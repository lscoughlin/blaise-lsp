{
  blaise-lsp - Code actions for unresolved names (card F12).

  Pure, in-memory query over a pinned analysis snapshot. Knows nothing
  about JSON, URIs, negotiated capabilities or line encodings: the wire
  adapter in Lsp.Protocol.Actions maps these results onto LSP 3.17
  textDocument/codeAction and codeAction/resolve responses.

  Result model
  ------------
  For an unresolved name the query proposes an implementation-uses
  addition, and only then when exactly one visible unit exports the name.
  The proposal carries a zero-width byte insertion (either appended to the
  existing implementation uses clause or anchored after the implementation
  keyword) plus everything resolve needs to revalidate: the diagnostic
  evidence, the target unit with its interface fingerprint, and the edit
  region. Competing exporters, an already-used target, a self-import and
  anything that is not a unit yield no action.

  Evidence shapes
  ---------------
  Two published facts can mark a name unresolved. Semantic refs carry
  Kind srkUnresolved with 1-based Line/Col (their spans stay 0-0, like
  every semantic span the frontend publishes); semantic diagnostics carry
  the compiler's E_SEMANTIC code with the "which is not in the uses
  clause" hint the semantic analyser appends (see TSemanticAnalyser.
  SemanticErrorInView in uSemantic.pas), and likewise a 0-0 span. Either
  suffices. A stale, positionless diagnostic never proposes on its own:
  the requested range must still spell the symbol in snapshot text.

  Insertion regions come from syntax tokens, never from uses-edge spans:
  the frontend publishes edges with empty spans, so the token scan is the
  production path. An implementation-section insertion cannot join the
  interface chain (back-edges through implementation uses are legal; see
  TUnitLoader.LoadTransitive), so WouldCreateInterfaceCycle only rejects
  a self-import for such insertions and still guards a hypothetical
  interface-section insertion that would close a cycle.
}
unit Lsp.Ide.Actions;

interface

uses
  SysUtils, Classes, Generics.Collections, StrUtils,
  Lsp.Types, Lsp.Text, Lsp.Analysis, Lsp.Facts;

const
  ACTION_KIND_QUICKFIX = 'quickfix';
  ACTION_USES_ADD = 'uses-add';

  { Diagnostic codes that can mark a name unresolved. E_SEMANTIC is what
    the compiler emits; unresolved-name is tolerated for older producers. }
  ACTION_DIAG_UNRESOLVED = 'unresolved-name';
  ACTION_DIAG_SEMANTIC = 'E_SEMANTIC';

type
  { One implementation-uses addition. EditOffset is a zero-width
    insertion point: the byte offset where EditText is inserted.
    HasDiagSpan is False when the evidence diagnostic carries no position
    (the 0-0 production shape). }
  TUsesAddAction = record
    Title: string;
    Kind: string;
    TargetUnit: string;
    SymbolName: string;
    DiagCode: string;
    DiagMessage: string;
    DiagSpan: TByteSpan;
    HasDiagSpan: Boolean;
    EditOffset: Int;
    EditText: string;
    TargetContextId: string;
    TargetFingerprint: string;
    SnapRevision: Int64;
  end;

  TResolveActionStatus = (
    rasOk,
    rasStale,
    rasUnknown
  );

{ Proposes an implementation-uses addition for ASymbolName at ARange in
  AFileId. Returns an owned list with zero or one actions; a nil snapshot,
  an unknown file, a non-unit, a cancelled token or missing evidence all
  yield an empty list, never an invented edit. }
function CollectUsesAddActions(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  const ARange: TByteSpan; const ASymbolName: string;
  ACancel: TCancelToken = nil): TList<TUsesAddAction>;

{ Re-runs the query for AStored on ASnap at ARange (the stored request
  span, which always spells the symbol) and requires the same target,
  diagnostic, region and dependency revision. rasOk fills AFresh with the
  revalidated proposal; rasStale means the world moved; rasUnknown means
  the input is malformed. }
function TryResolveUsesAddAction(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  const ARange: TByteSpan; const AStored: TUsesAddAction;
  out AFresh: TUsesAddAction;
  ACancel: TCancelToken = nil): TResolveActionStatus;

