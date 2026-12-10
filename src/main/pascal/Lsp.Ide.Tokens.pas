{
  blaise-lsp - Semantic tokens: full, range and delta (card F8).

  Answers textDocument/semanticTokens/full, /range and /full/delta from
  a pinned snapshot. Bound declaration name spans and bound reference
  spans are classified from their declaration kinds; every other visible
  token (keywords, numbers, strings, comments, directives, inactive
  source and unbound identifiers in damaged source) falls back to the
  syntax token stream. Bound spans always win over overlapping lexical
  spans, so a resolved use is never double-reported.

  The query core (CollectSemanticTokens and friends) works against the
  pinned snapshot plus an explicit file id and byte offsets only: no
  JSON, no URIs and no line encodings. The wire adapter
  (TTokensHandler) intersects the server legend with the client token
  types and modifiers already parsed by Lsp.Server, encodes positions
  and lengths in the negotiated position encoding, and retains full
  results behind result ids so a delta can be applied. A delta against
  an unknown or evicted id yields a full response.
}
unit Lsp.Ide.Tokens;

interface

uses
  SysUtils, Classes, Generics.Collections,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Text, Lsp.Server, Lsp.Facts, Lsp.Analysis;

const
  { Server legend: stable indexes into the advertised tokenTypes array. }
  TT_NAMESPACE   = 0;
  TT_TYPE        = 1;
  TT_CLASS       = 2;
  TT_ENUM        = 3;
  TT_INTERFACE   = 4;
  TT_STRUCT      = 5;
  TT_TYPEPARAM   = 6;
  TT_PARAMETER   = 7;
  TT_VARIABLE    = 8;
  TT_PROPERTY    = 9;
  TT_ENUMMEMBER  = 10;
  TT_EVENT       = 11;
  TT_FUNCTION    = 12;
  TT_METHOD      = 13;
  TT_MACRO       = 14;
  TT_KEYWORD     = 15;
  TT_MODIFIER    = 16;
  TT_COMMENT     = 17;
  TT_STRING      = 18;
  TT_NUMBER      = 19;
  TT_REGEXP      = 20;
  TT_OPERATOR    = 21;
  TT_DECORATOR   = 22;
  TT_COUNT       = 23;

  { Server legend: bit positions for the advertised tokenModifiers array. }
  TM_DECLARATION  = 0;
  TM_DEFINITION   = 1;
  TM_READONLY     = 2;
  TM_STATIC       = 3;
  TM_DEPRECATED   = 4;
  TM_ABSTRACT     = 5;
  TM_ASYNC        = 6;
  TM_MODIFICATION = 7;
  TM_DOCUMENTATION = 8;
  TM_DEFAULTLIB   = 9;
  TM_COUNT        = 10;

  { Retained full results per handler before the oldest id is evicted. }
  TOKENS_DEFAULT_RETAINED = 32;

type
  { One classified token in snapshot byte coordinates. TypeIdx is an
    index into the server legend (TT_*); ModMask holds TM_* bits. The
    span may cross line breaks; the encoder splits it per line. }
  TTokenEntry = record
    StartOff: Int;
    EndOff:   Int;
    TypeIdx:  Int;
    ModMask:  Int32;
  end;

{ Legend names in server index order. }
function TokenTypeName(AIdx: Int): string;
function TokenModifierName(AIdx: Int): string;
function TokenTypeIndexOf(const AName: string): Int;
function TokenModifierIndexOf(const AName: string): Int;

{ Maps a semantic declaration kind onto the server legend. Always
  sets the declaration modifier bit; const adds readonly, static
  members add static, virtuals add abstract, documented decls add
  documentation and artifact-only decls add defaultLibrary. }
procedure DeclTokenClass(const ADecl: TSemanticDecl; out AType: Int;
  out AMods: Int32);

{ True when ARef names a real declaration: a non-empty target key whose
  kind is neither unresolved nor ambiguous. }
function IsBoundTokenRef(const ARef: TSemanticRef): Boolean;

{ Collects every visible token for AFileId in snapshot coordinates,
  sorted by offset with no overlaps. Bound declaration and reference
  spans come first; syntax tokens and trivia fill the gaps (keywords,
  numbers, strings, operators, comments, directives, inactive source
  and unbound identifiers). AEndOff < 0 means no upper bound; otherwise
  spans are clipped to [AStartOff, AEndOff). Caller owns the list. }
function CollectSemanticTokens(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AStartOff: Int; AEndOff: Int; ACancel: TCancelToken = nil): TList<TTokenEntry>;

{ Encodes ATokens (already in file order) as an LSP data array:
  groups of deltaLine, deltaStartChar, length, tokenType,
  tokenModifiers. Positions and lengths use AEnc; multi-line spans are
  split per line. ATypeNames/AModNames carry the effective (client
  intersected) legend: entries whose type the client does not support
  are dropped and unsupported modifier bits are masked off. }
