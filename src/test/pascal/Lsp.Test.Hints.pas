{
  blaise-lsp - Parameter and inferred-type inlay hints (card F9) unit tests.

  Direct queries run against a hand-built snapshot, so fixture text and
  semantic facts stay consistent by construction. One test replays the
  query over real TLspFrontend facts for a small program, grounding the
  overload choice, the parameter matching and the declaration columns.
  Protocol tests drive textDocument/inlayHint and inlayHint/resolve
  through a real TLspServer, covering a utf-8 client with a resolve
  round-trip and a reduced-capability client without one.
}
unit Lsp.Test.Hints;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Project, Lsp.Server, Lsp.Facts,
  Lsp.Analysis, Lsp.Frontend,
  Lsp.Ide.Hints;

const
  FIX_HINTS =
    'unit HintDemo;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'type'#10 +
    '  TCustomer = record'#10 +
    '    Name: string;'#10 +
    '  end;'#10 +
    ''#10 +
    'function Add(A: Int; B: Int): Int; overload;'#10 +
    'function Add(A: Float; B: Float): Float; overload;'#10 +
    'procedure Greet(Customer: TCustomer);'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'var'#10 +
    '  Customer: TCustomer;'#10 +
    ''#10 +
    'procedure Greet(Customer: TCustomer);'#10 +
    'begin'#10 +
    'end;'#10 +
    ''#10 +
    'function Add(A: Int; B: Int): Int; overload;'#10 +
    'begin'#10 +
    '  Result := A + B;'#10 +
    'end;'#10 +
    ''#10 +
    'function Add(A: Float; B: Float): Float; overload;'#10 +
    'begin'#10 +
    '  Result := A + B;'#10 +
    'end;'#10 +
    ''#10 +
    'procedure Demo(X: Int);'#10 +
    'var'#10 +
    '  Total: Int;'#10 +
    '  Ratio: Float;'#10 +
    'begin'#10 +
    '  Total := Add(1, X);'#10 +
    '  Ratio := Add(1.5, 2.5, 3.5);'#10 +
    '  Greet(Customer);'#10 +
    '  Bogus(Q, 1);'#10 +
    '  BslUpper(S);'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  { Small compilable unit replayed through the real frontend. }
  FIX_REAL =
    'unit HintReal;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'type'#10 +
    '  TCalc = class'#10 +
    '  public'#10 +
    '    function Add(A: Int; B: Int): Int;'#10 +
    '  end;'#10 +
    ''#10 +
    'function Add(A: Int; B: Int): Int; overload;'#10 +
    'function Add(A: Float; B: Float): Float; overload;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'function Add(A: Int; B: Int): Int; overload;'#10 +
    'begin'#10 +
    '  Result := A + B;'#10 +
    'end;'#10 +
    ''#10 +
    'function Add(A: Float; B: Float): Float; overload;'#10 +
    'begin'#10 +
    '  Result := A + B;'#10 +
    'end;'#10 +
    ''#10 +
    'function TCalc.Add(A: Int; B: Int): Int;'#10 +
    'begin'#10 +
    '  Result := A + B;'#10 +
    'end;'#10 +
    ''#10 +
    'procedure Demo;'#10 +
    'var'#10 +
    '  Total: Int;'#10 +
    '  Ratio: Float;'#10 +
    '  Calc: TCalc;'#10 +
    'begin'#10 +
    '  Total := Add(1, 2);'#10 +
    '  Ratio := Add(1.5, 2.5);'#10 +
    '  Total := Calc.Add(1, 2);'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  { Multibyte literal before the second argument: utf-8 and utf-16
    positions of the later hint differ. Hand-built facts only. }
  FIX_UNI =
    'unit HintUni;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'function Add(A: Int; B: Int): Int;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'function Add(A: Int; B: Int): Int;'#10 +
    'begin'#10 +
    '  Result := A + B;'#10 +
    'end;'#10 +
    ''#10 +
    'procedure Demo;'#10 +
    'var'#10 +
    '  Total: Int;'#10 +
    'begin'#10 +
    '  Total := Add(''café'', 2);'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  K_ADD_INT = 'hintdemo||function|add|(int,int):int';
  K_ADD_FLOAT = 'hintdemo||function|add|(float,float):float';
  K_GREET = 'hintdemo||procedure|greet|(tCustomer)';
  K_BIF = 'bslstrings||function|bslupper|(string):string';
  K_UNI_ADD = 'hintuni||function|add|(int,int):int';

type
  TMockHintsFrontend = class(TObject, IAnalysisFrontend)
  public
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
  end;

  TTestLspHints = class(TTestCase)
  private
    function OpenDirect(const AUri, AText: string;
      out ADirect: TDirectSnap): TFileId;
    procedure CloseDirect(var ADirect: TDirectSnap);
    function QueryOffset(const AText, ASub: string; AOcc: Int = 1;
      AAdvance: Int = 0): Int;
    function FullRange(const AText: string): TByteSpan;
    function SpanOfLine(const AText: string; ALine: Int): TByteSpan;
    function JsonEscape(const S: string): string;
    function FrameMsg(const ABody: string): string;
    function ReadAllFrames(const AData: string): TStringList;
    function HintByLabel(AHints: TList<TInlayHint>;
      const ALabel: string): Int;
    function TryReadPath(const APath: string; out AText: string): Boolean;
    function TryReadFixture(const AName: string; out AText: string): Boolean;
  published
    procedure TestParamHintsResolvedOverload;
    procedure TestAmbiguousCallYieldsNothing;
    procedure TestExtraArgsSkipped;
    procedure TestSameNameArgSuppressed;
    procedure TestBifOnlyNoParamHints;
    procedure TestTypeHintsLocals;
    procedure TestRangeRestriction;
    procedure TestWithoutSyntaxFacts;
    procedure TestUnicodeEncoding;
    procedure TestCancelledAndSyncBroken;
    procedure TestCapabilities;
    procedure TestHandlerInlayHintAndResolve;
    procedure TestTranscriptSupported;
    procedure TestTranscriptReduced;
    procedure TestFixtureFilesOnDisk;
    procedure TestRealFrontendGrounding;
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

function TTestLspHints.QueryOffset(const AText, ASub: string; AOcc: Int;
  AAdvance: Int): Int;
