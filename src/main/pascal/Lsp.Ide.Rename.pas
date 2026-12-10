{
  blaise-lsp - Rename provider (card F11).

  Answers textDocument/prepareRename and textDocument/rename from a pinned
  analysis snapshot. The query core touches only immutable fact tables: the
  cursor resolves to a declaration through bound occurrence identity (the
  same rule as card F4), and every returned edit replaces a bound
  declaration name span or a bound reference span carrying one of the
  declaration's keys. Interface and implementation headings form one key
  set through their IntfDeclKey/ImplDeclKey links, so both spellings rename
  together; a same-spelled shadowing local keeps its own key and is never
  touched. Mixed-case uses rename because Blaise is case-insensitive while
  every stored span keeps its authored bytes.

  Before emitting edits the core revalidates the rename against the whole
  snapshot (speculative rebind across all analysed roots and contexts):
  an overloaded name, a new name owned by another declaration, an unbound
  use spelling the old or the new name, an ambiguous old use, an
  artifact-only or external declaration, and an edit landing outside owned
  open documents all refuse with a dedicated error instead of a partial
  edit. There is no "generated" marker in the published facts; a
  declaration or file that exists only as a compiled artifact (no authored
  source) is the generated case, mirroring the navigate precedent. Unit
  and program renames entail a physical file move, so they additionally
  require a client resource operation; the move itself stays the F15
  willRenameFiles owner's job and this provider returns only text edits.

  The wire adapter (TRenameHandler) negotiates only the edit shape:
  versioned documentChanges when the client supports them, otherwise a
  plain changes map, with open-document versions attached where
  negotiated. URIs, positions and the position encoding are adapter
  concerns; the core sees file IDs and byte offsets only.
}
unit Lsp.Ide.Rename;

interface

uses
  SysUtils, Classes, Generics.Collections,
  Json.Types,
  Lsp.Types, Lsp.Text, Lsp.Server, Lsp.Facts, Lsp.Analysis,
  Lsp.Ide.Occurrences;

type
  { Every way a rename can be refused. reNone means the rename may proceed. }
  TRenameError = (
    reNone,
    reNoTarget,        { cursor is not on a bound declaration or reference }
    reBadIdentifier,   { new name fails the Blaise identifier grammar }
    reKeyword,         { new name is a reserved word }
    reOverloadChanged, { another same-named declaration shares the unit }
    reCollision,       { another declaration already owns the new name }
    reCapture,         { an unbound use spells the new name: rebinding unprovable }
    reMissingCoverage, { an unbound use spells the old name: coverage incomplete }
    reAmbiguous,       { an ambiguous use spells the old name }
    reGenerated,       { declaration or edited file has no authored source }
    reExternalFile,    { an edit lands outside owned open documents }
    reNeedsResourceOp  { unit/program rename needs a resource operation }
  );

  { One replacement in snapshot coordinates. NewText always carries the
    requested new name; spans are disjoint by construction. }
  TRenameEdit = record
    FileId:  TFileId;
    Span:    TByteSpan;
    NewText: string;
  end;

  { The declaration under the cursor plus the exact identifier span the
    cursor sat in. AtRef tells a reference use from the declaration name. }
  TRenameTarget = record
    Decl:  TSemanticDecl;
    AtRef:  Boolean;
    Span:   TByteSpan;
  end;

{ True when AName (any case) is a Blaise reserved word: the uLexer keyword
  set, compared case-insensitively because the language is. }
function IsRenameKeyword(const AName: string): Boolean;

{ True when AName is a well-formed Blaise identifier: a non-empty ASCII
  letter-or-underscore start followed by letters, digits or underscores,
  and not a reserved word. Non-ASCII bytes are refused conservatively. }
function IsValidRenameIdentifier(const AName: string): Boolean;

{ Stable human-readable message for a refusal. }
function RenameErrorMessage(AError: TRenameError): string;

{ Maps a refusal onto its LSP error code: grammar failures are invalid
  params, every semantic refusal is a failed request. }
function RenameErrorToCode(AError: TRenameError): Int32;

{ Resolves the byte offset in AFileId to its bound rename target: a bound
  reference span wins, otherwise a declaration name span is used. Unbound
  references, whitespace and offsets outside every span yield False. }
function TryResolveRenameTarget(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; out ATarget: TRenameTarget): Boolean;