{ True when adding a Requester-to-Target edge in the given section would
  close an interface cycle. Implementation-section insertions never do
  (only a self-import is rejected there); interface-section insertions
  are rejected when Target already reaches Requester through interface
  uses edges published in syntax facts. }
function WouldCreateInterfaceCycle(ASnap: TAnalysisSnapshot;
  const ARequesterUnit, ATargetUnit: string;
  AInInterfaceSection: Boolean): Boolean;

{ True for diagnostics that mark ASymbolName unresolved: the tolerated
  unresolved-name code, or E_SEMANTIC with the quoted symbol and the
  uses-clause hint the compiler appends. }
function IsUnresolvedDiagnostic(const ACode, AMessage,
  ASymbolName: string): Boolean;

{ Compares the four revalidated axes: diagnostic, target, region and
  dependency revision. }
function SameUsesAddAction(const A, B: TUsesAddAction): Boolean;

implementation

function IsCancelled(ACancel: TCancelToken): Boolean;
begin
  Result := (ACancel <> nil) and ACancel.IsCancelled();
end;

function HasSubstring(const AHaystack, ANeedle: string): Boolean;
begin
  if ANeedle = '' then
    Exit(False);
  Result := Pos(LowerCase(ANeedle), LowerCase(AHaystack)) >= 0;
end;

function SpansOverlap(const A, B: TByteSpan): Boolean;
begin
  Result := (A.StartOffset < B.EndOffset) and (B.StartOffset < A.EndOffset);
end;

function EvidenceOverlaps(const AEvidence: TByteSpan;
  AEvidenceValid: Boolean; const ARange: TByteSpan): Boolean;
begin
  if (ARange.EndOffset <= ARange.StartOffset) then
    Exit(False);
  if AEvidenceValid and (AEvidence.EndOffset > AEvidence.StartOffset) then
    Exit(SpansOverlap(AEvidence, ARange));
  { Positionless evidence (the 0-0 production shape) cannot anchor the
    request; the caller already verified the range spells the symbol, so
    file-level evidence suffices. }
  Result := True;
end;

{ Byte range of a semantic ref. The frontend publishes 0-0 spans, so
  1-based Line/Col locate the name; the byte length of the name bounds it.
  ASCII-exact, best-effort past that. }
function RefByteRange(AIndex: TLineIndex; const ARef: TSemanticRef;
  out ARange: TByteSpan): Boolean;
var
  Pos: TLspPosition;
  Off: Int;
begin
  Result := False;
  ARange := MakeByteSpan(0, 0);
  if AIndex = nil then
    Exit;
  if ByteSpanValid(ARef.Span) and (ARef.Span.EndOffset > ARef.Span.StartOffset) then
  begin
    ARange := ARef.Span;
    Exit(True);
  end;
  if (ARef.Line <= 0) or (ARef.Col <= 0) then
    Exit;
  Pos := MakeLspPosition(ARef.Line - 1, ARef.Col - 1);
  if not AIndex.PositionToOffset(Pos, peUtf8, Off) then
    Exit;
  ARange := MakeByteSpan(Off, Off + Length(ARef.Name));
  Result := True;
end;

function OwnUnitName(ASnap: TAnalysisSnapshot; AFileId: TFileId): string;
var
  All: TList<TFileSemanticFacts>;
  Syn: TFileSyntaxFacts;
  I: Int;
begin
  Result := '';
  All := ASnap.GetAllSemantics();
  try
    for I := 0 to All.Count - 1 do
      if All[I].FileId = AFileId then
        Exit(All[I].UnitName);
  finally
    All.Free();
  end;
  Syn := ASnap.GetSyntax(AFileId);
  if Syn <> nil then
    Result := Syn.ModuleName;
end;

function SnapshotTextMatches(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  const ARange: TByteSpan; const ASymbolName: string): Boolean;
var
  Text: string;
begin
  Result := False;
  if (ASymbolName = '') or (ARange.EndOffset <= ARange.StartOffset) then
    Exit;
  if not ASnap.GetFileText(AFileId, Text) then
    Exit;
  if (ARange.StartOffset < 0) or (ARange.EndOffset > Length(Text)) then
    Exit;
  Result := SameText(Copy(Text, ARange.StartOffset,
    ARange.EndOffset - ARange.StartOffset), ASymbolName);
end;

