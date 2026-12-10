{
  blaise-lsp - Hover and signature help (card F1) unit tests.

  Direct queries run against a TAnalysisHost with a marker-driven mock
  frontend, so fixture text and semantic facts stay consistent by
  construction. Protocol tests drive textDocument/hover and
  textDocument/signatureHelp through a real TLspServer with a snapshot
  provider, covering markdown and reduced-capability clients.
}
unit Lsp.Test.Inspect;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Project, Lsp.Server, Lsp.Facts,
  Lsp.Analysis,
  Lsp.Ide.Inspect;

const
  FIX_HOVER =
    'unit InspectHover;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'type'#10 +
    '  TCustomer = record'#10 +
    '    Name: string;'#10 +
    '  end;'#10 +
    ''#10 +
    'var'#10 +
    '  Customer: TCustomer;'#10 +
    ''#10 +
    '// Greets the given customer by name.'#10 +
    '// Second doc line.'#10 +
    'procedure Greet(Customer: TCustomer);'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    '// Greets the given customer by name.'#10 +
    '// Second doc line.'#10 +
    'procedure Greet(Customer: TCustomer);'#10 +
    'begin'#10 +
    'end;'#10 +
    ''#10 +
    'procedure Welcome;'#10 +
    'var'#10 +
    '  Helper: TCustomer;'#10 +
    'begin'#10 +
    '  Helper := Customer;'#10 +
    '  Greet(Helper);'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  FIX_OVERLOAD =
    'unit InspectOverload;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'function Add(A: Int; B: Int): Int; overload;'#10 +
    'function Add(A: Float; B: Float): Float; overload;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    '// Adds two integers.'#10 +
    'function Add(A: Int; B: Int): Int; overload;'#10 +
    'begin'#10 +
    '  Result := A + B;'#10 +
    'end;'#10 +
    ''#10 +
    '// Adds two floats.'#10 +
    'function Add(A: Float; B: Float): Float; overload;'#10 +
    'begin'#10 +
    '  Result := A + B;'#10 +
    'end;'#10 +
    ''#10 +
    'procedure Demo;'#10 +
    'var'#10 +
    '  R: Int;'#10 +
    'begin'#10 +
    '  R := Add(1, 2);'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  FIX_NESTED =
    'unit InspectNested;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'function Add(A: Int; B: Int): Int; overload;'#10 +
    'function Add(A: Float; B: Float): Float; overload;'#10 +
    'function Max(A: Int; B: Int): Int;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'function Add(A: Int; B: Int): Int; overload;'#10 +
    'begin'#10 +
    '  Result := A + B;'#10 +
    'end;'#10 +
    ''#10 +
    'function Max(A: Int; B: Int): Int;'#10 +
    'begin'#10 +
    '  if A > B then'#10 +
    '    Result := A'#10 +
    '  else'#10 +
    '    Result := B;'#10 +
    'end;'#10 +
    ''#10 +
    'procedure Demo;'#10 +
    'var'#10 +
    '  R, X, Y: Int;'#10 +
    'begin'#10 +
    '  R := Sys.Max(Add(1, X), Y);'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  FIX_UNFINISHED =
    'unit InspectUnfinished;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'function Add(A: Int; B: Int): Int; overload;'#10 +
    'function Add(A: Float; B: Float): Float; overload;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'procedure Demo;'#10 +
    'var'#10 +
    '  R: Int;'#10 +
    'begin'#10 +
    '  R := Add(1, '#10 +
    'end.'#10;

  FIX_BIF =
    'unit UsesBif;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'uses'#10 +
    '  BslStrings;'#10 +
    ''#10 +
    'function TitleOf(const S: string): string;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'function TitleOf(const S: string): string;'#10 +
    'begin'#10 +
    '  Result := BslUpper(S);'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  FIX_UNRESOLVED =
    'unit InspectBroken;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'procedure Demo;'#10 +
    'begin'#10 +
    '  Bogus(1, 2);'#10 +
    '  Missing := 1;'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

type
  TMockInspectFrontend = class(TObject, IAnalysisFrontend)
  public
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
  end;

  TTestLspInspect = class(TTestCase)
  private
    function OpenDirect(const AUri, AText: string;
      out ADirect: TDirectSnap): TFileId;
    procedure CloseDirect(var ADirect: TDirectSnap);
    function QueryOffset(const AText, ASub: string; AOcc: Int = 1;
      AAdvance: Int = 0): Int;
    function OffsetLine(const AText: string; AOffset: Int): Int;
    function OffsetCol(const AText: string; AOffset: Int): Int;
    function JsonEscape(const S: string): string;
    function FrameMsg(const ABody: string): string;
    function ReadAllFrames(const AData: string): TStringList;
    function HoverAt(ASnap: TAnalysisSnapshot; AFileId: TFileId;
      const AText, ASub: string; AOcc: Int = 1;
      AAdvance: Int = 0): TInspectHover;
    function SigHelpAt(ASnap: TAnalysisSnapshot; AFileId: TFileId;
      const AText, ASub: string; AOcc: Int = 1;
      AAdvance: Int = 0): TInspectSigHelp;
  published
    procedure TestHoverCallWithDocsMarkdown;
    procedure TestHoverDeclarationSite;
    procedure TestHoverPlaintextNegotiation;
    procedure TestHoverOverloadChosen;
    procedure TestHoverUnresolvedNull;
    procedure TestHoverBifOnly;
    procedure TestSigNestedInnerActiveArg;
    procedure TestSigQualifiedOuter;
    procedure TestSigUnfinishedCandidates;
    procedure TestSigBifOnly;
    procedure TestSigUnknownCalleeNull;
    procedure TestCapabilities;
    procedure TestCancelledAndSyncBroken;
    procedure TestHostSnapshotOmitsSyntax;
    procedure TestHandlerHoverAndSigHelp;
    procedure TestTranscriptHoverAndSigHelp;
    procedure TestTranscriptPlaintextFallback;
  end;

type
  TDirectSnap = record
    Store: TDocumentStore;
    SynMap: TDictionary<TFileId, TFileSyntaxFacts>;
    SemMap: TDictionary<string, TFileSemanticFacts>;
    Syn: TFileSyntaxFacts;
    Sem: TFileSemanticFacts;
    Snap: TAnalysisSnapshot;
    FileId: TFileId;
  end;

var
  GHost: TAnalysisHost;
  GStore: TDocumentStore;
  GSynMap: TDictionary<TFileId, TFileSyntaxFacts>;
  GSemMap: TDictionary<string, TFileSemanticFacts>;

implementation

function FindSub(const S, ASub: string; AOcc: Int): Int;
var
  I, Len, SubLen, Found: Int;
  Match: Boolean;
  J: Int;