function EncodeTokenData(ATokens: TList<TTokenEntry>; AIndex: TLineIndex;
  AEnc: TPositionEncoding; ATypeNames, AModNames: TStringList): TJSONArray;

{ Effective legend for a client: the server legend entries the client
  lists, in server order. An empty client list (or nil caps) means full
  support. The caller owns the returned lists. }
procedure EffectiveLegend(AClientCaps: TClientCapabilities;
  ATypes, AMods: TStringList);

type
  { Wire adapter: advertises semanticTokensProvider with legend, range
    and full/delta support and answers full, range and delta requests
    from the pinned snapshot. Every full-shaped answer carries a fresh
    result id whose data is retained for later deltas; an unknown or
    evicted previous id yields a full response. }
  TTokensHandler = class(ILspRequestHandler)
  private
    [Weak] FServer: TLspServer;
    [Weak] FSnapshot: TAnalysisSnapshot;
    FRetained: TDictionary<string, TJSONArray>;
    FRetainOrder: TStringList;
    FMaxRetained: Int;
    FNextId: Int64;
    function SnapshotFileIdForUri(const AUri: string): TFileId;
    function NewResultId: string;
    procedure RetainResult(const AResultId: string; AData: TJSONArray);
    function BuildFullResult(AFileId: TFileId; AStartOff, AEndOff: Int;
      out AResultId: string): TJSONObject;
  public
    constructor Create(AServer: TLspServer);
    destructor Destroy; override;
    property Snapshot: TAnalysisSnapshot read FSnapshot write FSnapshot;
    property MaxRetained: Int read FMaxRetained write FMaxRetained;
    function IsRetained(const AResultId: string): Boolean;
    function RetainedCount: Int;
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
  end;

implementation

function TokenTypeName(AIdx: Int): string;
begin
  case AIdx of
    TT_NAMESPACE: Result := 'namespace';
    TT_TYPE: Result := 'type';
    TT_CLASS: Result := 'class';
    TT_ENUM: Result := 'enum';
    TT_INTERFACE: Result := 'interface';
    TT_STRUCT: Result := 'struct';
    TT_TYPEPARAM: Result := 'typeParameter';
    TT_PARAMETER: Result := 'parameter';
    TT_VARIABLE: Result := 'variable';
    TT_PROPERTY: Result := 'property';
    TT_ENUMMEMBER: Result := 'enumMember';
    TT_EVENT: Result := 'event';
    TT_FUNCTION: Result := 'function';
    TT_METHOD: Result := 'method';
    TT_MACRO: Result := 'macro';
    TT_KEYWORD: Result := 'keyword';
    TT_MODIFIER: Result := 'modifier';
    TT_COMMENT: Result := 'comment';
    TT_STRING: Result := 'string';
    TT_NUMBER: Result := 'number';
    TT_REGEXP: Result := 'regexp';
    TT_OPERATOR: Result := 'operator';
    TT_DECORATOR: Result := 'decorator';
  else
    Result := '';
  end;
end;

function TokenModifierName(AIdx: Int): string;
begin
  case AIdx of
    TM_DECLARATION: Result := 'declaration';
    TM_DEFINITION: Result := 'definition';
    TM_READONLY: Result := 'readonly';
    TM_STATIC: Result := 'static';
    TM_DEPRECATED: Result := 'deprecated';
    TM_ABSTRACT: Result := 'abstract';
    TM_ASYNC: Result := 'async';
    TM_MODIFICATION: Result := 'modification';
    TM_DOCUMENTATION: Result := 'documentation';
    TM_DEFAULTLIB: Result := 'defaultLibrary';
  else
    Result := '';
  end;
end;

function TokenTypeIndexOf(const AName: string): Int;
var
  I: Int;
begin
  for I := 0 to TT_COUNT - 1 do
  begin
    if TokenTypeName(I) = AName then
      Exit(I);
  end;
  Result := -1;
end;

function TokenModifierIndexOf(const AName: string): Int;
var
  I: Int;
begin
  for I := 0 to TM_COUNT - 1 do
  begin
    if TokenModifierName(I) = AName then
      Exit(I);
  end;
  Result := -1;
end;

function ModBit(AIdx: Int): Int32;
begin
  Result := Int32(1) shl AIdx;
end;

procedure DeclTokenClass(const ADecl: TSemanticDecl; out AType: Int;
  out AMods: Int32);