{ Revalidates a resolved target against ANewName across the whole
  snapshot. Returns True (AError = reNone) exactly when the rename may
  proceed; otherwise AError names the first refusal in deterministic
  order. AAllowPhysicalMove gates unit/program renames, which entail a
  file move owned by F15. }
function CheckRenameTarget(ASnapshot: TAnalysisSnapshot;
  const ATarget: TRenameTarget; const ANewName: string;
  AAllowPhysicalMove: Boolean; out AError: TRenameError): Boolean;

{ Full rename query: resolve, revalidate and collect the disjoint edit
  list (declaration name spans plus every bound reference span, sorted by
  file then offset). Returns an empty list with AError set on any
  refusal. The caller owns the returned list. }
function ComputeRenameEdits(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; const ANewName: string; AAllowPhysicalMove: Boolean;
  out AError: TRenameError; ACancel: TCancelToken): TList<TRenameEdit>;

type
  { Wire adapter: advertises renameProvider with prepare support and
    answers textDocument/prepareRename and textDocument/rename from the
    pinned snapshot. The snapshot is assigned by the owner (tests or the
    coordinator wiring); a nil snapshot answers prepare with null and
    rename with an empty edit so a request never blocks on analysis. }
  TRenameHandler = class(ILspRequestHandler)
  private
    [Weak] FServer: TLspServer;
    [Weak] FSnapshot: TAnalysisSnapshot;
    function SnapshotFileIdForUri(const AUri: string): TFileId;
    function ResolveOffset(const AUri: string; ALine, AChar: Int;
      out ASnapFileId: TFileId; out AOffset: Int): Boolean;
    function EncodeRange(AIndex: TLineIndex; const ASpan: TByteSpan;
      AEnc: TPositionEncoding): TJSONObject;
    function EncodeEdit(const AEdit: TRenameEdit;
      AEnc: TPositionEncoding; out AUri: string): TJSONObject;
    { Both answer functions return True exactly when the dispatcher should
      send a success response (a null result is a valid prepare answer).
      Every refusal returns False with an error code and message: the
      dispatcher drops handler errors on the True path, so errors must
      take the False path (the diagnostics precedent documents this). }
    function AnswerPrepare(const AUri: string; ALine, AChar: Int;
      ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32;
      out AErrMsg: string): Boolean;
    function AnswerRename(const AUri: string; ALine, AChar: Int;
      const ANewName: string; ACancel: TCancelToken; out AResult: TJSONData;
      out AErrCode: Int32; out AErrMsg: string): Boolean;
  public
    constructor Create(AServer: TLspServer);
    property Snapshot: TAnalysisSnapshot read FSnapshot write FSnapshot;
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
  end;

implementation

{ Reserved words: the uLexer keyword set (MapKeyword plus the contextual
  fptkIdentifier promotions), matched case-insensitively. }
const
  C_RENAME_KEYWORDS =
    ',PROGRAM,USES,VAR,THREADVAR,BEGIN,END,ASM,TYPE,RECORD,PACKED,CLASS,' +
    'PROCEDURE,FUNCTION,DIV,MOD,IF,THEN,ELSE,WHILE,DO,FOR,TO,DOWNTO,' +
    'REPEAT,UNTIL,TRY,FINALLY,EXCEPT,RAISE,NIL,UNIT,INTERFACE,' +
    'IMPLEMENTATION,VIRTUAL,OVERRIDE,IS,AS,AND,OR,NOT,EXIT,BREAK,' +
    'CONTINUE,CASE,OF,ARRAY,SET,IN,SHL,SHR,SAR,XOR,CONST,OUT,' +
    'CONSTRUCTOR,DESTRUCTOR,INHERITED,INITIALIZATION,FINALIZATION,EXTERNAL,';

function DelimitedContains(const AHaystack, ANeedle: string): Boolean;
var
  I, J: Int;
  Match: Boolean;
begin
  { 0-based manual substring search; avoids any reliance on Pos
    return conventions. Both sides already carry comma delimiters. }
  Result := False;
  if (Length(ANeedle) = 0) or (Length(AHaystack) < Length(ANeedle)) then
    Exit;
  I := 0;
  while I + Length(ANeedle) <= Length(AHaystack) do
  begin
    Match := True;
    for J := 0 to Length(ANeedle) - 1 do
    begin
      if Copy(AHaystack, I + J, 1) <> Copy(ANeedle, J, 1) then
      begin
        Match := False;
        Break;
      end;
    end;
    if Match then
      Exit(True);
    I := I + 1;
  end;
end;