begin
  Result := -1;
  Len := Length(S);
  SubLen := Length(ASub);
  Found := 0;
  if (SubLen = 0) or (SubLen > Len) then
    Exit;
  for I := 0 to Len - SubLen do
  begin
    Match := True;
    for J := 0 to SubLen - 1 do
    begin
      if OrdAt(S, I + J) <> OrdAt(ASub, J) then
      begin
        Match := False;
        Break;
      end;
    end;
    if Match then
    begin
      Inc(Found);
      if Found = AOcc then
        Exit(I);
    end;
  end;
end;

function TTestLspInspect.JsonEscape(const S: string): string;
var
  I: Int;
  Ch: string;
begin
  Result := '';
  for I := 0 to Length(S) - 1 do
  begin
    Ch := Copy(S, I, 1);
    if Ch = '\' then
      Result := Result + '\\'
    else if Ch = '"' then
      Result := Result + '\"'
    else if Ch = #10 then
      Result := Result + '\n'
    else if Ch = #13 then
      Result := Result + '\r'
    else if Ch = #9 then
      Result := Result + '\t'
    else
      Result := Result + Ch;
  end;
end;

procedure OffsetLineCol(const S: string; AOffset: Int;
  out ALine, ACol: Int);
var
  I, LineStart: Int;
