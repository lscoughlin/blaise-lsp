{
  blaise-lsp - Parameter and inferred-type inlay hints (card F9).

  Direct queries run over a pinned TAnalysisSnapshot: parameter hints map
  each argument of a resolved call to the chosen overload's parameter name,
  and type hints show a local variable's resolved type at its declaration
  name. Only unambiguous facts are reported: unresolved and ambiguous
  calls yield nothing, calls into artifact-only routines (which publish no
  parameter decls) yield nothing, and a hint lands only when the argument
  list or the declaration name is located exactly in the buffer text.
  No second name resolver lives here: overload choice, declaration keys
  and resolved types come from semantic facts, identifier spans from
  syntax tokens or verified line/column slices, and argument boundaries
  from a lexical scan of the pinned buffer text.

  The wire adapter (THintsHandler) owns the only JSON knowledge:
  inlayHintProvider advertisement with resolve support, range/position
  conversion with the negotiated encoding, and the resolve round-trip
  that re-derives tooltips from the current snapshot.
}
unit Lsp.Ide.Hints;

interface

uses
  SysUtils, Classes, Generics.Collections,
  Json.Types,
  Lsp.Types, Lsp.Text, Lsp.Server, Lsp.Facts, Lsp.Analysis;

type
  { Inlay hint flavour. hkParameter lands on a call argument and names
    the parameter; hkType lands on a local declaration name and shows
    the resolved type. }
  THintKind = (
    hkParameter,
    hkType
  );

  { One hint in snapshot coordinates. LabelText is the display label
    ('Name:' or ': Type'). TargetDeclKey names the callee (parameter
    hints) or the local (type hints) for the resolve round-trip;
    ArgIndex is the parameter position, or -1 for type hints. }
  TInlayHint = record
    Kind:          THintKind;
    Offset:        Int;    { 0-based UTF-8 byte offset }
    LabelText:     string;
    TooltipText:   string;
    HasTooltip:    Boolean;
    TargetDeclKey: string;
    ArgIndex:      Int;
    Name:          string;
  end;

  { Returns an owned snapshot for one request. The handler frees the
    returned snapshot. The coordinator injects the analysis host here. }
  TSnapshotProvider = reference to function: TAnalysisSnapshot;

{ Direct query: hints with offsets inside ARange (half-open byte span).
  Returns an empty list for a nil snapshot, a cancelled token, a broken
  sync revision, missing semantics or missing buffer text. }
function QueryInlayHints(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  ARange: TByteSpan; ACancel: TCancelToken = nil): TList<TInlayHint>;

{ Encodes one hint as an LSP InlayHint object. AIndex converts the byte
  offset with AEnc. Data carries the resolve identity when AWithData. }
function EncodeInlayHint(const AHint: TInlayHint; const AUri: string;
  AIndex: TLineIndex; AEnc: TPositionEncoding;
  AWithData: Boolean): TJSONObject;

type
  { Wire adapter: advertises inlayHintProvider with resolve support and
    answers textDocument/inlayHint and inlayHint/resolve from the pinned
    snapshot plus the open-buffer overlay. }
  THintsHandler = class(ILspRequestHandler)
  private
    [Weak] FServer: TLspServer;
    FSnapshotProvider: TSnapshotProvider;
    function ResolveSnapshotFile(ASnapshot: TAnalysisSnapshot;
      const AUri: string): TFileId;
    function HandleInlayHint(AParams: TJSONData; ACancel: TCancelToken;
      out AResult: TJSONData): Boolean;
    function HandleResolve(AParams: TJSONData; ACancel: TCancelToken;
      out AResult: TJSONData): Boolean;
  public
    constructor Create(AServer: TLspServer);
    property SnapshotProvider: TSnapshotProvider
      read FSnapshotProvider write FSnapshotProvider;
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities;
      ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData;
      ACancel: TCancelToken;
      out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList;
      AServer: TObject);
  end;

implementation

const
  { LSP InlayHintKind values. }
  HINT_KIND_TYPE = 1;
  HINT_KIND_PARAMETER = 2;