begin
  case ADecl.Kind of
    sdkUnit, sdkProgram: AType := TT_NAMESPACE;
    sdkType: AType := TT_TYPE;
    sdkClass: AType := TT_CLASS;
    sdkRecord: AType := TT_STRUCT;
    sdkInterface: AType := TT_INTERFACE;
    sdkEnum: AType := TT_ENUM;
    sdkEnumMember: AType := TT_ENUMMEMBER;
    sdkField, sdkProperty: AType := TT_PROPERTY;
    sdkMethod, sdkConstructor, sdkDestructor: AType := TT_METHOD;
    sdkOperator: AType := TT_OPERATOR;
    sdkProcedure, sdkFunction: AType := TT_FUNCTION;
    sdkParam: AType := TT_PARAMETER;
    sdkLocalVar, sdkGlobalVar, sdkThreadVar: AType := TT_VARIABLE;
    sdkConst: AType := TT_VARIABLE;
  else
    AType := TT_VARIABLE;
  end;
  AMods := ModBit(TM_DECLARATION);
  if ADecl.Kind = sdkConst then
    AMods := AMods or ModBit(TM_READONLY);
  if ADecl.IsStatic then
    AMods := AMods or ModBit(TM_STATIC);
  if ADecl.IsVirtual then
    AMods := AMods or ModBit(TM_ABSTRACT);
  if ADecl.DocComment <> '' then
    AMods := AMods or ModBit(TM_DOCUMENTATION);
  if ADecl.IsFromArtifactOnly then
    AMods := AMods or ModBit(TM_DEFAULTLIB);
end;

function IsBoundTokenRef(const ARef: TSemanticRef): Boolean;
begin
  Result := (ARef.TargetDeclKey <> '') and
    (ARef.Kind <> srkUnresolved) and (ARef.Kind <> srkAmbiguous);
end;

{ Maps a reference kind onto the legend when its target declaration is
  not in the snapshot (for example a dependency analysed under another
  context): calls read as functions, type uses as types, unit uses as
  namespaces, member uses as properties and plain reads/writes as
  variables. }
procedure RefKindFallback(AKind: TSemanticRefKind; out AType: Int;
  out AMods: Int32);
begin
  AMods := 0;
  case AKind of
    srkCall: AType := TT_FUNCTION;
    srkTypeRef: AType := TT_TYPE;
    srkUnitRef: AType := TT_NAMESPACE;
    srkMemberAccess: AType := TT_PROPERTY;
    srkWrite:
      begin
        AType := TT_VARIABLE;
        AMods := ModBit(TM_MODIFICATION);
      end;
  else
    AType := TT_VARIABLE;
  end;
end;

function TokensOverlap(const AStartA, AEndA, AStartB, AEndB: Int): Boolean;
begin
  Result := (AStartA < AEndB) and (AStartB < AEndA);
end;

procedure SortTokenEntries(AList: TList<TTokenEntry>);
var
  I, J: Int;
  Cur: TTokenEntry;
begin
  for I := 1 to AList.Count - 1 do
  begin
    Cur := AList[I];
    J := I - 1;
    while (J >= 0) and ((AList[J].StartOff > Cur.StartOff) or
      ((AList[J].StartOff = Cur.StartOff) and (AList[J].EndOff > Cur.EndOff))) do
    begin
      AList[J + 1] := AList[J];
      J := J - 1;
    end;
    AList[J + 1] := Cur;
  end;
end;

{ True when [AStart, AEnd) touches no span already collected: bound
  spans win and the lexical pass only fills the gaps. }
function IsCovered(AList: TList<TTokenEntry>; AStart, AEnd: Int): Boolean;
var
  I: Int;
begin
  for I := 0 to AList.Count - 1 do
  begin
    if TokensOverlap(AStart, AEnd, AList[I].StartOff, AList[I].EndOff) then
      Exit(True);
  end;
  Result := False;
end;

procedure AddBoundDecls(ASnapshot: TAnalysisSnapshot;
  AOwn: TFileSemanticFacts; AFileId: TFileId;
  AStartOff, AEndOff: Int; ACancel: TCancelToken; AOut: TList<TTokenEntry>);
var
  I: Int;
  Decl: TSemanticDecl;
  Entry: TTokenEntry;
  S, E: Int;
begin
  for I := 0 to AOwn.Decls.Count - 1 do
  begin
    if (ACancel <> nil) and ACancel.IsCancelled() then
      Exit;
    Decl := AOwn.Decls[I];
    if Decl.FileId <> AFileId then
      Continue;
    if not ByteSpanValid(Decl.NameSpan) or (Decl.NameSpan.EndOffset
      <= Decl.NameSpan.StartOffset) then
      Continue;
    S := Decl.NameSpan.StartOffset;
    E := Decl.NameSpan.EndOffset;
    if (AEndOff >= 0) and ((E <= AStartOff) or (S >= AEndOff)) then
      Continue;
    DeclTokenClass(Decl, Entry.TypeIdx, Entry.ModMask);
    if AEndOff >= 0 then
    begin
      if S < AStartOff then
        S := AStartOff;
      if E > AEndOff then
        E := AEndOff;
    end;
    Entry.StartOff := S;
    Entry.EndOff := E;
    AOut.Add(Entry);
  end;
end;

