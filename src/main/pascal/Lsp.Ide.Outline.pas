{
  blaise-lsp - Syntax-only document outline (card S1).

  Builds LSP document symbols from the token stream alone, with no
  dependency on the resolver, semantic facts or compiler object lifetimes.
  A best-effort recovery parser keeps later declarations visible when an
  earlier one is missing a terminator, so an open buffer yields an outline
  before (and while) analysis completes.

  The wire adapter (TOutlineHandler) negotiates hierarchical DocumentSymbol
  results against flat SymbolInformation results from the client
  capabilities already parsed by Lsp.Server.
}
unit Lsp.Ide.Outline;

interface

uses
  SysUtils, Classes, Generics.Collections, Streams,
  Json.Types, Json.Parser,
  uPasTokeniser,
  Lsp.Types, Lsp.Text, Lsp.Server;

const
  { LSP 3.17 SymbolKind values used by the outline encoder. }
  LSK_FILE         = 1;
  LSK_MODULE       = 2;
  LSK_NAMESPACE    = 3;
  LSK_PACKAGE      = 4;
  LSK_CLASS        = 5;
  LSK_METHOD       = 6;
  LSK_PROPERTY     = 7;
  LSK_FIELD        = 8;
  LSK_CONSTRUCTOR  = 9;
  LSK_ENUM         = 10;
  LSK_INTERFACE    = 11;
  LSK_FUNCTION     = 12;
  LSK_VARIABLE     = 13;
  LSK_CONSTANT     = 14;
  LSK_STRING       = 15;
  LSK_NUMBER       = 16;
  LSK_BOOLEAN      = 17;
  LSK_ARRAY        = 18;
  LSK_OBJECT       = 19;
  LSK_KEY          = 20;
  LSK_NULL         = 21;
  LSK_ENUMMEMBER   = 22;
  LSK_STRUCT       = 23;
  LSK_EVENT        = 24;
  LSK_OPERATOR     = 25;
  LSK_TYPEPARAM    = 26;

  { Maximum nesting depth for routines nested inside routine bodies. }
  OUTLINE_MAX_ROUTINE_DEPTH = 6;

  { Maximum characters kept in a node Detail header slice. }
  OUTLINE_MAX_DETAIL = 120;

type
  { One syntax-only outline entry. Span is the enclosing range, NameSpan
    the identifier range used as the LSP selectionRange. }
  TOutlineNode = class
  public
    Name:      string;
    Detail:    string;
    OwnerName: string;
    Kind:      Int32;
    Span:      TByteSpan;
    NameSpan:  TByteSpan;
    NameLine:  Int; { 1-based source line of the name token }
    Children:  TList<TOutlineNode>;
    constructor Create(const AName: string; AKind: Int32);
    destructor Destroy; override;
    function FindChild(const AName: string): TOutlineNode;
  end;

  { Whole-file outline. When the buffer has a unit/program/library/package
    header, Roots holds exactly one module node; otherwise Roots holds the
    top-level declarations directly. }
  TOutlineDocument = class
  public
    ModuleName: string;
    ModuleKind: Int32;
    HasModule:  Boolean;
    Roots:      TList<TOutlineNode>;
    constructor Create;
    destructor Destroy; override;
    { Appends every node name depth-first into AList (caller owns AList). }
    procedure CollectNames(AList: TStringList);
  end;

{ Builds a syntax-only outline from raw buffer text. Touches nothing but
  the tokenizer: safe to call while the resolver is blocked or absent. }
function BuildOutline(AFileId: TFileId; const AText: string): TOutlineDocument;

{ Encodes ADoc as LSP DocumentSymbol objects (hierarchical). Caller owns
  the returned array. AIndex converts byte spans with AEnc. }
function EncodeOutlineHierarchical(ADoc: TOutlineDocument; AIndex: TLineIndex;
  AEnc: TPositionEncoding): TJSONArray;

{ Encodes ADoc as LSP SymbolInformation objects (flat fallback).
  ContainerName carries the lexical owner for nested entries. }
function EncodeOutlineFlat(ADoc: TOutlineDocument; AIndex: TLineIndex;
  const AUri: string; AEnc: TPositionEncoding): TJSONArray;

type
  { Wire adapter: advertises documentSymbolProvider and answers
    textDocument/documentSymbol from the open-buffer overlay text. }
  TOutlineHandler = class(ILspRequestHandler)
  private
    [Weak] FServer: TLspServer;
  public
    constructor Create(AServer: TLspServer);
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
  end;

implementation

function MinInt(A, B: Int): Int;
begin
  if A < B then
    Result := A
  else
    Result := B;
end;

function MaxInt(A, B: Int): Int;
begin
  if A > B then
    Result := A
  else
    Result := B;
end;

{ Collapses runs of whitespace (including line breaks) to single spaces
  and truncates to OUTLINE_MAX_DETAIL characters. }
function HeaderDetail(const AText: string; AStart, AEnd: Int): string;
var
  I, TextLen: Int;
  Ch: string;
  LastWasSpace: Boolean;