function IsSpaceByte(B: Byte): Boolean;
begin
  Result := (B = Ord(' ')) or (B = Ord(#9)) or (B = Ord(#10)) or (B = Ord(#13));
end;

{ True when ARef records a resolved call: both the target and the
  chosen overload keys are present. The kind alone does not decide: a
  method call can surface as a member access when the collector merges
  the call identity into an earlier member ref, while plain member
  reads never carry a chosen overload key. Unresolved and ambiguous
  calls yield no hints. }
function IsBoundCallRef(const ARef: TSemanticRef): Boolean;
begin
  Result := (ARef.TargetDeclKey <> '') and
    (ARef.ChosenOverloadKey <> '') and
    ((ARef.Kind = srkCall) or (ARef.Kind = srkMemberAccess)) and
    (ARef.Kind <> srkUnresolved) and (ARef.Kind <> srkAmbiguous);
end;

{ Splits a declaration key of the form 'unit|owner|kind|name[|sig]'. }
function SplitKey(const AKey: string; AOut: TStringList): Boolean;
var
  Start, I: Int;
begin
  Result := False;
  AOut.Clear();
  Start := 0;
  for I := 0 to Length(AKey) do
  begin
    if (I = Length(AKey)) or (OrdAt(AKey, I) = Ord('|')) then
    begin
      AOut.Add(Copy(AKey, Start, I - Start));
      Start := I + 1;
    end;
  end;
  Result := AOut.Count >= 4;
end;

{ Collects the parameter decls of ACallee across every analysed unit,
  in declaration order and deduplicated by name. Only parameters of
  the exact chosen overload match: the routine owner and the signature
  part of the key must agree. Caller owns the returned list. }
function FindCalleeParams(ASnapshot: TAnalysisSnapshot;
  const ACallee: TSemanticDecl; ACancel: TCancelToken): TList<TSemanticDecl>;
var
  All: TList<TFileSemanticFacts>;
  CalleeParts, ParamParts: TStringList;
  F, I: Int;
  Param: TSemanticDecl;
  Seen: TStringList;
  CalleeOwner, CalleeSig: string;
  HasSig: Boolean;
begin
  Result := TList<TSemanticDecl>.Create();
  if ASnapshot = nil then
    Exit;
  CalleeParts := TStringList.Create();
  ParamParts := TStringList.Create();
  Seen := TStringList.Create();
  try
    if not SplitKey(ACallee.DeclKey, CalleeParts) then
      Exit;
    { The signature part is present for every routine collected from
      source or artifact; it separates overloads sharing one owner. }
    HasSig := CalleeParts.Count >= 5;
    if HasSig then
      CalleeSig := CalleeParts[4]
    else
      CalleeSig := '';
    { Parameters hang off the routine name qualified with the callee
      owner. Unit routines carry an empty owner, so the expected owner
      is the bare routine name; methods qualify with their type. }
    if ACallee.OwnerName = '' then
      CalleeOwner := LowerCase(ACallee.Name)
    else
      CalleeOwner := LowerCase(ACallee.OwnerName + '.' + ACallee.Name);
    All := ASnapshot.GetAllSemantics();
    try
      for F := 0 to All.Count - 1 do
      begin
        if (ACancel <> nil) and ACancel.IsCancelled() then
          Exit;
        for I := 0 to All[F].Decls.Count - 1 do
        begin
          Param := All[F].Decls[I];
          if Param.Kind <> sdkParam then
            Continue;
          if not SplitKey(Param.DeclKey, ParamParts) then
            Continue;
          if ParamParts.Count <> CalleeParts.Count then
            Continue;
          if HasSig and (ParamParts[4] <> CalleeSig) then
            Continue;
          if Seen.IndexOf(LowerCase(Param.Name)) >= 0 then
            Continue;
          if LowerCase(Param.OwnerName) <> CalleeOwner then
            Continue;
          Seen.Add(LowerCase(Param.Name));
          Result.Add(Param);
        end;
      end;
    finally
      All.Free();
    end;
  finally
    Seen.Free();
    ParamParts.Free();
    CalleeParts.Free();
  end;
end;

{ Verifies the buffer slice at AOffset spells AName (case-insensitive). }
function SliceMatches(const AText: string; AOffset: Int;
  const AName: string): Boolean;
var
  Len, I: Int;
begin
  Result := False;
  Len := Length(AName);
  if (Len = 0) or (AOffset < 0) or (AOffset + Len > Length(AText)) then
    Exit;
  for I := 0 to Len - 1 do
  begin
    if LowerCase(Copy(AText, AOffset + I, 1)) <>
      LowerCase(Copy(AName, I, 1)) then
      Exit;
  end;
  Result := True;
end;

{ Locates the end offset of the identifier AName anchored at the 1-based
  (ALine, ACol) fact position. Prefers the syntax token at that site,
  then a unique same-line token, then a verified line/column slice.
  Returns False when no exact site is found. }
function FindNameEnd(ASyn: TFileSyntaxFacts; const AText: string;
  const AName: string; ALine, ACol: Int; AIndex: TLineIndex;
  out AEnd: Int): Boolean;
var
  I, Count: Int;
  Tok: TSyntaxToken;
  UniqueEnd: Int;
  Base: Int;
  LspPos: TLspPosition;
begin
  Result := False;
  AEnd := 0;
  if (AName = '') or (ALine <= 0) or (ACol <= 0) then
    Exit;
  if ASyn <> nil then
  begin
    for I := 0 to ASyn.Tokens.Count - 1 do
    begin
      Tok := ASyn.Tokens[I];
      if Tok.Kind <> stkIdentifier then
        Continue;
      if (Tok.Line <> ALine) or (not SameText(Tok.Text, AName) and
        not SameText(Tok.RawText, AName)) then
        Continue;
      { The fact position names the identifier start in the lexer's
        numbering, so a token covering the anchored column is exact. }
      if (Tok.Col <= ACol) and
        (ACol < Tok.Col + Length(AName)) then
      begin
        AEnd := Tok.Span.EndOffset;
        Exit(True);
      end;
    end;
    { A unique same-line spelling is still exact; several matches mean
      the site is ambiguous without the column. }
    Count := 0;
    UniqueEnd := 0;
    for I := 0 to ASyn.Tokens.Count - 1 do
    begin
      Tok := ASyn.Tokens[I];
      if Tok.Kind <> stkIdentifier then
        Continue;
      if (Tok.Line <> ALine) or (not SameText(Tok.Text, AName) and
        not SameText(Tok.RawText, AName)) then
        Continue;
      Inc(Count);
      UniqueEnd := Tok.Span.EndOffset;
    end;
    if Count = 1 then
    begin
      AEnd := UniqueEnd;
      Exit(True);
    end;
  end;
  if AIndex = nil then
    Exit;
  LspPos := MakeLspPosition(ALine - 1, ACol - 1);
  if not AIndex.PositionToOffset(LspPos, peUtf8, Base) then
    Exit;
  if not SliceMatches(AText, Base, AName) then
    Exit;
  AEnd := Base + Length(AName);
  Result := True;
end;

procedure SkipWhitespace(const AText: string; var APos: Int);
begin
  while (APos < Length(AText)) and IsSpaceByte(OrdAt(AText, APos)) do
    Inc(APos);
end;

{ Skips a string or text block starting at APos (AText[APos] = ''').
  Returns False when the literal runs past the buffer end. }
function SkipStringLit(const AText: string; var APos: Int): Boolean;
var
  Triple: Boolean;
begin
  Result := False;
  if (APos >= Length(AText)) or (OrdAt(AText, APos) <> Ord('''')) then
    Exit;
  Triple := (APos + 2 < Length(AText)) and
    (OrdAt(AText, APos + 1) = Ord('''')) and
    (OrdAt(AText, APos + 2) = Ord(''''));
  if Triple then
    APos := APos + 3
  else
    Inc(APos);
  while APos < Length(AText) do
  begin
    if OrdAt(AText, APos) <> Ord('''') then
    begin
      Inc(APos);
      Continue;
    end;
    if Triple then
    begin
      if (APos + 2 < Length(AText)) and
        (OrdAt(AText, APos + 1) = Ord('''')) and
        (OrdAt(AText, APos + 2) = Ord('''')) then
      begin
        APos := APos + 3;
        Exit(True);
      end;
      Inc(APos);
      Continue;
    end;
    if (APos + 1 < Length(AText)) and (OrdAt(AText, APos + 1) = Ord('''')) then
    begin
      APos := APos + 2;
      Continue;
    end;
    Inc(APos);
    Exit(True);
  end;
end;

{ Skips a line comment, brace comment or paren-star comment starting
  at APos. Returns False when APos starts no comment. An unterminated
  comment runs to the buffer end, which still cannot hide a later
  argument boundary. }
function SkipComment(const AText: string; var APos: Int): Boolean;
var
  N: Int;
begin
  Result := False;
  N := Length(AText);
  if APos >= N then
    Exit;
  if (OrdAt(AText, APos) = Ord('/')) and (APos + 1 < N) and
    (OrdAt(AText, APos + 1) = Ord('/')) then
  begin
    APos := APos + 2;
    while (APos < N) and (OrdAt(AText, APos) <> Ord(#10)) do
      Inc(APos);
    Exit(True);
  end;
  if OrdAt(AText, APos) = Ord('{') then
  begin
    Inc(APos);
    while (APos < N) and (OrdAt(AText, APos) <> Ord('}')) do
      Inc(APos);
    if APos < N then
      Inc(APos);
    Exit(True);
  end;
  if (OrdAt(AText, APos) = Ord('(')) and (APos + 1 < N) and
    (OrdAt(AText, APos + 1) = Ord('*')) then
  begin
    APos := APos + 2;
    while (APos + 1 < N) and not ((OrdAt(AText, APos) = Ord('*')) and
      (OrdAt(AText, APos + 1) = Ord(')'))) do
      Inc(APos);
    if APos + 1 < N then
      APos := APos + 2
    else
      APos := N;
    Exit(True);
  end;
end;

{ Splits the argument list opening at AParenOff into the start and end
  offsets of its completed arguments (each terminated by a top-level
  comma or the closing paren; the end offset is the terminator
  position). Unbalanced or foreign closers stop the scan while keeping
  the completed arguments. Returns False when AParenOff names no
  paren. }
function SplitCallArgs(const AText: string; AParenOff: Int;
  AStarts, AEnds: TList<Int>): Boolean;
var
  I, N, Depth, CurStart: Int;
  ExpectArg: Boolean;
  C: Byte;
begin
  Result := False;
  N := Length(AText);
  if (AParenOff < 0) or (AParenOff >= N) or
    (OrdAt(AText, AParenOff) <> Ord('(')) then
    Exit;
  Result := True;
  I := AParenOff + 1;
  Depth := 0;
  ExpectArg := True;
  CurStart := 0;
  while I < N do
  begin
    if IsSpaceByte(OrdAt(AText, I)) then
    begin
      Inc(I);
      Continue;
    end;
    if ExpectArg then
    begin
      C := OrdAt(AText, I);
      if C = Ord(')') then
        Exit;
      if C = Ord(',') then
      begin
        Inc(I);
        Continue;
      end;
      CurStart := I;
      ExpectArg := False;
      Continue;
    end;
    C := OrdAt(AText, I);
    if C = Ord('''') then
    begin
      if not SkipStringLit(AText, I) then
        Exit;
      Continue;
    end;
    if SkipComment(AText, I) then
      Continue;
    if (C = Ord('(')) or (C = Ord('[')) then
    begin
      Inc(Depth);
      Inc(I);
      Continue;
    end;
    if C = Ord(')') then
    begin
      if Depth = 0 then
      begin
        AStarts.Add(CurStart);
        AEnds.Add(I);
        Exit;
      end;
      Dec(Depth);
      Inc(I);
      Continue;
    end;
    if (C = Ord(']')) or (C = Ord('}')) then
    begin
      if Depth = 0 then
        Exit;
      Dec(Depth);
      Inc(I);
      Continue;
    end;
    if C = Ord(',') then
    begin
      if Depth = 0 then
      begin
        AStarts.Add(CurStart);
        AEnds.Add(I);
        ExpectArg := True;
      end;
      Inc(I);
      Continue;
    end;
    Inc(I);
  end;
end;

{ Finds the offset just past the callee name and the opening paren of
  the call anchored at the identifier ending at ANameEnd. Returns False
  when no paren follows (indexing, member access or broken call). }
function FindCallParen(const AText: string; ANameEnd: Int;
  out AParenOff: Int): Boolean;
var
  I: Int;
begin
  Result := False;
  AParenOff := 0;
  I := ANameEnd;
  SkipWhitespace(AText, I);
  if (I < Length(AText)) and (OrdAt(AText, I) = Ord('(')) then
  begin
    AParenOff := I;
    Result := True;
  end;
end;

procedure SortHints(AHints: TList<TInlayHint>);
var
  I, J: Int;
  Cur: TInlayHint;
begin
  for I := 1 to AHints.Count - 1 do
  begin
    Cur := AHints[I];
    J := I - 1;
    while (J >= 0) and (AHints[J].Offset > Cur.Offset) do
    begin
      AHints[J + 1] := AHints[J];
      J := J - 1;
    end;
    AHints[J + 1] := Cur;
  end;
end;

function SameHint(const A, B: TInlayHint): Boolean;
begin
  Result := (A.Offset = B.Offset) and (A.LabelText = B.LabelText) and
    (A.Kind = B.Kind);
end;

procedure AddHintOnce(AHints: TList<TInlayHint>; const AHint: TInlayHint;
  ARange: TByteSpan);
var
  I: Int;
begin
  if (AHint.Offset < ARange.StartOffset) or
    (AHint.Offset >= ARange.EndOffset) then
    Exit;
  for I := 0 to AHints.Count - 1 do
  begin
    if SameHint(AHints[I], AHint) then
      Exit;
  end;
  AHints.Add(AHint);
end;

{ Trims ASCII whitespace around a buffer slice. }
function TrimSlice(const AText: string; AStart, AEnd: Int): string;
begin
  while (AStart < AEnd) and (AStart < Length(AText)) and
    IsSpaceByte(OrdAt(AText, AStart)) do
    Inc(AStart);
  while (AEnd > AStart) and IsSpaceByte(OrdAt(AText, AEnd - 1)) do
    Dec(AEnd);
  if AEnd > AStart then
    Result := Copy(AText, AStart, AEnd - AStart)
  else
    Result := '';
end;

{ Collects parameter hints for one resolved call. }
procedure CollectParamHints(ASnapshot: TAnalysisSnapshot;
  const AText: string; ASyn: TFileSyntaxFacts; AIndex: TLineIndex;
  const ARef: TSemanticRef; ACancel: TCancelToken; AOut: TList<TInlayHint>;
  ARange: TByteSpan);
var
  Callee: TSemanticDecl;
  CalleeKey: string;
  Params: TList<TSemanticDecl>;
  NameEnd, ParenOff: Int;
  ArgStarts, ArgEnds: TList<Int>;
  I, Limit: Int;
  ArgText: string;
  Hint: TInlayHint;
begin
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  { The chosen overload wins; the resolved target is the fallback. }
  CalleeKey := ARef.ChosenOverloadKey;
  if (CalleeKey = '') or
    not ASnapshot.FindDeclByKey(CalleeKey, Callee) then
  begin
    CalleeKey := ARef.TargetDeclKey;
    if not ASnapshot.FindDeclByKey(CalleeKey, Callee) then
      Exit;
  end;
  Params := FindCalleeParams(ASnapshot, Callee, ACancel);
  try
    { No published parameters (artifact-only routines included) means
      no unambiguous parameter facts. }
    if Params.Count = 0 then
      Exit;
    if not FindNameEnd(ASyn, AText, ARef.Name, ARef.Line, ARef.Col,
      AIndex, NameEnd) then
      Exit;
    if not FindCallParen(AText, NameEnd, ParenOff) then
      Exit;
    ArgStarts := TList<Int>.Create();
    ArgEnds := TList<Int>.Create();
    try
      if not SplitCallArgs(AText, ParenOff, ArgStarts, ArgEnds) then
        Exit;
      Limit := Params.Count;
      if ArgStarts.Count < Limit then
        Limit := ArgStarts.Count;
      for I := 0 to Limit - 1 do
      begin
        if (ACancel <> nil) and ACancel.IsCancelled() then
          Exit;
        Hint.Kind := hkParameter;
        Hint.Offset := ArgStarts[I];
        Hint.LabelText := Params[I].Name + ':';
        Hint.Name := Params[I].Name;
        if Params[I].TypeName <> '' then
          Hint.TooltipText := Params[I].Name + ': ' + Params[I].TypeName
        else
          Hint.TooltipText := Params[I].Name;
        Hint.HasTooltip := True;
        Hint.TargetDeclKey := Callee.DeclKey;
        Hint.ArgIndex := I;
        { An argument spelling exactly the parameter needs no hint. }
        ArgText := Trim(TrimSlice(AText, ArgStarts[I], ArgEnds[I]));
        if SameText(ArgText, Params[I].Name) then
          Continue;
        AddHintOnce(AOut, Hint, ARange);
      end;
    finally
      ArgEnds.Free();
      ArgStarts.Free();
    end;
  finally
    Params.Free();
  end;
end;

{ Collects the type hint for one local declaration: ': Type' at the end
  of the declaration name. Locals always carry a written type, so the
  hint echoes the frontend's resolved spelling. }
procedure CollectTypeHint(const AText: string; ASyn: TFileSyntaxFacts;
  AIndex: TLineIndex; const ADecl: TSemanticDecl; AOut: TList<TInlayHint>;
  ARange: TByteSpan);
var
  NameEnd: Int;
  Hint: TInlayHint;
begin
  if ADecl.TypeName = '' then
    Exit;
  if not FindNameEnd(ASyn, AText, ADecl.Name, ADecl.Line, ADecl.Col,
    AIndex, NameEnd) then
    Exit;
  Hint.Kind := hkType;
  Hint.Offset := NameEnd;
  Hint.LabelText := ': ' + ADecl.TypeName;
  Hint.Name := ADecl.Name;
  Hint.TooltipText := ADecl.Name + ': ' + ADecl.TypeName;
  Hint.HasTooltip := True;
  Hint.TargetDeclKey := ADecl.DeclKey;
  Hint.ArgIndex := -1;
  AddHintOnce(AOut, Hint, ARange);
end;

function QueryInlayHints(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  ARange: TByteSpan; ACancel: TCancelToken = nil): TList<TInlayHint>;
var
  Sem: TFileSemanticFacts;
  Syn: TFileSyntaxFacts;
  Text: string;
  Index: TLineIndex;
  I: Int;
  Ref: TSemanticRef;
  Decl: TSemanticDecl;
begin
  Result := TList<TInlayHint>.Create();
  if ASnapshot = nil then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  if ASnapshot.IsSyncBroken(AFileId) then
    Exit;
  Sem := ASnapshot.GetSemantics(AFileId, ACancel);
  if Sem = nil then
    Exit;
  if not ASnapshot.GetFileText(AFileId, Text) then
    Exit;
  Syn := ASnapshot.GetSyntax(AFileId, ACancel);
  Index := ASnapshot.GetLineIndex(AFileId);
  for I := 0 to Sem.Refs.Count - 1 do
  begin
    if (ACancel <> nil) and ACancel.IsCancelled() then
      Exit;
    Ref := Sem.Refs[I];
    if Ref.FileId <> AFileId then
      Continue;
    if not IsBoundCallRef(Ref) then
      Continue;
    CollectParamHints(ASnapshot, Text, Syn, Index, Ref, ACancel,
      Result, ARange);
  end;
  for I := 0 to Sem.Decls.Count - 1 do
  begin
    if (ACancel <> nil) and ACancel.IsCancelled() then
      Exit;
    Decl := Sem.Decls[I];
    if Decl.FileId <> AFileId then
      Continue;
    if Decl.Kind <> sdkLocalVar then
      Continue;
    CollectTypeHint(Text, Syn, Index, Decl, Result, ARange);
  end;
  SortHints(Result);
end;

function EncodeInlayHint(const AHint: TInlayHint; const AUri: string;
  AIndex: TLineIndex; AEnc: TPositionEncoding;
  AWithData: Boolean): TJSONObject;
var
  Range: TLspRange;
  PosObj, DataObj: TJSONObject;
begin
  Result := TJSONObject.Create();
  if AIndex <> nil then
    Range := AIndex.ByteSpanToRange(MakeByteSpan(AHint.Offset, AHint.Offset),
      AEnc)
  else
  begin
    Range.StartPos := MakeLspPosition(0, 0);
    Range.EndPos := MakeLspPosition(0, 0);
  end;
  PosObj := TJSONObject.Create();
  PosObj.Add('line', Int64(Range.StartPos.Line));
  PosObj.Add('character', Int64(Range.StartPos.Character));
  Result.Add('position', PosObj);
  Result.Add('label', AHint.LabelText);
  if AHint.Kind = hkParameter then
    Result.Add('kind', Int64(HINT_KIND_PARAMETER))
  else
    Result.Add('kind', Int64(HINT_KIND_TYPE));
  if AHint.HasTooltip then
    Result.Add('tooltip', AHint.TooltipText);
  if AWithData then
  begin
    DataObj := TJSONObject.Create();
    DataObj.Add('uri', AUri);
    DataObj.Add('key', AHint.TargetDeclKey);
    DataObj.Add('kind', Int64(Ord(AHint.Kind)));
    DataObj.Add('arg', Int64(AHint.ArgIndex));
    DataObj.Add('label', AHint.LabelText);
    Result.Add('data', DataObj);
  end;
end;

{ ------------------------------------------------------------------ }
{ Wire adapter                                                       }
{ ------------------------------------------------------------------ }

constructor THintsHandler.Create(AServer: TLspServer);
begin
  inherited Create();
  FServer := AServer;
  FSnapshotProvider := nil;
end;

function THintsHandler.ResolveSnapshotFile(ASnapshot: TAnalysisSnapshot;
  const AUri: string): TFileId;
var
  Sems: TList<TFileSemanticFacts>;
  I: Int;
begin
  Result := 0;
  if ASnapshot = nil then
    Exit;
  { The handler bridges the server document store and the pinned analysis
    snapshot by URI so the two stores never need shared file IDs. }
  Sems := ASnapshot.GetAllSemantics();
  try
    for I := 0 to Sems.Count - 1 do
    begin
      if ASnapshot.GetFileUri(Sems[I].FileId) = AUri then
        Exit(Sems[I].FileId);
    end;
  finally
    Sems.Free();
  end;
end;

procedure THintsHandler.PopulateServerCapabilities(
  const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
var
  ProviderObj: TJSONObject;
begin
  ProviderObj := TJSONObject.Create();
  ProviderObj.Add('resolveProvider', True);
  ACapsObj.Add('inlayHintProvider', ProviderObj);
end;

{ Reads a 0-based line/character pair; missing members default to zero. }
function ReadPosition(AParams: TJSONData; const APath: string;
  out ALine, AChar: Int): Boolean;
var
  PosNode, LineNode, CharNode: TJSONData;
begin
  Result := False;
  ALine := 0;
  AChar := 0;
  PosNode := AParams.FindPath(APath);
  if (PosNode = nil) or (PosNode.JSONType <> jtObject) then
    Exit;
  LineNode := PosNode.FindPath('line');
  if (LineNode <> nil) and (LineNode.JSONType = jtNumber) then
    ALine := Int(LineNode.AsInt64);
  CharNode := PosNode.FindPath('character');
  if (CharNode <> nil) and (CharNode.JSONType = jtNumber) then
    AChar := Int(CharNode.AsInt64);
  Result := True;
end;

function ReadUri(AParams: TJSONData; out AUri: string): Boolean;
var
  TextDoc, UriNode: TJSONData;
begin
  Result := False;
  AUri := '';
  TextDoc := AParams.FindPath('textDocument');
  if (TextDoc = nil) or (TextDoc.JSONType <> jtObject) then
    Exit;
  UriNode := TextDoc.FindPath('uri');
  if (UriNode = nil) or (UriNode.JSONType <> jtString) then
    Exit;
  AUri := UriNode.AsString;
  Result := AUri <> '';
end;

function THintsHandler.HandleInlayHint(AParams: TJSONData;
  ACancel: TCancelToken; out AResult: TJSONData): Boolean;
var
  Arr: TJSONArray;
  Uri: string;
  StartLine, StartChar, EndLine, EndChar: Int;
  ServerFileId, SnapFileId: TFileId;
  Doc: TDocumentRecord;
  Enc: TPositionEncoding;
  Span: TByteSpan;
  Ok: Boolean;
  Snap: TAnalysisSnapshot;
  Hints: TList<TInlayHint>;
  Idx: TLineIndex;
  FileUri: string;
  I: Int;
  ItemObj: TJSONObject;
begin
  Result := True;
  Arr := TJSONArray.Create();
  AResult := Arr;
  if (FServer = nil) or not Assigned(FSnapshotProvider) then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  if (AParams = nil) or not ReadUri(AParams, Uri) then
    Exit;
  if not ReadPosition(AParams, 'range.start', StartLine, StartChar) then
    Exit;
  if not ReadPosition(AParams, 'range.end', EndLine, EndChar) then
    Exit;
  ServerFileId := FServer.Documents.FindByUri(Uri);
  if ServerFileId <= 0 then
    Exit;
  Doc := FServer.Documents.GetDocument(ServerFileId);
  if (Doc = nil) or (Doc.SyncBroken) then
    Exit;
  Enc := FServer.ClientCaps.PositionEncoding;
  Ok := Doc.LineIndex.RangeToByteSpan(
    MakeLspRange(MakeLspPosition(StartLine, StartChar),
      MakeLspPosition(EndLine, EndChar)),
    Enc, Span);
  if not Ok then
    Exit;
  Snap := FSnapshotProvider();
  try
    if Snap = nil then
      Exit;
    SnapFileId := ResolveSnapshotFile(Snap, Uri);
    if SnapFileId <= 0 then
      Exit;
    Hints := QueryInlayHints(Snap, SnapFileId, Span, ACancel);
    try
      Idx := Snap.GetLineIndex(SnapFileId);
      FileUri := Snap.GetFileUri(SnapFileId);
      for I := 0 to Hints.Count - 1 do
      begin
        if (ACancel <> nil) and ACancel.IsCancelled() then
          Break;
        ItemObj := EncodeInlayHint(Hints[I], FileUri, Idx, Enc, True);
        Arr.Add(ItemObj);
      end;
    finally
      Hints.Free();
    end;
  finally
    Snap.Free();
  end;
end;

{ Copies the label, kind, position and tooltip members of an item so a
  resolve that cannot re-derive facts echoes the request unchanged. }
function EchoHintItem(AParams: TJSONData): TJSONObject;
var
  Node, LineNode, CharNode: TJSONData;
  PosObj: TJSONObject;
begin
  Result := TJSONObject.Create();
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;
  Node := AParams.FindPath('label');
  if (Node <> nil) and (Node.JSONType = jtString) then
    Result.Add('label', Node.AsString);
  Node := AParams.FindPath('kind');
  if (Node <> nil) and (Node.JSONType = jtNumber) then
    Result.Add('kind', Node.AsInt64);
  Node := AParams.FindPath('tooltip');
  if (Node <> nil) and (Node.JSONType = jtString) then
    Result.Add('tooltip', Node.AsString);
  Node := AParams.FindPath('position');
  if (Node <> nil) and (Node.JSONType = jtObject) then
  begin
    PosObj := TJSONObject.Create();
    LineNode := Node.FindPath('line');
    if (LineNode <> nil) and (LineNode.JSONType = jtNumber) then
      PosObj.Add('line', LineNode.AsInt64)
    else
      PosObj.Add('line', Int64(0));
    CharNode := Node.FindPath('character');
    if (CharNode <> nil) and (CharNode.JSONType = jtNumber) then
      PosObj.Add('character', CharNode.AsInt64)
    else
      PosObj.Add('character', Int64(0));
    Result.Add('position', PosObj);
  end;
end;

{ Re-derives the tooltip for a hint item from the current snapshot. The
  data identity (decl key, kind, argument and label) is retained from
  the original response; a decl that moved on answers with the untouched
  item so no invented tooltip is ever returned. }
function THintsHandler.HandleResolve(AParams: TJSONData;
  ACancel: TCancelToken; out AResult: TJSONData): Boolean;
var
  DataNode, KeyNode, KindNode, ArgNode, LabelNode: TJSONData;
  DeclKey, LabelText: string;
  KindInt, ArgInt: Int;
  Snap: TAnalysisSnapshot;
  Decl: TSemanticDecl;
  Params: TList<TSemanticDecl>;
  ItemObj: TJSONObject;
  Tooltip: string;
  HasTooltip: Boolean;
begin
  Result := True;
  AResult := nil;
  if (FServer = nil) or not Assigned(FSnapshotProvider) then
  begin
    AResult := EchoHintItem(AParams);
    Exit;
  end;
  if (ACancel <> nil) and ACancel.IsCancelled() then
  begin
    AResult := EchoHintItem(AParams);
    Exit;
  end;
  if AParams = nil then
  begin
    AResult := EchoHintItem(nil);
    Exit;
  end;
  DataNode := AParams.FindPath('data');
  if (DataNode = nil) or (DataNode.JSONType <> jtObject) then
  begin
    { Items from a reduced-capability exchange carry no data: echo the
      label-only shape back unchanged. }
    AResult := EchoHintItem(AParams);
    Exit;
  end;
  KeyNode := DataNode.FindPath('key');
  KindNode := DataNode.FindPath('kind');
  ArgNode := DataNode.FindPath('arg');
  LabelNode := DataNode.FindPath('label');
  if (KeyNode = nil) or (KeyNode.JSONType <> jtString) then
  begin
    AResult := EchoHintItem(AParams);
    Exit;
  end;
  DeclKey := KeyNode.AsString;
  KindInt := -1;
  if (KindNode <> nil) and (KindNode.JSONType = jtNumber) then
    KindInt := Int(KindNode.AsInt64);
  ArgInt := -1;
  if (ArgNode <> nil) and (ArgNode.JSONType = jtNumber) then
    ArgInt := Int(ArgNode.AsInt64);
  LabelText := '';
  if (LabelNode <> nil) and (LabelNode.JSONType = jtString) then
    LabelText := LabelNode.AsString;
  Snap := FSnapshotProvider();
  try
    HasTooltip := False;
    Tooltip := '';
    if (Snap <> nil) and Snap.FindDeclByKey(DeclKey, Decl) then
    begin
      if (KindInt = Ord(hkParameter)) and (Decl.Kind <> sdkParam) then
      begin
        { The data key names the callee routine: re-derive the
          parameter tooltip from its current parameter list. }
        Params := FindCalleeParams(Snap, Decl, ACancel);
        try
          if (ArgInt >= 0) and (ArgInt < Params.Count) and
            (LabelText = Params[ArgInt].Name + ':') then
          begin
            if Params[ArgInt].TypeName <> '' then
              Tooltip := Params[ArgInt].Name + ': ' + Params[ArgInt].TypeName
            else
              Tooltip := Params[ArgInt].Name;
            HasTooltip := True;
          end;
        finally
          Params.Free();
        end;
      end
      else if (KindInt = Ord(hkType)) and (Decl.Kind = sdkLocalVar) then
      begin
        if (Decl.TypeName <> '') and
          (LabelText = ': ' + Decl.TypeName) then
        begin
          Tooltip := Decl.Name + ': ' + Decl.TypeName;
          HasTooltip := True;
        end;
      end;
    end;
    if not HasTooltip then
    begin
      { Stale identity or unknown shape: echo the item unchanged. }
      AResult := EchoHintItem(AParams);
      Exit;
    end;
    ItemObj := TJSONObject.Create();
    ItemObj.Add('label', LabelText);
    if KindInt = Ord(hkParameter) then
      ItemObj.Add('kind', Int64(HINT_KIND_PARAMETER))
    else
      ItemObj.Add('kind', Int64(HINT_KIND_TYPE));
    ItemObj.Add('tooltip', Tooltip);
    AResult := ItemObj;
  finally
    Snap.Free();
  end;
end;

function THintsHandler.HandleRequest(const AMethod: string;
  AParams: TJSONData; ACancel: TCancelToken;
  out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  Result := False;
  if AMethod = 'textDocument/inlayHint' then
  begin
    if HandleInlayHint(AParams, ACancel, AResult) then
    begin
      AErrCode := 0;
      AErrMsg := '';
      Result := True;
    end;
    Exit;
  end;
  if AMethod = 'inlayHint/resolve' then
  begin
    if HandleResolve(AParams, ACancel, AResult) then
    begin
      { Resolve never answers nil: stale identities echo the item. }
      if AResult = nil then
        AResult := EchoHintItem(AParams);
      AErrCode := 0;
      AErrMsg := '';
      Result := True;
    end;
  end;
end;

procedure THintsHandler.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
begin
  { Hints are computed on demand from the pinned snapshot; no cached
    per-file state is retained here, so overlay edits need no eager
    work. A fresh snapshot from the host picks up the new facts. }
end;

procedure THintsHandler.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
end;

procedure THintsHandler.OnWorkspaceChanged(const AAdded,
  ARemoved: TStringList; AServer: TObject);
begin
end;

end.