procedure AddBoundRefs(ASnapshot: TAnalysisSnapshot;
  AOwn: TFileSemanticFacts; AFileId: TFileId;
  AStartOff, AEndOff: Int; ACancel: TCancelToken; AOut: TList<TTokenEntry>);
var
  I: Int;
  Ref: TSemanticRef;
  Target: TSemanticDecl;
  Entry: TTokenEntry;
  S, E: Int;
  Key: string;
begin
  for I := 0 to AOwn.Refs.Count - 1 do
  begin
    if (ACancel <> nil) and ACancel.IsCancelled() then
      Exit;
    Ref := AOwn.Refs[I];
    if Ref.FileId <> AFileId then
      Continue;
    if not IsBoundTokenRef(Ref) then
      Continue;
    if not ByteSpanValid(Ref.Span) or (Ref.Span.EndOffset <= Ref.Span.StartOffset) then
      Continue;
    Key := Ref.TargetDeclKey;
    if Ref.ChosenOverloadKey <> '' then
      Key := Ref.ChosenOverloadKey;
    if (Key <> '') and ASnapshot.FindDeclByKey(Key, Target) then
    begin
      { The use reads as its declaration: overloads and shadowing stay
        distinct because the key already chose the binding. Writes add
        the modification modifier; declarations never leak the
        declaration bit onto uses. }
      DeclTokenClass(Target, Entry.TypeIdx, Entry.ModMask);
      Entry.ModMask := Entry.ModMask and not ModBit(TM_DECLARATION);
      Entry.ModMask := Entry.ModMask and not ModBit(TM_DOCUMENTATION);
      if Ref.Kind = srkWrite then
        Entry.ModMask := Entry.ModMask or ModBit(TM_MODIFICATION);
    end
    else
      RefKindFallback(Ref.Kind, Entry.TypeIdx, Entry.ModMask);
    S := Ref.Span.StartOffset;
    E := Ref.Span.EndOffset;
    if (AEndOff >= 0) and ((E <= AStartOff) or (S >= AEndOff)) then
      Continue;
    if AEndOff >= 0 then
    begin
      if S < AStartOff then
        S := AStartOff;
      if E > AEndOff then
        E := AEndOff;
    end;
    Entry.StartOff := S;
    Entry.EndOff := E;
    AOut.Add(Entry);
  end;
end;

function LexicalTokenType(AKind: TSyntaxTokenKind): Int;
begin
  case AKind of
    stkKeyword: Result := TT_KEYWORD;
    stkNumber: Result := TT_NUMBER;
    stkString: Result := TT_STRING;
    stkOperator: Result := TT_OPERATOR;
    stkPunctuation: Result := TT_OPERATOR;
    stkAsmBlock: Result := TT_MACRO;
    stkIdentifier: Result := TT_VARIABLE;
  else
    Result := -1;
  end;
end;

procedure AddLexicalTokens(ASyn: TFileSyntaxFacts; AFileId: TFileId;
  AStartOff, AEndOff: Int; ACancel: TCancelToken; AOut: TList<TTokenEntry>);
var
  I: Int;
  Entry: TTokenEntry;
  S, E: Int;
begin
  for I := 0 to ASyn.Tokens.Count - 1 do
  begin
    if (ACancel <> nil) and ACancel.IsCancelled() then
      Exit;
    Entry.TypeIdx := LexicalTokenType(ASyn.Tokens[I].Kind);
    if Entry.TypeIdx < 0 then
      Continue;
    S := ASyn.Tokens[I].Span.StartOffset;
    E := ASyn.Tokens[I].Span.EndOffset;
    if (E <= S) or IsCovered(AOut, S, E) then
      Continue;
    { Unresolved and ambiguous references left no bound span, so their
      identifier stream entries reach this fallback untouched. }
    if (AEndOff >= 0) and ((E <= AStartOff) or (S >= AEndOff)) then
      Continue;
    if AEndOff >= 0 then
    begin
      if S < AStartOff then
        S := AStartOff;
      if E > AEndOff then
        E := AEndOff;
    end;
    Entry.StartOff := S;
    Entry.EndOff := E;
    Entry.ModMask := 0;
    AOut.Add(Entry);
  end;
  { Comments, directives and inactive regions live in trivia. Inactive
    source reads as ordinary comments: the code is not compiled, but it
    is still visible text worth dimming rather than dropping. }
  for I := 0 to ASyn.Trivia.Count - 1 do
  begin
    if (ACancel <> nil) and ACancel.IsCancelled() then
      Exit;
    case ASyn.Trivia[I].Kind of
      strkComment, strkInactiveSource:
        Entry.TypeIdx := TT_COMMENT;
      strkDirective:
        Entry.TypeIdx := TT_MACRO;
    else
      Continue;
    end;
    S := ASyn.Trivia[I].Span.StartOffset;
    E := ASyn.Trivia[I].Span.EndOffset;
    if (E <= S) or IsCovered(AOut, S, E) then
      Continue;
    if (AEndOff >= 0) and ((E <= AStartOff) or (S >= AEndOff)) then
      Continue;
    if AEndOff >= 0 then
    begin
      if S < AStartOff then
        S := AStartOff;
      if E > AEndOff then
        E := AEndOff;
    end;
    Entry.StartOff := S;
    Entry.EndOff := E;
    Entry.ModMask := 0;
    AOut.Add(Entry);
  end;
