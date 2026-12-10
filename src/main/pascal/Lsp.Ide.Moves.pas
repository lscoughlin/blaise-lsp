{
  blaise-lsp - File moves (card F15).

  Answers workspace/willRenameFiles and applies workspace/didRenameFiles
  from a pinned analysis snapshot. The query core touches only immutable
  fact tables: an unambiguous unit move (old file URI to new file URI)
  maps to the same text edits a unit rename would produce (card F11 owns
  that machinery and this unit reuses it), covering the moved file's own
  unit heading plus every bound uses reference in affected sources. The
  physical move itself stays the client's job: willRename returns text
  edits only, gated on client resource-operation support, and didRename
  refreshes host file IDs, paths and dependency revisions after the move
  notification.

  Refusal model: a conflicting unit mapping (another analysed file already
  owns the new unit name), an uncovered context (the moved file selects no
  single compilation context), a stale snapshot revision, a non-unit move,
  a new file name that is not a valid Blaise identifier, or unchanged
  names yield no edit rather than an unsafe one. Only the
  resource-operation gate is a request error, mirroring the rename
  precedent; mapping failures answer with a null edit.

  The wire adapter lives in this unit, following the rename/links
  precedent rather than the F12 actions split: there is no resolve
  round-trip and no opaque data to revalidate, so a single handler covers
  capability advertisement (workspace.fileOperations filters),
  willRenameFiles and the host refresh. The constructor takes the server,
  never JSON; the snapshot and host are assigned by the owner (tests or
  the coordinator wiring). didRenameFiles notifications do not reach
  handlers through the current server dispatcher (unknown notifications
  are ignored there), so the coordinator wires ApplyDidRenameFiles into
  its notification routing; the function itself is host-level and tested
  directly.
}
unit Lsp.Ide.Moves;

interface

uses
  SysUtils, Classes, Generics.Collections,
  Json.Types,
  Lsp.Types, Lsp.Text, Lsp.Server, Lsp.Facts, Lsp.Analysis,
  Lsp.Ide.Rename;

type
  { Every way a file move can be refused. meNone means the move maps to
    an edit list (possibly empty when the names match). }
  TMovesError = (
    meNone,
    meNoTarget,        { old URI is not a known analysed file }
    meNotUnit,         { old file declares no unit: programs cannot move-rename }
    meBadName,         { new file base name is not a valid Blaise identifier }
    meSameName,        { old and new unit names match: nothing to edit }
    meConflict,        { another analysed file already owns the new unit name }
    meStale,           { snapshot revision moved or context uncovered }
    meGenerated,       { declaration or file has no authored source }
    meExternalFile,    { an edit lands outside the open documents }
    meNeedsResourceOp  { unit move without client resource-operation support }
  );

  { One unambiguous unit move in snapshot coordinates. }
  TMoveTarget = record
    OldFileId:   TFileId;
    OldUri:      string;
    OldUnitName: string;
    NewUri:      string;
    NewUnitName: string;
    Decl:        TSemanticDecl;
  end;

{ Stable human-readable message for a refusal. }
function MovesErrorMessage(AError: TMovesError): string;

{ Maps a refusal onto its LSP error code: malformed input is invalid
  params, every semantic refusal is a failed request. }
function MovesErrorToCode(AError: TMovesError): Int32;

{ The unit name carried by APath: the file base name without its .pas
  extension. Returns '' when the path has no usable base name. Case is
  preserved; Blaise compares unit names case-insensitively. }
function UnitNameForFilePath(const APath: string): string;

{ Resolves AOldUri to its analysed unit declaration and derives the new
  unit name from ANewUri. Returns False with AError set when the old URI
  is unknown (meNoTarget), declares no unit (meNotUnit), or the new path
  yields no usable name (meBadName). }
function TryResolveMoveTarget(ASnap: TAnalysisSnapshot; const AOldUri,
  ANewUri: string; out ATarget: TMoveTarget;
  out AError: TMovesError): Boolean;

{ Revalidates a resolved move: revision freshness, identifier grammar,
  change, conflict, context coverage and the F11 rename rules. Returns
  True (AError = meNone) exactly when the move may proceed. AExpectedRev
  below zero skips the freshness check; the wire adapter passes -1 and
  tests pin a real revision. }
function CheckMoveTarget(ASnap: TAnalysisSnapshot;
  const ATarget: TMoveTarget; AAllowPhysicalMove: Boolean;
  AExpectedRev: Int64; out AError: TMovesError): Boolean;

