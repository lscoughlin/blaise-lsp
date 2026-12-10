{
  blaise-lsp - Hover and signature help (card F1).

  Direct queries over a pinned TAnalysisSnapshot: hover resolves the
  identifier at a byte offset through semantic references (honouring the
  chosen overload) or the declaration at that site, preserving authored
  spelling, declared/inferred types and adjacent comment docs. Signature
  help scans the enclosing call in the buffer text, counts the active
  argument, orders the chosen overload first and returns every viable
  overload when the call is unfinished. Artifact-only (BIF) declarations
  contribute signatures without source locations or docs.

  Positions from semantic facts (1-based line, 1-based byte column from
  the compiler lexer) are correlated through syntax identifier tokens,
  which carry the same numbering; without syntax the lookup falls back
  to a line plus case-insensitive name match.

  The wire adapter (TInspectHandler) owns the only JSON knowledge:
  capability advertisement, position/offset conversion with the negotiated
  encoding, and markdown/plain negotiation. Signature documentation
  follows the hover markdown flag until the server parses
  signatureHelp.documentationFormat.
}
unit Lsp.Ide.Inspect;

interface

uses
  SysUtils, Classes, Generics.Collections, StrUtils,
  Json.Types,
  Lsp.Types, Lsp.Text, Lsp.Server, Lsp.Facts, Lsp.Analysis;

const
  { Bounds for adjacent-doc collection and rendered values. }
  INSPECT_MAX_DOC_LINES = 20;
  INSPECT_MAX_DOC_CHARS = 2000;

type
  { Hover answer in plain coordinates. The adapter renders markdown or
    plain text from these fields. }
  TInspectHover = class
  public
    Found: Boolean;
    Name: string;         { authored spelling }
    Signature: string;    { authored signature, may be empty }
    TypeName: string;     { declared type, may be empty }
    InferredType: string; { inferred type at the use, when different }
    KindLabel: string;    { 'procedure', 'variable', ... }
    UnitName: string;
    OwnerName: string;
    DocText: string;
    HasDoc: Boolean;
    IsArtifactOnly: Boolean;
    Span: TByteSpan;      { use-site token span }
    HasSpan: Boolean;
    constructor Create;
  end;

  { One signature-help candidate. Params holds the authored parameter
    labels parsed from the signature text. }
  TInspectSignature = class
  public
    LabelText: string;
    DocText: string;
    HasDoc: Boolean;
    DeclKey: string;
    Params: TStringList;
    constructor Create;
    destructor Destroy; override;
  end;

  { Signature-help answer in plain coordinates. }
  TInspectSigHelp = class
  public
    Found: Boolean;
    IsUnfinished: Boolean;
    CalleeName: string;
    Signatures: TList<TInspectSignature>;
    ActiveSignature: Int;
    ActiveParameter: Int;
    constructor Create;
    destructor Destroy; override;
  end;

  { Returns an owned snapshot for one request. The handler frees the
    returned snapshot. The coordinator injects the analysis host here. }
  TSnapshotProvider = reference to function: TAnalysisSnapshot;

{ Direct query: hover at a 0-based UTF-8 byte offset. Never invents an
  answer for unresolved or ambiguous references: Found is False then. }
function QueryInspectHover(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; ACancel: TCancelToken = nil): TInspectHover;

{ Direct query: signature help for the call enclosing a 0-based UTF-8
  byte offset. Unfinished calls yield every viable overload. }
function QueryInspectSignatureHelp(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; ACancel: TCancelToken = nil): TInspectSigHelp;

{ Encodes a hover answer as an LSP Hover object (MarkupContent), or nil
  for no result. AIndex converts the use-site span with AEnc. }
function EncodeInspectHover(AHover: TInspectHover; AIndex: TLineIndex;
  AEnc: TPositionEncoding; AMarkdown: Boolean): TJSONData;

{ Encodes a signature-help answer as an LSP SignatureHelp object, or nil
  for no result. }
function EncodeInspectSignatureHelp(AHelp: TInspectSigHelp;
  AMarkdown: Boolean): TJSONData;