end;

function CollectSemanticTokens(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AStartOff: Int; AEndOff: Int; ACancel: TCancelToken = nil): TList<TTokenEntry>;
var
  Syn: TFileSyntaxFacts;
  Own: TFileSemanticFacts;
begin
  Result := TList<TTokenEntry>.Create();
  if ASnapshot = nil then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  if (AEndOff >= 0) and (AEndOff <= AStartOff) then
    Exit;
  Own := ASnapshot.GetSemantics(AFileId, ACancel);
  if Own <> nil then
  begin
    AddBoundDecls(ASnapshot, Own, AFileId, AStartOff, AEndOff, ACancel, Result);
    AddBoundRefs(ASnapshot, Own, AFileId, AStartOff, AEndOff, ACancel, Result);
  end;
  Syn := ASnapshot.GetSyntax(AFileId, ACancel);
  if Syn <> nil then
    AddLexicalTokens(Syn, AFileId, AStartOff, AEndOff, ACancel, Result);
  SortTokenEntries(Result);
end;

function FindEffectiveIndex(AName: string; ANames: TStringList): Int;
var
  I: Int;
begin
  Result := -1;
  if ANames = nil then
    Exit;
  for I := 0 to ANames.Count - 1 do
  begin
    if ANames[I] = AName then
      Exit(I);
  end;
end;

procedure EmitLineToken(AData: TJSONArray; ALine, AChar, ALength, AType, AMods: Int;
  var APrevLine, APrevChar: Int; AFirst: Boolean);
begin
  if AFirst then
    AData.Add(Int64(ALine))
  else
    AData.Add(Int64(ALine - APrevLine));
  if (not AFirst) and (ALine = APrevLine) then
    AData.Add(Int64(AChar - APrevChar))
  else
    AData.Add(Int64(AChar));
  AData.Add(Int64(ALength));
  AData.Add(Int64(AType));
  AData.Add(Int64(AMods));
  APrevLine := ALine;
  APrevChar := AChar;
end;

function EncodeTokenData(ATokens: TList<TTokenEntry>; AIndex: TLineIndex;
  AEnc: TPositionEncoding; ATypeNames, AModNames: TStringList): TJSONArray;
var
  I, L, EffType, SrvBit, EffBit, EffMods: Int;
  S, E, SegStart, SegEnd, WEnd: Int;
  StartPos, EndPos: TLspPosition;
  LineInfo: TLineInfo;
  PrevLine, PrevChar: Int;
  First: Boolean;
begin
  Result := TJSONArray.Create();
  if (ATokens = nil) or (AIndex = nil) then
    Exit;
  PrevLine := 0;
  PrevChar := 0;
  First := True;
  for I := 0 to ATokens.Count - 1 do
  begin
    EffType := FindEffectiveIndex(TokenTypeName(ATokens[I].TypeIdx), ATypeNames);
    if EffType < 0 then
      Continue;
    EffMods := 0;
    for SrvBit := 0 to TM_COUNT - 1 do
    begin
      if (ATokens[I].ModMask and ModBit(SrvBit)) = 0 then
        Continue;
      EffBit := FindEffectiveIndex(TokenModifierName(SrvBit), AModNames);
      if EffBit >= 0 then
        EffMods := EffMods or (Int(1) shl EffBit);
    end;
    { Split multi-line spans so every emitted token sits on one line. }
    S := ATokens[I].StartOff;
    E := ATokens[I].EndOff;
    if E <= S then
      Continue;
    StartPos := AIndex.OffsetToPosition(S, AEnc);
    L := StartPos.Line;
    while (L < AIndex.LineCount()) and (S < E) do
    begin
      if not AIndex.GetLine(L, LineInfo) then
        Break;
      SegStart := S;
      if SegStart < LineInfo.StartOffset then
        SegStart := LineInfo.StartOffset;
      WEnd := E;
      if WEnd > LineInfo.ContentEndOffset then
        WEnd := LineInfo.ContentEndOffset;
      SegEnd := WEnd;
      if SegEnd > SegStart then
      begin
        StartPos := AIndex.OffsetToPosition(SegStart, AEnc);
        EndPos := AIndex.OffsetToPosition(SegEnd, AEnc);
        EmitLineToken(Result, L, StartPos.Character,
          EndPos.Character - StartPos.Character,
          EffType, EffMods, PrevLine, PrevChar, First);
        First := False;
      end;
      if WEnd >= E then
        Break;
      { The token runs past this line: continue after the line ending. }
      if LineInfo.LineEndLen <= 0 then
        Break;
      S := LineInfo.ContentEndOffset + LineInfo.LineEndLen;
      L := L + 1;
    end;
  end;