begin
  Result := FindSub(AText, ASub, AOcc);
  if Result >= 0 then
    Result := Result + AAdvance;
end;

function TTestLspHints.FullRange(const AText: string): TByteSpan;
begin
  Result := MakeByteSpan(0, Length(AText));
end;

function TTestLspHints.SpanOfLine(const AText: string; ALine: Int): TByteSpan;
var
  I, LineNo, Start: Int;
begin
  LineNo := 1;
  I := 0;
  while I < Length(AText) do
  begin
    if LineNo = ALine then
    begin
      Start := I;
      while (I < Length(AText)) and (OrdAt(AText, I) <> Ord(#10)) do
        I := I + 1;
      Exit(MakeByteSpan(Start, I));
    end;
    if OrdAt(AText, I) = Ord(#10) then
      Inc(LineNo);
    I := I + 1;
  end;
  Result := MakeByteSpan(0, 0);
end;

function TTestLspHints.JsonEscape(const S: string): string;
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

function TTestLspHints.FrameMsg(const ABody: string): string;
begin
  Result := 'Content-Length: ' + IntToStr(Length(ABody)) + #13#10#13#10 + ABody;
end;

function TTestLspHints.ReadAllFrames(const AData: string): TStringList;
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

function TTestLspHints.HintByLabel(AHints: TList<TInlayHint>;
  const ALabel: string): Int;
var
  I: Int;
begin
  Result := -1;
  for I := 0 to AHints.Count - 1 do
  begin
    if AHints[I].LabelText = ALabel then
      Exit(I);
  end;
end;

function TTestLspHints.TryReadPath(const APath: string;
  out AText: string): Boolean;
var
  F: TFileInputStream;
  R: TStreamReader;
begin
  try
    F := TFileInputStream.Create(APath);
    try
      R := TStreamReader.Create(F, False);
      try
        AText := R.ReadAll();
      finally
        R.Free();
      end;
    finally
      F.Free();
    end;
    Result := True;
  except
    on E: Exception do
      Result := False;
  end;
end;

function TTestLspHints.TryReadFixture(const AName: string;
  out AText: string): Boolean;
var
  ExeDir: string;
begin
  Result := False;
  AText := '';
  if TryReadPath('src/test/resources/hints/' + AName, AText) then
    Exit(True);
  if TryReadPath('../blaise-lsp/src/test/resources/hints/' + AName,
    AText) then
    Exit(True);
  if TryReadPath('test-resources/hints/' + AName, AText) then
    Exit(True);
  ExeDir := ExtractFilePath(ParamStr(0));
  if (ExeDir <> '') and
    TryReadPath(ExeDir + '../src/test/resources/hints/' + AName,
      AText) then
    Exit(True);
end;

procedure AddIdentToken(ASyn: TFileSyntaxFacts; const AText: string;
  AOffset: Int; const AName: string);
var
  Line, Col: Int;
  Tok: TSyntaxToken;
begin
  OffsetLineCol(AText, AOffset, Line, Col);
  Tok.Kind := stkIdentifier;
  Tok.Text := AName;
  Tok.RawText := Copy(AText, AOffset, Length(AName));
  Tok.Span := MakeByteSpan(AOffset, AOffset + Length(AName));
  Tok.Line := Line;
  Tok.Col := Col;
  Tok.FromEmbed := False;
  ASyn.Tokens.Add(Tok);
end;

procedure AddDecl(ASem: TFileSemanticFacts; AFileId: TFileId;
  const AText, AUnit, AOwner, AName: string; AKind: TSemanticDeclKind;
  const AKey, AType: string; AAnchor: string; AOcc, ANameOff: Int);
var
  AnchorOff, Line, Col: Int;
  Decl: TSemanticDecl;
begin
  AnchorOff := FindSub(AText, AAnchor, AOcc);
  Line := 0;
  Col := 0;
  if AnchorOff >= 0 then
    OffsetLineCol(AText, AnchorOff + ANameOff, Line, Col);
  Decl.DeclKey := AKey;
  Decl.FileId := AFileId;
  Decl.UnitName := AUnit;
  Decl.OwnerName := AOwner;
  Decl.Name := AName;
  Decl.Signature := '';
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
  Decl.IsFromArtifactOnly := False;
  Decl.Span := MakeByteSpan(0, 0);
  Decl.NameSpan := MakeByteSpan(0, 0);
  Decl.Line := Line;
  Decl.Col := Col;
  Decl.ImplDeclKey := '';
  Decl.IntfDeclKey := '';
  ASem.Decls.Add(Decl);
end;

procedure AddRef(ASem: TFileSemanticFacts; AFileId: TFileId;
  const AText, AUnit, AName: string; AAnchor: string; AOcc, ANameOff: Int;
  const ATargetKey, AChosenKey: string; AKind: TSemanticRefKind);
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
  Ref.ExprTypeName := '';
  Ref.ChosenOverloadKey := AChosenKey;
  Ref.Kind := AKind;
  Ref.Span := MakeByteSpan(0, 0);
  Ref.Line := Line;
  Ref.Col := Col;
  Ref.IsVirtualCall := False;
  ASem.Refs.Add(Ref);
end;

function BuildSyntax(const AText: string; AFileId: TFileId;
  const AFilePath: string; ATextRev: Int64): TFileSyntaxFacts;
var
  Syn: TFileSyntaxFacts;
begin
  Syn := TFileSyntaxFacts.Create(AFileId, AFilePath, ATextRev);
  if FindSub(AText, 'HintDemo', 1) >= 0 then
  begin
    AddIdentToken(Syn, AText, FindSub(AText, 'Add(1, X)', 1), 'Add');
    AddIdentToken(Syn, AText, FindSub(AText, 'Add(1.5, 2.5, 3.5)', 1), 'Add');
    AddIdentToken(Syn, AText, FindSub(AText, 'Greet(Customer)', 1), 'Greet');
    AddIdentToken(Syn, AText, FindSub(AText, 'Bogus(Q, 1)', 1), 'Bogus');
    AddIdentToken(Syn, AText, FindSub(AText, 'BslUpper(S)', 1), 'BslUpper');
    AddIdentToken(Syn, AText, FindSub(AText, 'Total: Int', 1), 'Total');
    AddIdentToken(Syn, AText, FindSub(AText, 'Ratio: Float', 1), 'Ratio');
  end
  else if FindSub(AText, 'HintUni', 1) >= 0 then
  begin
    AddIdentToken(Syn, AText, FindSub(AText, 'Total: Int', 1), 'Total');
  end;
  Result := Syn;
end;

function BuildSemantics(const AText: string; AFileId: TFileId;
  const AFilePath: string; ARev: Int64): TFileSemanticFacts;
var
  Sem: TFileSemanticFacts;
  UnitName: string;
  BifDecl: TSemanticDecl;
  I: Int;
begin
  if FindSub(AText, 'HintDemo', 1) >= 0 then
    UnitName := 'HintDemo'
  else
    UnitName := 'HintUni';
  Sem := TFileSemanticFacts.Create(AFileId, UnitName, 'default', ARev);
  Sem.InterfaceFingerprint := 'f9-' + UnitName;
  if UnitName = 'HintUni' then
  begin
    AddDecl(Sem, AFileId, AText, UnitName, '', 'Add', sdkFunction,
      K_UNI_ADD, 'Int', 'function Add', 1, 9);
    AddDecl(Sem, AFileId, AText, UnitName, 'Add', 'A',
      sdkParam, 'hintuni|add|param|a|(int,int):int', 'Int',
      'function Add', 1, 9);
    AddDecl(Sem, AFileId, AText, UnitName, 'Add', 'B',
      sdkParam, 'hintuni|add|param|b|(int,int):int', 'Int',
      'function Add', 1, 9);
    AddDecl(Sem, AFileId, AText, UnitName, 'Demo', 'Total',
      sdkLocalVar, 'hintuni|hintuni.demo|local|total', 'Int',
      'Total: Int', 1, 0);
    AddRef(Sem, AFileId, AText, UnitName, 'Add', 'Total := Add(', 1, 9,
      K_UNI_ADD, K_UNI_ADD, srkCall);
    Result := Sem;
    Exit;
  end;
  AddDecl(Sem, AFileId, AText, UnitName, '', 'Add', sdkFunction,
    K_ADD_INT, 'Int', 'function Add', 1, 9);
  AddDecl(Sem, AFileId, AText, UnitName, '', 'Add', sdkFunction,
    K_ADD_FLOAT, 'Float', 'function Add', 2, 9);
  AddDecl(Sem, AFileId, AText, UnitName, 'Add', 'A', sdkParam,
    'hintdemo|add|param|a|(int,int):int', 'Int',
    'function Add', 1, 9);
  AddDecl(Sem, AFileId, AText, UnitName, 'Add', 'B', sdkParam,
    'hintdemo|add|param|b|(int,int):int', 'Int',
    'function Add', 1, 9);
  AddDecl(Sem, AFileId, AText, UnitName, 'Add', 'A', sdkParam,
    'hintdemo|add|param|a|(float,float):float', 'Float',
    'function Add', 2, 9);
  AddDecl(Sem, AFileId, AText, UnitName, 'Add', 'B', sdkParam,
    'hintdemo|add|param|b|(float,float):float', 'Float',
    'function Add', 2, 9);
  AddDecl(Sem, AFileId, AText, UnitName, '', 'Greet', sdkProcedure,
    K_GREET, '', 'procedure Greet', 1, 10);
  AddDecl(Sem, AFileId, AText, UnitName, 'Greet', 'Customer',
    sdkParam, 'hintdemo|greet|param|customer|(tCustomer)',
    'TCustomer', 'procedure Greet', 1, 10);
  AddDecl(Sem, AFileId, AText, UnitName, 'Demo', 'Total',
    sdkLocalVar, 'hintdemo|hintdemo.demo|local|total', 'Int',
    'Total: Int', 1, 0);
  AddDecl(Sem, AFileId, AText, UnitName, 'Demo', 'Ratio',
    sdkLocalVar, 'hintdemo|hintdemo.demo|local|ratio', 'Float',
    'Ratio: Float', 1, 0);
  { The collector publishes each parameter once; the repeated Greet
    parameter below exercises the query's name-dedupe guard. }
  AddDecl(Sem, AFileId, AText, UnitName, 'Greet', 'Customer',
    sdkParam, 'hintdemo|greet|param|customer|(tCustomer)',
    'TCustomer', 'procedure Greet', 1, 10);
  AddRef(Sem, AFileId, AText, UnitName, 'Add', 'Add(1, X)', 1, 0,
    K_ADD_INT, K_ADD_INT, srkCall);
  AddRef(Sem, AFileId, AText, UnitName, 'Add', 'Add(1.5, 2.5, 3.5)', 1, 0,
    K_ADD_FLOAT, K_ADD_FLOAT, srkCall);
  AddRef(Sem, AFileId, AText, UnitName, 'Greet', 'Greet(Customer)', 1, 0,
    K_GREET, K_GREET, srkCall);
  AddRef(Sem, AFileId, AText, UnitName, 'Bogus', 'Bogus(Q, 1)', 1, 0,
    '', '', srkAmbiguous);
  AddRef(Sem, AFileId, AText, UnitName, 'BslUpper', 'BslUpper(S)', 1, 0,
    K_BIF, K_BIF, srkCall);
  { The artifact-only declaration carries a signature but no parameter
    decls, so calls into it yield no parameter hints. }
  BifDecl.DeclKey := K_BIF;
  BifDecl.FileId := 0;
  BifDecl.UnitName := 'BslStrings';
  BifDecl.OwnerName := '';
  BifDecl.Name := 'BslUpper';
  BifDecl.Signature := 'function BslUpper(const S: string): string';
  BifDecl.TypeName := 'string';
  BifDecl.DocComment := '';
  BifDecl.GenericOriginUnit := '';
  BifDecl.GenericOriginKey := '';
  BifDecl.Kind := sdkFunction;
  BifDecl.Visibility := svPublic;
  BifDecl.IsInterfaceSection := True;
  BifDecl.IsStatic := False;
  BifDecl.IsVirtual := False;
  BifDecl.IsOverride := False;
  BifDecl.IsExternal := False;
  BifDecl.IsFromArtifactOnly := True;
  BifDecl.Span := MakeByteSpan(0, 0);
  BifDecl.NameSpan := MakeByteSpan(0, 0);
  BifDecl.Line := 0;
  BifDecl.Col := 0;
  BifDecl.ImplDeclKey := '';
  BifDecl.IntfDeclKey := '';
  Sem.Decls.Add(BifDecl);
  Result := Sem;
end;

function TMockHintsFrontend.ParseFileSyntax(AFileId: TFileId;
  const AFilePath, ASource: string;
  ATextRev: Int64; ADefines: TStringList;
  const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
begin
  Result := BuildSyntax(ASource, AFileId, AFilePath, ATextRev);
end;

function TMockHintsFrontend.AnalyseFileSemantics(AFileId: TFileId;
  const AFilePath, ASource: string;
  AContext: TCompilationContext;
  const AOverlays: TDictionary<string, string>;
  ARev: Int64): TFileSemanticFacts;
begin
  Result := BuildSemantics(ASource, AFileId, AFilePath, ARev);
end;

function TTestLspHints.OpenDirect(const AUri, AText: string;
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

procedure TTestLspHints.CloseDirect(var ADirect: TDirectSnap);
begin
  ADirect.Snap.Free();
  ADirect.Sem.Free();
  if ADirect.Syn <> nil then
    ADirect.Syn.Free();
  ADirect.SemMap.Free();
  ADirect.SynMap.Free();
  ADirect.Store.Free();
end;

{ Fresh non-owning snapshot shell over the test-global maps. The wire
  adapter frees each shell; the maps stay owned by the test. }
function DirectShell: TAnalysisSnapshot;
begin
  Result := TAnalysisSnapshot.Create(1, nil, GStore, nil, GSynMap, GSemMap);
end;

{ Host-backed snapshot through the mock frontend. Used only where the
  host path itself is under test; feature tests use OpenDirect. }
function OpenHostLocal(const AUri, AText: string; out AHost: TAnalysisHost;
  out AFrontend: TMockHintsFrontend): TFileId;
begin
  AFrontend := TMockHintsFrontend.Create();
  AHost := TAnalysisHost.Create(AFrontend);
  Result := AHost.ApplyDocumentOpen(AUri, 'blaise', 1, AText);
end;

function FullDocRangeParams(const AUri: string): TJSONObject;
var
  TextDoc, RangeObj, StartObj, EndObj: TJSONObject;
begin
  Result := TJSONObject.Create();
  TextDoc := TJSONObject.Create();
  TextDoc.Add('uri', AUri);
  Result.Add('textDocument', TextDoc);
  RangeObj := TJSONObject.Create();
  StartObj := TJSONObject.Create();
  StartObj.Add('line', Int64(0));
  StartObj.Add('character', Int64(0));
  RangeObj.Add('start', StartObj);
  EndObj := TJSONObject.Create();
  EndObj.Add('line', Int64(200));
  EndObj.Add('character', Int64(0));
  RangeObj.Add('end', EndObj);
  Result.Add('range', RangeObj);
end;

procedure TTestLspHints.TestParamHintsResolvedOverload;
var
  D: TDirectSnap;
  FileId: TFileId;
  Hints: TList<TInlayHint>;
  I, AIdx, BIdx: Int;
begin
  FileId := OpenDirect('file:///hints.pas', FIX_HINTS, D);
  try
    Hints := QueryInlayHints(D.Snap, FileId, FullRange(FIX_HINTS), nil);
    try
      AIdx := HintByLabel(Hints, 'A:');
      BIdx := HintByLabel(Hints, 'B:');
      AssertTrue('Parameter A hinted', AIdx >= 0);
      AssertTrue('Parameter B hinted', BIdx >= 0);
      AssertEquals('Chosen int overload', K_ADD_INT,
        Hints[AIdx].TargetDeclKey);
      AssertEquals('First argument', Int64(0), Int64(Hints[AIdx].ArgIndex));
      AssertEquals('Second argument', Int64(1), Int64(Hints[BIdx].ArgIndex));
      AssertTrue('Tooltip carries the type', Hints[AIdx].HasTooltip);
      AssertEquals('Tooltip text', 'A: Int', Hints[AIdx].TooltipText);
      I := QueryOffset(FIX_HINTS, 'Add(1, X)', 1);
      AssertEquals('First hint on the first argument', Int64(I + 4),
        Int64(Hints[AIdx].Offset));
      AssertTrue('Hint precedes the second',
        Hints[AIdx].Offset < Hints[BIdx].Offset);
      AssertEquals('Second hint on the second argument', 'X',
        Copy(FIX_HINTS, Hints[BIdx].Offset, 1));
    finally
      Hints.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspHints.TestAmbiguousCallYieldsNothing;
var
  D: TDirectSnap;
  FileId: TFileId;
  Hints: TList<TInlayHint>;
  I, BogusOff, QOff: Int;
begin
  FileId := OpenDirect('file:///hints.pas', FIX_HINTS, D);
  try
    BogusOff := QueryOffset(FIX_HINTS, 'Bogus(Q, 1)', 1);
    AssertTrue('Ambiguous call in fixture', BogusOff >= 0);
    QOff := BogusOff + Length('Bogus(');
    Hints := QueryInlayHints(D.Snap, FileId,
      MakeByteSpan(QOff, QOff + 3), nil);
    try
      AssertEquals('Ambiguous call yields no hints', Int64(0),
        Int64(Hints.Count));
    finally
      Hints.Free();
    end;
    Hints := QueryInlayHints(D.Snap, FileId, FullRange(FIX_HINTS), nil);
    try
      for I := 0 to Hints.Count - 1 do
      begin
        AssertTrue('No hint inside the ambiguous call',
          (Hints[I].Offset < QOff) or (Hints[I].Offset > QOff + 3));
      end;
    finally
      Hints.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspHints.TestExtraArgsSkipped;
var
  D: TDirectSnap;
  FileId: TFileId;
  Hints: TList<TInlayHint>;
  I, Count, CallOff: Int;
begin
  FileId := OpenDirect('file:///hints.pas', FIX_HINTS, D);
  try
    CallOff := QueryOffset(FIX_HINTS, 'Add(1.5, 2.5, 3.5)', 1);
    Hints := QueryInlayHints(D.Snap, FileId,
      MakeByteSpan(CallOff, CallOff + Length('Add(1.5, 2.5, 3.5)')), nil);
    try
      Count := 0;
      for I := 0 to Hints.Count - 1 do
      begin
        if Hints[I].Kind = hkParameter then
          Inc(Count);
      end;
      AssertEquals('Only the two parameters hinted', Int64(2),
        Int64(Count));
      AssertEquals('Float overload chosen', K_ADD_FLOAT,
        Hints[HintByLabel(Hints, 'A:')].TargetDeclKey);
    finally
      Hints.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspHints.TestSameNameArgSuppressed;
var
  D: TDirectSnap;
  FileId: TFileId;
  Hints: TList<TInlayHint>;
begin
  FileId := OpenDirect('file:///hints.pas', FIX_HINTS, D);
  try
    Hints := QueryInlayHints(D.Snap, FileId, FullRange(FIX_HINTS), nil);
    try
      { Greet(Customer: TCustomer) is called as Greet(Customer): the
        argument already spells the parameter, so no hint is emitted. }
      AssertEquals('Same-name argument suppressed', Int64(-1),
        Int64(HintByLabel(Hints, 'Customer:')));
    finally
      Hints.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspHints.TestBifOnlyNoParamHints;
var
  D: TDirectSnap;
  FileId: TFileId;
  Hints: TList<TInlayHint>;
  I, CallOff: Int;
begin
  FileId := OpenDirect('file:///hints.pas', FIX_HINTS, D);
  try
    CallOff := QueryOffset(FIX_HINTS, 'BslUpper(S)', 1);
    Hints := QueryInlayHints(D.Snap, FileId,
      MakeByteSpan(CallOff, CallOff + Length('BslUpper(S)')), nil);
    try
      for I := 0 to Hints.Count - 1 do
      begin
        AssertTrue('Artifact-only call yields no parameter hint',
          Hints[I].Kind <> hkParameter);
      end;
    finally
      Hints.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspHints.TestTypeHintsLocals;
var
  D: TDirectSnap;
  FileId: TFileId;
  Hints: TList<TInlayHint>;
  I, IntIdx, FloatIdx, TotalOff: Int;
begin
  FileId := OpenDirect('file:///hints.pas', FIX_HINTS, D);
  try
    Hints := QueryInlayHints(D.Snap, FileId, FullRange(FIX_HINTS), nil);
    try
      IntIdx := HintByLabel(Hints, ': Int');
      FloatIdx := HintByLabel(Hints, ': Float');
      AssertTrue('Local Total typed', IntIdx >= 0);
      AssertTrue('Local Ratio typed', FloatIdx >= 0);
      AssertEquals('Total tooltip', 'Total: Int',
        Hints[IntIdx].TooltipText);
      AssertEquals('Ratio tooltip', 'Ratio: Float',
        Hints[FloatIdx].TooltipText);
      TotalOff := QueryOffset(FIX_HINTS, 'Total: Int', 1);
      AssertEquals('Hint lands at the declaration name end',
        Int64(TotalOff + Length('Total')), Int64(Hints[IntIdx].Offset));
      AssertEquals('Name precedes the hint', 'Total',
        Copy(FIX_HINTS, Hints[IntIdx].Offset - Length('Total'),
          Length('Total')));
      for I := 0 to Hints.Count - 1 do
      begin
        if Hints[I].Kind = hkType then
          AssertTrue('Type hint inside the fixture range',
            (Hints[I].Offset >= 0) and
            (Hints[I].Offset < Length(FIX_HINTS)));
      end;
    finally
      Hints.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspHints.TestRangeRestriction;
var
  D: TDirectSnap;
  FileId: TFileId;
  Hints: TList<TInlayHint>;
  LineSpan: TByteSpan;
  LineNo, Col: Int;
begin
  FileId := OpenDirect('file:///hints.pas', FIX_HINTS, D);
  try
    { The ambiguous call line alone: nothing may leak in from the
      resolved calls around it. }
    OffsetLineCol(FIX_HINTS, QueryOffset(FIX_HINTS, 'Bogus(Q, 1)', 1),
      LineNo, Col);
    LineSpan := SpanOfLine(FIX_HINTS, LineNo);
    Hints := QueryInlayHints(D.Snap, FileId, LineSpan, nil);
    try
      AssertEquals('Restricted range stays empty', Int64(0),
        Int64(Hints.Count));
    finally
      Hints.Free();
    end;
    { The resolved call line alone carries exactly its two hints. }
    OffsetLineCol(FIX_HINTS, QueryOffset(FIX_HINTS, 'Add(1, X)', 1),
      LineNo, Col);
    LineSpan := SpanOfLine(FIX_HINTS, LineNo);
    Hints := QueryInlayHints(D.Snap, FileId, LineSpan, nil);
    try
      AssertEquals('Resolved line carries two hints', Int64(2),
        Int64(Hints.Count));
    finally
      Hints.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspHints.TestWithoutSyntaxFacts;
var
  D: TDirectSnap;
  FileId: TFileId;
  Hints: TList<TInlayHint>;
begin
  FileId := OpenDirect('file:///hints.pas', FIX_HINTS, D);
  try
    AssertTrue('Direct snapshot opened', FileId > 0);
    D.SynMap.Remove(FileId);
    D.Syn.Free();
    D.Syn := nil;
    AssertTrue('Semantics-only snapshot carries no syntax',
      D.Snap.GetSyntax(FileId, nil) = nil);
    Hints := QueryInlayHints(D.Snap, FileId, FullRange(FIX_HINTS), nil);
    try
      AssertTrue('Hints resolve without syntax',
        HintByLabel(Hints, 'A:') >= 0);
      AssertTrue('Type hints resolve without syntax',
        HintByLabel(Hints, ': Int') >= 0);
    finally
      Hints.Free();
    end;
  finally
    CloseDirect(D);
  end;
end;

procedure TTestLspHints.TestUnicodeEncoding;
var
  D: TDirectSnap;
  FileId: TFileId;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: THintsHandler;
  HandlerIntf: ILspRequestHandler;
  Params: TJSONObject;
  Res, Node, DataNode: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  Utf8Char, Utf16Char: Int;
  I: Int;
begin
  FileId := OpenDirect('file:///uni.pas', FIX_UNI, D);
  GStore := D.Store;
  GSynMap := D.SynMap;
  GSemMap := D.SemMap;
  try
    InStream := TMemoryInputStream.Create('');
    OutStream := TMemoryOutputStream.Create();
    try
      Server := TLspServer.Create(InStream, OutStream, nil);
      try
        Handler := THintsHandler.Create(Server);
        HandlerIntf := Handler;
        Server.Handler := HandlerIntf;
        Handler.SnapshotProvider := function: TAnalysisSnapshot
        begin
          Result := DirectShell();
        end;
        Server.Documents.DidOpen('file:///uni.pas', 'blaise', 1, FIX_UNI);
        Params := FullDocRangeParams('file:///uni.pas');
        try
          Server.ClientCaps.PositionEncoding := peUtf8;
          AssertTrue('Hint handled utf-8',
            Handler.HandleRequest('textDocument/inlayHint', Params, nil,
              Res, ErrCode, ErrMsg));
          try
            AssertEquals('No error', Int64(0), Int64(ErrCode));
            AssertTrue('Hint array returned', (Res <> nil) and
              (Res.JSONType = jtArray));
            Utf8Char := -1;
            for I := 0 to TJSONArray(Res).Count - 1 do
            begin
              Node := TJSONArray(Res).Items[I];
              DataNode := Node.FindPath('label');
              if (DataNode <> nil) and (DataNode.AsString = 'B:') then
              begin
                DataNode := Node.FindPath('position.character');
                Utf8Char := Int(DataNode.AsInt64);
              end;
            end;
            AssertTrue('Second argument hinted', Utf8Char >= 0);
          finally
            Res.Free();
          end;
          Server.ClientCaps.PositionEncoding := peUtf16;
          AssertTrue('Hint handled utf-16',
            Handler.HandleRequest('textDocument/inlayHint', Params, nil,
              Res, ErrCode, ErrMsg));
          try
            Utf16Char := -1;
            for I := 0 to TJSONArray(Res).Count - 1 do
            begin
              Node := TJSONArray(Res).Items[I];
              DataNode := Node.FindPath('label');
              if (DataNode <> nil) and (DataNode.AsString = 'B:') then
              begin
                DataNode := Node.FindPath('position.character');
                Utf16Char := Int(DataNode.AsInt64);
              end;
            end;
            AssertTrue('Second argument hinted utf-16', Utf16Char >= 0);
            AssertEquals('Multibyte literal shifts the later hint',
              Int64(1), Int64(Utf8Char - Utf16Char));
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

procedure TTestLspHints.TestCancelledAndSyncBroken;
var
  Host: TAnalysisHost;
  Frontend: TMockHintsFrontend;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Cancel: TCancelToken;
  Hints: TList<TInlayHint>;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
  Applied: Boolean;
begin
  FileId := OpenHostLocal('file:///hints.pas', FIX_HINTS, Host, Frontend);
  try
    Cancel := TCancelToken.Create();
    try
      Cancel.Cancel();
      Snap := Host.CreateSnapshot();
      try
        Hints := QueryInlayHints(Snap, FileId, FullRange(FIX_HINTS),
          Cancel);
        try
          AssertEquals('Cancelled query reports nothing', Int64(0),
            Int64(Hints.Count));
        finally
          Hints.Free();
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
    Applied := Host.ApplyDocumentChange('file:///hints.pas', 2, Changes,
      peUtf16, Err);
    AssertTrue('Invalid range rejected', not Applied);
    Snap := Host.CreateSnapshot();
    try
      Hints := QueryInlayHints(Snap, FileId, FullRange(FIX_HINTS), nil);
      try
        AssertEquals('Desynchronized answers suspended', Int64(0),
          Int64(Hints.Count));
      finally
        Hints.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspHints.TestCapabilities;
var
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: THintsHandler;
  Caps: TClientCapabilities;
  CapsObj: TJSONObject;
  Node: TJSONData;
begin
  InStream := TMemoryInputStream.Create('');
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := THintsHandler.Create(Server);
      try
        Caps := TClientCapabilities.Create();
        try
          CapsObj := TJSONObject.Create();
          try
            Handler.PopulateServerCapabilities(Caps, CapsObj);
            Node := CapsObj.FindPath('inlayHintProvider.resolveProvider');
            AssertTrue('Resolve support advertised', (Node <> nil) and
              (Node.JSONType = jtBoolean) and Node.AsBoolean);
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

function HintByLabelRaw(ARes: TJSONData; const ALabel: string): Int;
var
  I: Int;
  ItemNode, LabelNode: TJSONData;
begin
  Result := -1;
  if (ARes = nil) or (ARes.JSONType <> jtArray) then
    Exit;
  for I := 0 to TJSONArray(ARes).Count - 1 do
  begin
    ItemNode := TJSONArray(ARes).Items[I];
    LabelNode := ItemNode.FindPath('label');
    if (LabelNode <> nil) and (LabelNode.AsString = ALabel) then
      Exit(I);
  end;
end;

procedure TTestLspHints.TestHandlerInlayHintAndResolve;
var
  D: TDirectSnap;
  FileId: TFileId;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: THintsHandler;
  HandlerIntf: ILspRequestHandler;
  Params: TJSONObject;
  Res, Node, ItemNode: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  I, ItemIdx: Int;
  LabelText, KeyText: string;
  KindNum, ArgNum: Int;
  TypeLabel, TypeKey: string;
  TypeKind: Int;

  procedure CheckResolve(const ALabel: string; AKindLsp: Int;
    const AKey: string; AKindOrd, AArg: Int; const ATooltip: string);
  var
    RP, DObj: TJSONObject;
    R2: TJSONData;
  begin
    RP := TJSONObject.Create();
    try
      RP.Add('label', ALabel);
      RP.Add('kind', Int64(AKindLsp));
      DObj := TJSONObject.Create();
      DObj.Add('uri', 'file:///hints.pas');
      DObj.Add('key', AKey);
      DObj.Add('kind', Int64(AKindOrd));
      DObj.Add('arg', Int64(AArg));
      DObj.Add('label', ALabel);
      RP.Add('data', DObj);
      AssertTrue('Resolve handled for ' + ALabel,
        Handler.HandleRequest('inlayHint/resolve', RP, nil, R2,
          ErrCode, ErrMsg));
      try
        AssertEquals('Resolve keeps the label', ALabel,
          R2.FindPath('label').AsString);
        AssertEquals('Resolve re-derives the tooltip', ATooltip,
          R2.FindPath('tooltip').AsString);
      finally
        R2.Free();
      end;
    finally
      RP.Free();
    end;
  end;

begin
  FileId := OpenDirect('file:///hints.pas', FIX_HINTS, D);
  GStore := D.Store;
  GSynMap := D.SynMap;
  GSemMap := D.SemMap;
  try
    InStream := TMemoryInputStream.Create('');
    OutStream := TMemoryOutputStream.Create();
    try
      Server := TLspServer.Create(InStream, OutStream, nil);
      try
        Handler := THintsHandler.Create(Server);
        HandlerIntf := Handler;
        Server.Handler := HandlerIntf;
        Handler.SnapshotProvider := function: TAnalysisSnapshot
        begin
          Result := DirectShell();
        end;
        Server.Documents.DidOpen('file:///hints.pas', 'blaise', 1,
          FIX_HINTS);
        Params := FullDocRangeParams('file:///hints.pas');
        try
          AssertTrue('Inlay hints handled',
            Handler.HandleRequest('textDocument/inlayHint', Params, nil,
              Res, ErrCode, ErrMsg));
          try
            AssertEquals('No error', Int64(0), Int64(ErrCode));
            AssertTrue('Hint array returned', (Res <> nil) and
              (Res.JSONType = jtArray));
            AssertEquals('Four parameters plus two types', Int64(6),
              Int64(TJSONArray(Res).Count));
            ItemIdx := -1;
            for I := 0 to TJSONArray(Res).Count - 1 do
            begin
              ItemNode := TJSONArray(Res).Items[I];
              Node := ItemNode.FindPath('label');
              AssertTrue('Label present', (Node <> nil) and
                (Node.JSONType = jtString));
              Node := ItemNode.FindPath('kind');
              AssertTrue('Kind present', (Node <> nil) and
                (Node.JSONType = jtNumber));
              Node := ItemNode.FindPath('tooltip');
              AssertTrue('Tooltip inline', (Node <> nil) and
                (Node.JSONType = jtString));
              Node := ItemNode.FindPath('data');
              AssertTrue('Resolve identity present',
                (Node <> nil) and (Node.JSONType = jtObject));
              if (ItemNode.FindPath('label').AsString = 'A:') and
                (ItemNode.FindPath('data.key').AsString = K_ADD_INT) then
                ItemIdx := I;
            end;
            AssertTrue('Int overload hint found', ItemIdx >= 0);
            ItemNode := TJSONArray(Res).Items[ItemIdx];
            LabelText := ItemNode.FindPath('label').AsString;
            KindNum := Int(ItemNode.FindPath('kind').AsInt64);
            AssertEquals('Parameter kind', Int64(2), Int64(KindNum));
            KeyText := ItemNode.FindPath('data.key').AsString;
            ArgNum := Int(ItemNode.FindPath('data.arg').AsInt64);
            ItemIdx := HintByLabelRaw(Res, ': Int');
            AssertTrue('Local type hint found', ItemIdx >= 0);
            ItemNode := TJSONArray(Res).Items[ItemIdx];
            TypeLabel := ItemNode.FindPath('label').AsString;
            TypeKind := Int(ItemNode.FindPath('kind').AsInt64);
            AssertEquals('Type kind', Int64(1), Int64(TypeKind));
            TypeKey := ItemNode.FindPath('data.key').AsString;
          finally
            Res.Free();
            Res := nil;
          end;
          CheckResolve('A:', KindNum, K_ADD_INT, Ord(hkParameter), ArgNum,
            'A: Int');
          CheckResolve(': Int', TypeKind, TypeKey, Ord(hkType), -1,
            'Total: Int');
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

procedure TTestLspHints.TestTranscriptSupported;
var
  D: TDirectSnap;
  FileId: TFileId;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: THintsHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  Node, ItemNode: TJSONData;
  HintSeen: Boolean;
begin
  FileId := OpenDirect('file:///hints.pas', FIX_HINTS, D);
  GStore := D.Store;
  GSynMap := D.SynMap;
  GSemMap := D.SemMap;
  try
    AssertTrue('Host registered the document', FileId > 0);
    InputData :=
      FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"general":{"positionEncodings":["utf-8"]},"textDocument":{"inlayHint":{"resolveSupport":{"properties":["tooltip"]}}}}}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///hints.pas","languageId":"blaise","version":1,"text":"' +
        JsonEscape(FIX_HINTS) + '"}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/inlayHint","params":{"textDocument":{"uri":"file:///hints.pas"},"range":{"start":{"line":0,"character":0},"end":{"line":200,"character":0}}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":4,"method":"shutdown","params":null}') +
      FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

    InStream := TMemoryInputStream.Create(InputData);
    OutStream := TMemoryOutputStream.Create();
    try
      Server := TLspServer.Create(InStream, OutStream, nil);
      try
        Handler := THintsHandler.Create(Server);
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
        HintSeen := False;
        for I := 0 to Frames.Count - 1 do
        begin
          if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
            Continue;
          try
            if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
            begin
              AssertTrue('Hint response carries a result', Msg.Result <> nil);
              AssertTrue('Hint result is an array',
                Msg.Result.JSONType = jtArray);
              AssertEquals('Four parameters plus two types', Int64(6),
                Int64(TJSONArray(Msg.Result).Count));
              ItemNode := TJSONArray(Msg.Result).Items[0];
              Node := ItemNode.FindPath('kind');
              AssertTrue('Hint kind present', (Node <> nil) and
                (Node.JSONType = jtNumber));
              Node := ItemNode.FindPath('data');
              AssertTrue('Resolve identity present', (Node <> nil) and
                (Node.JSONType = jtObject));
              HintSeen := True;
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
        AssertTrue('Hint response frame observed', HintSeen);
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

procedure TTestLspHints.TestTranscriptReduced;
var
  D: TDirectSnap;
  FileId: TFileId;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: THintsHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  Node, ItemNode: TJSONData;
  HintSeen: Boolean;
begin
  FileId := OpenDirect('file:///hints.pas', FIX_HINTS, D);
  GStore := D.Store;
  GSynMap := D.SynMap;
  GSemMap := D.SemMap;
  try
    AssertTrue('Host registered the document', FileId > 0);
    { A reduced-capability client declares nothing: utf-16 positions
      and no resolve round-trip. Tooltips arrive inline. }
    InputData :=
      FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///hints.pas","languageId":"blaise","version":1,"text":"' +
        JsonEscape(FIX_HINTS) + '"}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/inlayHint","params":{"textDocument":{"uri":"file:///hints.pas"},"range":{"start":{"line":0,"character":0},"end":{"line":200,"character":0}}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":3,"method":"shutdown","params":null}') +
      FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

    InStream := TMemoryInputStream.Create(InputData);
    OutStream := TMemoryOutputStream.Create();
    try
      Server := TLspServer.Create(InStream, OutStream, nil);
      try
        Handler := THintsHandler.Create(Server);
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
        HintSeen := False;
        for I := 0 to Frames.Count - 1 do
        begin
          if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
            Continue;
          try
            if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
            begin
              AssertTrue('Hint response carries a result', Msg.Result <> nil);
              AssertEquals('Four parameters plus two types', Int64(6),
                Int64(TJSONArray(Msg.Result).Count));
              ItemNode := TJSONArray(Msg.Result).Items[0];
              Node := ItemNode.FindPath('tooltip');
              AssertTrue('Tooltip inline without resolve', (Node <> nil) and
                (Node.JSONType = jtString));
              Node := ItemNode.FindPath('position.line');
              AssertTrue('Position present', (Node <> nil) and
                (Node.JSONType = jtNumber));
              HintSeen := True;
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
        AssertTrue('Hint response frame observed', HintSeen);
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

procedure TTestLspHints.TestFixtureFilesOnDisk;
var
  DiskText: string;
begin
  AssertTrue('hints fixture loads', TryReadFixture('hints.pas', DiskText));
  AssertEquals('hints fixture matches inline', Trim(FIX_HINTS),
    Trim(DiskText));
  AssertTrue('hints fixture names the demo unit',
    FindSub(DiskText, 'unit HintDemo;', 1) >= 0);
  AssertTrue('hints fixture has the ambiguous call',
    FindSub(DiskText, 'Bogus(Q, 1)', 1) >= 0);
end;

procedure TTestLspHints.TestRealFrontendGrounding;
var
  Store: TDocumentStore;
  Provider: TSnapshotSourceProvider;
  Context: TCompilationContext;
  IdResolver: TFileIdResolver;
  Syn: TFileSyntaxFacts;
  Sem: TFileSemanticFacts;
  SynMap: TDictionary<TFileId, TFileSyntaxFacts>;
  SemMap: TDictionary<string, TFileSemanticFacts>;
  Snap: TAnalysisSnapshot;
  FileId: TFileId;
  Hints: TList<TInlayHint>;
  I, ACount, BCount, TypeCount: Int;
  TotalOff: Int;
begin
  Store := TDocumentStore.Create();
  try
    FileId := Store.DidOpen('file:///hintreal.pas', 'blaise', 1, FIX_REAL);
    Provider := TSnapshotSourceProvider.Create();
    Context := TCompilationContext.Create();
    try
      Context.UnitPaths.Add('.');
      Context.SourceDir := '.';
      Provider.SetOverlay('HintReal.pas', FIX_REAL);
      IdResolver := function(const APath: string): TFileId
      begin
        Result := FileId;
      end;
      Syn := TLspFrontend.ParseFileSyntax(FileId, 'HintReal.pas', FIX_REAL,
        1, nil, Provider);
      Sem := TLspFrontend.AnalyseFileSemantics(FileId, 'HintReal.pas',
        FIX_REAL, Context, Provider, 1, IdResolver);
      try
        AssertTrue('Real syntax facts published', Syn <> nil);
        AssertTrue('Real semantics published', Sem <> nil);
        SynMap := TDictionary<TFileId, TFileSyntaxFacts>.Create();
        SemMap := TDictionary<string, TFileSemanticFacts>.Create();
        try
          SynMap[FileId] := Syn;
          SemMap['default'] := Sem;
          Snap := TAnalysisSnapshot.Create(1, nil, Store, nil, SynMap,
            SemMap);
          try
            Hints := QueryInlayHints(Snap, FileId, FullRange(FIX_REAL),
              nil);
            try
              ACount := 0;
              BCount := 0;
              TypeCount := 0;
              for I := 0 to Hints.Count - 1 do
              begin
                if Hints[I].LabelText = 'A:' then
                  Inc(ACount);
                if Hints[I].LabelText = 'B:' then
                  Inc(BCount);
                if Hints[I].Kind = hkType then
                  Inc(TypeCount);
                AssertTrue('Real hint carries a tooltip',
                  Hints[I].HasTooltip);
              end;
              { Two overload calls plus one method call contribute A and
                B each; an ambiguous choice would surface here as a
                missing hint. }
              AssertEquals('Overloads and method hint A',
                Int64(3), Int64(ACount));
              AssertEquals('Overloads and method hint B',
                Int64(3), Int64(BCount));
              AssertEquals('Locals typed', Int64(3),
                Int64(TypeCount));
              AssertTrue('Total type hinted',
                HintByLabel(Hints, ': Int64') >= 0);
              TotalOff := FindSub(FIX_REAL, 'Total: Int', 1);
              AssertTrue('Total declaration in fixture', TotalOff >= 0);
              I := HintByLabel(Hints, ': Int64');
              AssertEquals('Hint at the Total name end',
                Int64(TotalOff + Length('Total')),
                Int64(Hints[I].Offset));
              AssertEquals('Name precedes the hint', 'Total',
                Copy(FIX_REAL, Hints[I].Offset - Length('Total'),
                  Length('Total')));
            finally
              Hints.Free();
            end;
          finally
            Snap.Free();
          end;
        finally
          SemMap.Free();
          SynMap.Free();
        end;
      finally
        Sem.Free();
        Syn.Free();
      end;
    finally
      Context.Free();
      Provider.Free();
    end;
  finally
    Store.Free();
  end;
end;

initialization
  RegisterTest(TTestLspHints);

end.
