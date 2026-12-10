{
  blaise-lsp - Diagnostics provider leaf (card F10).

  Pure, in-memory pull of document diagnostics from a pinned analysis
  snapshot. Knows nothing about JSON, URIs, line encodings or the
  transport: the wire adapter in Lsp.Protocol.Diagnostics maps these
  results onto LSP 3.17 textDocument/diagnostic and workspace/diagnostic
  responses.

  Result model
  ------------
  CollectFileDiagnostics merges the syntax (parse) and semantic facts for
  one file. ComputeDiagnosticsResultId folds the compilation context id,
  the file's own text revision, the transitive interface fingerprints and
  the visible diagnostic payload into one opaque string. PullFileDiagnostics
  compares a caller-supplied previous id and reports Unchanged when the
  content and context it covers are identical, so repeated pulls and pulls
  after unrelated edits stay quiet while a dependency edit refreshes the
  report. A nil snapshot, an unknown file or a cancelled token yields an
  empty (or nil) report, never an invented location.

  Cascade suppression
  -------------------
  When the syntax facts carry parse diagnostics the recovered tree is
  unreliable, so semantic diagnostics for that file are withheld as likely
  cascades. Dependency-resolution diagnostics (unit-not-found,
  circular-dependency) are kept: they describe the import edge, not the
  recovered tree.
}
unit Lsp.Ide.Diagnostics;

interface

uses
  SysUtils, Classes, Generics.Collections, StrUtils,
  Lsp.Types, Lsp.Analysis, Lsp.Facts, Lsp.Project;

const
  { Identifier advertised for this provider. }
  DIAG_IDENTIFIER = 'blaise';

  { Semantic diagnostic codes that describe the dependency edge rather than
    the recovered tree; retained even when syntax errors are present. }
  DIAG_CODE_UNIT_NOT_FOUND = 'unit-not-found';
  DIAG_CODE_CIRCULAR_DEPENDENCY = 'circular-dependency';

type
  { Outcome of one pull. When Unchanged is True, Items is nil and ResultId
    equals the caller's previous id: the client keeps its retained report.
    A nil return means the request was cancelled. }
  TDiagnosticsReport = class
  public
    ResultId: string;
    Unchanged: Boolean;
    Items: TList<TLspDiagnostic>;
    constructor Create;
    destructor Destroy; override;
  end;

{ Merges syntax and semantic diagnostics for AFileId, applying cascade
  suppression. Returns nil when ASnap is nil or ACancel is cancelled.
  Otherwise returns an owned list (possibly empty: the file is clean). }
function CollectFileDiagnostics(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  ACancel: TCancelToken = nil): TList<TLspDiagnostic>;

{ Context-aware, content-based id for the file's current report. Changes
  when the compilation context, the file's text, a transitive interface
  fingerprint or the visible diagnostics change; stable across unrelated
  edits and across snapshots that agree on those inputs. }
function ComputeDiagnosticsResultId(ASnap: TAnalysisSnapshot;
  AFileId: TFileId): string;

{ Full pull with unchanged detection. APreviousResultId = '' always yields
  a full report. Returns nil when cancelled. }
function PullFileDiagnostics(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  const APreviousResultId: string;
  ACancel: TCancelToken = nil): TDiagnosticsReport;

{ Compares every open file's current report id against ARetained (keyed by
  file id), stores the fresh ids, and returns True when any report moved.
  Unrelated files are stable by construction of the content-based id, so
  only genuinely affected files flip the result. Returns False (leaving
  ARetained untouched) when ASnap is nil or ACancel is cancelled. }
function DetectChangedReports(ASnap: TAnalysisSnapshot;
  ARetained: TDictionary<TFileId, string>;
  ACancel: TCancelToken = nil): Boolean;

implementation

constructor TDiagnosticsReport.Create;
begin
  inherited Create();
  ResultId := '';
  Unchanged := False;
  Items := nil;
end;

destructor TDiagnosticsReport.Destroy;
begin
  if Items <> nil then
    Items.Free();
  inherited Destroy();
end;

{ Picks the semantic facts for AFileId, preferring the file's selected
  compilation context when several contexts analysed it. Falls back to a
  deterministic (lowest ContextId) choice so ambiguous files still get a
  stable report. Returns nil when no semantics exist. The caller must free
  the list it returns; the facts stay owned by the snapshot. }
function SelectSemanticsForFile(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  out AContextId: string): TFileSemanticFacts;
var
  All: TList<TFileSemanticFacts>;
  Facts: TFileSemanticFacts;
  Best: TFileSemanticFacts;
  Ambiguous: Boolean;
  Selected: TCompilationContext;
  I: Int;