end;

procedure EffectiveLegend(AClientCaps: TClientCapabilities;
  ATypes, AMods: TStringList);
var
  I: Int;
begin
  if ATypes <> nil then
  begin
    ATypes.Clear();
    if (AClientCaps = nil) or (AClientCaps.SemanticTokenTypes.Count = 0) then
    begin
      for I := 0 to TT_COUNT - 1 do
        ATypes.Add(TokenTypeName(I));
    end
    else
    begin
      for I := 0 to TT_COUNT - 1 do
      begin
        if AClientCaps.SemanticTokenTypes.IndexOf(TokenTypeName(I)) >= 0 then
          ATypes.Add(TokenTypeName(I));
      end;
    end;
  end;
  if AMods <> nil then
  begin
    AMods.Clear();
    if (AClientCaps = nil) or (AClientCaps.SemanticTokenModifiers.Count = 0) then
    begin
      for I := 0 to TM_COUNT - 1 do
        AMods.Add(TokenModifierName(I));
    end
    else
    begin
      for I := 0 to TM_COUNT - 1 do
      begin
        if AClientCaps.SemanticTokenModifiers.IndexOf(TokenModifierName(I)) >= 0 then
          AMods.Add(TokenModifierName(I));
      end;
    end;
  end;
end;

{ TTokensHandler }

constructor TTokensHandler.Create(AServer: TLspServer);
begin
  inherited Create();
  FServer := AServer;
  FSnapshot := nil;
  FRetained := TDictionary<string, TJSONArray>.Create();
  FRetainOrder := TStringList.Create();
  FMaxRetained := TOKENS_DEFAULT_RETAINED;
  FNextId := 1;
end;

destructor TTokensHandler.Destroy;
var
  Arr: TJSONArray;
begin
  for Arr in FRetained.Values() do
    Arr.Free();
  FRetained.Free();
  FRetainOrder.Free();
  inherited Destroy();
end;

function TTokensHandler.SnapshotFileIdForUri(const AUri: string): TFileId;
var
  Ids: TList<TFileId>;
  I: Int;
begin
  Result := 0;
  if FSnapshot = nil then
    Exit;
  { The handler bridges the server document store and the pinned
    analysis snapshot by URI so the two stores never need shared
    file IDs. Syntax facts cover every open file, including ones the
    resolver has not analysed yet. }
  Ids := FSnapshot.GetAllFileIds();
  try
    for I := 0 to Ids.Count - 1 do
    begin
      if FSnapshot.GetFileUri(Ids[I]) = AUri then
        Exit(Ids[I]);
    end;
  finally
    Ids.Free();
  end;
end;

function TTokensHandler.NewResultId: string;
begin
  Result := 'tok-' + IntToStr(FNextId);
  FNextId := FNextId + 1;
end;

procedure TTokensHandler.RetainResult(const AResultId: string; AData: TJSONArray);
var
  Copy: TJSONArray;
  Old: string;
  I, Dup: Int;
begin
  if FRetained.ContainsKey(AResultId) then
  begin
    FRetained[AResultId].Free();
    FRetained.Remove(AResultId);
    Dup := FRetainOrder.IndexOf(AResultId);
    if Dup >= 0 then
      FRetainOrder.Delete(Dup);
  end;
  Copy := TJSONArray.Create();
  if AData <> nil then
  begin
    for I := 0 to AData.Count - 1 do
      Copy.Add(AData.Items[I].AsInt64);
  end;
  FRetained.Add(AResultId, Copy);
  FRetainOrder.Add(AResultId);
  while FRetainOrder.Count > FMaxRetained do
  begin
    Old := FRetainOrder[0];
    FRetainOrder.Delete(0);
    if FRetained.ContainsKey(Old) then
    begin
      FRetained[Old].Free();
      FRetained.Remove(Old);
    end;
  end;
end;

function TTokensHandler.IsRetained(const AResultId: string): Boolean;
begin
  Result := FRetained.ContainsKey(AResultId);
end;

function TTokensHandler.RetainedCount: Int;
begin
  Result := FRetained.Count;
end;

function TTokensHandler.BuildFullResult(AFileId: TFileId; AStartOff, AEndOff: Int;
  out AResultId: string): TJSONObject;
var
  Toks: TList<TTokenEntry>;
  Idx: TLineIndex;
  Types, Mods: TStringList;
  Enc: TPositionEncoding;
  Data: TJSONArray;