{ Collects the distinct units (spelled as published) exporting ASymbolName
  through their interface section, excluding the requesting unit itself,
  private members and member decls that uses-visibility cannot reach.
  Enum members stay: they are reachable unqualified through uses. }
procedure FindExporterUnits(ASnap: TAnalysisSnapshot;
  const ASymbolName, AOwnUnit: string; AOutKeys, AOutNames: TStringList;
  out AExportFacts: TFileSemanticFacts; ACancel: TCancelToken);
var
  All: TList<TFileSemanticFacts>;
  I, J: Int;
  Decl: TSemanticDecl;
  Key: string;
begin
  AExportFacts := nil;
  All := ASnap.GetAllSemantics();
  try
    for I := 0 to All.Count - 1 do
    begin
      if IsCancelled(ACancel) then
        Exit;
      for J := 0 to All[I].Decls.Count - 1 do
      begin
        Decl := All[I].Decls[J];
        if not SameText(Decl.Name, ASymbolName) then
          Continue;
        if not Decl.IsInterfaceSection then
          Continue;
        if (Decl.Visibility = svPrivate) or
          (Decl.Visibility = svStrictPrivate) then
          Continue;
        if (Decl.OwnerName <> '') and (Decl.Kind <> sdkEnumMember) then
          Continue;
        if SameText(Decl.UnitName, AOwnUnit) then
          Continue;
        Key := UpperCase(Decl.UnitName);
        if AOutKeys.IndexOf(Key) < 0 then
        begin
          AOutKeys.Add(Key);
          AOutNames.Add(Decl.UnitName);
          if AExportFacts = nil then
            AExportFacts := All[I];
        end;
      end;
    end;
  finally
    All.Free();
  end;
end;

function TargetAlreadyUsed(ASyn: TFileSyntaxFacts;
  const ATargetUnit: string): Boolean;
var
  I: Int;
begin
  Result := False;
  if ASyn = nil then
    Exit;
  for I := 0 to ASyn.UsesEdges.Count - 1 do
    if SameText(ASyn.UsesEdges[I].UnitName, ATargetUnit) then
      Exit(True);
end;

{ Insertion point for an implementation-uses addition, derived from syntax
  tokens. Returns False when no implementation section (or no safe anchor
  past it) exists. When an implementation uses clause exists the insert
  lands before its terminating semicolon (AAppendToUses True, AEol
  unused); otherwise a fresh uses line goes after the implementation
  keyword. }
function FindImplUsesInsertion(ASyn: TFileSyntaxFacts; AIndex: TLineIndex;
  out AOffset: Int; out AAppendToUses: Boolean; out AEol: string): Boolean;
var
  I, UsesIdx, ImplIdx, SemiIdx: Int;
begin
  Result := False;
  AOffset := 0;
  AAppendToUses := False;
  AEol := #10;
  if (ASyn = nil) or (ASyn.Tokens.Count = 0) then
    Exit;
  ImplIdx := -1;
  for I := 0 to ASyn.Tokens.Count - 1 do
    if (ASyn.Tokens[I].Kind = stkKeyword) and
      SameText(ASyn.Tokens[I].Text, 'implementation') then
    begin
      ImplIdx := I;
      Break;
    end;
  if ImplIdx < 0 then
    Exit;
  UsesIdx := -1;
  for I := ImplIdx + 1 to ASyn.Tokens.Count - 1 do
    if (ASyn.Tokens[I].Kind = stkKeyword) and
      SameText(ASyn.Tokens[I].Text, 'uses') then
    begin
      UsesIdx := I;
      Break;
    end;
  if UsesIdx >= 0 then
  begin
    SemiIdx := -1;
    for I := UsesIdx + 1 to ASyn.Tokens.Count - 1 do
      if (ASyn.Tokens[I].Kind = stkPunctuation) and
        (ASyn.Tokens[I].Text = ';') then
      begin
        SemiIdx := I;
        Break;
      end;
    { The first semicolon past uses terminates that clause: unit names
      cannot contain one. A broken clause with no terminator is left
      alone rather than guessed at. }
    if SemiIdx < 0 then
      Exit;
    AOffset := ASyn.Tokens[SemiIdx].Span.StartOffset;
    AAppendToUses := True;
    Result := True;
    Exit;
  end;
  AOffset := ASyn.Tokens[ImplIdx].Span.EndOffset;
  if AIndex <> nil then
    AEol := AIndex.DetectLineEnding();
  if AEol = '' then
    AEol := #10;
  Result := True;