function IsRenameKeyword(const AName: string): Boolean;
begin
  Result := (AName <> '') and
    DelimitedContains(C_RENAME_KEYWORDS, ',' + UpperCase(AName) + ',');
end;

function IsAsciiLetter(const C: string): Boolean;
begin
  Result := ((C >= 'A') and (C <= 'Z')) or ((C >= 'a') and (C <= 'z'));
end;

function IsAsciiDigit(const C: string): Boolean;
begin
  Result := (C >= '0') and (C <= '9');
end;

function IsValidRenameIdentifier(const AName: string): Boolean;
var
  I: Int;
  C: string;
begin
  Result := False;
  if Length(AName) = 0 then
    Exit;
  C := Copy(AName, 0, 1);
  if not (IsAsciiLetter(C) or (C = '_')) then
    Exit;
  for I := 1 to Length(AName) - 1 do
  begin
    C := Copy(AName, I, 1);
    if not (IsAsciiLetter(C) or IsAsciiDigit(C) or (C = '_')) then
      Exit;
  end;
  if IsRenameKeyword(AName) then
    Exit;
  Result := True;
end;

function RenameErrorMessage(AError: TRenameError): string;
begin
  case AError of
    reNone:            Result := '';
    reNoTarget:        Result := 'No renameable symbol at this position';
    reBadIdentifier:   Result := 'New name is not a valid Blaise identifier';
    reKeyword:         Result := 'New name is a reserved word';
    reOverloadChanged: Result := 'Rename would change overload resolution';
    reCollision:       Result := 'New name collides with an existing declaration';
    reCapture:         Result := 'New name would capture an unbound use';
    reMissingCoverage: Result := 'Unbound uses of the old name remain';
    reAmbiguous:       Result := 'Ambiguous uses of the old name remain';
    reGenerated:       Result := 'Declaration has no authored source';
    reExternalFile:    Result := 'Rename reaches a file outside the open documents';
    reNeedsResourceOp: Result := 'Renaming a unit requires a client resource operation';
  else
    Result := 'Rename refused';
  end;
end;

function RenameErrorToCode(AError: TRenameError): Int32;
begin
  if (AError = reBadIdentifier) or (AError = reKeyword) then
    Result := LSP_ERR_INVALID_PARAMS
  else
    Result := LSP_ERR_REQUEST_FAILED;
end;

function RenameSpanContains(const ASpan: TByteSpan; AOffset: Int): Boolean;
begin
  Result := (AOffset >= ASpan.StartOffset) and (AOffset < ASpan.EndOffset);
end;

function TryResolveRenameTarget(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; out ATarget: TRenameTarget): Boolean;
var
  Sem: TFileSemanticFacts;
  I: Int;
  Ref: TSemanticRef;
begin
  Result := False;
  ATarget.Decl.DeclKey := '';
  ATarget.AtRef := False;
  ATarget.Span := MakeByteSpan(0, 0);
  if ASnapshot = nil then
    Exit;
  Sem := ASnapshot.GetSemantics(AFileId);
  if Sem = nil then
    Exit;
  { A bound reference span wins so a use resolves through overload choice
    and shadowing to the exact declaration it was bound to. }
  for I := 0 to Sem.Refs.Count - 1 do
  begin
    Ref := Sem.Refs[I];
    if IsBoundRef(Ref) and (Ref.FileId = AFileId) and RenameSpanContains(Ref.Span, AOffset) then
    begin
      if not ASnapshot.FindDeclByKey(Ref.TargetDeclKey, ATarget.Decl) then
        Exit(False);
      ATarget.AtRef := True;
      ATarget.Span := Ref.Span;
      Exit(True);
    end;
  end;
  { Fall back to the declaration name span under the cursor. }
  for I := 0 to Sem.Decls.Count - 1 do
  begin
    if (Sem.Decls[I].FileId = AFileId) and RenameSpanContains(Sem.Decls[I].NameSpan, AOffset) then
    begin
      ATarget.Decl := Sem.Decls[I];
      ATarget.AtRef := False;
      ATarget.Span := Sem.Decls[I].NameSpan;
      Exit(True);
    end;
  end;
end;

{ Collects every declaration key that renames as one: the target key plus
  its interface/implementation partner links in both directions. }
procedure CollectRenameKeys(ASnapshot: TAnalysisSnapshot;
  const ADecl: TSemanticDecl; AKeys: TStringList);