begin
  AResultId := NewResultId();
  Data := nil;
  if (FServer <> nil) and (FSnapshot <> nil) then
  begin
    Enc := FServer.ClientCaps.PositionEncoding;
    Types := TStringList.Create();
    Mods := TStringList.Create();
    try
      EffectiveLegend(FServer.ClientCaps, Types, Mods);
      Toks := CollectSemanticTokens(FSnapshot, AFileId, AStartOff, AEndOff);
      try
        Idx := FSnapshot.GetLineIndex(AFileId);
        Data := EncodeTokenData(Toks, Idx, Enc, Types, Mods);
      finally
        Toks.Free();
      end;
    finally
      Mods.Free();
      Types.Free();
    end;
  end;
  if Data = nil then
    Data := TJSONArray.Create();
  Result := TJSONObject.Create();
  Result.Add('resultId', AResultId);
  Result.Add('data', Data);
  RetainResult(AResultId, Data);
end;

procedure TTokensHandler.PopulateServerCapabilities(
  const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
var
  ProviderObj, LegendObj, FullObj: TJSONObject;
  TypeArr, ModArr: TJSONArray;
  Types, Mods: TStringList;
  I: Int;
begin
  { The legend is the server legend intersected with the client token
    types and modifiers, in server order; an empty client list means
    full support. Range and full/delta answers are always served. }
  ProviderObj := TJSONObject.Create();
  LegendObj := TJSONObject.Create();
  TypeArr := TJSONArray.Create();
  ModArr := TJSONArray.Create();
  Types := TStringList.Create();
  Mods := TStringList.Create();
  try
    EffectiveLegend(AClientCaps, Types, Mods);
    for I := 0 to Types.Count - 1 do
      TypeArr.Add(Types[I]);
    for I := 0 to Mods.Count - 1 do
      ModArr.Add(Mods[I]);
    LegendObj.Add('tokenTypes', TypeArr);
    LegendObj.Add('tokenModifiers', ModArr);
    ProviderObj.Add('legend', LegendObj);
  finally
    Mods.Free();
    Types.Free();
  end;
  ProviderObj.Add('range', True);
  FullObj := TJSONObject.Create();
  FullObj.Add('delta', True);
  ProviderObj.Add('full', FullObj);
  ACapsObj.Add('semanticTokensProvider', ProviderObj);
end;

function TTokensHandler.HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
var
  IsFull, IsRange, IsDelta: Boolean;
  Uri: string;
  PrevId: string;
  TextDoc, RangeNode, StartNode, EndNode: TJSONData;
  UriNode, LineNode, CharNode, PrevNode: TJSONData;
  ServerFileId, SnapFileId: TFileId;
  Doc: TDocumentRecord;
  Enc: TPositionEncoding;
  StartPos, EndPos: TLspPosition;
  ByteSpan: TByteSpan;
  ResultId: string;
  FullObj: TJSONObject;
  PrevData, CurData, PrevCopy: TJSONArray;
  EditsArr, EditData: TJSONArray;
  EditObj: TJSONObject;
  Prefix, Suffix, I: Int;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  Result := False;
  IsFull := AMethod = 'textDocument/semanticTokens/full';
  IsRange := AMethod = 'textDocument/semanticTokens/range';
  IsDelta := AMethod = 'textDocument/semanticTokens/full/delta';
  if not (IsFull or IsRange or IsDelta) then
    Exit;
  Result := True;
  AErrCode := 0;
  AErrMsg := '';

  Uri := '';
  PrevId := '';
  if (AParams <> nil) and (AParams.JSONType = jtObject) then
  begin
    TextDoc := AParams.FindPath('textDocument');
    if (TextDoc <> nil) and (TextDoc.JSONType = jtObject) then
    begin
      UriNode := TextDoc.FindPath('uri');
      if (UriNode <> nil) and (UriNode.JSONType = jtString) then
        Uri := UriNode.AsString;
    end;
    if IsDelta then
    begin
      PrevNode := AParams.FindPath('previousResultId');
      if (PrevNode <> nil) and (PrevNode.JSONType = jtString) then
        PrevId := PrevNode.AsString;
    end;
  end;

  { Cancellation is reported by the dispatcher; without a server, a
    snapshot or a URI there are no facts to read, so answer with an
    empty full-shaped result that still carries a retained id. }
  if (FServer = nil) or (FSnapshot = nil) or (Uri = '') then
  begin
    AResult := BuildFullResult(0, 0, -1, ResultId);
    Exit;
  end;
  if (ACancel <> nil) and ACancel.IsCancelled() then
  begin
    AResult := BuildFullResult(0, 0, -1, ResultId);
    Exit;
  end;
  ServerFileId := FServer.Documents.FindByUri(Uri);
  if ServerFileId <= 0 then
  begin
    AResult := BuildFullResult(0, 0, -1, ResultId);
    Exit;
  end;
  Doc := FServer.Documents.GetDocument(ServerFileId);
  if (Doc = nil) or (Doc.SyncBroken) then
  begin
    AResult := BuildFullResult(0, 0, -1, ResultId);
    Exit;
  end;
  SnapFileId := SnapshotFileIdForUri(Uri);
  if SnapFileId <= 0 then
  begin
    AResult := BuildFullResult(0, 0, -1, ResultId);
    Exit;
  end;
  Enc := FServer.ClientCaps.PositionEncoding;

  if IsRange then
  begin
    StartPos := MakeLspPosition(0, 0);
    EndPos := MakeLspPosition(0, 0);
    if (AParams <> nil) and (AParams.JSONType = jtObject) then
    begin
      RangeNode := AParams.FindPath('range');
      if (RangeNode <> nil) and (RangeNode.JSONType = jtObject) then
      begin
        StartNode := RangeNode.FindPath('start');
        EndNode := RangeNode.FindPath('end');
        if (StartNode <> nil) and (StartNode.JSONType = jtObject) then
        begin
          LineNode := StartNode.FindPath('line');
          CharNode := StartNode.FindPath('character');
          if (LineNode <> nil) and (LineNode.JSONType = jtNumber) then
            StartPos.Line := Int(LineNode.AsInt64);
          if (CharNode <> nil) and (CharNode.JSONType = jtNumber) then
            StartPos.Character := Int(CharNode.AsInt64);
        end;
        if (EndNode <> nil) and (EndNode.JSONType = jtObject) then
        begin
          LineNode := EndNode.FindPath('line');
          CharNode := EndNode.FindPath('character');
          if (LineNode <> nil) and (LineNode.JSONType = jtNumber) then
            EndPos.Line := Int(LineNode.AsInt64);
          if (CharNode <> nil) and (CharNode.JSONType = jtNumber) then
            EndPos.Character := Int(CharNode.AsInt64);
        end;
      end;
    end;
    if not Doc.LineIndex.RangeToByteSpan(MakeLspRange(StartPos, EndPos), Enc, ByteSpan) then
    begin
      AResult := BuildFullResult(0, 0, -1, ResultId);
      Exit;
    end;
    AResult := BuildFullResult(SnapFileId, ByteSpan.StartOffset, ByteSpan.EndOffset, ResultId);
    Exit;
  end;

  if IsDelta then
  begin
    { Copy the previous answer first: building the fresh full retains a
      new id, which may evict the previous id at capacity. }
    PrevCopy := nil;
    if (PrevId <> '') and FRetained.ContainsKey(PrevId) then
    begin
      PrevData := FRetained[PrevId];
      PrevCopy := TJSONArray.Create();
      for I := 0 to PrevData.Count - 1 do
        PrevCopy.Add(PrevData.Items[I].AsInt64);
    end;
    FullObj := TJSONObject(BuildFullResult(SnapFileId, 0, -1, ResultId));
    try
      CurData := TJSONArray(FullObj.FindPath('data'));
      if (PrevCopy <> nil) and (CurData <> nil) then
      begin
        { The previous answer is still retained: emit one splice edit.
          Identical data yields an empty edit list under a fresh id. }
        PrevData := PrevCopy;
        Prefix := 0;
        while (Prefix < PrevData.Count) and (Prefix < CurData.Count) and
          (PrevData.Items[Prefix].AsInt64 = CurData.Items[Prefix].AsInt64) do
          Prefix := Prefix + 1;
        Suffix := 0;
        while (Suffix < PrevData.Count - Prefix) and (Suffix < CurData.Count - Prefix) and
          (PrevData.Items[PrevData.Count - 1 - Suffix].AsInt64 =
           CurData.Items[CurData.Count - 1 - Suffix].AsInt64) do
          Suffix := Suffix + 1;
        AResult := TJSONObject.Create();
        TJSONObject(AResult).Add('resultId', ResultId);
        EditsArr := TJSONArray.Create();
        TJSONObject(AResult).Add('edits', EditsArr);
        EditObj := TJSONObject.Create();
        EditObj.Add('start', Int64(Prefix));
        EditObj.Add('deleteCount', Int64(PrevData.Count - Prefix - Suffix));
        EditData := TJSONArray.Create();
        for I := Prefix to CurData.Count - 1 - Suffix do
          EditData.Add(CurData.Items[I].AsInt64);
        EditObj.Add('data', EditData);
        EditsArr.Add(EditObj);
        RetainResult(ResultId, CurData);
      end
      else
      begin
        { Unknown or evicted id: fall back to a full response. The
          freshly built object already carries its retained id. }
        AResult := FullObj;
        FullObj := nil;
      end;
    finally
      if FullObj <> nil then
        FullObj.Free();
      if PrevCopy <> nil then
        PrevCopy.Free();
    end;
    Exit;
  end;

  AResult := BuildFullResult(SnapFileId, 0, -1, ResultId);
end;

procedure TTokensHandler.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
begin
  { Tokens are computed on demand from the pinned snapshot; no cached
    per-file state is retained here, so overlay edits need no eager
    work. A fresh snapshot from the host picks up the new facts. }
end;

procedure TTokensHandler.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
end;

procedure TTokensHandler.OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
begin
end;

end.