begin
  ALine := 1;
  LineStart := 0;
  for I := 0 to AOffset - 1 do
  begin
    if (I >= 0) and (I < Length(S)) and (OrdAt(S, I) = Ord(#10)) then
    begin
      Inc(ALine);
      LineStart := I + 1;
    end;
  end;
  ACol := AOffset - LineStart + 1;
end;

procedure AddCommentTrivia(ASyn: TFileSyntaxFacts; const AText: string);
var
  I, Len, LineNo, LineStart, LineEnd: Int;
  LineText: string;
  Trv: TSyntaxTrivia;
begin
  Len := Length(AText);
  LineNo := 1;
  LineStart := 0;
  for I := 0 to Len do
  begin
    if (I = Len) or (OrdAt(AText, I) = Ord(#10)) then
    begin
      LineEnd := I;
      if (LineEnd > LineStart) and (OrdAt(AText, LineEnd - 1) = Ord(#13)) then
        Dec(LineEnd);
      LineText := Copy(AText, LineStart, LineEnd - LineStart);
      if (Length(LineText) >= 2) and (Copy(LineText, 0, 2) = '//') then
      begin
        Trv.Kind := strkComment;
        Trv.Span := MakeByteSpan(LineStart, LineEnd);
        Trv.Line := LineNo;
        Trv.Col := 1;
        Trv.Text := LineText;
        ASyn.Trivia.Add(Trv);
      end;
      LineStart := I + 1;
      Inc(LineNo);
    end;
  end;
end;

procedure AddIdentToken(ASyn: TFileSyntaxFacts; const AText: string;
  const AAnchor: string; AOcc, ANameOff: Int; const AName: string);
var
  AnchorOff, Line, Col: Int;
  Tok: TSyntaxToken;
begin
  AnchorOff := FindSub(AText, AAnchor, AOcc);
  if AnchorOff < 0 then
    Exit;
  OffsetLineCol(AText, AnchorOff + ANameOff, Line, Col);
  Tok.Kind := stkIdentifier;
  Tok.Text := AName;
  Tok.RawText := AName;
  Tok.Span := MakeByteSpan(AnchorOff + ANameOff,
    AnchorOff + ANameOff + Length(AName));
  Tok.Line := Line;
  Tok.Col := Col;
  Tok.FromEmbed := False;
  ASyn.Tokens.Add(Tok);
end;

function BuildSyntax(const AText: string; AFileId: TFileId;
  const AFilePath: string; ATextRev: Int64): TFileSyntaxFacts;
var
  Syn: TFileSyntaxFacts;
begin
  { Fixtures without published syntax exercise the line/name fallback. }
  if (Pos('InspectUnfinished', AText) > 0) or (Pos('InspectBroken', AText) > 0) then
    Exit(nil);
  Syn := TFileSyntaxFacts.Create(AFileId, AFilePath, ATextRev);
  AddCommentTrivia(Syn, AText);
  if Pos('InspectHover', AText) > 0 then
  begin
    AddIdentToken(Syn, AText, 'Greet(Helper', 1, 0, 'Greet');
    AddIdentToken(Syn, AText, 'procedure Greet', 2, 10, 'Greet');
    AddIdentToken(Syn, AText, ':= Customer', 1, 3, 'Customer');
    AddIdentToken(Syn, AText, 'Customer: TCustomer', 1, 0, 'Customer');
  end
  else if Pos('InspectOverload', AText) > 0 then
  begin
    AddIdentToken(Syn, AText, 'Add(1, 2)', 1, 0, 'Add');
    AddIdentToken(Syn, AText, 'function Add', 3, 9, 'Add');
    AddIdentToken(Syn, AText, 'function Add', 4, 9, 'Add');
  end
  else if Pos('InspectNested', AText) > 0 then
  begin
    AddIdentToken(Syn, AText, 'Add(1, X)', 1, 0, 'Add');
    AddIdentToken(Syn, AText, 'Sys.Max', 1, 4, 'Max');
  end
  else if Pos('UsesBif', AText) > 0 then
  begin
    AddIdentToken(Syn, AText, 'BslUpper(S)', 1, 0, 'BslUpper');
  end;
  Result := Syn;
end;

procedure AddDecl(ASem: TFileSemanticFacts; AFileId: TFileId;
  const AText, AUnit, AOwner, AName, ASig, AType: string;
  AKind: TSemanticDeclKind; const AAnchor: string; AOcc, ANameOff: Int;
  const ADeclKey: string; AArtifactOnly: Boolean);
var
  AnchorOff, Line, Col: Int;
  Decl: TSemanticDecl;
begin
  AnchorOff := FindSub(AText, AAnchor, AOcc);
  Line := 0;
  Col := 0;
  if AnchorOff >= 0 then
    OffsetLineCol(AText, AnchorOff + ANameOff, Line, Col);
  Decl.DeclKey := ADeclKey;
  Decl.FileId := AFileId;
  Decl.UnitName := AUnit;
  Decl.OwnerName := AOwner;
  Decl.Name := AName;
  Decl.Signature := ASig;
  Decl.TypeName := AType;
  Decl.DocComment := '';
  Decl.GenericOriginUnit := '';
  Decl.GenericOriginKey := '';
  Decl.Kind := AKind;
  Decl.Visibility := svPublic;
  Decl.IsInterfaceSection := False;
  Decl.IsStatic := False;
  Decl.IsVirtual := False;
  Decl.IsOverride := False;
  Decl.IsExternal := False;
  Decl.IsFromArtifactOnly := AArtifactOnly;
  Decl.Span := MakeByteSpan(0, 0);
  Decl.NameSpan := MakeByteSpan(0, 0);
  Decl.Line := Line;
  Decl.Col := Col;
  Decl.ImplDeclKey := '';
  Decl.IntfDeclKey := '';
  ASem.Decls.Add(Decl);
end;

procedure FixLastDeclNoSource(ASem: TFileSemanticFacts);
var
  Decl: TSemanticDecl;
begin
  if ASem.Decls.Count = 0 then
    Exit;
  Decl := ASem.Decls[ASem.Decls.Count - 1];
  Decl.Line := 0;
  Decl.Col := 0;
  ASem.Decls[ASem.Decls.Count - 1] := Decl;
end;

procedure AddRef(ASem: TFileSemanticFacts; AFileId: TFileId;
  const AText, AUnit, AName: string; const AAnchor: string; AOcc, ANameOff: Int;
  const ATargetKey, AChosenKey, AExprType: string; AKind: TSemanticRefKind);
var
  AnchorOff, Line, Col: Int;
  Ref: TSemanticRef;
begin
  AnchorOff := FindSub(AText, AAnchor, AOcc);
  if AnchorOff < 0 then
    Exit;
  OffsetLineCol(AText, AnchorOff + ANameOff, Line, Col);
  Ref.FileId := AFileId;
  Ref.UnitName := AUnit;
  Ref.Name := AName;
  Ref.TargetDeclKey := ATargetKey;
  Ref.TargetUnit := '';
  Ref.TargetQualified := '';
  Ref.ExprTypeName := AExprType;
  Ref.ChosenOverloadKey := AChosenKey;
  Ref.Kind := AKind;
  Ref.Span := MakeByteSpan(0, 0);
  Ref.Line := Line;
  Ref.Col := Col;
  Ref.IsVirtualCall := False;
  ASem.Refs.Add(Ref);
end;

function BuildSemantics(const AText: string; AFileId: TFileId;
  const AFilePath: string; ARev: Int64): TFileSemanticFacts;
var
  Sem: TFileSemanticFacts;
  UnitName: string;
begin
  if Pos('InspectHover', AText) > 0 then
    UnitName := 'InspectHover'
  else if Pos('InspectOverload', AText) > 0 then
    UnitName := 'InspectOverload'
  else if Pos('InspectNested', AText) > 0 then
    UnitName := 'InspectNested'
  else if Pos('InspectUnfinished', AText) > 0 then
    UnitName := 'InspectUnfinished'
  else if Pos('UsesBif', AText) > 0 then
    UnitName := 'UsesBif'
  else
    UnitName := 'InspectBroken';
  Sem := TFileSemanticFacts.Create(AFileId, UnitName, 'default', ARev);
  Sem.InterfaceFingerprint := 'f1-' + UnitName;
  if Pos('InspectHover', AText) > 0 then
  begin
    AddDecl(Sem, AFileId, AText, UnitName, UnitName, 'Greet',
      'procedure Greet(Customer: TCustomer)', '', sdkProcedure,
      'procedure Greet', 2, 10, 'InspectHover.Greet', False);
    AddDecl(Sem, AFileId, AText, UnitName, UnitName, 'Customer',
      '', 'TCustomer', sdkGlobalVar,
      'Customer: TCustomer', 1, 0, 'InspectHover.Customer', False);
    AddRef(Sem, AFileId, AText, UnitName, 'Greet', 'Greet(Helper', 1, 0,
      'InspectHover.Greet', 'InspectHover.Greet', '', srkCall);
    AddRef(Sem, AFileId, AText, UnitName, 'Customer', ':= Customer', 1, 3,
      'InspectHover.Customer', '', 'TCustomer', srkRead);
  end
  else if Pos('InspectOverload', AText) > 0 then
  begin
    AddDecl(Sem, AFileId, AText, UnitName, UnitName, 'Add',
      'function Add(A: Int; B: Int): Int', 'Int', sdkFunction,
      'function Add', 3, 9, 'InspectOverload.Add#int', False);
    AddDecl(Sem, AFileId, AText, UnitName, UnitName, 'Add',
      'function Add(A: Float; B: Float): Float', 'Float', sdkFunction,
      'function Add', 4, 9, 'InspectOverload.Add#float', False);
    AddRef(Sem, AFileId, AText, UnitName, 'Add', 'Add(1, 2)', 1, 0,
      'InspectOverload.Add#int', 'InspectOverload.Add#int', 'Int', srkCall);
  end
  else if Pos('InspectNested', AText) > 0 then
  begin
    AddDecl(Sem, AFileId, AText, UnitName, UnitName, 'Add',
      'function Add(A: Int; B: Int): Int', 'Int', sdkFunction,
      'function Add', 3, 9, 'InspectNested.Add#int', False);
    AddDecl(Sem, AFileId, AText, UnitName, UnitName, 'Add',
      'function Add(A: Float; B: Float): Float', 'Float', sdkFunction,
      'function Add', 2, 9, 'InspectNested.Add#float', False);
    AddDecl(Sem, AFileId, AText, 'Sys', 'Sys', 'Max',
      'function Max(A: Int; B: Int): Int', 'Int', sdkFunction,
      'function Max', 2, 9, 'Sys.Max', False);
    AddRef(Sem, AFileId, AText, UnitName, 'Add', 'Add(1, X)', 1, 0,
      'InspectNested.Add#int', 'InspectNested.Add#int', 'Int', srkCall);
    AddRef(Sem, AFileId, AText, UnitName, 'Max', 'Sys.Max', 1, 4,
      'Sys.Max', 'Sys.Max', 'Int', srkCall);
  end
  else if Pos('InspectUnfinished', AText) > 0 then
  begin
    AddDecl(Sem, AFileId, AText, UnitName, UnitName, 'Add',
      'function Add(A: Int; B: Int): Int', 'Int', sdkFunction,
      'function Add', 1, 9, 'InspectUnfinished.Add#int', False);
    AddDecl(Sem, AFileId, AText, UnitName, UnitName, 'Add',
      'function Add(A: Float; B: Float): Float', 'Float', sdkFunction,
      'function Add', 2, 9, 'InspectUnfinished.Add#float', False);
  end
  else if Pos('UsesBif', AText) > 0 then
  begin
    AddDecl(Sem, AFileId, AText, 'BslStrings', 'BslStrings', 'BslUpper',
      'function BslUpper(const S: string): string', 'string', sdkFunction,
      'BslUpper(S)', 1, 0, 'BslStrings.BslUpper', True);
    FixLastDeclNoSource(Sem);
    AddRef(Sem, AFileId, AText, UnitName, 'BslUpper', 'BslUpper(S)', 1, 0,
      'BslStrings.BslUpper', 'BslStrings.BslUpper', 'string', srkCall);
  end
  else
  begin
    AddRef(Sem, AFileId, AText, UnitName, 'Bogus', 'Bogus(1, 2)', 1, 0,
      '', '', '', srkUnresolved);
    AddRef(Sem, AFileId, AText, UnitName, 'Missing', 'Missing := 1', 1, 0,
      '', '', '', srkUnresolved);
  end;
  Result := Sem;
end;

function TMockInspectFrontend.ParseFileSyntax(AFileId: TFileId;
  const AFilePath, ASource: string;
  ATextRev: Int64; ADefines: TStringList;
  const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
begin
  Result := BuildSyntax(ASource, AFileId, AFilePath, ATextRev);
end;

function TMockInspectFrontend.AnalyseFileSemantics(AFileId: TFileId;
  const AFilePath, ASource: string;
  AContext: TCompilationContext;
  const AOverlays: TDictionary<string, string>;
  ARev: Int64): TFileSemanticFacts;
begin
  Result := BuildSemantics(ASource, AFileId, AFilePath, ARev);
end;

{ TTestLspInspect helpers }

function TTestLspInspect.OpenDirect(const AUri, AText: string;
  out ADirect: TDirectSnap): TFileId;
begin
  ADirect.Store := TDocumentStore.Create();
  ADirect.FileId := ADirect.Store.DidOpen(AUri, 'blaise', 1, AText);
  ADirect.Syn := BuildSyntax(AText, ADirect.FileId, AUri, 1);
  ADirect.Sem := BuildSemantics(AText, ADirect.FileId, AUri, 1);
  ADirect.SynMap := TDictionary<TFileId, TFileSyntaxFacts>.Create();
  if ADirect.Syn <> nil then
    ADirect.SynMap[ADirect.FileId] := ADirect.Syn;
  ADirect.SemMap := TDictionary<string, TFileSemanticFacts>.Create();
  ADirect.SemMap['default'] := ADirect.Sem;
  ADirect.Snap := TAnalysisSnapshot.Create(1, nil, ADirect.Store, nil,
    ADirect.SynMap, ADirect.SemMap);
  Result := ADirect.FileId;
end;

procedure TTestLspInspect.CloseDirect(var ADirect: TDirectSnap);
begin
  ADirect.Snap.Free();
  ADirect.Sem.Free();
  if ADirect.Syn <> nil then
    ADirect.Syn.Free();
  ADirect.SemMap.Free();
  ADirect.SynMap.Free();
  ADirect.Store.Free();
end;

{ Host-backed snapshot through the mock frontend. Used only where the
  host path itself is under test; feature tests use OpenDirect. }
function OpenHostLocal(const AUri, AText: string; out AHost: TAnalysisHost;
  out AFrontend: TMockInspectFrontend): TFileId;
begin
  AFrontend := TMockInspectFrontend.Create();
  AHost := TAnalysisHost.Create(AFrontend);
  Result := AHost.ApplyDocumentOpen(AUri, 'blaise', 1, AText);
end;

{ Fresh non-owning snapshot shell over the test-global maps. The wire
  adapter frees each shell; the maps stay owned by the test. }
function DirectShell: TAnalysisSnapshot;
begin
  Result := TAnalysisSnapshot.Create(1, nil, GStore, nil, GSynMap, GSemMap);
end;

function TTestLspInspect.QueryOffset(const AText, ASub: string; AOcc: Int;
  AAdvance: Int): Int;
begin
  Result := FindSub(AText, ASub, AOcc);
  if Result >= 0 then
    Result := Result + AAdvance;
end;

function TTestLspInspect.OffsetLine(const AText: string; AOffset: Int): Int;
var
  Col: Int;
begin
  OffsetLineCol(AText, AOffset, Result, Col);
end;

function TTestLspInspect.OffsetCol(const AText: string; AOffset: Int): Int;
var
  Line: Int;
begin
  OffsetLineCol(AText, AOffset, Line, Result);
end;


function TTestLspInspect.FrameMsg(const ABody: string): string;
begin
  Result := 'Content-Length: ' + IntToStr(Length(ABody)) + #13#10#13#10 + ABody;
end;

function TTestLspInspect.ReadAllFrames(const AData: string): TStringList;
var
  InStream: TMemoryInputStream;
  Reader: TLspFrameReader;
  Body: string;
  Status: TLspFrameStatus;
begin
  Result := TStringList.Create();
  InStream := TMemoryInputStream.Create(AData);
  try
    Reader := TLspFrameReader.Create(InStream);
    try
      while True do
      begin
        Status := Reader.ReadFrame(Body);
        if Status <> frOk then
          Break;
        Result.Add(Body);
      end;
    finally
      Reader.Free();
    end;
  finally
    InStream.Free();
  end;
end;

function TTestLspInspect.HoverAt(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  const AText, ASub: string; AOcc: Int;
  AAdvance: Int): TInspectHover;
var
  Off: Int;
begin
  Off := QueryOffset(AText, ASub, AOcc, AAdvance);
  AssertTrue('Fixture offset found for ' + ASub, Off >= 0);
  Result := QueryInspectHover(ASnap, AFileId, Off, nil);
end;

function TTestLspInspect.SigHelpAt(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  const AText, ASub: string; AOcc: Int;
  AAdvance: Int): TInspectSigHelp;
var
  Off: Int;
begin
  Off := QueryOffset(AText, ASub, AOcc, AAdvance);
  AssertTrue('Fixture offset found for ' + ASub, Off >= 0);
  Result := QueryInspectSignatureHelp(ASnap, AFileId, Off, nil);
end;

{ TTestLspInspect tests }

procedure TTestLspInspect.TestHoverCallWithDocsMarkdown;
var
  D: TDirectSnap;
  FileId: TFileId;
  Off: Int;
  Hover: TInspectHover;
  Idx: TLineIndex;
  Res, Node: TJSONData;
begin
  FileId := OpenDirect('file:///hover.pas', FIX_HOVER, D);
  try
    Off := QueryOffset(FIX_HOVER, 'Greet(Helper', 1, 2);
    Hover := QueryInspectHover(D.Snap, FileId, Off, nil);
    try
      AssertTrue('Hover found on the call', Hover.Found);
      AssertEquals('Authored name', 'Greet', Hover.Name);
      AssertEquals('Authored signature', 'procedure Greet(Customer: TCustomer)',
        Hover.Signature);
      AssertTrue('Adjacent docs kept', Hover.HasDoc);
      AssertTrue('Doc first line',
        FindSub(Hover.DocText, 'Greets the given customer by name.', 1) >= 0);
      AssertTrue('Doc second line',
        FindSub(Hover.DocText, 'Second doc line.', 1) >= 0);
      AssertTrue('Use-site span kept', Hover.HasSpan);
      AssertTrue('Not artifact-only', not Hover.IsArtifactOnly);
      Idx := D.Snap.GetLineIndex(FileId);
      AssertTrue('Line index available', Idx <> nil);
      Res := EncodeInspectHover(Hover, Idx, peUtf16, True);
      try
        AssertTrue('Hover encodes an object',
          (Res <> nil) and (Res.JSONType = jtObject));
        Node := Res.FindPath('contents.kind');
        AssertTrue('Markdown kind negotiated', (Node <> nil) and
          (Node.JSONType = jtString) and (Node.AsString = 'markdown'));
        Node := Res.FindPath('contents.value');
        AssertTrue('Markdown value present', (Node <> nil) and
          (Node.JSONType = jtString));
        AssertTrue('Value carries a blaise fence',
          FindSub(Node.AsString, '```blaise', 1) >= 0);
        AssertTrue('Value carries the signature',
          FindSub(Node.AsString, 'procedure Greet(Customer: TCustomer)', 1) >= 0);
        AssertTrue('Value carries the docs',
          FindSub(Node.AsString, 'Second doc line.', 1) >= 0);
        Node := Res.FindPath('range.start.line');
        AssertTrue('Range start line present', (Node <> nil) and
          (Node.JSONType = jtNumber));
        AssertEquals('Range starts on the call line',
          Int64(OffsetLine(FIX_HOVER, Off) - 1), Node.AsInt64);
      finally
        Res.Free();
      end;
    finally
      Hover.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspInspect.TestHoverDeclarationSite;
var
  D: TDirectSnap;
  FileId: TFileId;
  Hover: TInspectHover;
  Res, Node: TJSONData;
begin
  FileId := OpenDirect('file:///hover.pas', FIX_HOVER, D);
  try
    Hover := HoverAt(D.Snap, FileId, FIX_HOVER, 'procedure Greet', 2, 11);
    try
      AssertTrue('Hover found on the declaration heading', Hover.Found);
      AssertEquals('Authored signature', 'procedure Greet(Customer: TCustomer)',
        Hover.Signature);
      AssertTrue('Impl docs kept', Hover.HasDoc);
      AssertTrue('Impl doc text',
        FindSub(Hover.DocText, 'Greets the given customer by name.', 1) >= 0);
    finally
      Hover.Free();
    end;
    Hover := HoverAt(D.Snap, FileId, FIX_HOVER, ':= Customer', 1, 3);
    try
      AssertTrue('Hover found on the variable use', Hover.Found);
      AssertEquals('Declared type preserved', 'TCustomer', Hover.TypeName);
      AssertEquals('Kind label', 'variable', Hover.KindLabel);
      Res := EncodeInspectHover(Hover, nil, peUtf16, False);
      try
        Node := Res.FindPath('contents.value');
        AssertTrue('Name and type line rendered', (Node <> nil) and
          (Node.JSONType = jtString) and
          (FindSub(Node.AsString, 'Customer: TCustomer', 1) >= 0));
      finally
        Res.Free();
      end;
    finally
      Hover.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspInspect.TestHoverPlaintextNegotiation;
var
  D: TDirectSnap;
  FileId: TFileId;
  Hover: TInspectHover;
  Res, Node: TJSONData;
begin
  FileId := OpenDirect('file:///hover.pas', FIX_HOVER, D);
  try
    Hover := HoverAt(D.Snap, FileId, FIX_HOVER, 'Greet(Helper', 1, 2);
    try
      AssertTrue('Hover found', Hover.Found);
      Res := EncodeInspectHover(Hover, nil, peUtf16, False);
      try
        Node := Res.FindPath('contents.kind');
        AssertTrue('Plaintext kind negotiated', (Node <> nil) and
          (Node.JSONType = jtString) and (Node.AsString = 'plaintext'));
        Node := Res.FindPath('contents.value');
        AssertTrue('Plaintext value present', (Node <> nil) and
          (Node.JSONType = jtString));
        AssertTrue('Plaintext carries the signature',
          FindSub(Node.AsString, 'procedure Greet(Customer: TCustomer)', 1) >= 0);
        AssertTrue('Plaintext carries the docs',
          FindSub(Node.AsString, 'Greets the given customer by name.', 1) >= 0);
        AssertTrue('Plaintext has no code fence',
          FindSub(Node.AsString, '```', 1) < 0);
        AssertTrue('Range omitted without an index',
          Res.FindPath('range') = nil);
      finally
        Res.Free();
      end;
    finally
      Hover.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspInspect.TestHoverOverloadChosen;
var
  D: TDirectSnap;
  FileId: TFileId;
  Hover: TInspectHover;
begin
  FileId := OpenDirect('file:///over.pas', FIX_OVERLOAD, D);
  try
    Hover := HoverAt(D.Snap, FileId, FIX_OVERLOAD, 'Add(1, 2)', 1, 1);
    try
      AssertTrue('Hover found on the overloaded call', Hover.Found);
      AssertEquals('Chosen authored signature',
        'function Add(A: Int; B: Int): Int', Hover.Signature);
      AssertTrue('Chosen overload docs', Hover.HasDoc);
      AssertTrue('Integer doc text',
        FindSub(Hover.DocText, 'Adds two integers.', 1) >= 0);
      AssertTrue('Float doc excluded',
        FindSub(Hover.DocText, 'Adds two floats.', 1) < 0);
    finally
      Hover.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspInspect.TestHoverUnresolvedNull;
var
  D: TDirectSnap;
  FileId: TFileId;
  Hover: TInspectHover;
begin
  FileId := OpenDirect('file:///broken.pas', FIX_UNRESOLVED, D);
  try
    Hover := HoverAt(D.Snap, FileId, FIX_UNRESOLVED, 'Bogus(1, 2)', 1, 2);
    try
      AssertTrue('Unresolved name yields no hover', not Hover.Found);
    finally
      Hover.Free();
    end;
    Hover := HoverAt(D.Snap, FileId, FIX_UNRESOLVED, 'Bogus(1, 2)', 1, 6);
    try
      AssertTrue('Literal without binding yields no hover', not Hover.Found);
    finally
      Hover.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspInspect.TestHoverBifOnly;
var
  D: TDirectSnap;
  FileId: TFileId;
  Hover: TInspectHover;
begin
  FileId := OpenDirect('file:///usesbif.pas', FIX_BIF, D);
  try
    Hover := HoverAt(D.Snap, FileId, FIX_BIF, 'BslUpper(S)', 1, 2);
    try
      AssertTrue('BIF-only symbol hovers', Hover.Found);
      AssertEquals('BIF signature',
        'function BslUpper(const S: string): string', Hover.Signature);
      AssertTrue('Artifact-only flagged', Hover.IsArtifactOnly);
      AssertTrue('No invented docs', not Hover.HasDoc);
      AssertTrue('Use-site span kept', Hover.HasSpan);
    finally
      Hover.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspInspect.TestSigNestedInnerActiveArg;
var
  D: TDirectSnap;
  FileId: TFileId;
  Help: TInspectSigHelp;
begin
  FileId := OpenDirect('file:///nested.pas', FIX_NESTED, D);
  try
    Help := SigHelpAt(D.Snap, FileId, FIX_NESTED, 'Add(1, X)', 1, 6);
    try
      AssertTrue('Signature help inside the nested call', Help.Found);
      AssertEquals('Inner callee', 'Add', Help.CalleeName);
      AssertTrue('Nested finished call', not Help.IsUnfinished);
      AssertEquals('Second argument active', Int64(1), Int64(Help.ActiveParameter));
      AssertEquals('Both overloads listed', Int64(2), Int64(Help.Signatures.Count));
      AssertEquals('Chosen overload first',
        'function Add(A: Int; B: Int): Int', Help.Signatures[0].LabelText);
      AssertEquals('Float overload second',
        'function Add(A: Float; B: Float): Float', Help.Signatures[1].LabelText);
      AssertEquals('Chosen signature active', Int64(0), Int64(Help.ActiveSignature));
      AssertEquals('Two parameters parsed', Int64(2),
        Int64(Help.Signatures[0].Params.Count));
      AssertEquals('First parameter label', 'A: Int',
        Help.Signatures[0].Params[0]);
    finally
      Help.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspInspect.TestSigQualifiedOuter;
var
  D: TDirectSnap;
  FileId: TFileId;
  Help: TInspectSigHelp;
begin
  FileId := OpenDirect('file:///nested.pas', FIX_NESTED, D);
  try
    Help := SigHelpAt(D.Snap, FileId, FIX_NESTED, 'X), Y', 1, 4);
    try
      AssertTrue('Signature help in the outer call', Help.Found);
      AssertEquals('Qualifier stripped', 'Max', Help.CalleeName);
      AssertTrue('Outer call finished', not Help.IsUnfinished);
      AssertEquals('Second argument active', Int64(1), Int64(Help.ActiveParameter));
      AssertEquals('Anchored to the qualified overload family', Int64(1),
        Int64(Help.Signatures.Count));
      AssertEquals('Qualified signature',
        'function Max(A: Int; B: Int): Int', Help.Signatures[0].LabelText);
    finally
      Help.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspInspect.TestSigUnfinishedCandidates;
var
  D: TDirectSnap;
  FileId: TFileId;
  Help: TInspectSigHelp;
  Hover: TInspectHover;
begin
  FileId := OpenDirect('file:///unfinished.pas', FIX_UNFINISHED, D);
  try
    Help := SigHelpAt(D.Snap, FileId, FIX_UNFINISHED, '  R := Add(1, ', 1,
      Length('  R := Add(1, '));
    try
      AssertTrue('Unfinished call yields help', Help.Found);
      AssertTrue('Marked unfinished', Help.IsUnfinished);
      AssertEquals('Viable candidates listed', Int64(2),
        Int64(Help.Signatures.Count));
      AssertEquals('Second argument active', Int64(1), Int64(Help.ActiveParameter));
      AssertEquals('First candidate active', Int64(0), Int64(Help.ActiveSignature));
    finally
      Help.Free();
    end;
    { No syntax facts here: hover falls back to line/name matching. }
    Hover := HoverAt(D.Snap, FileId, FIX_UNFINISHED, 'function Add', 1, 10);
    try
      AssertTrue('Fallback hover finds the declaration', Hover.Found);
      AssertEquals('Fallback signature',
        'function Add(A: Int; B: Int): Int', Hover.Signature);
      AssertTrue('Fallback hover has no span', not Hover.HasSpan);
    finally
      Hover.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspInspect.TestSigBifOnly;
var
  D: TDirectSnap;
  FileId: TFileId;
  Help: TInspectSigHelp;
begin
  FileId := OpenDirect('file:///usesbif.pas', FIX_BIF, D);
  try
    Help := SigHelpAt(D.Snap, FileId, FIX_BIF, 'BslUpper(S)', 1, 9);
    try
      AssertTrue('BIF-only signature help', Help.Found);
      AssertEquals('One BIF candidate', Int64(1), Int64(Help.Signatures.Count));
      AssertEquals('BIF label',
        'function BslUpper(const S: string): string',
        Help.Signatures[0].LabelText);
      AssertEquals('BIF parameter parsed', Int64(1),
        Int64(Help.Signatures[0].Params.Count));
      AssertTrue('BIF has no docs', not Help.Signatures[0].HasDoc);
      AssertEquals('First argument active', Int64(0), Int64(Help.ActiveParameter));
    finally
      Help.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspInspect.TestSigUnknownCalleeNull;
var
  D: TDirectSnap;
  FileId: TFileId;
  Help: TInspectSigHelp;
begin
  FileId := OpenDirect('file:///broken.pas', FIX_UNRESOLVED, D);
  try
    Help := SigHelpAt(D.Snap, FileId, FIX_UNRESOLVED, 'Bogus(1,', 1, 8);
    try
      AssertTrue('Unknown callee yields no help', not Help.Found);
    finally
      Help.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspInspect.TestCapabilities;
var
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TInspectHandler;
  Caps: TClientCapabilities;
  CapsObj: TJSONObject;
  Node: TJSONData;
begin
  InStream := TMemoryInputStream.Create('');
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := TInspectHandler.Create(Server);
      try
        Caps := TClientCapabilities.Create();
        try
          CapsObj := TJSONObject.Create();
          try
            Handler.PopulateServerCapabilities(Caps, CapsObj);
            Node := CapsObj.FindPath('hoverProvider');
            AssertTrue('hoverProvider advertised', (Node <> nil) and
              (Node.JSONType = jtBoolean) and Node.AsBoolean);
            Node := CapsObj.FindPath('signatureHelpProvider.triggerCharacters');
            AssertTrue('Trigger characters advertised', (Node <> nil) and
              (Node.JSONType = jtArray) and (TJSONArray(Node).Count = 2));
            AssertEquals('Paren trigger', '(',
              TJSONArray(Node).Items[0].AsString);
            AssertEquals('Comma trigger', ',',
              TJSONArray(Node).Items[1].AsString);
          finally
            CapsObj.Free();
          end;
        finally
          Caps.Free();
        end;
      finally
        Handler.Free();
      end;
    finally
      Server.Free();
    end;
  finally
    OutStream.Free();
    InStream.Free();
  end;
end;

procedure TTestLspInspect.TestCancelledAndSyncBroken;
var
  Host: TAnalysisHost;
  Frontend: TMockInspectFrontend;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Cancel: TCancelToken;
  Hover: TInspectHover;
  Help: TInspectSigHelp;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
  Applied: Boolean;
  Off: Int;
begin
  FileId := OpenHostLocal('file:///hover.pas', FIX_HOVER, Host, Frontend);
  try
    Cancel := TCancelToken.Create();
    try
      Cancel.Cancel();
      Snap := Host.CreateSnapshot();
      try
        Off := QueryOffset(FIX_HOVER, 'Greet(Helper', 1, 2);
        Hover := QueryInspectHover(Snap, FileId, Off, Cancel);
        try
          AssertTrue('Cancelled hover reports nothing', not Hover.Found);
        finally
          Hover.Free();
        end;
        Help := QueryInspectSignatureHelp(Snap, FileId, Off, Cancel);
        try
          AssertTrue('Cancelled signature help reports nothing', not Help.Found);
        finally
          Help.Free();
        end;
      finally
        Snap.Free();
      end;
    finally
      Cancel.Free();
    end;
    Changes[0].HasRange := True;
    Changes[0].Range.StartPos := MakeLspPosition(99, 0);
    Changes[0].Range.EndPos := MakeLspPosition(99, 0);
    Changes[0].NewText := 'x';
    Applied := Host.ApplyDocumentChange('file:///hover.pas', 2, Changes,
      peUtf16, Err);
    AssertTrue('Invalid range rejected', not Applied);
    Snap := Host.CreateSnapshot();
    try
      Off := QueryOffset(FIX_HOVER, 'Greet(Helper', 1, 2);
      Hover := QueryInspectHover(Snap, FileId, Off, nil);
      try
        AssertTrue('Desynchronized answers suspended', not Hover.Found);
      finally
        Hover.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspInspect.TestHostSnapshotOmitsSyntax;
var
  Host: TAnalysisHost;
  Frontend: TMockInspectFrontend;
  D: TDirectSnap;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Hover: TInspectHover;
  Off: Int;
begin
  { Host snapshots publish syntax facts; a semantics-only snapshot (as
    served while a file has no successful parse) still answers hover from
    line/name matching. }
  FileId := OpenHostLocal('file:///over.pas', FIX_OVERLOAD, Host, Frontend);
  try
    Snap := Host.CreateSnapshot();
    try
      AssertTrue('Host snapshot exists', Snap <> nil);
      AssertTrue('Host publishes syntax facts',
        Snap.GetSyntax(FileId, nil) <> nil);
      AssertTrue('Host publishes semantics', Snap.GetSemantics(FileId, nil) <> nil);
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;

  FileId := OpenDirect('file:///over.pas', FIX_OVERLOAD, D);
  try
    AssertTrue('Direct snapshot opened', FileId > 0);
    if D.Syn <> nil then
    begin
      D.SynMap.Remove(FileId);
      D.Syn.Free();
    end;
    AssertTrue('Semantics-only snapshot carries no syntax',
      D.Snap.GetSyntax(FileId, nil) = nil);
    Off := QueryOffset(FIX_OVERLOAD, 'function Add', 3, 10);
    Hover := QueryInspectHover(D.Snap, FileId, Off, nil);
    try
      AssertTrue('Fallback hover answers without syntax', Hover.Found);
      AssertEquals('Fallback signature',
        'function Add(A: Int; B: Int): Int', Hover.Signature);
    finally
      Hover.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspInspect.TestHandlerHoverAndSigHelp;
var
  D: TDirectSnap;
  FileId: TFileId;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TInspectHandler;
  HandlerIntf: ILspRequestHandler;
  Params, TextDoc, PosObj: TJSONObject;
  Res, Node: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  Off: Int;
begin
  FileId := OpenDirect('file:///over.pas', FIX_OVERLOAD, D);
  GStore := D.Store;
  GSynMap := D.SynMap;
  GSemMap := D.SemMap;
  try
    AssertTrue('Host registered the document', FileId > 0);
    InStream := TMemoryInputStream.Create('');
    OutStream := TMemoryOutputStream.Create();
    try
      Server := TLspServer.Create(InStream, OutStream, nil);
      try
        Handler := TInspectHandler.Create(Server);
        HandlerIntf := Handler;
        Server.Handler := HandlerIntf;
        Handler.SnapshotProvider := function: TAnalysisSnapshot
        begin
          Result := DirectShell();
        end;
        Server.Documents.DidOpen('file:///over.pas', 'blaise', 1, FIX_OVERLOAD);
        Server.ClientCaps.SupportsMarkdownHover := True;
        Off := FindSub(FIX_OVERLOAD, 'Add(1, 2)', 1) + 1;
        Params := TJSONObject.Create();
        TextDoc := TJSONObject.Create();
        TextDoc.Add('uri', 'file:///over.pas');
        Params.Add('textDocument', TextDoc);
        PosObj := TJSONObject.Create();
        PosObj.Add('line', Int64(OffsetLine(FIX_OVERLOAD, Off) - 1));
        PosObj.Add('character', Int64(OffsetCol(FIX_OVERLOAD, Off) - 1));
        Params.Add('position', PosObj);
        try
          AssertTrue('Hover handled',
            Handler.HandleRequest('textDocument/hover', Params, nil,
              Res, ErrCode, ErrMsg));
          try
            AssertEquals('No error', Int64(0), Int64(ErrCode));
            AssertTrue('Hover object returned', (Res <> nil) and
              (Res.JSONType = jtObject));
            Node := Res.FindPath('contents.value');
            AssertTrue('Chosen signature in handler hover', (Node <> nil) and
              (Node.JSONType = jtString) and
              (FindSub(Node.AsString, 'function Add(A: Int; B: Int): Int', 1) >= 0));
          finally
            Res.Free();
          end;
          Off := FindSub(FIX_OVERLOAD, 'Add(1, 2)', 1) + Length('Add(1,');
          Params.Free();
          Params := TJSONObject.Create();
          TextDoc := TJSONObject.Create();
          TextDoc.Add('uri', 'file:///over.pas');
          Params.Add('textDocument', TextDoc);
          PosObj := TJSONObject.Create();
          PosObj.Add('line', Int64(OffsetLine(FIX_OVERLOAD, Off) - 1));
          PosObj.Add('character', Int64(OffsetCol(FIX_OVERLOAD, Off) - 1));
          Params.Add('position', PosObj);
          AssertTrue('Signature help handled',
            Handler.HandleRequest('textDocument/signatureHelp', Params, nil,
              Res, ErrCode, ErrMsg));
          try
            AssertEquals('No error', Int64(0), Int64(ErrCode));
            Node := Res.FindPath('activeParameter');
            AssertTrue('Active parameter present', (Node <> nil) and
              (Node.JSONType = jtNumber));
            AssertEquals('Second argument active', Int64(1), Node.AsInt64);
          finally
            Res.Free();
          end;
        finally
          Params.Free();
        end;
      finally
        Server.Free();
      end;
    finally
      OutStream.Free();
      InStream.Free();
    end;
  finally
    GStore := nil;
  GSynMap := nil;
  GSemMap := nil;
    CloseDirect(D);
  end;
end;

procedure TTestLspInspect.TestTranscriptHoverAndSigHelp;
var
  D: TDirectSnap;
  FileId: TFileId;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TInspectHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I, HoverLine, HoverChar, SigLine, SigChar, SigCount: Int;
  Node: TJSONData;
  HoverSeen, SigSeen: Boolean;
begin
  FileId := OpenDirect('file:///over.pas', FIX_OVERLOAD, D);
  GStore := D.Store;
  GSynMap := D.SynMap;
  GSemMap := D.SemMap;
  try
    AssertTrue('Host registered the document', FileId > 0);
    HoverLine := OffsetLine(FIX_OVERLOAD, FindSub(FIX_OVERLOAD, 'Add(1, 2)', 1) + 1) - 1;
    HoverChar := OffsetCol(FIX_OVERLOAD, FindSub(FIX_OVERLOAD, 'Add(1, 2)', 1) + 1) - 1;
    SigLine := OffsetLine(FIX_OVERLOAD, FindSub(FIX_OVERLOAD, 'Add(1, 2)', 1) +
      Length('Add(1,')) - 1;
    SigChar := OffsetCol(FIX_OVERLOAD, FindSub(FIX_OVERLOAD, 'Add(1, 2)', 1) +
      Length('Add(1,')) - 1;
    InputData :=
      FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"textDocument":{"hover":{"contentFormat":["markdown","plaintext"]}}}}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///over.pas","languageId":"blaise","version":1,"text":"' +
        JsonEscape(FIX_OVERLOAD) + '"}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///over.pas"},"position":{"line":' +
        IntToStr(HoverLine) + ',"character":' + IntToStr(HoverChar) + '}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":3,"method":"textDocument/signatureHelp","params":{"textDocument":{"uri":"file:///over.pas"},"position":{"line":' +
        IntToStr(SigLine) + ',"character":' + IntToStr(SigChar) + '}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":4,"method":"shutdown","params":null}') +
      FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

    InStream := TMemoryInputStream.Create(InputData);
    OutStream := TMemoryOutputStream.Create();
    try
      Server := TLspServer.Create(InStream, OutStream, nil);
      try
        Handler := TInspectHandler.Create(Server);
        HandlerIntf := Handler;
        Server.Handler := HandlerIntf;
        Handler.SnapshotProvider := function: TAnalysisSnapshot
        begin
          Result := DirectShell();
        end;
        ExitCode := Server.Run();
        AssertEquals('Clean exit after shutdown', Int64(0), Int64(ExitCode));
      finally
        Server.Free();
      end;

      Frames := ReadAllFrames(OutStream.ToString());
      try
        HoverSeen := False;
        SigSeen := False;
        for I := 0 to Frames.Count - 1 do
        begin
          if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
            Continue;
          try
            if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
            begin
              AssertTrue('Hover response carries a result', Msg.Result <> nil);
              Node := Msg.Result.FindPath('contents.kind');
              AssertTrue('Markdown negotiated over stdio', (Node <> nil) and
                (Node.AsString = 'markdown'));
              Node := Msg.Result.FindPath('contents.value');
              AssertTrue('Overload signature over stdio', (Node <> nil) and
                (FindSub(Node.AsString, 'function Add(A: Int; B: Int): Int', 1) >= 0));
              HoverSeen := True;
            end
            else if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(3)) then
            begin
              AssertTrue('SigHelp response carries a result', Msg.Result <> nil);
              Node := Msg.Result.FindPath('signatures');
              AssertTrue('Two signatures over stdio', (Node <> nil) and
                (Node.JSONType = jtArray) and (TJSONArray(Node).Count = 2));
              SigCount := TJSONArray(Node).Count;
              AssertEquals('Two signatures', Int64(2), Int64(SigCount));
              Node := Msg.Result.FindPath('signatures');
              AssertTrue('Chosen overload first over stdio',
                FindSub(TJSONArray(Node).Items[0].FindPath('label').AsString,
                  'function Add(A: Int; B: Int): Int', 1) >= 0);
              Node := Msg.Result.FindPath('activeParameter');
              AssertTrue('Active parameter present', Node <> nil);
              AssertEquals('Second argument active', Int64(1), Node.AsInt64);
              SigSeen := True;
            end;
          finally
            if Msg.Params <> nil then
              Msg.Params.Free();
            if Msg.Result <> nil then
              Msg.Result.Free();
            if Msg.ErrorData <> nil then
              Msg.ErrorData.Free();
          end;
        end;
        AssertTrue('Hover response frame observed', HoverSeen);
        AssertTrue('Signature-help response frame observed', SigSeen);
      finally
        Frames.Free();
      end;
    finally
      OutStream.Free();
      InStream.Free();
    end;
  finally
    GStore := nil;
  GSynMap := nil;
  GSemMap := nil;
    CloseDirect(D);
  end;
end;

procedure TTestLspInspect.TestTranscriptPlaintextFallback;
var
  D: TDirectSnap;
  FileId: TFileId;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TInspectHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I, HoverLine, HoverChar: Int;
  Node: TJSONData;
  HoverSeen: Boolean;
begin
  FileId := OpenDirect('file:///hover.pas', FIX_HOVER, D);
  GStore := D.Store;
  GSynMap := D.SynMap;
  GSemMap := D.SemMap;
  try
    AssertTrue('Host registered the document', FileId > 0);
    HoverLine := OffsetLine(FIX_HOVER, FindSub(FIX_HOVER, 'Greet(Helper', 1) + 2) - 1;
    HoverChar := OffsetCol(FIX_HOVER, FindSub(FIX_HOVER, 'Greet(Helper', 1) + 2) - 1;
    InputData :=
      FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///hover.pas","languageId":"blaise","version":1,"text":"' +
        JsonEscape(FIX_HOVER) + '"}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///hover.pas"},"position":{"line":' +
        IntToStr(HoverLine) + ',"character":' + IntToStr(HoverChar) + '}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":3,"method":"shutdown","params":null}') +
      FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

    InStream := TMemoryInputStream.Create(InputData);
    OutStream := TMemoryOutputStream.Create();
    try
      Server := TLspServer.Create(InStream, OutStream, nil);
      try
        Handler := TInspectHandler.Create(Server);
        HandlerIntf := Handler;
        Server.Handler := HandlerIntf;
        Handler.SnapshotProvider := function: TAnalysisSnapshot
        begin
          Result := DirectShell();
        end;
        ExitCode := Server.Run();
        AssertEquals('Clean exit after shutdown', Int64(0), Int64(ExitCode));
      finally
        Server.Free();
      end;

      Frames := ReadAllFrames(OutStream.ToString());
      try
        HoverSeen := False;
        for I := 0 to Frames.Count - 1 do
        begin
          if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
            Continue;
          try
            if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
            begin
              AssertTrue('Hover response carries a result', Msg.Result <> nil);
              Node := Msg.Result.FindPath('contents.kind');
              AssertTrue('Plaintext fallback negotiated', (Node <> nil) and
                (Node.AsString = 'plaintext'));
              Node := Msg.Result.FindPath('contents.value');
              AssertTrue('Plaintext signature over stdio', (Node <> nil) and
                (FindSub(Node.AsString, 'procedure Greet(Customer: TCustomer)', 1) >= 0));
              AssertTrue('No markdown fence in fallback',
                FindSub(Node.AsString, '```', 1) < 0);
              HoverSeen := True;
            end;
          finally
            if Msg.Params <> nil then
              Msg.Params.Free();
            if Msg.Result <> nil then
              Msg.Result.Free();
            if Msg.ErrorData <> nil then
              Msg.ErrorData.Free();
          end;
        end;
        AssertTrue('Plaintext hover response observed', HoverSeen);
      finally
        Frames.Free();
      end;
    finally
      OutStream.Free();
      InStream.Free();
    end;
  finally
    GStore := nil;
  GSynMap := nil;
  GSemMap := nil;
    CloseDirect(D);
  end;
end;

initialization
  RegisterTest(TTestLspInspect);

end.