var
  Sems: TList<TFileSemanticFacts>;
  S, I: Int;
begin
  if AKeys.IndexOf(ADecl.DeclKey) < 0 then
    AKeys.Add(ADecl.DeclKey);
  if (ADecl.IntfDeclKey <> '') and (AKeys.IndexOf(ADecl.IntfDeclKey) < 0) then
    AKeys.Add(ADecl.IntfDeclKey);
  if (ADecl.ImplDeclKey <> '') and (AKeys.IndexOf(ADecl.ImplDeclKey) < 0) then
    AKeys.Add(ADecl.ImplDeclKey);
  { Reverse links: a heading reached from its body and vice versa. }
  Sems := ASnapshot.GetAllSemantics();
  try
    for S := 0 to Sems.Count - 1 do
    begin
      for I := 0 to Sems[S].Decls.Count - 1 do
      begin
        if (Sems[S].Decls[I].IntfDeclKey = ADecl.DeclKey) and
          (AKeys.IndexOf(Sems[S].Decls[I].DeclKey) < 0) then
          AKeys.Add(Sems[S].Decls[I].DeclKey);
        if (Sems[S].Decls[I].ImplDeclKey = ADecl.DeclKey) and
          (AKeys.IndexOf(Sems[S].Decls[I].DeclKey) < 0) then
          AKeys.Add(Sems[S].Decls[I].DeclKey);
      end;
    end;
  finally
    Sems.Free();
  end;
end;

function SameUnitName(const AUnitA, AUnitB: string): Boolean;
begin
  Result := UpperCase(AUnitA) = UpperCase(AUnitB);
end;

{ True when another same-named declaration shares the target unit without
  belonging to the rename key set: renaming would split an overload set
  (or a same-unit redeclaration) and change overload resolution. }
function HasOverloadSibling(ASnapshot: TAnalysisSnapshot;
  const ATarget: TRenameTarget; AKeys: TStringList): Boolean;
var
  Same: TList<TSemanticDecl>;
  I: Int;
begin
  Result := False;
  Same := ASnapshot.FindAllDeclsByName(ATarget.Decl.Name);
  try
    for I := 0 to Same.Count - 1 do
    begin
      if SameUnitName(Same[I].UnitName, ATarget.Decl.UnitName) and
        (AKeys.IndexOf(Same[I].DeclKey) < 0) then
        Exit(True);
    end;
  finally
    Same.Free();
  end;
end;

{ Speculative rebind scan over every analysed root. Returns the first
  refusal found, or reNone when every pass is clean. }
function ScanUnboundUses(ASnapshot: TAnalysisSnapshot; const AOldName: string;
  const ANewName: string; ACheckOld, ACheckNew: Boolean): TRenameError;
var
  Sems: TList<TFileSemanticFacts>;
  S, I: Int;
  Ref: TSemanticRef;
  SawMissing, SawAmbiguous, SawCapture: Boolean;
begin
  Result := reNone;
  SawMissing := False;
  SawAmbiguous := False;
  SawCapture := False;
  Sems := ASnapshot.GetAllSemantics();
  try
    for S := 0 to Sems.Count - 1 do
    begin
      for I := 0 to Sems[S].Refs.Count - 1 do
      begin
        Ref := Sems[S].Refs[I];
        if ACheckOld and (Ref.Kind = srkUnresolved) and SameText(Ref.Name, AOldName) then
          SawMissing := True;
        if ACheckOld and (Ref.Kind = srkAmbiguous) and SameText(Ref.Name, AOldName) then
          SawAmbiguous := True;
        if ACheckNew and ((Ref.Kind = srkUnresolved) or (Ref.Kind = srkAmbiguous)) and
          SameText(Ref.Name, ANewName) then
          SawCapture := True;
      end;
    end;
  finally
    Sems.Free();
  end;
  { Deterministic priority: coverage first, then ambiguity, then capture. }
  if SawMissing then
    Exit(reMissingCoverage);
  if SawAmbiguous then
    Exit(reAmbiguous);
  if SawCapture then
    Exit(reCapture);
end;

{ True when a different declaration already owns the new name anywhere in
  the snapshot: renaming into it would collide or silently merge scopes. }
function HasNameCollision(ASnapshot: TAnalysisSnapshot; const ANewName: string;
  AKeys: TStringList): Boolean;
var
  Same: TList<TSemanticDecl>;
  I: Int;