end;

function IsUnresolvedDiagnostic(const ACode, AMessage,
  ASymbolName: string): Boolean;
var
  Quoted: string;
begin
  Result := False;
  if ASymbolName = '' then
    Exit;
  if ACode = ACTION_DIAG_UNRESOLVED then
    Exit(True);
  if ACode <> ACTION_DIAG_SEMANTIC then
    Exit(False);
  Quoted := '''' + ASymbolName + '''';
  Result := HasSubstring(AMessage, Quoted) and
    HasSubstring(AMessage, 'uses clause');
end;

function HasUnresolvedEvidence(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  const ARange: TByteSpan; const ASymbolName: string;
  out ACode, AMessage: string; out ASpan: TByteSpan;
  out ASpanValid: Boolean; ACancel: TCancelToken): Boolean;
var
  All: TList<TFileSemanticFacts>;
  Syn: TFileSyntaxFacts;
  Index: TLineIndex;
  I, J: Int;
  RefRange: TByteSpan;
begin
  Result := False;
  ACode := '';
  AMessage := '';
  ASpan := MakeByteSpan(0, 0);
  ASpanValid := False;
  Index := ASnap.GetLineIndex(AFileId);
  All := ASnap.GetAllSemantics();
  try
    { Compiler diagnostics first: they carry the message the user sees.
      Unresolved refs back them up when no diagnostic is positioned. }
    for I := 0 to All.Count - 1 do
    begin
      if IsCancelled(ACancel) then
        Exit(False);
      if All[I].FileId <> AFileId then
        Continue;
      for J := 0 to All[I].Diagnostics.Count - 1 do
      begin
        if not IsUnresolvedDiagnostic(All[I].Diagnostics[J].Code,
          All[I].Diagnostics[J].Message, ASymbolName) then
          Continue;
        if not EvidenceOverlaps(All[I].Diagnostics[J].Span,
          ByteSpanValid(All[I].Diagnostics[J].Span) and
          (All[I].Diagnostics[J].Span.EndOffset >
           All[I].Diagnostics[J].Span.StartOffset), ARange) then
          Continue;
        ACode := All[I].Diagnostics[J].Code;
        AMessage := All[I].Diagnostics[J].Message;
        ASpan := All[I].Diagnostics[J].Span;
        ASpanValid := ByteSpanValid(ASpan) and
          (ASpan.EndOffset > ASpan.StartOffset);
        Exit(True);
      end;
    end;
    for I := 0 to All.Count - 1 do
    begin
      if IsCancelled(ACancel) then
        Exit(False);
      if All[I].FileId <> AFileId then
        Continue;
      for J := 0 to All[I].Refs.Count - 1 do
      begin
        if All[I].Refs[J].Kind <> srkUnresolved then
          Continue;
        if not SameText(All[I].Refs[J].Name, ASymbolName) then
          Continue;
        if not RefByteRange(Index, All[I].Refs[J], RefRange) then
          Continue;
        if not EvidenceOverlaps(RefRange, True, ARange) then
          Continue;
        ACode := ACTION_DIAG_UNRESOLVED;
        AMessage := 'Unresolved name ''' + ASymbolName + '''';
        ASpan := RefRange;
        ASpanValid := True;
        Exit(True);
      end;
    end;
  finally
    All.Free();
  end;
  { Syntax diagnostics cannot mark a name unresolved on their own, so the
    semantic pass above is the whole trigger. }
  Result := False;
end;

function WouldCreateInterfaceCycle(ASnap: TAnalysisSnapshot;
  const ARequesterUnit, ATargetUnit: string;
  AInInterfaceSection: Boolean): Boolean;
var
  Adjacency: TDictionary<string, TStringList>;
  OwnedLists: TList<TStringList>;
  Visited: TDictionary<string, Boolean>;
  Stack: TList<string>;
  Ids: TList<TFileId>;
  FileId: TFileId;
  Syn: TFileSyntaxFacts;
  I: Int;
  Edge: TUsesEdge;
  FromKey, ToKey, Curr, Next: string;
  AdjList: TStringList;
begin
  Result := False;
  if (ARequesterUnit = '') or (ATargetUnit = '') then
    Exit;
  if SameText(ARequesterUnit, ATargetUnit) then
    Exit(True);
  if not AInInterfaceSection then
    Exit(False);
  Adjacency := TDictionary<string, TStringList>.Create();
  try
    Ids := ASnap.GetAllFileIds();
    try
      for FileId in Ids do
      begin
        Syn := ASnap.GetSyntax(FileId);
        if Syn = nil then
          Continue;
        for I := 0 to Syn.UsesEdges.Count - 1 do
        begin
          Edge := Syn.UsesEdges[I];
          if not Edge.IsInterfaceSection then
            Continue;
          FromKey := UpperCase(Trim(Syn.ModuleName));
          if FromKey = '' then
            Continue;
          ToKey := UpperCase(Trim(Edge.UnitName));
          if (ToKey = '') or (ToKey = FromKey) then
            Continue;
          if not Adjacency.TryGetValue(FromKey, AdjList) then
          begin
            AdjList := TStringList.Create();
            Adjacency[FromKey] := AdjList;
          end;
          if AdjList.IndexOf(ToKey) < 0 then
            AdjList.Add(ToKey);
        end;
      end;
    finally
      Ids.Free();
    end;
    Visited := TDictionary<string, Boolean>.Create();
    Stack := TList<string>.Create();
    try
      Stack.Add(UpperCase(ATargetUnit));
      Visited[UpperCase(ATargetUnit)] := True;
      while Stack.Count > 0 do
      begin
        Curr := Stack[Stack.Count - 1];
        Stack.Delete(Stack.Count - 1);
        if Curr = UpperCase(ARequesterUnit) then
          Exit(True);
        if Adjacency.TryGetValue(Curr, AdjList) then
          for I := 0 to AdjList.Count - 1 do
          begin
            Next := AdjList[I];
            if not Visited.ContainsKey(Next) then
            begin
              Visited[Next] := True;
              Stack.Add(Next);
            end;
          end;
      end;
    finally
      Stack.Free();
      Visited.Free();
    end;
  finally
    OwnedLists := Adjacency.Values();
    try
      for AdjList in OwnedLists do
        AdjList.Free();
    finally
      OwnedLists.Free();
    end;
    Adjacency.Free();
  end;
end;

function SameUsesAddAction(const A, B: TUsesAddAction): Boolean;
begin
  Result := SameText(A.TargetUnit, B.TargetUnit) and
    SameText(A.SymbolName, B.SymbolName) and
    (A.DiagCode = B.DiagCode) and
    (A.DiagSpan.StartOffset = B.DiagSpan.StartOffset) and
    (A.DiagSpan.EndOffset = B.DiagSpan.EndOffset) and
    (A.EditOffset = B.EditOffset) and
    (A.EditText = B.EditText) and
    (A.TargetFingerprint = B.TargetFingerprint);
end;

function CollectUsesAddActions(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  const ARange: TByteSpan; const ASymbolName: string;
  ACancel: TCancelToken = nil): TList<TUsesAddAction>;
var
  Syn: TFileSyntaxFacts;
  Index: TLineIndex;
  OwnUnit: string;
  ExporterKeys, ExporterNames: TStringList;
  ExportFacts: TFileSemanticFacts;
  TargetUnit: string;
  InsertOffset: Int;
  AppendToUses: Boolean;
  InsertEol: string;
  Action: TUsesAddAction;
  Text: string;
begin
  Result := TList<TUsesAddAction>.Create();
  try
    if (ASnap = nil) or (AFileId <= 0) or (ASymbolName = '') then
      Exit;
    if IsCancelled(ACancel) then
      Exit;
    if (ARange.EndOffset <= ARange.StartOffset) then
      Exit;
    Syn := ASnap.GetSyntax(AFileId);
    if (Syn = nil) or not Syn.IsUnit then
      Exit;
    if not ASnap.GetFileText(AFileId, Text) then
      Exit;
    if not SnapshotTextMatches(ASnap, AFileId, ARange, ASymbolName) then
      Exit;
    OwnUnit := OwnUnitName(ASnap, AFileId);
    if OwnUnit = '' then
      OwnUnit := Syn.ModuleName;
    if not HasUnresolvedEvidence(ASnap, AFileId, ARange, ASymbolName,
      Action.DiagCode, Action.DiagMessage, Action.DiagSpan,
      Action.HasDiagSpan, ACancel) then
      Exit;
    if IsCancelled(ACancel) then
      Exit;
    ExporterKeys := TStringList.Create();
    ExporterNames := TStringList.Create();
    try
      FindExporterUnits(ASnap, ASymbolName, OwnUnit, ExporterKeys,
        ExporterNames, ExportFacts, ACancel);
      if IsCancelled(ACancel) then
        Exit;
      { Zero exporters: nothing visible to add. Several: competing
        exports the action must not choose between. }
      if ExporterKeys.Count <> 1 then
        Exit;
      TargetUnit := ExporterNames[0];
    finally
      ExporterNames.Free();
      ExporterKeys.Free();
    end;
    if TargetAlreadyUsed(Syn, TargetUnit) then
      Exit;
    if WouldCreateInterfaceCycle(ASnap, OwnUnit, TargetUnit, False) then
      Exit;
    Index := ASnap.GetLineIndex(AFileId);
    if not FindImplUsesInsertion(Syn, Index, InsertOffset, AppendToUses,
      InsertEol) then
      Exit;
    if AppendToUses then
      Action.EditText := ', ' + TargetUnit
    else
      Action.EditText := InsertEol + 'uses ' + TargetUnit + ';';
    Action.EditOffset := InsertOffset;
    if (Action.EditOffset < 0) or (Action.EditOffset > Length(Text)) then
      Exit;
    if IsCancelled(ACancel) then
      Exit;
    Action.Title := 'Add ''' + TargetUnit + ''' to implementation uses (' +
      ASymbolName + ')';
    Action.Kind := ACTION_KIND_QUICKFIX;
    Action.TargetUnit := TargetUnit;
    Action.SymbolName := ASymbolName;
    if ExportFacts <> nil then
    begin
      Action.TargetContextId := ExportFacts.ContextId;
      Action.TargetFingerprint := ExportFacts.InterfaceFingerprint;
    end
    else
    begin
      Action.TargetContextId := '';
      Action.TargetFingerprint := '';
    end;
    Action.SnapRevision := ASnap.Revision;
    Result.Add(Action);
  except
    Result.Free();
    raise;
  end;
end;

function TryResolveUsesAddAction(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  const ARange: TByteSpan; const AStored: TUsesAddAction;
  out AFresh: TUsesAddAction;
  ACancel: TCancelToken = nil): TResolveActionStatus;
var
  Fresh: TList<TUsesAddAction>;
begin
  AFresh.Title := '';
  AFresh.Kind := '';
  AFresh.TargetUnit := '';
  AFresh.SymbolName := '';
  AFresh.DiagCode := '';
  AFresh.DiagMessage := '';
  AFresh.DiagSpan := MakeByteSpan(0, 0);
  AFresh.HasDiagSpan := False;
  AFresh.EditOffset := 0;
  AFresh.EditText := '';
  AFresh.TargetContextId := '';
  AFresh.TargetFingerprint := '';
  AFresh.SnapRevision := 0;
  Result := rasUnknown;
  if (ASnap = nil) or (AFileId <= 0) then
    Exit(rasUnknown);
  if (AStored.TargetUnit = '') or (AStored.SymbolName = '') then
    Exit(rasUnknown);
  if (AStored.EditOffset < 0) or (AStored.EditText = '') then
    Exit(rasUnknown);
  if (ARange.EndOffset <= ARange.StartOffset) then
    Exit(rasUnknown);
  if IsCancelled(ACancel) then
    Exit(rasUnknown);
  Fresh := CollectUsesAddActions(ASnap, AFileId, ARange,
    AStored.SymbolName, ACancel);
  try
    if IsCancelled(ACancel) then
      Exit(rasUnknown);
    if Fresh.Count <> 1 then
      Exit(rasStale);
    if not SameUsesAddAction(Fresh[0], AStored) then
      Exit(rasStale);
    AFresh := Fresh[0];
    AFresh.SnapRevision := ASnap.Revision;
    Result := rasOk;
  finally
    Fresh.Free();
  end;
end;

end.