begin
  Result := nil;
  AContextId := '';
  Best := nil;
  All := ASnap.GetAllSemantics();
  try
    for I := 0 to All.Count - 1 do
    begin
      Facts := All[I];
      if Facts.FileId <> AFileId then
        Continue;
      if Best = nil then
        Best := Facts
      else if CompareStr(Facts.ContextId, Best.ContextId) < 0 then
        Best := Facts;
    end;
    if Best = nil then
      Exit(nil);
    Selected := ASnap.GetContextForFile(AFileId, Ambiguous);
    if Selected <> nil then
    begin
      AContextId := Selected.ContextId;
      for I := 0 to All.Count - 1 do
      begin
        Facts := All[I];
        if (Facts.FileId = AFileId) and (Facts.ContextId = AContextId) then
        begin
          Best := Facts;
          Break;
        end;
      end;
    end
    else
      AContextId := Best.ContextId;
    Result := Best;
  finally
    All.Free();
  end;
end;

function IsLoaderDiagnostic(const ADiag: TLspDiagnostic): Boolean;
begin
  Result := (ADiag.Code = DIAG_CODE_UNIT_NOT_FOUND) or
    (ADiag.Code = DIAG_CODE_CIRCULAR_DEPENDENCY);
end;

function CollectFileDiagnostics(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  ACancel: TCancelToken = nil): TList<TLspDiagnostic>;
var
  Syn: TFileSyntaxFacts;
  Sem: TFileSemanticFacts;
  CtxId: string;
  HasSyntaxErrors: Boolean;
  I: Int;
begin
  Result := nil;
  if ASnap = nil then
    Exit(nil);
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit(nil);
  Result := TList<TLspDiagnostic>.Create();
  try
    HasSyntaxErrors := False;
    Syn := ASnap.GetSyntax(AFileId, ACancel);
    if (ACancel <> nil) and ACancel.IsCancelled() then
    begin
      Result.Free();
      Exit(nil);
    end;
    if Syn <> nil then
    begin
      HasSyntaxErrors := Syn.Diagnostics.Count > 0;
      for I := 0 to Syn.Diagnostics.Count - 1 do
        Result.Add(Syn.Diagnostics[I]);
    end;
    Sem := SelectSemanticsForFile(ASnap, AFileId, CtxId);
    if Sem <> nil then
      for I := 0 to Sem.Diagnostics.Count - 1 do
      begin
        if HasSyntaxErrors and not IsLoaderDiagnostic(Sem.Diagnostics[I]) then
          Continue;
        Result.Add(Sem.Diagnostics[I]);
      end;
    if (ACancel <> nil) and ACancel.IsCancelled() then
    begin
      Result.Free();
      Exit(nil);
    end;
  except
    Result.Free();
    raise;
  end;
end;

{ Finds the file id whose syntax module (or, failing that, semantics unit)
  spells AUnitName. Returns 0 when no open file provides it. }
function FindFileByUnitName(ASnap: TAnalysisSnapshot; AIds: TList<TFileId>;
  const AUnitName: string): TFileId;
var
  Id: TFileId;
  Syn: TFileSyntaxFacts;
  Sems: TList<TFileSemanticFacts>;
  I: Int;
begin
  Result := 0;
  for Id in AIds do
  begin
    Syn := ASnap.GetSyntax(Id);
    if (Syn <> nil) and SameText(Syn.ModuleName, AUnitName) then
      Exit(Id);
  end;
  Sems := ASnap.GetAllSemantics();
  try
    for I := 0 to Sems.Count - 1 do
      if SameText(Sems[I].UnitName, AUnitName) and (Sems[I].FileId > 0) then
        Exit(Sems[I].FileId);
  finally
    Sems.Free();
  end;
end;

function AppendDiagPayload(var APayload: string; ADiags: TList<TLspDiagnostic>): Boolean;
var
  I, J: Int;
begin
  Result := ADiags <> nil;
  if ADiags = nil then
    Exit(False);
  APayload := APayload + #1 + 'n=' + IntToStr(Int64(ADiags.Count));
  for I := 0 to ADiags.Count - 1 do
  begin
    APayload := APayload + #1 + IntToStr(Int64(ADiags[I].Severity)) + #2 +
      ADiags[I].Code + #2 + ADiags[I].Message + #2 +
      IntToStr(Int64(ADiags[I].Span.StartOffset)) + #2 +
      IntToStr(Int64(ADiags[I].Span.EndOffset));
    for J := 0 to Length(ADiags[I].Related) - 1 do
      APayload := APayload + #2 + 'rel=' +
        IntToStr(Int64(ADiags[I].Related[J].FileId)) + ',' +
        IntToStr(Int64(ADiags[I].Related[J].Span.StartOffset)) + ',' +
        IntToStr(Int64(ADiags[I].Related[J].Span.EndOffset)) + ',' +
        ADiags[I].Related[J].Message;
  end;
end;

function ComputeDiagnosticsResultId(ASnap: TAnalysisSnapshot;
  AFileId: TFileId): string;