type
  { Wire adapter: advertises hoverProvider and signatureHelpProvider and
    answers textDocument/hover and textDocument/signatureHelp from the
    open-buffer overlay plus the injected snapshot. }
  TInspectHandler = class(ILspRequestHandler)
  private
    [Weak] FServer: TLspServer;
    FSnapshotProvider: TSnapshotProvider;
    function ResolveSnapshotFile(ASnapshot: TAnalysisSnapshot;
      const AUri: string): TFileId;
    function ParseTextPosition(AParams: TJSONData; out AUri: string;
      out ALine, AChar: Int): Boolean;
    function HandleHover(AParams: TJSONData; ACancel: TCancelToken;
      out AResult: TJSONData): Boolean;
    function HandleSignatureHelp(AParams: TJSONData; ACancel: TCancelToken;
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

function IsWordByte(B: Byte): Boolean;
begin
  Result := ((B >= Ord('A')) and (B <= Ord('Z'))) or
            ((B >= Ord('a')) and (B <= Ord('z'))) or
            ((B >= Ord('0')) and (B <= Ord('9'))) or
            (B = Ord('_')) or (B >= $80);
end;

function IsSpaceByte(B: Byte): Boolean;
begin
  Result := (B = Ord(' ')) or (B = Ord(#9)) or (B = Ord(#10)) or (B = Ord(#13));
end;

{ TInspectHover }

constructor TInspectHover.Create;
begin
  inherited Create();
  Found := False;
  Name := '';
  Signature := '';
  TypeName := '';
  InferredType := '';
  KindLabel := '';
  UnitName := '';
  OwnerName := '';
  DocText := '';
  HasDoc := False;
  IsArtifactOnly := False;
  Span := MakeByteSpan(0, 0);
  HasSpan := False;
end;

{ TInspectSignature }

constructor TInspectSignature.Create;
begin
  inherited Create();
  LabelText := '';
  DocText := '';
  HasDoc := False;
  DeclKey := '';
  Params := TStringList.Create();
end;

destructor TInspectSignature.Destroy;
begin
  Params.Free();
  inherited Destroy();
end;

{ TInspectSigHelp }

constructor TInspectSigHelp.Create;
begin
  inherited Create();
  Found := False;
  IsUnfinished := False;
  CalleeName := '';
  Signatures := TList<TInspectSignature>.Create();
  ActiveSignature := 0;
  ActiveParameter := 0;
end;

destructor TInspectSigHelp.Destroy;
var
  I: Int;
begin
  for I := 0 to Signatures.Count - 1 do
    Signatures[I].Free();
  Signatures.Free();
  inherited Destroy();
end;

{ Identifier and token helpers }

{ Extracts the word around AOffset. Returns '' when the cursor touches
  no word byte. }
function IdentifierAt(const AText: string; AOffset: Int;
  out AStart, AEnd: Int): string;
var
  L, R, Len: Int;
begin
  Result := '';
  AStart := 0;
  AEnd := 0;
  Len := Length(AText);
  if (AOffset < 0) or (AOffset > Len) then
    Exit;
  L := AOffset;
  while (L > 0) and IsWordByte(OrdAt(AText, L - 1)) do
    Dec(L);
  R := AOffset;
  while (R < Len) and IsWordByte(OrdAt(AText, R)) do
    Inc(R);
  if R <= L then
    Exit;
  AStart := L;
  AEnd := R;
  Result := Copy(AText, L, R - L);
end;

{ Finds the smallest syntax identifier token containing AOffset. }
function FindIdentifierToken(ASyn: TFileSyntaxFacts; AOffset: Int;
  out ATok: TSyntaxToken): Boolean;
var
  I: Int;
  Tok: TSyntaxToken;
  BestLen: Int;
begin
  Result := False;
  if ASyn = nil then
    Exit;
  BestLen := -1;
  for I := 0 to ASyn.Tokens.Count - 1 do
  begin
    Tok := ASyn.Tokens[I];
    if Tok.Kind <> stkIdentifier then
      Continue;
    if (Tok.Span.StartOffset <= AOffset) and (AOffset <= Tok.Span.EndOffset) then
    begin
      if (not Result) or ((Tok.Span.EndOffset - Tok.Span.StartOffset) < BestLen) then
      begin
        ATok := Tok;
        BestLen := Tok.Span.EndOffset - Tok.Span.StartOffset;
        Result := True;
      end;
    end;
  end;
end;

function FindRefAt(ASem: TFileSemanticFacts; AFileId: TFileId;
  const AName: string; ALine, ACol: Int; out ARef: TSemanticRef): Boolean;
var
  I: Int;
  Ref: TSemanticRef;
begin
  Result := False;
  if ASem = nil then
    Exit;
  { Exact pass: same line and, when the column is known from a token,
    the same column. }
  for I := 0 to ASem.Refs.Count - 1 do
  begin
    Ref := ASem.Refs[I];
    if Ref.FileId <> AFileId then
      Continue;
    if not SameText(Ref.Name, AName) then
      Continue;
    if Ref.Line <> ALine then
      Continue;
    if (ACol >= 0) and (Ref.Col <> ACol) then
      Continue;
    ARef := Ref;
    Exit(True);
  end;
  { Fallback without a column: first same-line, same-name reference. }
  if ACol >= 0 then
  begin
    for I := 0 to ASem.Refs.Count - 1 do
    begin
      Ref := ASem.Refs[I];
      if Ref.FileId <> AFileId then
        Continue;
      if not SameText(Ref.Name, AName) then
        Continue;
      if Ref.Line <> ALine then
        Continue;
      ARef := Ref;
      Exit(True);
    end;
  end;
end;

function FindDeclAt(ASem: TFileSemanticFacts; AFileId: TFileId;
  const AName: string; ALine, ACol: Int;
  out ADecl: TSemanticDecl): Boolean;
var
  I: Int;
  Decl: TSemanticDecl;
begin
  Result := False;
  if ASem = nil then
    Exit;
  for I := 0 to ASem.Decls.Count - 1 do
  begin
    Decl := ASem.Decls[I];
    if Decl.FileId <> AFileId then
      Continue;
    if not SameText(Decl.Name, AName) then
      Continue;
    if Decl.Line <> ALine then
      Continue;
    if (ACol >= 0) and (Decl.Col <> ACol) then
      Continue;
    ADecl := Decl;
    Exit(True);
  end;
  if ACol >= 0 then
  begin
    for I := 0 to ASem.Decls.Count - 1 do
    begin
      Decl := ASem.Decls[I];
      if Decl.FileId <> AFileId then
        Continue;
      if not SameText(Decl.Name, AName) then
        Continue;
      if Decl.Line <> ALine then
        Continue;
      ADecl := Decl;
      Exit(True);
    end;
  end;
end;

function DeclKindLabel(AKind: TSemanticDeclKind): string;
begin
  if AKind = sdkProcedure then
    Result := 'procedure'
  else if AKind = sdkFunction then
    Result := 'function'
  else if AKind = sdkMethod then
    Result := 'method'
  else if AKind = sdkConstructor then
    Result := 'constructor'
  else if AKind = sdkDestructor then
    Result := 'destructor'
  else if AKind = sdkOperator then
    Result := 'operator'
  else if AKind = sdkProperty then
    Result := 'property'
  else if AKind = sdkField then
    Result := 'field'
  else if AKind = sdkParam then
    Result := 'parameter'
  else if (AKind = sdkLocalVar) or (AKind = sdkGlobalVar) then
    Result := 'variable'
  else if AKind = sdkThreadVar then
    Result := 'threadvar'
  else if AKind = sdkConst then
    Result := 'constant'
  else if AKind = sdkClass then
    Result := 'class'
  else if AKind = sdkRecord then
    Result := 'record'
  else if AKind = sdkInterface then
    Result := 'interface'
  else if AKind = sdkEnum then
    Result := 'enum'
  else if AKind = sdkEnumMember then
    Result := 'enum member'
  else if AKind = sdkType then
    Result := 'type'
  else if AKind = sdkUnit then
    Result := 'unit'
  else if AKind = sdkProgram then
    Result := 'program'
  else
    Result := 'declaration';
end;

{ Adjacent documentation }

function StripCommentDelims(const AText: string): string;
var
  S: string;
begin
  S := Trim(AText);
  if (Length(S) >= 2) and (Copy(S, 0, 2) = '//') then
    S := Trim(Copy(S, 2, Length(S) - 2))
  else if (Length(S) >= 4) and (Copy(S, 0, 2) = '(*') and
    (Copy(S, Length(S) - 2, 2) = '*)') then
    S := Trim(Copy(S, 2, Length(S) - 4))
  else if (Length(S) >= 2) and (Copy(S, 0, 1) = '{') and
    (Copy(S, Length(S) - 1, 1) = '}') then
    S := Trim(Copy(S, 1, Length(S) - 2));
  Result := S;
end;

{ Collects contiguous comment lines immediately above ADeclLine.
  Multiple trivia on one line join with a space. }
function AdjacentDocText(ASnapshot: TAnalysisSnapshot; ADeclFileId: TFileId;
  ADeclLine: Int; ACancel: TCancelToken): string;
var
  Syn: TFileSyntaxFacts;
  LineDocs: TDictionary<Int, string>;
  I, Expected, Total: Int;
  Trv: TSyntaxTrivia;
  S, LineDoc: string;
  Lines: TStringList;
begin
  Result := '';
  if (ASnapshot = nil) or (ADeclLine <= 0) then
    Exit;
  Syn := ASnapshot.GetSyntax(ADeclFileId, ACancel);
  if Syn = nil then
    Exit;
  LineDocs := TDictionary<Int, string>.Create();
  Lines := TStringList.Create();
  try
    for I := 0 to Syn.Trivia.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Exit;
      Trv := Syn.Trivia[I];
      if Trv.Kind <> strkComment then
        Continue;
      if (Trv.Line <= 0) or (Trv.Line >= ADeclLine) then
        Continue;
      S := StripCommentDelims(Trv.Text);
      if S = '' then
        Continue;
      if LineDocs.TryGetValue(Trv.Line, LineDoc) then
        LineDocs[Trv.Line] := LineDoc + ' ' + S
      else
        LineDocs[Trv.Line] := S;
    end;
    Expected := ADeclLine - 1;
    Total := 0;
    while (Expected > 0) and (Lines.Count < INSPECT_MAX_DOC_LINES) do
    begin
      if not LineDocs.TryGetValue(Expected, LineDoc) then
        Break;
      Lines.Insert(0, LineDoc);
      Total := Total + Length(LineDoc) + 1;
      if Total >= INSPECT_MAX_DOC_CHARS then
        Break;
      Dec(Expected);
    end;
    for I := 0 to Lines.Count - 1 do
    begin
      if I > 0 then
        Result := Result + #10;
      Result := Result + Lines[I];
    end;
    if Length(Result) > INSPECT_MAX_DOC_CHARS then
      Result := Copy(Result, 0, INSPECT_MAX_DOC_CHARS);
  finally
    Lines.Free();
    LineDocs.Free();
  end;
end;

function HoverSignatureLine(AHover: TInspectHover): string;
begin
  if AHover.Signature <> '' then
    Result := AHover.Signature
  else if AHover.TypeName <> '' then
    Result := AHover.Name + ': ' + AHover.TypeName
  else
    Result := AHover.Name;
end;

function BuildHoverMarkdown(AHover: TInspectHover): string;
var
  Sb: TStringBuilder;
begin
  Sb := TStringBuilder.Create();
  try
    Sb.Append('```blaise'#10);
    Sb.Append(HoverSignatureLine(AHover));
    Sb.Append(#10'```');
    if AHover.KindLabel <> '' then
    begin
      Sb.Append(#10#10'_');
      Sb.Append(AHover.KindLabel);
      Sb.Append('_');
      if AHover.UnitName <> '' then
      begin
        Sb.Append(' in `');
        Sb.Append(AHover.UnitName);
        Sb.Append('`');
      end;
    end;
    if AHover.HasDoc then
    begin
      Sb.Append(#10#10);
      Sb.Append(AHover.DocText);
    end;
    if AHover.InferredType <> '' then
    begin
      Sb.Append(#10#10'Inferred type: `');
      Sb.Append(AHover.InferredType);
      Sb.Append('`');
    end;
    Result := Sb.ToString();
  finally
    Sb.Free();
  end;
end;

function BuildHoverPlain(AHover: TInspectHover): string;
var
  Sb: TStringBuilder;
begin
  Sb := TStringBuilder.Create();
  try
    Sb.Append(HoverSignatureLine(AHover));
    if AHover.KindLabel <> '' then
    begin
      Sb.Append(#10);
      Sb.Append(AHover.KindLabel);
      if AHover.UnitName <> '' then
      begin
        Sb.Append(' in ');
        Sb.Append(AHover.UnitName);
      end;
    end;
    if AHover.HasDoc then
    begin
      Sb.Append(#10#10);
      Sb.Append(AHover.DocText);
    end;
    if AHover.InferredType <> '' then
    begin
      Sb.Append(#10#10'Inferred type: ');
      Sb.Append(AHover.InferredType);
    end;
    Result := Sb.ToString();
  finally
    Sb.Free();
  end;
end;

function QueryInspectHover(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; ACancel: TCancelToken): TInspectHover;
var
  Text, Name: string;
  WordStart, WordEnd: Int;
  Syn: TFileSyntaxFacts;
  Tok: TSyntaxToken;
  HasTok: Boolean;
  Line, Col: Int;
  Idx: TLineIndex;
  Pos: TLspPosition;
  Sem: TFileSemanticFacts;
  Ref: TSemanticRef;
  Decl: TSemanticDecl;
  Doc: string;
begin
  Result := TInspectHover.Create();
  if ASnapshot = nil then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  if ASnapshot.IsSyncBroken(AFileId) then
    Exit;
  if not ASnapshot.GetFileText(AFileId, Text) then
    Exit;
  if (AOffset < 0) or (AOffset > Length(Text)) then
    Exit;
  Name := IdentifierAt(Text, AOffset, WordStart, WordEnd);
  if Name = '' then
    Exit;
  Syn := ASnapshot.GetSyntax(AFileId, ACancel);
  HasTok := FindIdentifierToken(Syn, AOffset, Tok);
  if HasTok then
  begin
    Line := Tok.Line;
    Col := Tok.Col;
  end
  else
  begin
    Idx := ASnapshot.GetLineIndex(AFileId);
    if Idx = nil then
      Exit;
    Pos := Idx.OffsetToPosition(AOffset, peUtf8);
    Line := Pos.Line + 1;
    Col := -1;
  end;
  Sem := ASnapshot.GetSemantics(AFileId, ACancel);
  if Sem = nil then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  if FindRefAt(Sem, AFileId, Name, Line, Col, Ref) then
  begin
    { Unresolved and ambiguous references carry no target: report no
      hover rather than an invented one. }
    if Ref.TargetDeclKey = '' then
      Exit;
    if (Ref.ChosenOverloadKey <> '') and
      ASnapshot.FindDeclByKey(Ref.ChosenOverloadKey, Decl) then
    begin
    end
    else if not ASnapshot.FindDeclByKey(Ref.TargetDeclKey, Decl) then
      Exit;
    if (Ref.ExprTypeName <> '') and not SameText(Ref.ExprTypeName, Decl.TypeName) then
      Result.InferredType := Ref.ExprTypeName;
  end
  else if not FindDeclAt(Sem, AFileId, Name, Line, Col, Decl) then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  Result.Found := True;
  if HasTok and (Tok.RawText <> '') then
    Result.Name := Tok.RawText
  else
    Result.Name := Decl.Name;
  Result.Signature := Decl.Signature;
  Result.TypeName := Decl.TypeName;
  Result.KindLabel := DeclKindLabel(Decl.Kind);
  Result.UnitName := Decl.UnitName;
  Result.OwnerName := Decl.OwnerName;
  Result.IsArtifactOnly := Decl.IsFromArtifactOnly;
  if HasTok then
  begin
    Result.Span := Tok.Span;
    Result.HasSpan := True;
  end;
  if Decl.DocComment <> '' then
  begin
    Result.DocText := Decl.DocComment;
    Result.HasDoc := True;
  end
  else
  begin
    Doc := AdjacentDocText(ASnapshot, Decl.FileId, Decl.Line, ACancel);
    if Doc <> '' then
    begin
      Result.DocText := Doc;
      Result.HasDoc := True;
    end;
  end;
end;

{ Signature help }

{ Scans backwards for the innermost '(' still open at AOffset.
  Single-quoted strings are skipped; comment-embedded parens are a
  known limitation (see unresolved notes). }
function FindEnclosingParen(const AText: string; AOffset: Int;
  out AOpen: Int): Boolean;
var
  I, Depth: Int;
  B: Byte;
  InStr: Boolean;
begin
  Result := False;
  AOpen := -1;
  if (AOffset < 0) or (AOffset > Length(AText)) then
    Exit;
  I := AOffset - 1;
  Depth := 0;
  InStr := False;
  while I >= 0 do
  begin
    B := OrdAt(AText, I);
    if InStr then
    begin
      if B = Ord('''') then
      begin
        if (I + 1 < Length(AText)) and (OrdAt(AText, I + 1) = Ord('''')) then
          Dec(I)
        else
          InStr := False;
      end;
    end
    else
    begin
      if B = Ord('''') then
        InStr := True
      else if B = Ord(')') then
        Inc(Depth)
      else if B = Ord('(') then
      begin
        if Depth = 0 then
        begin
          AOpen := I;
          Exit(True);
        end;
        Dec(Depth);
      end;
    end;
    Dec(I);
  end;
end;

function IsEndKeywordAt(const AText: string; APos: Int): Boolean;
var
  BeforeOk, AfterOk: Boolean;
begin
  Result := False;
  if (APos < 0) or (APos + 3 > Length(AText)) then
    Exit;
  if not SameText(Copy(AText, APos, 3), 'end') then
    Exit;
  if APos = 0 then
    BeforeOk := True
  else
    BeforeOk := not IsWordByte(OrdAt(AText, APos - 1));
  if APos + 3 >= Length(AText) then
    AfterOk := True
  else
    AfterOk := not IsWordByte(OrdAt(AText, APos + 3));
  Result := BeforeOk and AfterOk;
end;

{ Forward scan from AOpen: counts top-level commas before AOffset and
  classifies the call as finished (matching ')' at depth 0) or
  unfinished (top-level ';', an 'end' keyword, or EOF first). }
function ClassifyCallArgs(const AText: string; AOpen, AOffset: Int;
  out AArgIndex: Int; out AFinished: Boolean): Boolean;
var
  I, Len, Depth: Int;
  B: Byte;
  InStr: Boolean;
begin
  Result := True;
  AArgIndex := 0;
  AFinished := False;
  Len := Length(AText);
  if (AOpen < 0) or (AOpen >= Len) then
    Exit(False);
  I := AOpen + 1;
  Depth := 0;
  InStr := False;
  while I < Len do
  begin
    B := OrdAt(AText, I);
    if InStr then
    begin
      if B = Ord('''') then
      begin
        if (I + 1 < Len) and (OrdAt(AText, I + 1) = Ord('''')) then
          Inc(I)
        else
          InStr := False;
      end;
    end
    else
    begin
      if B = Ord('''') then
        InStr := True
      else if B = Ord('(') then
        Inc(Depth)
      else if B = Ord(')') then
      begin
        if Depth = 0 then
        begin
          AFinished := True;
          Exit(True);
        end;
        Dec(Depth);
      end
      else if (B = Ord(',')) and (Depth = 0) and (I < AOffset) then
        Inc(AArgIndex)
      else if (B = Ord(';')) and (Depth = 0) then
        Exit(True)
      else if (Depth = 0) and IsEndKeywordAt(AText, I) then
        Exit(True);
    end;
    Inc(I);
  end;
end;

{ Extracts the bare callee name before AOpen, following dotted
  qualification. Returns '' for non-identifier callees. }
function CalleeAt(const AText: string; AOpen: Int;
  out AQualStart, ANameStart, ANameEnd: Int): string;
var
  J, K, DotPos: Int;
begin
  Result := '';
  AQualStart := -1;
  ANameStart := -1;
  ANameEnd := -1;
  if (AOpen <= 0) or (AOpen > Length(AText)) then
    Exit;
  J := AOpen - 1;
  while (J >= 0) and IsSpaceByte(OrdAt(AText, J)) do
    Dec(J);
  K := J;
  while (K >= 0) and IsWordByte(OrdAt(AText, K)) do
    Dec(K);
  if K >= J then
    Exit;
  ANameStart := K + 1;
  ANameEnd := J + 1;
  AQualStart := ANameStart;
  { Walk back over dotted qualifiers (allowing spaces around dots). }
  while True do
  begin
    DotPos := AQualStart - 1;
    while (DotPos >= 0) and IsSpaceByte(OrdAt(AText, DotPos)) do
      Dec(DotPos);
    if (DotPos < 0) or (OrdAt(AText, DotPos) <> Ord('.')) then
      Break;
    K := DotPos - 1;
    while (K >= 0) and IsSpaceByte(OrdAt(AText, K)) do
      Dec(K);
    J := K;
    while (K >= 0) and IsWordByte(OrdAt(AText, K)) do
      Dec(K);
    if K >= J then
      Break;
    AQualStart := K + 1;
  end;
  Result := Copy(AText, ANameStart, ANameEnd - ANameStart);
end;

function IsRoutineKind(AKind: TSemanticDeclKind): Boolean;
begin
  Result := (AKind = sdkProcedure) or (AKind = sdkFunction) or
            (AKind = sdkMethod) or (AKind = sdkConstructor) or
            (AKind = sdkDestructor) or (AKind = sdkOperator);
end;

{ Splits the outer parameter group of ASig on top-level ';' and ','.
  Returns the parameter count. }
function ParseSigParams(const ASig: string; AParams: TStringList): Int;
var
  Open, I, Len, Depth: Int;
  B: Byte;
  SegStart: Int;
  Seg: string;
begin
  Result := 0;
  if AParams = nil then
    Exit;
  AParams.Clear();
  Len := Length(ASig);
  Open := -1;
  for I := 0 to Len - 1 do
  begin
    if OrdAt(ASig, I) = Ord('(') then
    begin
      Open := I;
      Break;
    end;
  end;
  if Open < 0 then
    Exit;
  I := Open + 1;
  Depth := 0;
  SegStart := I;
  while I < Len do
  begin
    B := OrdAt(ASig, I);
    if B = Ord('(') then
      Inc(Depth)
    else if B = Ord(')') then
    begin
      if Depth = 0 then
      begin
        Seg := Trim(Copy(ASig, SegStart, I - SegStart));
        if Seg <> '' then
          AParams.Add(Seg);
        Break;
      end;
      Dec(Depth);
    end
    else if ((B = Ord(';')) or (B = Ord(','))) and (Depth = 0) then
    begin
      Seg := Trim(Copy(ASig, SegStart, I - SegStart));
      if Seg <> '' then
        AParams.Add(Seg);
      SegStart := I + 1;
    end;
    Inc(I);
  end;
  Result := AParams.Count;
end;

function SignatureLabel(const ADecl: TSemanticDecl): string;
begin
  if ADecl.Signature <> '' then
    Result := ADecl.Signature
  else if ADecl.TypeName <> '' then
    Result := ADecl.Name + ': ' + ADecl.TypeName
  else
    Result := ADecl.Name;
end;

function QueryInspectSignatureHelp(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; ACancel: TCancelToken): TInspectSigHelp;
var
  Text, Callee: string;
  OpenParen, QualStart, NameStart, NameEnd: Int;
  ArgIndex: Int;
  Finished: Boolean;
  Syn: TFileSyntaxFacts;
  Tok: TSyntaxToken;
  HasTok: Boolean;
  CalleeLine, CalleeCol: Int;
  Sem: TFileSemanticFacts;
  All, Family: TList<TSemanticDecl>;
  I, J: Int;
  Decl: TSemanticDecl;
  Ref: TSemanticRef;
  HasRef: Boolean;
  Anchor: TSemanticDecl;
  HasAnchor: Boolean;
  Sig: TInspectSignature;
  Order: TList<Int>;
  MaxParams, K: Int;
  Doc: string;
begin
  Result := TInspectSigHelp.Create();
  if ASnapshot = nil then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  if ASnapshot.IsSyncBroken(AFileId) then
    Exit;
  if not ASnapshot.GetFileText(AFileId, Text) then
    Exit;
  if (AOffset < 0) or (AOffset > Length(Text)) then
    Exit;
  if not FindEnclosingParen(Text, AOffset, OpenParen) then
    Exit;
  Callee := CalleeAt(Text, OpenParen, QualStart, NameStart, NameEnd);
  if Callee = '' then
    Exit;
  if not ClassifyCallArgs(Text, OpenParen, AOffset, ArgIndex, Finished) then
    Exit;
  Sem := ASnapshot.GetSemantics(AFileId, ACancel);
  if Sem = nil then
    Exit;
  { Anchor the overload family on the callee reference when the
    resolver bound one: sibling overloads share its owner and unit. }
  HasAnchor := False;
  HasRef := False;
  Syn := ASnapshot.GetSyntax(AFileId, ACancel);
  HasTok := (Syn <> nil) and FindIdentifierToken(Syn, NameStart, Tok);
  if HasTok then
  begin
    CalleeLine := Tok.Line;
    CalleeCol := Tok.Col;
  end
  else
  begin
    CalleeLine := -1;
    CalleeCol := -1;
  end;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  if (CalleeLine > 0) and FindRefAt(Sem, AFileId, Callee, CalleeLine, CalleeCol, Ref) then
  begin
    HasRef := True;
    if (Ref.ChosenOverloadKey <> '') and
      ASnapshot.FindDeclByKey(Ref.ChosenOverloadKey, Anchor) then
      HasAnchor := True
    else if (Ref.TargetDeclKey <> '') and
      ASnapshot.FindDeclByKey(Ref.TargetDeclKey, Anchor) then
      HasAnchor := True;
  end;
  All := ASnapshot.FindAllDeclsByName(Callee);
  Family := TList<TSemanticDecl>.Create();
  Order := TList<Int>.Create();
  try
    for I := 0 to All.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Exit;
      if IsRoutineKind(All[I].Kind) then
        Family.Add(All[I]);
    end;
    if Family.Count = 0 then
      Exit;
    if HasAnchor then
    begin
      J := 0;
      while J < Family.Count do
      begin
        if SameText(Family[J].OwnerName, Anchor.OwnerName) and
          SameText(Family[J].UnitName, Anchor.UnitName) then
          Inc(J)
        else
          Family.Delete(J);
      end;
      if Family.Count = 0 then
      begin
        for I := 0 to All.Count - 1 do
        begin
          if IsRoutineKind(All[I].Kind) then
            Family.Add(All[I]);
        end;
      end;
    end;
    { Order: chosen overload first, then the referenced target, then
      declaration order. }
    for I := 0 to Family.Count - 1 do
      Order.Add(I);
    if HasRef then
    begin
      for I := 0 to Family.Count - 1 do
      begin
        if (Ref.ChosenOverloadKey <> '') and (Family[I].DeclKey = Ref.ChosenOverloadKey) then
        begin
          Order.Delete(Order.IndexOf(I));
          Order.Insert(0, I);
          Break;
        end;
      end;
      for I := 0 to Family.Count - 1 do
      begin
        if (Family[I].DeclKey = Ref.TargetDeclKey) and (Order[0] <> I) then
        begin
          Order.Delete(Order.IndexOf(I));
          Order.Insert(0, I);
          Break;
        end;
      end;
    end;
    Result.Found := True;
    Result.CalleeName := Callee;
    Result.IsUnfinished := not Finished;
    Result.ActiveParameter := ArgIndex;
    K := 0;
    for I := 0 to Order.Count - 1 do
    begin
      Decl := Family[Order[I]];
      Sig := TInspectSignature.Create();
      Sig.LabelText := SignatureLabel(Decl);
      Sig.DeclKey := Decl.DeclKey;
      ParseSigParams(Sig.LabelText, Sig.Params);
      if Sig.Params.Count > K then
        K := Sig.Params.Count;
      if Decl.DocComment <> '' then
      begin
        Sig.DocText := Decl.DocComment;
        Sig.HasDoc := True;
      end
      else
      begin
        Doc := AdjacentDocText(ASnapshot, Decl.FileId, Decl.Line, ACancel);
        if Doc <> '' then
        begin
          Sig.DocText := Doc;
          Sig.HasDoc := True;
        end;
      end;
      Result.Signatures.Add(Sig);
      if HasRef and (Ref.ChosenOverloadKey <> '') and
        (Decl.DeclKey = Ref.ChosenOverloadKey) then
        Result.ActiveSignature := Result.Signatures.Count - 1;
    end;
    MaxParams := K;
    if (MaxParams > 0) and (Result.ActiveParameter > MaxParams - 1) then
      Result.ActiveParameter := MaxParams - 1;
    if Result.ActiveParameter < 0 then
      Result.ActiveParameter := 0;
    if (Result.ActiveSignature < 0) or
      (Result.ActiveSignature >= Result.Signatures.Count) then
      Result.ActiveSignature := 0;
  finally
    Order.Free();
    Family.Free();
    All.Free();
  end;
end;

{ Encoders }

function EncodeInspectRange(AIndex: TLineIndex; const ASpan: TByteSpan;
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

function EncodeInspectHover(AHover: TInspectHover; AIndex: TLineIndex;
  AEnc: TPositionEncoding; AMarkdown: Boolean): TJSONData;
var
  Obj, ContObj: TJSONObject;
  Val: string;
begin
  Result := nil;
  if (AHover = nil) or (not AHover.Found) then
    Exit;
  if AMarkdown then
    Val := BuildHoverMarkdown(AHover)
  else
    Val := BuildHoverPlain(AHover);
  Obj := TJSONObject.Create();
  ContObj := TJSONObject.Create();
  if AMarkdown then
    ContObj.Add('kind', 'markdown')
  else
    ContObj.Add('kind', 'plaintext');
  ContObj.Add('value', Val);
  Obj.Add('contents', ContObj);
  if AHover.HasSpan and (AIndex <> nil) then
    Obj.Add('range', EncodeInspectRange(AIndex, AHover.Span, AEnc));
  Result := Obj;
end;

function EncodeInspectSignatureHelp(AHelp: TInspectSigHelp;
  AMarkdown: Boolean): TJSONData;
var
  Obj, SigObj, DocObj, ParObj: TJSONObject;
  Arr, ParArr: TJSONArray;
  I, J: Int;
  Sig: TInspectSignature;
begin
  Result := nil;
  if (AHelp = nil) or (not AHelp.Found) then
    Exit;
  Obj := TJSONObject.Create();
  Arr := TJSONArray.Create();
  for I := 0 to AHelp.Signatures.Count - 1 do
  begin
    Sig := AHelp.Signatures[I];
    SigObj := TJSONObject.Create();
    SigObj.Add('label', Sig.LabelText);
    if Sig.HasDoc then
    begin
      if AMarkdown then
      begin
        DocObj := TJSONObject.Create();
        DocObj.Add('kind', 'markdown');
        DocObj.Add('value', Sig.DocText);
        SigObj.Add('documentation', DocObj);
      end
      else
        SigObj.Add('documentation', Sig.DocText);
    end;
    if Sig.Params.Count > 0 then
    begin
      ParArr := TJSONArray.Create();
      for J := 0 to Sig.Params.Count - 1 do
      begin
        ParObj := TJSONObject.Create();
        ParObj.Add('label', Sig.Params[J]);
        ParArr.Add(ParObj);
      end;
      SigObj.Add('parameters', ParArr);
    end;
    Arr.Add(SigObj);
  end;
  Obj.Add('signatures', Arr);
  Obj.Add('activeSignature', Int64(AHelp.ActiveSignature));
  Obj.Add('activeParameter', Int64(AHelp.ActiveParameter));
  Result := Obj;
end;

{ TInspectHandler }

constructor TInspectHandler.Create(AServer: TLspServer);
begin
  inherited Create();
  FServer := AServer;
end;

procedure TInspectHandler.PopulateServerCapabilities(
  const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
var
  SigObj: TJSONObject;
  Trig: TJSONArray;
begin
  ACapsObj.Add('hoverProvider', True);
  SigObj := TJSONObject.Create();
  Trig := TJSONArray.Create();
  Trig.Add(TJSONString.Create('('));
  Trig.Add(TJSONString.Create(','));
  SigObj.Add('triggerCharacters', Trig);
  ACapsObj.Add('signatureHelpProvider', SigObj);
end;

function TInspectHandler.ResolveSnapshotFile(ASnapshot: TAnalysisSnapshot;
  const AUri: string): TFileId;
var
  Ids: TList<TFileId>;
  I: Int;
begin
  Result := 0;
  if (ASnapshot = nil) or (AUri = '') then
    Exit;
  Ids := ASnapshot.GetAllFileIds();
  try
    for I := 0 to Ids.Count - 1 do
    begin
      if ASnapshot.GetFileUri(Ids[I]) = AUri then
        Exit(Ids[I]);
    end;
  finally
    Ids.Free();
  end;
end;

function TInspectHandler.ParseTextPosition(AParams: TJSONData;
  out AUri: string; out ALine, AChar: Int): Boolean;
var
  TextDoc, PosNode, LineNode, CharNode, UriNode: TJSONData;
begin
  Result := False;
  AUri := '';
  ALine := -1;
  AChar := -1;
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;
  TextDoc := AParams.FindPath('textDocument');
  if (TextDoc = nil) or (TextDoc.JSONType <> jtObject) then
    Exit;
  UriNode := TextDoc.FindPath('uri');
  if (UriNode = nil) or (UriNode.JSONType <> jtString) then
    Exit;
  AUri := UriNode.AsString;
  PosNode := AParams.FindPath('position');
  if (PosNode = nil) or (PosNode.JSONType <> jtObject) then
    Exit;
  LineNode := PosNode.FindPath('line');
  CharNode := PosNode.FindPath('character');
  if (LineNode = nil) or (LineNode.JSONType <> jtNumber) then
    Exit;
  if (CharNode = nil) or (CharNode.JSONType <> jtNumber) then
    Exit;
  ALine := Int(LineNode.AsInt64);
  AChar := Int(CharNode.AsInt64);
  Result := (AUri <> '') and (ALine >= 0) and (AChar >= 0);
end;

function TInspectHandler.HandleHover(AParams: TJSONData; ACancel: TCancelToken;
  out AResult: TJSONData): Boolean;
var
  Uri: string;
  Line, Char: Int;
  FileId: TFileId;
  Doc: TDocumentRecord;
  Off: Int;
  Snap: TAnalysisSnapshot;
  Hover: TInspectHover;
begin
  AResult := nil;
  Result := True;
  if FServer = nil then
    Exit;
  if not ParseTextPosition(AParams, Uri, Line, Char) then
    Exit;
  FileId := FServer.Documents.FindByUri(Uri);
  if FileId <= 0 then
    Exit;
  Doc := FServer.Documents.GetDocument(FileId);
  if (Doc = nil) or (Doc.SyncBroken) then
    Exit;
  if not Doc.LineIndex.PositionToOffset(MakeLspPosition(Line, Char),
    FServer.ClientCaps.PositionEncoding, Off) then
    Exit;
  if not Assigned(FSnapshotProvider) then
    Exit;
  Snap := FSnapshotProvider();
  if Snap = nil then
    Exit;
  try
    FileId := ResolveSnapshotFile(Snap, Uri);
    if FileId <= 0 then
      Exit;
    Hover := QueryInspectHover(Snap, FileId, Off, ACancel);
    try
      AResult := EncodeInspectHover(Hover, Doc.LineIndex,
        FServer.ClientCaps.PositionEncoding,
        FServer.ClientCaps.SupportsMarkdownHover);
    finally
      Hover.Free();
    end;
  finally
    Snap.Free();
  end;
end;

function TInspectHandler.HandleSignatureHelp(AParams: TJSONData;
  ACancel: TCancelToken; out AResult: TJSONData): Boolean;
var
  Uri: string;
  Line, Char: Int;
  FileId: TFileId;
  Doc: TDocumentRecord;
  Off: Int;
  Snap: TAnalysisSnapshot;
  Help: TInspectSigHelp;
begin
  AResult := nil;
  Result := True;
  if FServer = nil then
    Exit;
  { The LSP signature-help context (trigger kind, retrigger state) only
    hints when to request; the answer is recomputed from the buffer, so
    it is accepted and ignored. }
  if not ParseTextPosition(AParams, Uri, Line, Char) then
    Exit;
  FileId := FServer.Documents.FindByUri(Uri);
  if FileId <= 0 then
    Exit;
  Doc := FServer.Documents.GetDocument(FileId);
  if (Doc = nil) or (Doc.SyncBroken) then
    Exit;
  if not Doc.LineIndex.PositionToOffset(MakeLspPosition(Line, Char),
    FServer.ClientCaps.PositionEncoding, Off) then
    Exit;
  if not Assigned(FSnapshotProvider) then
    Exit;
  Snap := FSnapshotProvider();
  if Snap = nil then
    Exit;
  try
    FileId := ResolveSnapshotFile(Snap, Uri);
    if FileId <= 0 then
      Exit;
    Help := QueryInspectSignatureHelp(Snap, FileId, Off, ACancel);
    try
      AResult := EncodeInspectSignatureHelp(Help,
        FServer.ClientCaps.SupportsMarkdownHover);
    finally
      Help.Free();
    end;
  finally
    Snap.Free();
  end;
end;

function TInspectHandler.HandleRequest(const AMethod: string; AParams: TJSONData;
  ACancel: TCancelToken;
  out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  Result := False;
  if AMethod = 'textDocument/hover' then
  begin
    if HandleHover(AParams, ACancel, AResult) then
    begin
      AErrCode := 0;
      AErrMsg := '';
      Result := True;
    end;
  end
  else if AMethod = 'textDocument/signatureHelp' then
  begin
    if HandleSignatureHelp(AParams, ACancel, AResult) then
    begin
      AErrCode := 0;
      AErrMsg := '';
      Result := True;
    end;
  end;
end;

procedure TInspectHandler.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
begin
  { Stateless per request: overlay text and snapshots are read when the
    request arrives, so overlay edits need no eager work. }
end;

procedure TInspectHandler.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
end;

procedure TInspectHandler.OnWorkspaceChanged(const AAdded, ARemoved: TStringList;
  AServer: TObject);
begin
end;

end.