begin
  Result := '';
  TextLen := Length(AText);
  if AStart < 0 then
    AStart := 0;
  if AEnd > TextLen then
    AEnd := TextLen;
  LastWasSpace := True;
  for I := AStart to AEnd - 1 do
  begin
    Ch := Copy(AText, I, 1);
    if (Ch = ' ') or (Ch = #9) or (Ch = #10) or (Ch = #13) then
    begin
      if not LastWasSpace then
        Result := Result + ' ';
      LastWasSpace := True;
    end
    else
    begin
      Result := Result + Ch;
      LastWasSpace := False;
    end;
    if Length(Result) >= OUTLINE_MAX_DETAIL then
      Break;
  end;
  { Trim one trailing space left by the collapse. }
  if (Length(Result) > 0) and (Copy(Result, Length(Result) - 1, 1) = ' ') then
    Result := Copy(Result, 0, Length(Result) - 1);
end;

{ TOutlineNode }

constructor TOutlineNode.Create(const AName: string; AKind: Int32);
begin
  inherited Create();
  Name := AName;
  Detail := '';
  OwnerName := '';
  Kind := AKind;
  Span := MakeByteSpan(0, 0);
  NameSpan := MakeByteSpan(0, 0);
  NameLine := 0;
  Children := TList<TOutlineNode>.Create();
end;

destructor TOutlineNode.Destroy;
var
  I: Int;
begin
  for I := 0 to Children.Count - 1 do
    Children[I].Free();
  Children.Free();
  inherited Destroy();
end;

function TOutlineNode.FindChild(const AName: string): TOutlineNode;
var
  I: Int;
begin
  Result := nil;
  for I := 0 to Children.Count - 1 do
  begin
    if Children[I].Name = AName then
      Exit(Children[I]);
  end;
end;

{ TOutlineDocument }

constructor TOutlineDocument.Create;
begin
  inherited Create();
  ModuleName := '';
  ModuleKind := LSK_MODULE;
  HasModule := False;
  Roots := TList<TOutlineNode>.Create();
end;

destructor TOutlineDocument.Destroy;
var
  I: Int;
begin
  for I := 0 to Roots.Count - 1 do
    Roots[I].Free();
  Roots.Free();
  inherited Destroy();
end;

procedure TOutlineDocument.CollectNames(AList: TStringList);

  procedure Walk(ANode: TOutlineNode);
  var
    K: Int;
  begin
    AList.Add(ANode.Name);
    for K := 0 to ANode.Children.Count - 1 do
      Walk(ANode.Children[K]);
  end;

var
  I: Int;
begin
  for I := 0 to Roots.Count - 1 do
    Walk(Roots[I]);
end;

{ ------------------------------------------------------------------ }
{ Recovery parser: significant-token cursor over the tokenizer stream }
{ ------------------------------------------------------------------ }

type
  TSigToken = record
    Kind:  TFpgPasTokenKind;
    Text:  string;
    Upper: string;
    Start: Int; { 0-based half-open byte offsets }
    TokEnd: Int;
    Line:  Int; { 1-based }
  end;

  TOutlineBuilder = class
  private
    FFileId: TFileId;
    FText:   string;
    FTokens: array of TSigToken;
    FCount:  Int;
    FPos:    Int;
    function AtEnd(): Boolean;
    function Cur: TSigToken;
    procedure Advance;
    function IsKw(APos: Int; const AWord: string): Boolean;
    function IsKwAny(APos: Int; const AWords: array of string): Boolean;
    { Matches a word regardless of token class: visibility sections arrive
      as identifiers because the tokenizer only knows real keywords
      (PRIVATE/PUBLIC/STRICT are not among them). }
    function IsWord(APos: Int; const AWord: string): Boolean;
    function IsWordAny(APos: Int; const AWords: array of string): Boolean;
    function IsIdent(APos: Int): Boolean;
    function IsSym(APos: Int; const ASym: string): Boolean;
    function StartsDeclaration(APos: Int): Boolean;
    function StartsRoutine(APos: Int): Boolean;
    { Skips to a ';' at nesting depth 0 and consumes it. Stops (without
      consuming) at EOF or, when ARecover, at a declaration starter so a
      missing terminator cannot swallow the following declaration. }
    function SkipToSemi(ARecover: Boolean): Boolean;
    procedure SkipBalanced(const AOpen, AClose: string);
    procedure SkipBody;
    function ParseRoutine(const AOwner: string; AParent: TList<TOutlineNode>; ADepth: Int): Boolean;
    procedure ParseTypeSection(AParent: TList<TOutlineNode>; const AOwner: string);
    function ParseTypeDecl(AParent: TList<TOutlineNode>; const AOwner: string): Boolean;
    procedure ParseCompositeMembers(AParent: TList<TOutlineNode>; const ATypeName: string; AKind: Int32; ANameStart: Int);
    procedure ParseConstSection(AParent: TList<TOutlineNode>; const AOwner: string; AIsResourceString: Boolean);
    procedure ParseVarSection(AParent: TList<TOutlineNode>; const AOwner: string);
    procedure ParsePropertyDecl(AParent: TList<TOutlineNode>; const AOwner: string);
    procedure ParseUses;
    procedure ParseModuleHeader(ADoc: TOutlineDocument; out AModuleNode: TOutlineNode);
  public
    constructor Create(AFileId: TFileId; const AText: string);
    function Build: TOutlineDocument;
  end;

constructor TOutlineBuilder.Create(AFileId: TFileId; const AText: string);
var
  Tokenizer: TFpgPascalTokeniser;
  Tok: TFpgPasToken;
  Entry: TSigToken;
begin
  inherited Create();
  FFileId := AFileId;
  FText := AText;
  FCount := 0;
  FPos := 0;
  SetLength(FTokens, 0);
  Tokenizer := TFpgPascalTokeniser.Create();
  try
    Tokenizer.SetSource(AText);
    while True do
    begin
      Tok := Tokenizer.NextToken();
      if Tok.Kind = fptkEOF then
        Break;
      { Comments, directives and inactive-source markers carry no outline
        structure; whitespace and line endings only separate tokens. }
      if (Tok.Kind = fptkWhitespace) or (Tok.Kind = fptkLineEnding) or
         (Tok.Kind = fptkComment) or (Tok.Kind = fptkDirective) then
        Continue;
      Entry.Kind := Tok.Kind;
      Entry.Text := Tokenizer.TokenText();
      Entry.Upper := UpperCase(Entry.Text);
      Entry.Start := Tok.ByteStart;
      Entry.TokEnd := Tok.ByteEnd;
      Entry.Line := Tok.Line;
      SetLength(FTokens, FCount + 1);
      FTokens[FCount] := Entry;
      Inc(FCount);
    end;
  finally
    Tokenizer.Free();
  end;
end;

function TOutlineBuilder.AtEnd: Boolean;
begin
  Result := FPos >= FCount;
end;

function TOutlineBuilder.Cur: TSigToken;
begin
  if FPos < FCount then
    Result := FTokens[FPos]
  else
  begin
    Result.Kind := fptkEOF;
    Result.Text := '';
    Result.Upper := '';
    Result.Start := Length(FText);
    Result.TokEnd := Length(FText);
    Result.Line := 1;
  end;
end;

procedure TOutlineBuilder.Advance;
begin
  if FPos < FCount then
    Inc(FPos);
end;

function TOutlineBuilder.IsKw(APos: Int; const AWord: string): Boolean;
begin
  Result := (APos < FCount) and (FTokens[APos].Kind = fptkKeyword) and
    (FTokens[APos].Upper = AWord);
end;

function TOutlineBuilder.IsKwAny(APos: Int; const AWords: array of string): Boolean;
var
  W: Int;
begin
  Result := False;
  if (APos >= FCount) or (FTokens[APos].Kind <> fptkKeyword) then
    Exit;
  for W := 0 to Length(AWords) - 1 do
  begin
    if FTokens[APos].Upper = AWords[W] then
      Exit(True);
  end;
end;

function TOutlineBuilder.IsIdent(APos: Int): Boolean;
begin
  Result := (APos < FCount) and (FTokens[APos].Kind = fptkIdentifier);
end;

function TOutlineBuilder.IsWord(APos: Int; const AWord: string): Boolean;
begin
  Result := (APos < FCount) and
    ((FTokens[APos].Kind = fptkKeyword) or (FTokens[APos].Kind = fptkIdentifier)) and
    (FTokens[APos].Upper = AWord);
end;

function TOutlineBuilder.IsWordAny(APos: Int; const AWords: array of string): Boolean;
var
  W: Int;
begin
  Result := False;
  if (APos >= FCount) or
     ((FTokens[APos].Kind <> fptkKeyword) and (FTokens[APos].Kind <> fptkIdentifier)) then
    Exit;
  for W := 0 to Length(AWords) - 1 do
  begin
    if FTokens[APos].Upper = AWords[W] then
      Exit(True);
  end;
end;

function TOutlineBuilder.IsSym(APos: Int; const ASym: string): Boolean;
begin
  Result := (APos < FCount) and (FTokens[APos].Kind = fptkSymbol) and
    (FTokens[APos].Text = ASym);
end;

function TOutlineBuilder.StartsRoutine(APos: Int): Boolean;
begin
  Result := IsKwAny(APos, ['PROCEDURE', 'FUNCTION', 'CONSTRUCTOR', 'DESTRUCTOR', 'OPERATOR']);
end;

function TOutlineBuilder.StartsDeclaration(APos: Int): Boolean;
begin
  { Any token that can open a new declaration at the current level: the
    recovery sync set. Missing terminators stop here. }
  if StartsRoutine(APos) then
    Exit(True);
  if IsKwAny(APos, ['TYPE', 'CONST', 'VAR', 'THREADVAR', 'RESOURCESTRING',
    'USES', 'LABEL', 'EXPORTS',
    'INTERFACE', 'IMPLEMENTATION', 'INITIALIZATION', 'FINALIZATION',
    'BEGIN', 'END', 'PROPERTY']) then
    Exit(True);
  Result := False;
end;

function TOutlineBuilder.SkipToSemi(ARecover: Boolean): Boolean;
var
  ParenDepth, BracketDepth: Int;
begin
  Result := False;
  ParenDepth := 0;
  BracketDepth := 0;
  while FPos < FCount do
  begin
    if (ParenDepth = 0) and (BracketDepth = 0) then
    begin
      if IsSym(FPos, ';') then
      begin
        Advance();
        Exit(True);
      end;
      if ARecover and StartsDeclaration(FPos) then
        Exit(False);
    end;
    if IsSym(FPos, '(') then
      Inc(ParenDepth)
    else if IsSym(FPos, ')') and (ParenDepth > 0) then
      Dec(ParenDepth)
    else if IsSym(FPos, '[') then
      Inc(BracketDepth)
    else if IsSym(FPos, ']') and (BracketDepth > 0) then
      Dec(BracketDepth);
    Advance();
  end;
  Result := False;
end;

procedure TOutlineBuilder.SkipBalanced(const AOpen, AClose: string);
var
  Depth: Int;
begin
  if not IsSym(FPos, AOpen) then
    Exit;
  Depth := 0;
  while FPos < FCount do
  begin
    if IsSym(FPos, AOpen) then
      Inc(Depth)
    else if IsSym(FPos, AClose) then
    begin
      Dec(Depth);
      if Depth <= 0 then
      begin
        Advance();
        Break;
      end;
    end;
    Advance();
  end;
end;

{ Consumes a routine body starting at BEGIN/ASM: BEGIN/TRY/CASE/REPEAT/ASM
  open a level, END/UNTIL close one. Stops after the level-0 END (plus an
  optional ';') or at EOF. }
procedure TOutlineBuilder.SkipBody;
var
  Depth: Int;
begin
  Depth := 0;
  while FPos < FCount do
  begin
    if IsKwAny(FPos, ['BEGIN', 'TRY', 'CASE', 'REPEAT', 'ASM']) then
    begin
      Inc(Depth);
      Advance();
    end
    else if IsKw(FPos, 'END') then
    begin
      Dec(Depth);
      Advance();
      if Depth <= 0 then
      begin
        if IsSym(FPos, ';') then
          Advance();
        Break;
      end;
    end
    else if IsKw(FPos, 'UNTIL') then
    begin
      Dec(Depth);
      Advance();
      if Depth <= 0 then
      begin
        if IsSym(FPos, ';') then
          Advance();
        Break;
      end;
    end
    else
      Advance();
  end;
end;

procedure TOutlineBuilder.ParseUses;
begin
  { Current token is USES: unit names (with optional IN 'file' suffixes)
    carry no outline entries. Unit names cannot be keywords, so a strict
    skip to ';' is safe here. }
  Advance();
  SkipToSemi(False);
end;

procedure TOutlineBuilder.ParseModuleHeader(ADoc: TOutlineDocument; out AModuleNode: TOutlineNode);
var
  HeadUpper, Name: string;
  NameStart, NameEnd, NameLine: Int;
begin
  AModuleNode := nil;
  if AtEnd() then
    Exit;
  HeadUpper := '';
  if Cur().Kind = fptkKeyword then
    HeadUpper := Cur().Upper;
  if (HeadUpper <> 'UNIT') and (HeadUpper <> 'PROGRAM') and (HeadUpper <> 'LIBRARY') and
     (HeadUpper <> 'PACKAGE') then
    Exit;
  Advance();
  Name := '';
  NameStart := 0;
  NameEnd := 0;
  NameLine := 1;
  if IsIdent(FPos) then
  begin
    Name := Cur().Text;
    NameStart := Cur().Start;
    NameEnd := Cur().TokEnd;
    NameLine := Cur().Line;
    Advance();
    while IsSym(FPos, '.') do
    begin
      Advance();
      if IsIdent(FPos) then
      begin
        Name := Name + '.' + Cur().Text;
        NameEnd := Cur().TokEnd;
        Advance();
      end
      else
        Break;
    end;
  end;
  if IsSym(FPos, ';') then
    Advance();
  AModuleNode := TOutlineNode.Create(Name, LSK_MODULE);
  AModuleNode.Detail := LowerCase(HeadUpper) + ' ' + Name;
  AModuleNode.Span := MakeByteSpan(0, Length(FText));
  AModuleNode.NameSpan := MakeByteSpan(NameStart, NameEnd);
  AModuleNode.NameLine := NameLine;
  ADoc.ModuleName := Name;
  ADoc.ModuleKind := LSK_MODULE;
  ADoc.HasModule := True;
end;

function TOutlineBuilder.ParseRoutine(const AOwner: string; AParent: TList<TOutlineNode>; ADepth: Int): Boolean;
var
  KwUpper, OwnerName, Name: string;
  Kind: Int32;
  KwStart, NameStart, NameEnd, NameLine, HeaderEnd, TrailerPasses: Int;
  SavePos, NestedIdx: Int;
  HasBody: Boolean;
  TempChildren: TList<TOutlineNode>;
  Node: TOutlineNode;
  InComposite: Boolean;
begin
  Result := False;
  if not StartsRoutine(FPos) then
    Exit;
  KwUpper := FTokens[FPos].Upper;
  KwStart := FTokens[FPos].Start;
  InComposite := AOwner <> '';
  if KwUpper = 'CONSTRUCTOR' then
    Kind := LSK_CONSTRUCTOR
  else if KwUpper = 'OPERATOR' then
    Kind := LSK_OPERATOR
  else if KwUpper = 'DESTRUCTOR' then
    Kind := LSK_METHOD
  else if InComposite then
    Kind := LSK_METHOD
  else
    Kind := LSK_FUNCTION;
  Advance();

  { Routine name: dotted Owner.Name, or a symbol for operators. }
  OwnerName := AOwner;
  Name := '';
  NameStart := KwStart;
  NameEnd := KwStart;
  NameLine := Cur().Line;
  if KwUpper = 'OPERATOR' then
  begin
    if not AtEnd() and ((Cur().Kind = fptkIdentifier) or (Cur().Kind = fptkSymbol)) then
    begin
      Name := 'operator ' + Cur().Text;
      NameStart := Cur().Start;
      NameEnd := Cur().TokEnd;
      NameLine := Cur().Line;
      Advance();
    end
    else
      Name := 'operator';
  end
  else if IsIdent(FPos) then
  begin
    Name := Cur().Text;
    NameStart := Cur().Start;
    NameEnd := Cur().TokEnd;
    NameLine := Cur().Line;
    Advance();
    while IsSym(FPos, '.') and IsIdent(FPos + 1) do
    begin
      OwnerName := Name;
      if AOwner <> '' then
        OwnerName := AOwner + '.' + Name;
      Advance();
      Name := FTokens[FPos].Text;
      NameStart := FTokens[FPos].Start;
      NameEnd := FTokens[FPos].TokEnd;
      NameLine := FTokens[FPos].Line;
      Advance();
    end;
    { Qualified implementation name (TMyClass.Foo) without a passed owner. }
    if (AOwner = '') and (OwnerName = AOwner) then
      OwnerName := '';
  end
  else
  begin
    { Nameless routine header: skip it without emitting a node. }
    SkipToSemi(True);
    Exit(True);
  end;

  { Generic parameters and the formal parameter list are opaque. }
  if IsSym(FPos, '<') then
    SkipBalanced('<', '>');
  if IsSym(FPos, '(') then
    SkipBalanced('(', ')');
  { Optional result type: advance to the header terminator. A routine-start
    or section keyword before any ';' means the header itself is broken
    (missing semicolon): close the node here and resync on that token. }
  HeaderEnd := NameEnd;
  while (FPos < FCount) and not IsSym(FPos, ';') do
  begin
    if StartsDeclaration(FPos) then
    begin
      Node := TOutlineNode.Create(Name, Kind);
      Node.OwnerName := OwnerName;
      Node.Detail := HeaderDetail(FText, KwStart, Cur().Start);
      Node.Span := MakeByteSpan(KwStart, Cur().Start);
      Node.NameSpan := MakeByteSpan(NameStart, NameEnd);
      Node.NameLine := NameLine;
      AParent.Add(Node);
      Exit(False);
    end;
    Advance();
  end;
  if IsSym(FPos, ';') then
  begin
    HeaderEnd := FTokens[FPos].TokEnd;
    Advance();
  end;

  Node := TOutlineNode.Create(Name, Kind);
  Node.OwnerName := OwnerName;
  Node.NameSpan := MakeByteSpan(NameStart, NameEnd);
  Node.NameLine := NameLine;

  { Directive trailers (forward, external 'lib', overload, ...) each end
    at their own ';'. A bare identifier here cannot open a declaration,
    so skipping to ';' is safe; stop at a body or a new declaration. }
  TrailerPasses := 0;
  while (TrailerPasses < 4) and (FPos < FCount) do
  begin
    if IsSym(FPos, '[') then
    begin
      SkipBalanced('[', ']');
      if IsSym(FPos, ';') then
      begin
        HeaderEnd := FTokens[FPos].TokEnd;
        Advance();
      end;
      Inc(TrailerPasses);
    end
    else if (Cur().Kind = fptkString) or (Cur().Kind = fptkNumber) then
    begin
      if not SkipToSemi(True) then
        Break;
      HeaderEnd := Cur().Start;
      Inc(TrailerPasses);
    end
    else if (Cur().Kind = fptkIdentifier) and not StartsDeclaration(FPos) then
    begin
      if not SkipToSemi(True) then
        Break;
      HeaderEnd := Cur().Start;
      Inc(TrailerPasses);
    end
    else
      Break;
  end;

  { Nested declarations live between the header and the body. A following
    routine is only nested when a body for this routine actually follows:
    parse speculatively and roll back for forward declarations, so a
    sibling routine is never adopted as a child. }
  SavePos := FPos;
  HasBody := False;
  TempChildren := TList<TOutlineNode>.Create();
  try
    while (FPos < FCount) and not IsKwAny(FPos, ['BEGIN', 'ASM']) and
      not StartsDeclaration(FPos) do
      Advance();
    if ADepth < OUTLINE_MAX_ROUTINE_DEPTH then
    begin
      while FPos < FCount do
      begin
        if IsKw(FPos, 'TYPE') then
        begin
          Advance();
          ParseTypeSection(TempChildren, Name);
        end
        else if IsKwAny(FPos, ['CONST', 'RESOURCESTRING']) then
        begin
          if IsKw(FPos, 'RESOURCESTRING') then
          begin
            Advance();
            ParseConstSection(TempChildren, Name, True);
          end
          else
          begin
            Advance();
            ParseConstSection(TempChildren, Name, False);
          end;
        end
        else if IsKwAny(FPos, ['VAR', 'THREADVAR']) then
        begin
          Advance();
          ParseVarSection(TempChildren, Name);
        end
        else if StartsRoutine(FPos) then
        begin
          if not ParseRoutine(Name, TempChildren, ADepth + 1) then
            Break;
        end
        else
          Break;
      end;
    end;
    HasBody := IsKwAny(FPos, ['BEGIN', 'ASM']);
    if HasBody then
    begin
      for NestedIdx := 0 to TempChildren.Count - 1 do
        Node.Children.Add(TempChildren[NestedIdx]);
      SkipBody();
      HeaderEnd := Cur().Start;
      Node.Detail := HeaderDetail(FText, KwStart, MinInt(HeaderEnd, KwStart + OUTLINE_MAX_DETAIL * 4));
      Node.Span := MakeByteSpan(KwStart, Cur().Start);
    end
    else
    begin
      for NestedIdx := 0 to TempChildren.Count - 1 do
        TempChildren[NestedIdx].Free();
      FPos := SavePos;
      { Forward declaration or a header the recovery pass already closed. }
      Node.Detail := HeaderDetail(FText, KwStart, HeaderEnd);
      Node.Span := MakeByteSpan(KwStart, MaxInt(HeaderEnd, NameEnd));
    end;
  finally
    TempChildren.Free();
  end;
  AParent.Add(Node);
  Result := True;
end;

procedure TOutlineBuilder.ParseTypeSection(AParent: TList<TOutlineNode>; const AOwner: string);
begin
  { Current token is TYPE (already consumed by the caller in some paths). }
  while FPos < FCount do
  begin
    if StartsDeclaration(FPos) or IsKwAny(FPos, ['END', 'PRIVATE', 'PROTECTED', 'PUBLIC', 'PUBLISHED']) then
      Break;
    if IsIdent(FPos) then
    begin
      if not ParseTypeDecl(AParent, AOwner) then
        Break;
    end
    else
      Advance();
  end;
end;

function TOutlineBuilder.ParseTypeDecl(AParent: TList<TOutlineNode>; const AOwner: string): Boolean;
var
  Name: string;
  NameStart, NameEnd, NameLine, DeclStart: Int;
  Node: TOutlineNode;
  TypeWord: string;
  EnumName: string;
  EnumStart, EnumEnd, EnumLine: Int;
  EnumNode: TOutlineNode;
begin
  Result := False;
  if not IsIdent(FPos) then
    Exit;
  Name := Cur().Text;
  NameStart := Cur().Start;
  NameEnd := Cur().TokEnd;
  NameLine := Cur().Line;
  DeclStart := Cur().Start;
  Advance();

  { Generic prefix and generic parameter lists are opaque; GENERIC itself
    is a tokenizer keyword, so match by word. }
  if IsWord(FPos, 'GENERIC') then
    Advance();
  if IsSym(FPos, '<') then
    SkipBalanced('<', '>');

  if not IsSym(FPos, '=') then
  begin
    { Broken type header: keep the name, resync without swallowing. }
    Node := TOutlineNode.Create(Name, LSK_STRUCT);
    Node.OwnerName := AOwner;
    Node.Detail := 'type ' + Name;
    Node.Span := MakeByteSpan(DeclStart, Cur().Start);
    Node.NameSpan := MakeByteSpan(NameStart, NameEnd);
    Node.NameLine := NameLine;
    AParent.Add(Node);
    SkipToSemi(True);
    Exit(False);
  end;
  Advance();
  if IsKwAny(FPos, ['PACKED', 'BITPACKED']) then
    Advance();

  TypeWord := '';
  if Cur().Kind = fptkKeyword then
    TypeWord := Cur().Upper;

  if (TypeWord = 'CLASS') or (TypeWord = 'RECORD') or (TypeWord = 'OBJECT') then
  begin
    Advance();
    if (TypeWord = 'CLASS') and IsKw(FPos, 'OF') then
    begin
      { Class reference type ('class of TBase'): an alias, not a composite. }
      Node := TOutlineNode.Create(Name, LSK_CLASS);
      Node.OwnerName := AOwner;
      SkipToSemi(True);
      Node.Detail := HeaderDetail(FText, DeclStart, Cur().Start);
      Node.Span := MakeByteSpan(DeclStart, Cur().Start);
      Node.NameSpan := MakeByteSpan(NameStart, NameEnd);
      Node.NameLine := NameLine;
      AParent.Add(Node);
      Exit(True);
    end;
    Node := TOutlineNode.Create(Name, LSK_CLASS);
    if TypeWord <> 'CLASS' then
      Node.Kind := LSK_STRUCT;
    Node.OwnerName := AOwner;
    Node.NameSpan := MakeByteSpan(NameStart, NameEnd);
    Node.NameLine := NameLine;
    AParent.Add(Node);
    ParseCompositeMembers(Node.Children, Name, Node.Kind, DeclStart);
    Node.Detail := HeaderDetail(FText, DeclStart, Cur().Start);
    Node.Span := MakeByteSpan(DeclStart, Cur().Start);
    Exit(True);
  end;

  { DISPINTERFACE carries the same member shape as INTERFACE; without this
    branch its END would terminate the whole unit scan. }
  if (TypeWord = 'INTERFACE') or (TypeWord = 'DISPINTERFACE') then
  begin
    Advance();
    if IsSym(FPos, '(') then
      SkipBalanced('(', ')');
    if IsSym(FPos, '[') then
      SkipBalanced('[', ']');
    Node := TOutlineNode.Create(Name, LSK_INTERFACE);
    Node.OwnerName := AOwner;
    Node.NameSpan := MakeByteSpan(NameStart, NameEnd);
    Node.NameLine := NameLine;
    AParent.Add(Node);
    ParseCompositeMembers(Node.Children, Name, LSK_INTERFACE, DeclStart);
    Node.Detail := HeaderDetail(FText, DeclStart, Cur().Start);
    Node.Span := MakeByteSpan(DeclStart, Cur().Start);
    Exit(True);
  end;

  if IsSym(FPos, '(') then
  begin
    { Enumerated type: members up to ')'. }
    Node := TOutlineNode.Create(Name, LSK_ENUM);
    Node.OwnerName := AOwner;
    Node.NameSpan := MakeByteSpan(NameStart, NameEnd);
    Node.NameLine := NameLine;
    Advance();
    while (FPos < FCount) and not IsSym(FPos, ')') do
    begin
      if IsIdent(FPos) then
      begin
        EnumName := Cur().Text;
        EnumStart := Cur().Start;
        EnumEnd := Cur().TokEnd;
        EnumLine := Cur().Line;
        Advance();
        if IsSym(FPos, '=') then
        begin
          Advance();
          while (FPos < FCount) and not IsSym(FPos, ',') and
            not IsSym(FPos, ')') and not StartsDeclaration(FPos) do
            Advance();
        end;
        EnumNode := TOutlineNode.Create(EnumName, LSK_ENUMMEMBER);
        EnumNode.OwnerName := Name;
        EnumNode.Span := MakeByteSpan(EnumStart, EnumEnd);
        EnumNode.NameSpan := MakeByteSpan(EnumStart, EnumEnd);
        EnumNode.NameLine := EnumLine;
        Node.Children.Add(EnumNode);
        if IsSym(FPos, ',') then
          Advance();
      end
      else if StartsDeclaration(FPos) then
        Break
      else
        Advance();
    end;
    if IsSym(FPos, ')') then
      Advance();
    SkipToSemi(True);
    Node.Detail := HeaderDetail(FText, DeclStart, Cur().Start);
    Node.Span := MakeByteSpan(DeclStart, Cur().Start);
    AParent.Add(Node);
    Exit(True);
  end;

  { Alias, procedural type, pointer, array, set, range: one node. }
  Node := TOutlineNode.Create(Name, LSK_STRUCT);
  if (TypeWord = 'PROCEDURE') or (TypeWord = 'FUNCTION') then
    Node.Kind := LSK_FUNCTION;
  Node.OwnerName := AOwner;
  Node.NameSpan := MakeByteSpan(NameStart, NameEnd);
  Node.NameLine := NameLine;
  SkipToSemi(True);
  Node.Detail := HeaderDetail(FText, DeclStart, Cur().Start);
  Node.Span := MakeByteSpan(DeclStart, Cur().Start);
  AParent.Add(Node);
  Result := True;
end;

procedure TOutlineBuilder.ParseCompositeMembers(AParent: TList<TOutlineNode>; const ATypeName: string; AKind: Int32; ANameStart: Int);
var
  FieldNames: array of string;
  FieldStarts: array of Int;
  FieldEnds: array of Int;
  FieldLines: array of Int;
  FieldCount, I: Int;
  FieldNode: TOutlineNode;
begin
  while FPos < FCount do
  begin
    if IsKw(FPos, 'END') then
    begin
      Advance();
      if IsSym(FPos, ';') then
        Advance();
      Break;
    end;
    if IsWordAny(FPos, ['PRIVATE', 'PROTECTED', 'PUBLIC', 'PUBLISHED']) then
    begin
      Advance();
      Continue;
    end;
    if IsWord(FPos, 'STRICT') then
    begin
      Advance();
      Continue;
    end;
    if StartsRoutine(FPos) then
    begin
      if not ParseRoutine(ATypeName, AParent, 0) then
        Continue;
      Continue;
    end;
    if IsKw(FPos, 'PROPERTY') then
    begin
      Advance();
      ParsePropertyDecl(AParent, ATypeName);
      Continue;
    end;
    if IsKwAny(FPos, ['TYPE', 'CONST', 'VAR']) then
    begin
      if IsKw(FPos, 'TYPE') then
      begin
        Advance();
        ParseTypeSection(AParent, ATypeName);
      end
      else if IsKw(FPos, 'CONST') then
      begin
        Advance();
        ParseConstSection(AParent, ATypeName, False);
      end
      else
      begin
        Advance();
        ParseVarSection(AParent, ATypeName);
      end;
      Continue;
    end;
    if IsIdent(FPos) then
    begin
      { Possible field group: collect names up to ':'. }
      FieldCount := 0;
      SetLength(FieldNames, 0);
      SetLength(FieldStarts, 0);
      SetLength(FieldEnds, 0);
      SetLength(FieldLines, 0);
      while IsIdent(FPos) or (IsSym(FPos, ',') ) do
      begin
        if IsIdent(FPos) then
        begin
          SetLength(FieldNames, FieldCount + 1);
          SetLength(FieldStarts, FieldCount + 1);
          SetLength(FieldEnds, FieldCount + 1);
          SetLength(FieldLines, FieldCount + 1);
          FieldNames[FieldCount] := Cur().Text;
          FieldStarts[FieldCount] := Cur().Start;
          FieldEnds[FieldCount] := Cur().TokEnd;
          FieldLines[FieldCount] := Cur().Line;
          Inc(FieldCount);
        end;
        Advance();
        if not IsSym(FPos, ',') then
          Break;
        Advance();
      end;
      if IsSym(FPos, ':') and (FieldCount > 0) then
      begin
        for I := 0 to FieldCount - 1 do
        begin
          FieldNode := TOutlineNode.Create(FieldNames[I], LSK_FIELD);
          FieldNode.OwnerName := ATypeName;
          FieldNode.NameSpan := MakeByteSpan(FieldStarts[I], FieldEnds[I]);
          FieldNode.NameLine := FieldLines[I];
          FieldNode.Span := MakeByteSpan(FieldStarts[I], FieldEnds[I]);
          AParent.Add(FieldNode);
        end;
        SkipToSemi(True);
        for I := AParent.Count - FieldCount to AParent.Count - 1 do
        begin
          if (I >= 0) and (I < AParent.Count) then
            AParent[I].Span := MakeByteSpan(AParent[I].Span.StartOffset, Cur().Start);
        end;
      end
      else
      begin
        { Not a field group (e.g. a stray identifier): resync safely. }
        SkipToSemi(True);
      end;
      Continue;
    end;
    if StartsDeclaration(FPos) or IsKw(FPos, 'BEGIN') then
      Break;
    Advance();
  end;
end;

procedure TOutlineBuilder.ParseConstSection(AParent: TList<TOutlineNode>; const AOwner: string; AIsResourceString: Boolean);
var
  Node: TOutlineNode;
begin
  { Current token is the first candidate name (section keyword consumed). }
  while IsIdent(FPos) do
  begin
    Node := TOutlineNode.Create(Cur().Text, LSK_CONSTANT);
    if AIsResourceString then
      Node.Kind := LSK_STRING;
    Node.OwnerName := AOwner;
    Node.NameSpan := MakeByteSpan(Cur().Start, Cur().TokEnd);
    Node.NameLine := Cur().Line;
    Node.Span := MakeByteSpan(Cur().Start, Cur().TokEnd);
    Advance();
    if IsSym(FPos, ':') then
    begin
      { Typed constant: skip the type, keep scanning for '=' or ';'. }
      Advance();
      while (FPos < FCount) and not IsSym(FPos, '=') and not IsSym(FPos, ';') and
        not StartsDeclaration(FPos) do
        Advance();
    end;
    if IsSym(FPos, '=') then
    begin
      Advance();
      SkipToSemi(True);
    end
    else if IsSym(FPos, ';') then
      Advance()
    else
      SkipToSemi(True);
    Node.Span := MakeByteSpan(Node.Span.StartOffset, Cur().Start);
    AParent.Add(Node);
  end;
end;

procedure TOutlineBuilder.ParseVarSection(AParent: TList<TOutlineNode>; const AOwner: string);
var
  Pending: array of TOutlineNode;
  PendingCount, I: Int;
  Node: TOutlineNode;
begin
  { Current token is the first candidate name (section keyword consumed).
    Names share one type: 'A, B: Int;'. Owner set for composites marks
    fields; at unit or routine scope these are variables. }
  while (FPos < FCount) and not StartsDeclaration(FPos) do
  begin
    PendingCount := 0;
    SetLength(Pending, 0);
    while IsIdent(FPos) do
    begin
      if AOwner <> '' then
        Node := TOutlineNode.Create(Cur().Text, LSK_FIELD)
      else
        Node := TOutlineNode.Create(Cur().Text, LSK_VARIABLE);
      Node.OwnerName := AOwner;
      Node.NameSpan := MakeByteSpan(Cur().Start, Cur().TokEnd);
      Node.NameLine := Cur().Line;
      Node.Span := MakeByteSpan(Cur().Start, Cur().TokEnd);
      Advance();
      SetLength(Pending, PendingCount + 1);
      Pending[PendingCount] := Node;
      Inc(PendingCount);
      if not IsSym(FPos, ',') then
        Break;
      Advance();
    end;
    if (PendingCount > 0) and IsSym(FPos, ':') then
    begin
      Advance();
      SkipToSemi(True);
      for I := 0 to PendingCount - 1 do
      begin
        Pending[I].Span := MakeByteSpan(Pending[I].Span.StartOffset, Cur().Start);
        AParent.Add(Pending[I]);
      end;
      SetLength(Pending, 0);
    end
    else
    begin
      { Not a variable group: release the candidates and resync. }
      for I := 0 to PendingCount - 1 do
        Pending[I].Free();
      SetLength(Pending, 0);
      if not IsIdent(FPos) then
        Break;
      SkipToSemi(True);
    end;
  end;
end;

procedure TOutlineBuilder.ParsePropertyDecl(AParent: TList<TOutlineNode>; const AOwner: string);
var
  Node: TOutlineNode;
begin
  { Current token is the property name (PROPERTY keyword consumed). }
  if not IsIdent(FPos) then
  begin
    SkipToSemi(True);
    Exit;
  end;
  Node := TOutlineNode.Create(Cur().Text, LSK_PROPERTY);
  Node.OwnerName := AOwner;
  Node.NameSpan := MakeByteSpan(Cur().Start, Cur().TokEnd);
  Node.NameLine := Cur().Line;
  Node.Span := MakeByteSpan(Cur().Start, Cur().TokEnd);
  Advance();
  if IsSym(FPos, '[') then
    SkipBalanced('[', ']');
  { Type, index specifiers, read/write clauses: opaque up to ';'. }
  SkipToSemi(True);
  Node.Detail := HeaderDetail(FText, Node.Span.StartOffset, Cur().Start);
  Node.Span := MakeByteSpan(Node.Span.StartOffset, Cur().Start);
  AParent.Add(Node);
end;

function TOutlineBuilder.Build: TOutlineDocument;
var
  ModuleNode: TOutlineNode;
  TopList: TList<TOutlineNode>;
begin
  Result := TOutlineDocument.Create();
  ModuleNode := nil;
  ParseModuleHeader(Result, ModuleNode);
  if ModuleNode <> nil then
    TopList := ModuleNode.Children
  else
    TopList := Result.Roots;
  while FPos < FCount do
  begin
    if StartsRoutine(FPos) then
      ParseRoutine('', TopList, 0)
    else if IsKw(FPos, 'TYPE') then
    begin
      Advance();
      ParseTypeSection(TopList, '');
    end
    else if IsKwAny(FPos, ['CONST', 'RESOURCESTRING']) then
    begin
      if IsKw(FPos, 'RESOURCESTRING') then
      begin
        Advance();
        ParseConstSection(TopList, '', True);
      end
      else
      begin
        Advance();
        ParseConstSection(TopList, '', False);
      end;
    end
    else if IsKwAny(FPos, ['VAR', 'THREADVAR']) then
    begin
      Advance();
      ParseVarSection(TopList, '');
    end
    else if IsKw(FPos, 'USES') then
      ParseUses()
    else if IsKwAny(FPos, ['INTERFACE', 'IMPLEMENTATION', 'INITIALIZATION', 'FINALIZATION']) then
      Advance()
    else if IsKw(FPos, 'LABEL') or IsKw(FPos, 'EXPORTS') then
    begin
      Advance();
      SkipToSemi(False);
    end
    else if IsKw(FPos, 'BEGIN') then
    begin
      SkipBody();
      Break;
    end
    else if IsKw(FPos, 'END') then
    begin
      Advance();
      if IsSym(FPos, '.') then
        Advance();
      Break;
    end
    else
      Advance();
  end;
  { Without a module header the roots already hold the top-level nodes. }
  if ModuleNode <> nil then
  begin
    ModuleNode.Span := MakeByteSpan(0, Length(FText));
    Result.Roots.Add(ModuleNode);
  end;
end;

function BuildOutline(AFileId: TFileId; const AText: string): TOutlineDocument;
var
  Builder: TOutlineBuilder;
begin
  Builder := TOutlineBuilder.Create(AFileId, AText);
  try
    Result := Builder.Build();
  finally
    Builder.Free();
  end;
end;

{ ------------------------------------------------------------------ }
{ LSP encoding: hierarchical DocumentSymbol vs flat SymbolInformation }
{ ------------------------------------------------------------------ }

function EncodeLspRange(AIndex: TLineIndex; const ASpan: TByteSpan; AEnc: TPositionEncoding): TJSONObject;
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

function EncodeOutlineNodeHier(ANode: TOutlineNode; AIndex: TLineIndex; AEnc: TPositionEncoding): TJSONObject;
var
  ChildrenArr: TJSONArray;
  I: Int;
begin
  Result := TJSONObject.Create();
  Result.Add('name', ANode.Name);
  Result.Add('kind', Int64(ANode.Kind));
  Result.Add('range', EncodeLspRange(AIndex, ANode.Span, AEnc));
  Result.Add('selectionRange', EncodeLspRange(AIndex, ANode.NameSpan, AEnc));
  if ANode.Detail <> '' then
    Result.Add('detail', ANode.Detail);
  if ANode.Children.Count > 0 then
  begin
    ChildrenArr := TJSONArray.Create();
    Result.Add('children', ChildrenArr);
    for I := 0 to ANode.Children.Count - 1 do
      ChildrenArr.Add(EncodeOutlineNodeHier(ANode.Children[I], AIndex, AEnc));
  end;
end;

function EncodeOutlineHierarchical(ADoc: TOutlineDocument; AIndex: TLineIndex;
  AEnc: TPositionEncoding): TJSONArray;
var
  I: Int;
begin
  Result := TJSONArray.Create();
  for I := 0 to ADoc.Roots.Count - 1 do
    Result.Add(EncodeOutlineNodeHier(ADoc.Roots[I], AIndex, AEnc));
end;

procedure EncodeOutlineNodeFlat(ANode: TOutlineNode; AIndex: TLineIndex;
  const AUri: string; AEnc: TPositionEncoding; AContainer: string; AOut: TJSONArray);
var
  ItemObj, LocObj: TJSONObject;
  I: Int;
  ChildContainer: string;
begin
  ItemObj := TJSONObject.Create();
  ItemObj.Add('name', ANode.Name);
  ItemObj.Add('kind', Int64(ANode.Kind));
  LocObj := TJSONObject.Create();
  LocObj.Add('uri', AUri);
  LocObj.Add('range', EncodeLspRange(AIndex, ANode.Span, AEnc));
  ItemObj.Add('location', LocObj);
  if AContainer <> '' then
    ItemObj.Add('containerName', AContainer);
  AOut.Add(ItemObj);
  if ANode.Name <> '' then
  begin
    if AContainer <> '' then
      ChildContainer := AContainer + '.' + ANode.Name
    else
      ChildContainer := ANode.Name;
  end
  else
    ChildContainer := AContainer;
  for I := 0 to ANode.Children.Count - 1 do
    EncodeOutlineNodeFlat(ANode.Children[I], AIndex, AUri, AEnc, ChildContainer, AOut);
end;

function EncodeOutlineFlat(ADoc: TOutlineDocument; AIndex: TLineIndex;
  const AUri: string; AEnc: TPositionEncoding): TJSONArray;
var
  I: Int;
begin
  Result := TJSONArray.Create();
  for I := 0 to ADoc.Roots.Count - 1 do
    EncodeOutlineNodeFlat(ADoc.Roots[I], AIndex, AUri, AEnc, '', Result);
end;

{ TOutlineHandler }

constructor TOutlineHandler.Create(AServer: TLspServer);
begin
  inherited Create();
  FServer := AServer;
end;

procedure TOutlineHandler.PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
begin
  { Syntax-only outline has no client preconditions beyond the document
    sync both sides already negotiate. }
  ACapsObj.Add('documentSymbolProvider', True);
end;

function TOutlineHandler.HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
var
  TextDoc, UriNode: TJSONData;
  Uri: string;
  FileId: TFileId;
  Doc: TDocumentRecord;
  Outline: TOutlineDocument;
  Hierarchical: Boolean;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  Result := False;
  if AMethod <> 'textDocument/documentSymbol' then
    Exit;
  { Cancellation is reported by the dispatcher itself; a missing server
    cannot answer, so return an empty outline rather than an error. }
  if FServer = nil then
  begin
    AResult := TJSONArray.Create();
    AErrCode := 0;
    AErrMsg := '';
    Exit(True);
  end;
  Uri := '';
  if (AParams <> nil) and (AParams.JSONType = jtObject) then
  begin
    TextDoc := AParams.FindPath('textDocument');
    if (TextDoc <> nil) and (TextDoc.JSONType = jtObject) then
    begin
      UriNode := TextDoc.FindPath('uri');
      if (UriNode <> nil) and (UriNode.JSONType = jtString) then
        Uri := UriNode.AsString;
    end;
  end;
  if Uri = '' then
  begin
    AErrCode := LSP_ERR_INVALID_PARAMS;
    AErrMsg := 'documentSymbol requires textDocument.uri';
    Exit(True);
  end;
  { The outline reads the open overlay text only: it never waits for the
    resolver, analysis jobs, or project state, so this request completes
    while semantic work is still parked or absent. }
  FileId := FServer.Documents.FindByUri(Uri);
  if FileId <= 0 then
  begin
    AResult := TJSONArray.Create();
    Exit(True);
  end;
  Doc := FServer.Documents.GetDocument(FileId);
  if (Doc = nil) or (Doc.SyncBroken) then
  begin
    AResult := TJSONArray.Create();
    Exit(True);
  end;
  Hierarchical := FServer.ClientCaps.SupportsHierarchicalDocumentSymbols;
  Outline := BuildOutline(FileId, Doc.Text);
  try
    if Hierarchical then
      AResult := EncodeOutlineHierarchical(Outline, Doc.LineIndex, FServer.ClientCaps.PositionEncoding)
    else
      AResult := EncodeOutlineFlat(Outline, Doc.LineIndex, Doc.Uri, FServer.ClientCaps.PositionEncoding);
  finally
    Outline.Free();
  end;
  AErrCode := 0;
  AErrMsg := '';
  Result := True;
end;

procedure TOutlineHandler.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
begin
  { Syntax outline is computed on demand per request; no cached per-file
    state is retained here, so overlay edits need no eager work. }
end;

procedure TOutlineHandler.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
end;

procedure TOutlineHandler.OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
begin
end;

end.