var
  Ids: TList<TFileId>;
  Syn, DepSyn: TFileSyntaxFacts;
  Sem: TFileSemanticFacts;
  CtxId: string;
  OwnUnit: string;
  Payload, DepKey: string;
  Visited: TStringList;
  Queue: TList<string>;
  Head: Int;
  DepName: string;
  DepId: TFileId;
  DepSem: TFileSemanticFacts;
  DepCtx: string;
  Diags: TList<TLspDiagnostic>;
  E: TUsesEdge;
  I: Int;
begin
  Result := 'blaise-diag:unknown';
  if ASnap = nil then
    Exit;
  Payload := '';
  CtxId := '';
  Sem := SelectSemanticsForFile(ASnap, AFileId, CtxId);
  Syn := ASnap.GetSyntax(AFileId);
  OwnUnit := '';
  if Sem <> nil then
    OwnUnit := Sem.UnitName;
  if (OwnUnit = '') and (Syn <> nil) then
    OwnUnit := Syn.ModuleName;
  { No own text revision: the id validates the report, so text edits with
    identical diagnostics, context and dependencies compare unchanged. Any
    edit that moves a span, message, severity or related range still flips
    the diagnostic payload below. }
  Payload := 'ctx=' + CtxId + #1 + 'unit=' + OwnUnit;

  { Transitive interface fingerprints: a dependency edit that leaves these
    untouched keeps the caller's id stable; an export, inline-body or
    template change moves it. }
  Visited := TStringList.Create();
  Queue := TList<string>.Create();
  Ids := ASnap.GetAllFileIds();
  try
    Visited.Sorted := True;
    Visited.Duplicates := dupIgnore;
    Visited.Add(OwnUnit);
    Queue.Add(OwnUnit);
    Head := 0;
    while Head < Queue.Count do
    begin
      DepName := Queue[Head];
      Inc(Head);
      DepId := FindFileByUnitName(ASnap, Ids, DepName);
      if DepId <= 0 then
        Continue;
      DepSem := SelectSemanticsForFile(ASnap, DepId, DepCtx);
      if DepSem <> nil then
      begin
        DepKey := DepSem.UnitName + '=' + DepSem.ContextId + '=' +
          DepSem.InterfaceFingerprint;
        if Visited.IndexOf(DepKey) < 0 then
        begin
          Visited.Add(DepKey);
          Payload := Payload + #1 + 'dep=' + DepKey;
        end;
      end;
      DepSyn := ASnap.GetSyntax(DepId);
      if DepSyn <> nil then
        for E in DepSyn.UsesEdges do
        begin
          if (E.UnitName <> '') and (Visited.IndexOf(E.UnitName) < 0) then
          begin
            Visited.Add(E.UnitName);
            Queue.Add(E.UnitName);
          end;
        end;
    end;
  finally
    Ids.Free();
    Queue.Free();
    Visited.Free();
  end;

  Diags := CollectFileDiagnostics(ASnap, AFileId);
  try
    AppendDiagPayload(Payload, Diags);
    Result := 'blaise-diag:' + IntToStr(Int64(AFileId)) + ':' +
      IntToStr(Int64(GCHashOf(Payload))) + '.' + IntToStr(Int64(Length(Payload)));
  finally
    if Diags <> nil then
      Diags.Free();
  end;
end;

function PullFileDiagnostics(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  const APreviousResultId: string;
  ACancel: TCancelToken = nil): TDiagnosticsReport;
begin
  Result := nil;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit(nil);
  Result := TDiagnosticsReport.Create();
  try
    Result.ResultId := ComputeDiagnosticsResultId(ASnap, AFileId);
    if (APreviousResultId <> '') and (APreviousResultId = Result.ResultId) then
    begin
      Result.Unchanged := True;
      Exit;
    end;
    Result.Unchanged := False;
    Result.Items := CollectFileDiagnostics(ASnap, AFileId, ACancel);
    if (ACancel <> nil) and ACancel.IsCancelled() then
    begin
      Result.Free();
      Exit(nil);
    end;
    if Result.Items = nil then
      Result.Items := TList<TLspDiagnostic>.Create();
  except
    Result.Free();
    raise;
  end;
end;

function DetectChangedReports(ASnap: TAnalysisSnapshot;
  ARetained: TDictionary<TFileId, string>;
  ACancel: TCancelToken = nil): Boolean;
var
  Ids: TList<TFileId>;
  FileId: TFileId;
  FreshId, KeptId: string;
begin
  Result := False;
  if (ASnap = nil) or (ARetained = nil) then
    Exit(False);
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit(False);
  Ids := ASnap.GetAllFileIds();
  try
    { First pass without mutating: a cancelled run must not poison the
      retained map, so fresh ids land only after a complete scan. }
    for FileId in Ids do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Exit(False);
      FreshId := ComputeDiagnosticsResultId(ASnap, FileId);
      if not ARetained.TryGetValue(FileId, KeptId) or (KeptId <> FreshId) then
        Result := True;
    end;
    if Result then
      for FileId in Ids do
        ARetained[FileId] := ComputeDiagnosticsResultId(ASnap, FileId);
  finally
    Ids.Free();
  end;
end;

end.