begin
  Result := False;
  Same := ASnapshot.FindAllDeclsByName(ANewName);
  try
    for I := 0 to Same.Count - 1 do
    begin
      if AKeys.IndexOf(Same[I].DeclKey) < 0 then
        Exit(True);
    end;
  finally
    Same.Free();
  end;
end;

function CheckRenameTarget(ASnapshot: TAnalysisSnapshot;
  const ATarget: TRenameTarget; const ANewName: string;
  AAllowPhysicalMove: Boolean; out AError: TRenameError): Boolean;
var
  Keys: TStringList;
  Probe: TRenameError;
begin
  Result := False;
  AError := reNoTarget;
  if ASnapshot = nil then
    Exit;
  if ATarget.Decl.DeclKey = '' then
    Exit;
  if ATarget.Decl.IsFromArtifactOnly or ATarget.Decl.IsExternal then
  begin
    AError := reGenerated;
    Exit;
  end;
  if not IsValidRenameIdentifier(ANewName) then
  begin
    if IsRenameKeyword(ANewName) then
      AError := reKeyword
    else
      AError := reBadIdentifier;
    Exit;
  end;
  if ((ATarget.Decl.Kind = sdkUnit) or (ATarget.Decl.Kind = sdkProgram)) and
    not AAllowPhysicalMove then
  begin
    AError := reNeedsResourceOp;
    Exit;
  end;
  Keys := TStringList.Create();
  try
    CollectRenameKeys(ASnapshot, ATarget.Decl, Keys);
    if HasOverloadSibling(ASnapshot, ATarget, Keys) then
    begin
      AError := reOverloadChanged;
      Exit;
    end;
    { A case-only rename is binding-neutral: it cannot lose coverage or
      capture a scope, so only the collision check still applies. }
    if not SameText(ANewName, ATarget.Decl.Name) then
    begin
      Probe := ScanUnboundUses(ASnapshot, ATarget.Decl.Name, ANewName, True, True);
      if Probe <> reNone then
      begin
        AError := Probe;
        Exit;
      end;
    end;
    if HasNameCollision(ASnapshot, ANewName, Keys) then
    begin
      AError := reCollision;
      Exit;
    end;
  finally
    Keys.Free();
  end;
  AError := reNone;
  Result := True;
end;

procedure SortRenameEdits(AList: TList<TRenameEdit>);
var
  I, J: Int;
  Cur: TRenameEdit;
begin
  for I := 1 to AList.Count - 1 do
  begin
    Cur := AList[I];
    J := I - 1;
    while (J >= 0) and ((AList[J].FileId > Cur.FileId) or
      ((AList[J].FileId = Cur.FileId) and (AList[J].Span.StartOffset > Cur.Span.StartOffset))) do
    begin
      AList[J + 1] := AList[J];
      J := J - 1;
    end;
    AList[J + 1] := Cur;
  end;
end;

function SameRenameEdit(const A, B: TRenameEdit): Boolean;
begin
  Result := (A.FileId = B.FileId) and
    (A.Span.StartOffset = B.Span.StartOffset) and
    (A.Span.EndOffset = B.Span.EndOffset);
end;

procedure AddRenameEditOnce(AList: TList<TRenameEdit>; const AEdit: TRenameEdit);
var
  I: Int;
begin
  for I := 0 to AList.Count - 1 do
  begin
    if SameRenameEdit(AList[I], AEdit) then
      Exit;
  end;
  AList.Add(AEdit);
end;

{ Refuses edits that land in files without authored facts, in files the
  snapshot does not own, or in files whose text moved under the analysis. }
function CheckEditFilesOwned(ASnapshot: TAnalysisSnapshot;
  AEdits: TList<TRenameEdit>): TRenameError;
var
  Seen: TList<TFileId>;
  I, F: Int;
  Sem: TFileSemanticFacts;
begin
  Result := reNone;
  Seen := TList<TFileId>.Create();
  try
    for I := 0 to AEdits.Count - 1 do
    begin
      if Seen.IndexOf(AEdits[I].FileId) >= 0 then
        Continue;
      Seen.Add(AEdits[I].FileId);
      Sem := ASnapshot.GetSemantics(AEdits[I].FileId);
      if (Sem = nil) or Sem.IsFromArtifactOnly then
        Exit(reGenerated);
      F := AEdits[I].FileId;
      if not ASnapshot.IsFileOpen(F) then
        Exit(reExternalFile);
      if ASnapshot.IsSyncBroken(F) then
        Exit(reExternalFile);
    end;
  finally
    Seen.Free();
  end;