{ Full move query: resolve, revalidate and collect the disjoint edit
  list (the unit heading plus every bound uses reference, sorted by file
  then offset). Returns an empty list with AError set on any refusal.
  The caller owns the returned list. }
function ComputeMoveEdits(ASnap: TAnalysisSnapshot; const AOldUri,
  ANewUri: string; AAllowPhysicalMove: Boolean; AExpectedRev: Int64;
  out AError: TMovesError; ACancel: TCancelToken): TList<TRenameEdit>;

{ Host-level didRenameFiles refresh for one moved file: carries the old
  buffer text onto the new URI (close plus open, so file IDs, paths and
  dependency revisions refresh through the normal open path) and returns
  the new file ID. Returns False when the old URI holds no document.
  The coordinator calls this from its didRenameFiles notification
  routing; the server dispatcher does not fan notifications out to
  handlers today. }
function ApplyDidRenameFiles(AHost: TAnalysisHost; const AOldUri,
  ANewUri: string; const ALanguageId: string; AVersion: Int64;
  out ANewFileId: TFileId): Boolean;

type
  { Wire adapter: advertises workspace.fileOperations willRename/didRename
    filters for Blaise sources and answers workspace/willRenameFiles from
    the pinned snapshot. The snapshot is assigned by the owner (tests or
    the coordinator wiring); a nil snapshot answers with a null edit so a
    request never blocks on analysis. }
  TMovesHandler = class(ILspRequestHandler)
  private
    [Weak] FServer: TLspServer;
    [Weak] FSnapshot: TAnalysisSnapshot;
    [Weak] FHost: TAnalysisHost;
    function EncodeRange(AIndex: TLineIndex; const ASpan: TByteSpan;
      AEnc: TPositionEncoding): TJSONObject;
    function EncodeEdit(const AEdit: TRenameEdit;
      AEnc: TPositionEncoding; out AUri: string): TJSONObject;
    { Reads the files array of a willRenameFiles request into parallel
      old/new URI lists. Returns False on malformed input. }
    function ReadMoveFiles(AParams: TJSONData; AOldUris,
      ANewUris: TStringList): Boolean;
    function AnswerWillRename(AOldUris, ANewUris: TStringList;
      ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32;
      out AErrMsg: string): Boolean;
  public
    constructor Create(AServer: TLspServer);
    property Snapshot: TAnalysisSnapshot read FSnapshot write FSnapshot;
    property Host: TAnalysisHost read FHost write FHost;
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
  end;

implementation

function MovesErrorMessage(AError: TMovesError): string;
begin
  case AError of
    meNone:            Result := '';
    meNoTarget:        Result := 'Moved file is not a known analysed file';
    meNotUnit:         Result := 'Only unit files can be move-renamed';
    meBadName:         Result := 'New file name is not a valid Blaise unit name';
    meSameName:        Result := 'New unit name matches the old one';
    meConflict:        Result := 'Another file already owns the new unit name';
    meStale:           Result := 'Move input is stale or its context is uncovered';
    meGenerated:       Result := 'Moved unit has no authored source';
    meExternalFile:    Result := 'Move reaches a file outside the open documents';
    meNeedsResourceOp: Result := 'A unit move requires a client resource operation';
  else
    Result := 'Move refused';
  end;
end;

function MovesErrorToCode(AError: TMovesError): Int32;
begin
  if AError = meBadName then
    Result := LSP_ERR_INVALID_PARAMS
  else
    Result := LSP_ERR_REQUEST_FAILED;
end;

{ The file base name: everything after the last path separator. Blaise
  strings are 0-based (ADR-0002), so Copy takes 0-based offsets here. }
function BaseNameOf(const APath: string): string;
var
  I, Cut: Int;
begin
  Cut := 0;
  for I := 0 to Length(APath) - 1 do
  begin
    if (Copy(APath, I, 1) = '/') or (Copy(APath, I, 1) = '\') then
      Cut := I + 1;
  end;
  Result := Copy(APath, Cut, Length(APath) - Cut);
end;

function EndsWithPas(const ABase: string): Boolean;
begin
  Result := (Length(ABase) > 4) and
    (Copy(ABase, Length(ABase) - 4, 4) = '.pas');
end;

function UnitNameForFilePath(const APath: string): string;
var
  Base: string;
begin
  Result := '';
  Base := BaseNameOf(Trim(APath));
  if not EndsWithPas(Base) then
    Exit;
  Result := Copy(Base, 0, Length(Base) - 4);
  if Trim(Result) = '' then
    Result := '';
end;

{ The snapshot-side file ID behind a document URI, or 0. Mirrors the
  rename/links bridge so the handler never assumes shared file IDs. }
function SnapshotFileIdForUri(ASnap: TAnalysisSnapshot;
  const AUri: string): TFileId;
var
  FileIds: TList<TFileId>;
  I: Int;
begin
  Result := 0;
  if (ASnap = nil) or (AUri = '') then
    Exit;
  FileIds := ASnap.GetAllFileIds();
  try
    for I := 0 to FileIds.Count - 1 do
    begin
      if ASnap.GetFileUri(FileIds[I]) = AUri then
        Exit(FileIds[I]);
    end;
  finally
    FileIds.Free();
  end;
end;

function TryResolveMoveTarget(ASnap: TAnalysisSnapshot; const AOldUri,
  ANewUri: string; out ATarget: TMoveTarget;
  out AError: TMovesError): Boolean;
var
  Sem: TFileSemanticFacts;
  NewPath: string;
  I: Int;
begin
  Result := False;
  AError := meNoTarget;
  ATarget.OldFileId := 0;
  ATarget.OldUri := AOldUri;
  ATarget.OldUnitName := '';
  ATarget.NewUri := ANewUri;
  ATarget.NewUnitName := '';
  ATarget.Decl.DeclKey := '';
  if ASnap = nil then
    Exit;
  ATarget.OldFileId := SnapshotFileIdForUri(ASnap, AOldUri);
  if ATarget.OldFileId <= 0 then
    Exit;
  Sem := ASnap.GetSemantics(ATarget.OldFileId);
  if Sem = nil then
    Exit;
  { Only a unit move renames: the moved file must declare a unit. A
    program or any other module kind has no heading/import mapping. }
  for I := 0 to Sem.Decls.Count - 1 do
  begin
    if (Sem.Decls[I].Kind = sdkUnit) and
      (Sem.Decls[I].FileId = ATarget.OldFileId) then
    begin
      ATarget.Decl := Sem.Decls[I];
      Break;
    end;
  end;
  if ATarget.Decl.DeclKey = '' then
  begin
    AError := meNotUnit;
    Exit;
  end;
  ATarget.OldUnitName := ATarget.Decl.Name;
  if not UriToFilePath(ANewUri, NewPath) then
  begin
    AError := meBadName;
    Exit;
  end;
  ATarget.NewUnitName := UnitNameForFilePath(NewPath);
  if ATarget.NewUnitName = '' then
  begin
    AError := meBadName;
    Exit;
  end;
  AError := meNone;
  Result := True;
end;

{ True when another analysed file already owns ANewName: either its unit
  declaration spells it (case-insensitively, the language rule) or its
  own file base does. The moved file itself never counts. }
function HasMoveConflict(ASnap: TAnalysisSnapshot;
  const ATarget: TMoveTarget): Boolean;
var
  FileIds: TList<TFileId>;
  I, J: Int;
  Sem: TFileSemanticFacts;
  Path: string;
begin
  Result := False;
  FileIds := ASnap.GetAllFileIds();
  try
    for I := 0 to FileIds.Count - 1 do
    begin
      if FileIds[I] = ATarget.OldFileId then
        Continue;
      Sem := ASnap.GetSemantics(FileIds[I]);
      if Sem <> nil then
      begin
        for J := 0 to Sem.Decls.Count - 1 do
        begin
          if (Sem.Decls[J].Kind = sdkUnit) and
            (Sem.Decls[J].FileId = FileIds[I]) and
            SameText(Sem.Decls[J].Name, ATarget.NewUnitName) then
            Exit(True);
        end;
      end;
      Path := ASnap.GetFilePath(FileIds[I]);
      if (Path <> '') and
        SameText(UnitNameForFilePath(Path), ATarget.NewUnitName) and
        (UnitNameForFilePath(Path) <> '') then
        Exit(True);
    end;
  finally
    FileIds.Free();
  end;
end;

{ Maps the rename refusal onto the move refusal. Overload splits and
  collisions are conflicting mappings here; unbound or ambiguous uses of
  the old name mean the snapshot cannot prove coverage, which is stale
  input for a move. }
function MapRenameError(AError: TRenameError): TMovesError;
begin
  case AError of
    reNone:            Result := meNone;
    reNoTarget:        Result := meNoTarget;
    reBadIdentifier:   Result := meBadName;
    reKeyword:         Result := meBadName;
    reOverloadChanged: Result := meConflict;
    reCollision:       Result := meConflict;
    reCapture:         Result := meStale;
    reMissingCoverage: Result := meStale;
    reAmbiguous:       Result := meStale;
    reGenerated:       Result := meGenerated;
    reExternalFile:    Result := meExternalFile;
    reNeedsResourceOp: Result := meNeedsResourceOp;
  else
    Result := meStale;
  end;
end;

function CheckMoveTarget(ASnap: TAnalysisSnapshot;
  const ATarget: TMoveTarget; AAllowPhysicalMove: Boolean;
  AExpectedRev: Int64; out AError: TMovesError): Boolean;
var
  RenameTarget: TRenameTarget;
  RenameErr: TRenameError;
  Ambiguous: Boolean;
begin
  Result := False;
  AError := meStale;
  if (ASnap = nil) or (ATarget.Decl.DeclKey = '') then
  begin
    AError := meNoTarget;
    Exit;
  end;
  { A pinned revision the caller no longer holds is stale input: the
    edits below would be computed against facts the caller never saw. }
  if (AExpectedRev >= 0) and (ASnap.Revision <> AExpectedRev) then
    Exit;
  if ATarget.Decl.IsFromArtifactOnly or ATarget.Decl.IsExternal then
  begin
    AError := meGenerated;
    Exit;
  end;
  if not IsValidRenameIdentifier(ATarget.NewUnitName) then
  begin
    AError := meBadName;
    Exit;
  end;
  { A case-only or identical file move renames nothing: unit names match
    case-insensitively, so no heading or import changes. }
  if SameText(ATarget.NewUnitName, ATarget.OldUnitName) then
  begin
    AError := meSameName;
    Exit;
  end;
  if HasMoveConflict(ASnap, ATarget) then
  begin
    AError := meConflict;
    Exit;
  end;
  { A file the project graph cannot place in exactly one context has no
    unambiguous unit mapping: dependents cannot be enumerated safely. }
  ASnap.GetContextForFile(ATarget.OldFileId, Ambiguous);
  if Ambiguous then
    Exit;
  { The text edits are exactly a unit rename (heading plus bound uses
    references), so the F11 speculative-rebind rules apply unchanged. }
  RenameTarget.Decl := ATarget.Decl;
  RenameTarget.AtRef := False;
  RenameTarget.Span := ATarget.Decl.NameSpan;
  if not CheckRenameTarget(ASnap, RenameTarget, ATarget.NewUnitName,
    AAllowPhysicalMove, RenameErr) then
  begin
    AError := MapRenameError(RenameErr);
    Exit;
  end;
  AError := meNone;
  Result := True;
end;

procedure AddMoveEditOnce(AEdits: TList<TRenameEdit>; const AEdit: TRenameEdit);
var
  K: Int;
begin
  for K := 0 to AEdits.Count - 1 do
  begin
    if (AEdits[K].FileId = AEdit.FileId) and
      (AEdits[K].Span.StartOffset = AEdit.Span.StartOffset) and
      (AEdits[K].Span.EndOffset = AEdit.Span.EndOffset) then
      Exit;
  end;
  AEdits.Add(AEdit);
end;

procedure SortMoveEdits(AEdits: TList<TRenameEdit>);
var
  I, J: Int;
  Cur: TRenameEdit;
begin
  for I := 1 to AEdits.Count - 1 do
  begin
    Cur := AEdits[I];
    J := I - 1;
    while (J >= 0) and ((AEdits[J].FileId > Cur.FileId) or
      ((AEdits[J].FileId = Cur.FileId) and (AEdits[J].Span.StartOffset > Cur.Span.StartOffset))) do
    begin
      AEdits[J + 1] := AEdits[J];
      J := J - 1;
    end;
    AEdits[J + 1] := Cur;
  end;
end;

{ The parser publishes import edges without per-use spans, so uses-clause
  identifiers never appear as bound refs. For a unit move, rewrite them
  lexically: any open, in-sync file with authored facts that resolved an
  import of the old unit gets its uses-clause identifier tokens replaced.
  Files that failed to resolve the old unit are left alone. }
procedure CollectUsesClauseEdits(ASnap: TAnalysisSnapshot; const AOldName,
  ANewName: string; AOldFileId: TFileId; AEdits: TList<TRenameEdit>;
  ACancel: TCancelToken);
var
  FileIds: TList<TFileId>;
  F, I, T: Int;
  Syn: TFileSyntaxFacts;
  Sem: TFileSemanticFacts;
  ImportsOld, HasUnresolved, InUses: Boolean;
  Tok: TSyntaxToken;
  Edit: TRenameEdit;
begin
  FileIds := ASnap.GetAllFileIds();
  try
    for F := 0 to FileIds.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Exit;
      if FileIds[F] = AOldFileId then
        Continue;
      Sem := ASnap.GetSemantics(FileIds[F]);
      if (Sem = nil) or Sem.IsFromArtifactOnly then
        Continue;
      if not ASnap.IsFileOpen(FileIds[F]) or ASnap.IsSyncBroken(FileIds[F]) then
        Continue;
      Syn := ASnap.GetSyntax(FileIds[F]);
      if Syn = nil then
        Continue;
      ImportsOld := False;
      for I := 0 to Syn.UsesEdges.Count - 1 do
      begin
        if SameText(Syn.UsesEdges[I].UnitName, AOldName) then
        begin
          ImportsOld := True;
          Break;
        end;
      end;
      if not ImportsOld then
        Continue;
      { An import the resolver could not bind may name a different,
        unresolvable unit: never rewrite it. }
      HasUnresolved := False;
      for I := 0 to Sem.Diagnostics.Count - 1 do
      begin
        if (Sem.Diagnostics[I].Code = 'unit-not-found') and
          (Pos(UpperCase(AOldName), UpperCase(Sem.Diagnostics[I].Message)) > 0) then
        begin
          HasUnresolved := True;
          Break;
        end;
      end;
      if HasUnresolved then
        Continue;
      InUses := False;
      for T := 0 to Syn.Tokens.Count - 1 do
      begin
        Tok := Syn.Tokens[T];
        if Tok.FromEmbed then
        begin
          InUses := False;
          Continue;
        end;
        if not InUses then
        begin
          if (Tok.Kind = stkKeyword) and SameText(Tok.Text, 'uses') then
            InUses := True;
        end
        else if Tok.Kind = stkIdentifier then
        begin
          if SameText(Tok.Text, AOldName) then
          begin
            Edit.FileId := FileIds[F];
            Edit.Span := Tok.Span;
            Edit.NewText := ANewName;
            AddMoveEditOnce(AEdits, Edit);
          end;
        end
        else if (Tok.Kind = stkPunctuation) and (Tok.Text = ';') then
          InUses := False
        else if not ((Tok.Kind = stkPunctuation) and (Tok.Text = ',')) then
          InUses := False;
      end;
    end;
  finally
    FileIds.Free();
  end;
end;

function ComputeMoveEdits(ASnap: TAnalysisSnapshot; const AOldUri,
  ANewUri: string; AAllowPhysicalMove: Boolean; AExpectedRev: Int64;
  out AError: TMovesError; ACancel: TCancelToken): TList<TRenameEdit>;
var
  Target: TMoveTarget;
  ResolveErr: TMovesError;
  RenameErr: TRenameError;
begin
  Result := TList<TRenameEdit>.Create();
  AError := meNoTarget;
  if ASnap = nil then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
  begin
    AError := meStale;
    Exit;
  end;
  if not TryResolveMoveTarget(ASnap, AOldUri, ANewUri, Target, ResolveErr) then
  begin
    AError := ResolveErr;
    Exit;
  end;
  if not CheckMoveTarget(ASnap, Target, AAllowPhysicalMove, AExpectedRev, AError) then
    Exit;
  { CheckMoveTarget already ran the rename rules; this call collects the
    disjoint edit list deterministically. It cannot fail after the check
    passed on the same pinned snapshot, but a refusal still maps instead
    of emitting a partial list. }
  Result.Free();
  Result := ComputeRenameEdits(ASnap, Target.OldFileId,
    Target.Decl.NameSpan.StartOffset, Target.NewUnitName,
    AAllowPhysicalMove, RenameErr, ACancel);
  if RenameErr <> reNone then
  begin
    AError := MapRenameError(RenameErr);
    Result.Clear();
  end
  else
  begin
    AError := meNone;
    { Bound refs cover the heading and use sites, but import identifiers
      have no refs: rewrite resolved uses clauses lexically. }
    if Target.Decl.Kind = sdkUnit then
    begin
      CollectUsesClauseEdits(ASnap, Target.Decl.Name, Target.NewUnitName,
        Target.OldFileId, Result, ACancel);
      SortMoveEdits(Result);
    end;
  end;
end;

function ApplyDidRenameFiles(AHost: TAnalysisHost; const AOldUri,
  ANewUri: string; const ALanguageId: string; AVersion: Int64;
  out ANewFileId: TFileId): Boolean;
var
  Snap: TAnalysisSnapshot;
  OldFileId: TFileId;
  FileIds: TList<TFileId>;
  Text: string;
  Found: Boolean;
  I: Int;
begin
  Result := False;
  ANewFileId := 0;
  if (AHost = nil) or (AOldUri = '') or (ANewUri = '') then
    Exit;
  if AOldUri = ANewUri then
    Exit;
  { Read the old buffer text from a fresh snapshot, then carry it onto
    the new URI through close plus open: the open path re-analyses and
    refreshes dependency revisions, so dependents bind the new unit. }
  Snap := AHost.CreateSnapshot();
  try
    OldFileId := 0;
    Found := False;
    FileIds := Snap.GetAllFileIds();
    try
      for I := 0 to FileIds.Count - 1 do
      begin
        if Snap.GetFileUri(FileIds[I]) = AOldUri then
        begin
          OldFileId := FileIds[I];
          Found := True;
          Break;
        end;
      end;
    finally
      FileIds.Free();
    end;
    if not Found then
      Exit;
    if not Snap.GetFileText(OldFileId, Text) then
      Exit;
  finally
    Snap.Free();
  end;
  if not AHost.ApplyDocumentClose(AOldUri) then
    Exit;
  ANewFileId := AHost.ApplyDocumentOpen(ANewUri, ALanguageId, AVersion, Text);
  Result := ANewFileId > 0;
end;

{ ------------------------------------------------------------------ }
{ Wire adapter                                                       }
{ ------------------------------------------------------------------ }

constructor TMovesHandler.Create(AServer: TLspServer);
begin
  inherited Create();
  FServer := AServer;
  FSnapshot := nil;
  FHost := nil;
end;

procedure TMovesHandler.PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
var
  WorkspaceObj, FileOpsObj, WillObj, DidObj, FilterObj,
    PatternObj: TJSONObject;
  FiltersArr: TJSONArray;
  Node: TJSONData;
begin
  { Blaise units live in .pas files (one unit per file, ADR-0021), so the
    file-operation filters cover that glob only. Merges into the workspace
    object the server already advertises rather than replacing it. }
  WorkspaceObj := nil;
  Node := ACapsObj.FindPath('workspace');
  if (Node <> nil) and (Node.JSONType = jtObject) then
    WorkspaceObj := TJSONObject(Node);
  if WorkspaceObj = nil then
  begin
    WorkspaceObj := TJSONObject.Create();
    ACapsObj.Add('workspace', WorkspaceObj);
  end;
  FileOpsObj := TJSONObject.Create();
  WorkspaceObj.Add('fileOperations', FileOpsObj);
  WillObj := TJSONObject.Create();
  FileOpsObj.Add('willRename', WillObj);
  FiltersArr := TJSONArray.Create();
  WillObj.Add('filters', FiltersArr);
  FilterObj := TJSONObject.Create();
  FilterObj.Add('scheme', 'file');
  PatternObj := TJSONObject.Create();
  PatternObj.Add('glob', '**/*.pas');
  FilterObj.Add('pattern', PatternObj);
  FiltersArr.Add(FilterObj);
  DidObj := TJSONObject.Create();
  FileOpsObj.Add('didRename', DidObj);
  FiltersArr := TJSONArray.Create();
  DidObj.Add('filters', FiltersArr);
  FilterObj := TJSONObject.Create();
  FilterObj.Add('scheme', 'file');
  PatternObj := TJSONObject.Create();
  PatternObj.Add('glob', '**/*.pas');
  FilterObj.Add('pattern', PatternObj);
  FiltersArr.Add(FilterObj);
end;

function TMovesHandler.EncodeRange(AIndex: TLineIndex; const ASpan: TByteSpan;
  AEnc: TPositionEncoding): TJSONObject;
var
  R: TLspRange;
  StartObj, EndObj: TJSONObject;
begin
  if AIndex <> nil then
    R := AIndex.ByteSpanToRange(ASpan, AEnc)
  else
  begin
    R.StartPos := MakeLspPosition(0, 0);
    R.EndPos := MakeLspPosition(0, 0);
  end;
  Result := TJSONObject.Create();
  StartObj := TJSONObject.Create();
  StartObj.Add('line', Int64(R.StartPos.Line));
  StartObj.Add('character', Int64(R.StartPos.Character));
  Result.Add('start', StartObj);
  EndObj := TJSONObject.Create();
  EndObj.Add('line', Int64(R.EndPos.Line));
  EndObj.Add('character', Int64(R.EndPos.Character));
  Result.Add('end', EndObj);
end;

function TMovesHandler.EncodeEdit(const AEdit: TRenameEdit;
  AEnc: TPositionEncoding; out AUri: string): TJSONObject;
var
  Idx: TLineIndex;
  ItemObj: TJSONObject;
begin
  AUri := FSnapshot.GetFileUri(AEdit.FileId);
  Idx := FSnapshot.GetLineIndex(AEdit.FileId);
  ItemObj := TJSONObject.Create();
  ItemObj.Add('range', EncodeRange(Idx, AEdit.Span, AEnc));
  ItemObj.Add('newText', AEdit.NewText);
  Result := ItemObj;
end;

function TMovesHandler.ReadMoveFiles(AParams: TJSONData; AOldUris,
  ANewUris: TStringList): Boolean;
var
  FilesNode, Item, OldNode, NewNode: TJSONData;
  I: Int;
begin
  Result := False;
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;
  FilesNode := AParams.FindPath('files');
  if (FilesNode = nil) or (FilesNode.JSONType <> jtArray) then
    Exit;
  Result := True;
  for I := 0 to TJSONArray(FilesNode).Count - 1 do
  begin
    Item := TJSONArray(FilesNode).Items[I];
    if (Item = nil) or (Item.JSONType <> jtObject) then
      Exit(False);
    OldNode := Item.FindPath('oldUri');
    NewNode := Item.FindPath('newUri');
    if (OldNode = nil) or (OldNode.JSONType <> jtString) or
      (NewNode = nil) or (NewNode.JSONType <> jtString) or
      (OldNode.AsString = '') or (NewNode.AsString = '') then
      Exit(False);
    AOldUris.Add(OldNode.AsString);
    ANewUris.Add(NewNode.AsString);
  end;
end;

function TMovesHandler.AnswerWillRename(AOldUris, ANewUris: TStringList;
  ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32;
  out AErrMsg: string): Boolean;
var
  AllEdits: TList<TRenameEdit>;
  PairEdits: TList<TRenameEdit>;
  MoveErr: TMovesError;
  I, K: Int;
  Enc: TPositionEncoding;
  Versioned: Boolean;
  RespObj, ChangesObj, DocObj, TextDocObj: TJSONObject;
  DocChanges: TJSONArray;
  UriLists: TDictionary<string, TJSONArray>;
  EditUri: string;
  EditObj: TJSONObject;
  Arr: TJSONArray;
  ServerFileId: TFileId;
  Doc: TDocumentRecord;
  LastUri: string;
  LastVersion: Int64;
begin
  AResult := nil;
  AErrCode := 0;
  AErrMsg := '';
  Result := True;
  { Every pair must map before any edit is emitted: a partial edit set
    across a multi-file move is exactly the unsafe outcome the card
    forbids. Mapping failures answer with a null edit; only the missing
    resource-operation gate is a request error. }
  AllEdits := TList<TRenameEdit>.Create();
  try
    for I := 0 to AOldUris.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Exit;
      { An explicit willRename file-operation flag grants moves on its own;
        otherwise a rename-capable resource operation does (F11 precedent). }
      PairEdits := ComputeMoveEdits(FSnapshot, AOldUris[I], ANewUris[I],
        FServer.ClientCaps.SupportsWillRenameFiles or
        FServer.ClientCaps.SupportsResourceOperations, -1, MoveErr, ACancel);
      try
        if (ACancel <> nil) and ACancel.IsCancelled() then
          Exit;
        if MoveErr = meNeedsResourceOp then
        begin
          AErrCode := MovesErrorToCode(MoveErr);
          AErrMsg := MovesErrorMessage(MoveErr);
          Exit(False);
        end;
        if MoveErr <> meNone then
          Exit;
        for K := 0 to PairEdits.Count - 1 do
          AllEdits.Add(PairEdits[K]);
      finally
        PairEdits.Free();
      end;
    end;
    { Every edited file must be an open server document: the versions we
      attach come from the server store, and an edit elsewhere is owned
      by someone else. }
    Enc := FServer.ClientCaps.PositionEncoding;
    for I := 0 to AllEdits.Count - 1 do
    begin
      EditUri := FSnapshot.GetFileUri(AllEdits[I].FileId);
      ServerFileId := FServer.Documents.FindByUri(EditUri);
      if ServerFileId <= 0 then
      begin
        AErrCode := LSP_ERR_REQUEST_FAILED;
        AErrMsg := MovesErrorMessage(meExternalFile);
        Exit(False);
      end;
      Doc := FServer.Documents.GetDocument(ServerFileId);
      if (Doc = nil) or (not Doc.IsOpen) or (Doc.SyncBroken) then
      begin
        AErrCode := LSP_ERR_REQUEST_FAILED;
        AErrMsg := MovesErrorMessage(meExternalFile);
        Exit(False);
      end;
    end;
    Versioned := FServer.ClientCaps.SupportsVersionedDocumentChanges;
    RespObj := TJSONObject.Create();
    AResult := RespObj;
    if Versioned then
    begin
      DocChanges := TJSONArray.Create();
      RespObj.Add('documentChanges', DocChanges);
      LastUri := '';
      TextDocObj := nil;
      Arr := nil;
      for I := 0 to AllEdits.Count - 1 do
      begin
        EditUri := FSnapshot.GetFileUri(AllEdits[I].FileId);
        if EditUri <> LastUri then
        begin
          ServerFileId := FServer.Documents.FindByUri(EditUri);
          Doc := FServer.Documents.GetDocument(ServerFileId);
          LastVersion := 0;
          if Doc <> nil then
            LastVersion := Doc.Version;
          DocObj := TJSONObject.Create();
          TextDocObj := TJSONObject.Create();
          TextDocObj.Add('uri', EditUri);
          TextDocObj.Add('version', LastVersion);
          DocObj.Add('textDocument', TextDocObj);
          Arr := TJSONArray.Create();
          DocObj.Add('edits', Arr);
          DocChanges.Add(DocObj);
          LastUri := EditUri;
        end;
        EditObj := EncodeEdit(AllEdits[I], Enc, EditUri);
        Arr.Add(EditObj);
      end;
    end
    else
    begin
      ChangesObj := TJSONObject.Create();
      RespObj.Add('changes', ChangesObj);
      UriLists := TDictionary<string, TJSONArray>.Create();
      try
        for I := 0 to AllEdits.Count - 1 do
        begin
          EditObj := EncodeEdit(AllEdits[I], Enc, EditUri);
          if not UriLists.TryGetValue(EditUri, Arr) then
          begin
            Arr := TJSONArray.Create();
            UriLists[EditUri] := Arr;
            ChangesObj.Add(EditUri, Arr);
          end;
          Arr.Add(EditObj);
        end;
      finally
        UriLists.Free();
      end;
    end;
  finally
    AllEdits.Free();
  end;
end;

function TMovesHandler.HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
var
  OldUris, NewUris: TStringList;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  Result := False;
  if AMethod <> 'workspace/willRenameFiles' then
    Exit;
  { Without a server or a snapshot there are no facts to read, so the
    move answers with a null edit. Cancellation is reported by the
    dispatcher. }
  AErrCode := 0;
  AErrMsg := '';
  Result := True;
  if (FServer = nil) or (FSnapshot = nil) then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  OldUris := TStringList.Create();
  NewUris := TStringList.Create();
  try
    if not ReadMoveFiles(AParams, OldUris, NewUris) then
    begin
      AErrCode := LSP_ERR_INVALID_PARAMS;
      AErrMsg := 'Missing files array';
      Exit(False);
    end;
    Result := AnswerWillRename(OldUris, NewUris, ACancel, AResult, AErrCode, AErrMsg);
  finally
    OldUris.Free();
    NewUris.Free();
  end;
end;

procedure TMovesHandler.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
begin
  { Edits are computed on demand from the pinned snapshot; no cached
    per-file state is retained here, so overlay edits need no eager work.
    A fresh snapshot from the host picks up the new facts. }
end;

procedure TMovesHandler.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
end;

procedure TMovesHandler.OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
begin
end;

end.