end;

function ComputeRenameEdits(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; const ANewName: string; AAllowPhysicalMove: Boolean;
  out AError: TRenameError; ACancel: TCancelToken): TList<TRenameEdit>;
var
  Target: TRenameTarget;
  Keys: TStringList;
  K, I: Int;
  Decl: TSemanticDecl;
  Refs: TList<TSemanticRef>;
  Edit: TRenameEdit;
begin
  Result := TList<TRenameEdit>.Create();
  AError := reNoTarget;
  if ASnapshot = nil then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  if not TryResolveRenameTarget(ASnapshot, AFileId, AOffset, Target) then
    Exit;
  if not CheckRenameTarget(ASnapshot, Target, ANewName, AAllowPhysicalMove, AError) then
    Exit;
  Keys := TStringList.Create();
  try
    CollectRenameKeys(ASnapshot, Target.Decl, Keys);
    for K := 0 to Keys.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
      begin
        AError := reNoTarget;
        Result.Clear();
        Exit;
      end;
      { Every heading that renames as one contributes its name span. }
      if ASnapshot.FindDeclByKey(Keys[K], Decl) then
      begin
        Edit.FileId := Decl.FileId;
        Edit.Span := Decl.NameSpan;
        Edit.NewText := ANewName;
        AddRenameEditOnce(Result, Edit);
      end;
      { Every reference bound to this key renames with it; unbound spans
        never carry a key, so only bound occurrences survive. }
      Refs := ASnapshot.FindAllRefsToDecl(Keys[K]);
      try
        for I := 0 to Refs.Count - 1 do
        begin
          if not IsBoundRef(Refs[I]) then
            Continue;
          Edit.FileId := Refs[I].FileId;
          Edit.Span := Refs[I].Span;
          Edit.NewText := ANewName;
          AddRenameEditOnce(Result, Edit);
        end;
      finally
        Refs.Free();
      end;
    end;
  finally
    Keys.Free();
  end;
  AError := CheckEditFilesOwned(ASnapshot, Result);
  if AError <> reNone then
    Result.Clear()
  else
    SortRenameEdits(Result);
end;

{ ------------------------------------------------------------------ }
{ Wire adapter                                                       }
{ ------------------------------------------------------------------ }

constructor TRenameHandler.Create(AServer: TLspServer);
begin
  inherited Create();
  FServer := AServer;
  FSnapshot := nil;
end;

function TRenameHandler.SnapshotFileIdForUri(const AUri: string): TFileId;
var
  Sems: TList<TFileSemanticFacts>;
  I: Int;
begin
  Result := 0;
  if FSnapshot = nil then
    Exit;
  { The handler bridges the server document store and the pinned analysis
    snapshot by URI so the two stores never need shared file IDs. }
  Sems := FSnapshot.GetAllSemantics();
  try
    for I := 0 to Sems.Count - 1 do
    begin
      if FSnapshot.GetFileUri(Sems[I].FileId) = AUri then
        Exit(Sems[I].FileId);
    end;
  finally
    Sems.Free();
  end;
end;

procedure TRenameHandler.PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
var
  RenameObj: TJSONObject;
begin
  { Rename always carries prepare support; the edit shape (versioned
    documentChanges versus a plain changes map) is negotiated per
    response from the client capabilities the server already parsed. }
  RenameObj := TJSONObject.Create();
  RenameObj.Add('prepareProvider', True);
  ACapsObj.Add('renameProvider', RenameObj);
end;

function TRenameHandler.EncodeRange(AIndex: TLineIndex; const ASpan: TByteSpan;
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

function ReadRenamePosition(AParams: TJSONData; out AUri: string;
  out ALine, AChar: Int): Boolean;
var
  TextDoc, PosNode, UriNode, LineNode, CharNode: TJSONData;
begin
  Result := False;
  AUri := '';
  ALine := 0;
  AChar := 0;
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;
  TextDoc := AParams.FindPath('textDocument');
  if (TextDoc <> nil) and (TextDoc.JSONType = jtObject) then
  begin
    UriNode := TextDoc.FindPath('uri');
    if (UriNode <> nil) and (UriNode.JSONType = jtString) then
      AUri := UriNode.AsString;
  end;
  PosNode := AParams.FindPath('position');
  if (PosNode <> nil) and (PosNode.JSONType = jtObject) then
  begin
    LineNode := PosNode.FindPath('line');
    if (LineNode <> nil) and (LineNode.JSONType = jtNumber) then
      ALine := Int(LineNode.AsInt64);
    CharNode := PosNode.FindPath('character');
    if (CharNode <> nil) and (CharNode.JSONType = jtNumber) then
      AChar := Int(CharNode.AsInt64);
  end;
  Result := AUri <> '';
end;

function ReadNewName(AParams: TJSONData; out ANewName: string): Boolean;
var
  NameNode: TJSONData;
begin
  Result := False;
  ANewName := '';
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;
  NameNode := AParams.FindPath('newName');
  if (NameNode <> nil) and (NameNode.JSONType = jtString) then
  begin
    ANewName := NameNode.AsString;
    Result := True;
  end;
end;

{ Resolves the request URI/position to a snapshot file and byte offset.
  Returns 0 when the server and snapshot stores disagree. }
function TRenameHandler.ResolveOffset(const AUri: string; ALine, AChar: Int;
  out ASnapFileId: TFileId; out AOffset: Int): Boolean;
var
  ServerFileId: TFileId;
  Doc: TDocumentRecord;
  Enc: TPositionEncoding;
  LspPos: TLspPosition;
begin
  Result := False;
  ASnapFileId := 0;
  AOffset := 0;
  ServerFileId := FServer.Documents.FindByUri(AUri);
  if ServerFileId <= 0 then
    Exit;
  Doc := FServer.Documents.GetDocument(ServerFileId);
  if (Doc = nil) or (not Doc.IsOpen) or (Doc.SyncBroken) then
    Exit;
  Enc := FServer.ClientCaps.PositionEncoding;
  LspPos := MakeLspPosition(ALine, AChar);
  if not Doc.LineIndex.PositionToOffset(LspPos, Enc, AOffset) then
    Exit;
  ASnapFileId := SnapshotFileIdForUri(AUri);
  Result := ASnapFileId > 0;
end;

function TRenameHandler.AnswerPrepare(const AUri: string; ALine, AChar: Int;
  ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32;
  out AErrMsg: string): Boolean;
var
  SnapFileId: TFileId;
  Offset: Int;
  Target: TRenameTarget;
  Idx: TLineIndex;
  RespObj: TJSONObject;
begin
  { Nothing renameable (or nothing analysed) answers with JSON null, per
    the LSP prepareRename contract; only malformed requests are errors. }
  AResult := nil;
  AErrCode := 0;
  AErrMsg := '';
  Result := True;
  if not ResolveOffset(AUri, ALine, AChar, SnapFileId, Offset) then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  if not TryResolveRenameTarget(FSnapshot, SnapFileId, Offset, Target) then
    Exit;
  if Target.Decl.IsFromArtifactOnly or Target.Decl.IsExternal then
    Exit;
  Idx := FSnapshot.GetLineIndex(SnapFileId);
  RespObj := TJSONObject.Create();
  RespObj.Add('range', EncodeRange(Idx, Target.Span, FServer.ClientCaps.PositionEncoding));
  RespObj.Add('placeholder', Target.Decl.Name);
  AResult := RespObj;
end;

function TRenameHandler.EncodeEdit(const AEdit: TRenameEdit;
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

function TRenameHandler.AnswerRename(const AUri: string; ALine, AChar: Int;
  const ANewName: string; ACancel: TCancelToken; out AResult: TJSONData;
  out AErrCode: Int32; out AErrMsg: string): Boolean;
var
  SnapFileId: TFileId;
  Offset: Int;
  Edits: TList<TRenameEdit>;
  RenameErr: TRenameError;
  Enc: TPositionEncoding;
  Versioned: Boolean;
  RespObj, ChangesObj, DocObj, TextDocObj: TJSONObject;
  DocChanges: TJSONArray;
  UriLists: TDictionary<string, TJSONArray>;
  I: Int;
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
  if not ResolveOffset(AUri, ALine, AChar, SnapFileId, Offset) then
  begin
    { Unknown or out-of-sync documents rename to an empty edit, mirroring
      the occurrences empty-array answer. }
    RespObj := TJSONObject.Create();
    RespObj.Add('changes', TJSONObject.Create());
    AResult := RespObj;
    Exit(True);
  end;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit(True);
  Edits := ComputeRenameEdits(FSnapshot, SnapFileId, Offset, ANewName,
    FServer.ClientCaps.SupportsResourceOperations, RenameErr, ACancel);
  try
    if (ACancel <> nil) and ACancel.IsCancelled() then
      Exit(True);
    if RenameErr <> reNone then
    begin
      AErrCode := RenameErrorToCode(RenameErr);
      AErrMsg := RenameErrorMessage(RenameErr);
      Exit(False);
    end;
    { Every edited file must be an open server document: the versions we
      attach come from the server store, and an edit elsewhere is owned
      by someone else. }
    Enc := FServer.ClientCaps.PositionEncoding;
    for I := 0 to Edits.Count - 1 do
    begin
      EditUri := FSnapshot.GetFileUri(Edits[I].FileId);
      ServerFileId := FServer.Documents.FindByUri(EditUri);
      if ServerFileId <= 0 then
      begin
        AErrCode := LSP_ERR_REQUEST_FAILED;
        AErrMsg := RenameErrorMessage(reExternalFile);
        Exit(False);
      end;
      Doc := FServer.Documents.GetDocument(ServerFileId);
      if (Doc = nil) or (not Doc.IsOpen) or (Doc.SyncBroken) then
      begin
        AErrCode := LSP_ERR_REQUEST_FAILED;
        AErrMsg := RenameErrorMessage(reExternalFile);
        Exit(False);
      end;
    end;
    Versioned := FServer.ClientCaps.SupportsVersionedDocumentChanges;
    RespObj := TJSONObject.Create();
    AResult := RespObj;
    if Versioned then
    begin
      { Edits arrive sorted by file then offset, so one documentChanges
        entry per file run keeps the list disjoint and ordered. }
      DocChanges := TJSONArray.Create();
      RespObj.Add('documentChanges', DocChanges);
      LastUri := '';
      TextDocObj := nil;
      Arr := nil;
      for I := 0 to Edits.Count - 1 do
      begin
        EditUri := FSnapshot.GetFileUri(Edits[I].FileId);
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
        EditObj := EncodeEdit(Edits[I], Enc, EditUri);
        Arr.Add(EditObj);
      end;
    end
    else
    begin
      ChangesObj := TJSONObject.Create();
      RespObj.Add('changes', ChangesObj);
      UriLists := TDictionary<string, TJSONArray>.Create();
      try
        for I := 0 to Edits.Count - 1 do
        begin
          EditObj := EncodeEdit(Edits[I], Enc, EditUri);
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
    Edits.Free();
  end;
end;

function TRenameHandler.HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
var
  IsPrepare, IsRename: Boolean;
  Uri: string;
  LineNum, CharNum: Int;
  NewName: string;
  EmptyObj: TJSONObject;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  Result := False;
  IsPrepare := AMethod = 'textDocument/prepareRename';
  IsRename := AMethod = 'textDocument/rename';
  if not (IsPrepare or IsRename) then
    Exit;
  { Cancellation is reported by the dispatcher; without a server or a
    snapshot there are no facts to read, so prepare answers null and
    rename answers an empty edit. }
  AErrCode := 0;
  AErrMsg := '';
  Result := True;
  if (FServer = nil) or (FSnapshot = nil) then
  begin
    if IsRename then
    begin
      EmptyObj := TJSONObject.Create();
      EmptyObj.Add('changes', TJSONObject.Create());
      AResult := EmptyObj;
    end;
    Exit;
  end;
  if ACancel <> nil then
  begin
    if ACancel.IsCancelled() then
      Exit;
  end;
  if not ReadRenamePosition(AParams, Uri, LineNum, CharNum) then
  begin
    AErrCode := LSP_ERR_INVALID_PARAMS;
    AErrMsg := 'Missing textDocument or position';
    Exit(False);
  end;
  if IsPrepare then
    Result := AnswerPrepare(Uri, LineNum, CharNum, ACancel, AResult, AErrCode, AErrMsg)
  else
  begin
    if not ReadNewName(AParams, NewName) then
    begin
      AErrCode := LSP_ERR_INVALID_PARAMS;
      AErrMsg := 'Missing newName';
      Exit(False);
    end;
    Result := AnswerRename(Uri, LineNum, CharNum, NewName, ACancel, AResult, AErrCode, AErrMsg);
  end;
end;

procedure TRenameHandler.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
begin
  { Edits are computed on demand from the pinned snapshot; no cached
    per-file state is retained here, so overlay edits need no eager work.
    A fresh snapshot from the host picks up the new facts. }
end;

procedure TRenameHandler.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
end;

procedure TRenameHandler.OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
begin
end;

end.
