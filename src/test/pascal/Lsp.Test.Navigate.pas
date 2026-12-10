{
  blaise-lsp - Navigate provider (card F3) unit tests.

  Covers declaration/definition/typeDefinition/implementation against a
  pinned snapshot built from curated facts: a qualified use reaches the
  interface heading and the implementation body, a variable use reaches
  its declared type, an interface method reaches implementing and
  overriding members, and artifact-only or unknown bindings yield no
  invented location. Also covers LocationLink vs Location negotiation
  and end-to-end stdio transcripts.
}
unit Lsp.Test.Navigate;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Server, Lsp.Facts, Lsp.Analysis,
  Lsp.Project, Lsp.Frontend, Lsp.Ide.Navigate;

const
  NAV_LIB_TEXT =
    'unit Shapes;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'type'#10 +
    '  TShape = class'#10 +
    '  public'#10 +
    '    procedure Draw; virtual;'#10 +
    '  end;'#10 +
    ''#10 +
    '  TSquare = class(TShape)'#10 +
    '  public'#10 +
    '    procedure Draw; override;'#10 +
    '  end;'#10 +
    ''#10 +
    'procedure PaintShape(S: TShape);'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'procedure PaintShape(S: TShape);'#10 +
    'begin'#10 +
    'end;'#10 +
    ''#10 +
    'procedure TShape.Draw;'#10 +
    'begin'#10 +
    'end;'#10 +
    ''#10 +
    'procedure TSquare.Draw;'#10 +
    'begin'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  NAV_APP_TEXT =
    'program App;'#10 +
    ''#10 +
    'uses Shapes;'#10 +
    ''#10 +
    'var'#10 +
    '  S: TShape;'#10 +
    ''#10 +
    'begin'#10 +
    '  WriteLn(''x'');'#10 +
    '  Bogus;'#10 +
    '  PaintShape(S);'#10 +
    '  S.Draw;'#10 +
    'end.'#10;

  NAV_LIB_URI = 'file:///lib.pas';
  NAV_APP_URI = 'file:///app.pas';

type
  { Curated frontend: returns hand-built semantic facts so the navigate
    query is tested without a compiler. Spans are derived from the same
    marker texts the tests assert against. }
  TNavigateMockFrontend = class(TObject, IAnalysisFrontend)
  public
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
  end;

  TTestLspNavigate = class(TTestCase)
  private
    function ScanFor(const S, ASub: string; AStart: Int): Int;
    function ScanNth(const S, ASub: string; N: Int): Int;
    function OpenHost(out AHost: TAnalysisHost; out ALibId, AAppId: TFileId): TNavigateMockFrontend;
    function OpenNavStack(out AServer: TLspServer; out AHost: TAnalysisHost;
      out AFrontend: TNavigateMockFrontend; out ALibId, AAppId: TFileId;
      out AInStream: TMemoryInputStream; out AOutStream: TMemoryOutputStream): TNavigateHandler;
    function JsonEscape(const S: string): string;
    function FrameMsg(const ABody: string): string;
    function ReadAllFrames(const AData: string): TStringList;
    function CollectKeys(ATargets: TList<TNavigateTarget>): TStringList;
  published
    procedure TestDeclarationFromQualifiedUse_ReachesHeading;
    procedure TestDefinitionFromQualifiedUse_ReachesBody;
    procedure TestDeclarationFromBodyUse_ReachesHeading;
    procedure TestTypeDefinitionVariableUse_ReachesDeclaredType;
    procedure TestTypeDefinitionRoutineCallWithoutType_IsEmpty;
    procedure TestImplementationInterfaceMethod_FindsBodiesAndOverrides;
    procedure TestImplementationPlainRoutine_FindsOnlyBody;
    procedure TestArtifactTarget_YieldsNoLocation;
    procedure TestUnknownBinding_YieldsNoLocation;
    procedure TestOffsetWithoutReference_IsEmpty;
    procedure TestCapabilitiesAdvertiseFourProviders;
    procedure TestRealFrontendCrossFileDefinition_ReachesBody;
    procedure TestRealFrontendOverloadedCrossFileDefinition_ReachesBody;
    procedure TestRealFrontendCrossFileDeclaration_ReachesInterface;
    procedure TestAdapterDefinition_LocationLink;
    procedure TestAdapterDefinition_LocationFallback;
    procedure TestTranscriptDefinition_LocationLink;
    procedure TestTranscriptDefinition_LocationFallback;
  end;

implementation

function TTestLspNavigate.ScanFor(const S, ASub: string; AStart: Int): Int;
var
  I: Int;
begin
  Result := -1;
  if ASub = '' then
    Exit;
  if AStart < 0 then
    AStart := 0;
  for I := AStart to Length(S) - Length(ASub) do
  begin
    if Copy(S, I, Length(ASub)) = ASub then
      Exit(I);
  end;
end;

function TTestLspNavigate.ScanNth(const S, ASub: string; N: Int): Int;
var
  Found, From: Int;
begin
  Result := -1;
  From := 0;
  for Found := 1 to N do
  begin
    Result := ScanFor(S, ASub, From);
    if Result < 0 then
      Exit;
    From := Result + 1;
  end;
end;

{ ------------------------- mock frontend ------------------------- }

function TNavigateMockFrontend.ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
  ATextRev: Int64; ADefines: TStringList;
  const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
var
  Syn: TFileSyntaxFacts;
  Edge: TUsesEdge;
begin
  Syn := TFileSyntaxFacts.Create(AFileId, AFilePath, ATextRev);
  if Copy(ASource, 0, 4) = 'unit' then
  begin
    Syn.IsUnit := True;
    Syn.ModuleName := 'Shapes';
  end
  else
  begin
    Syn.IsUnit := False;
    Syn.ModuleName := 'App';
    Edge.UnitName := 'Shapes';
    Edge.Span := MakeByteSpan(0, 0);
    Edge.IsInterfaceSection := True;
    Syn.UsesEdges.Add(Edge);
  end;
  Result := Syn;
end;

function NavScanFor(const S, ASub: string; AStart: Int): Int;
var
  I: Int;
begin
  Result := -1;
  if ASub = '' then
    Exit;
  for I := AStart to Length(S) - Length(ASub) do
  begin
    if Copy(S, I, Length(ASub)) = ASub then
      Exit(I);
  end;
end;

function TNavigateMockFrontend.AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
  AContext: TCompilationContext;
  const AOverlays: TDictionary<string, string>;
  ARev: Int64): TFileSemanticFacts;
var
  Sem: TFileSemanticFacts;
  Decl: TSemanticDecl;
  Ref: TSemanticRef;
  Rel: TSemanticTypeRel;
  CtxId: string;
  P, P2: Int;

  procedure AddLibDecl(const AKey, AName, AOwner: string; AKind: TSemanticDeclKind;
    const AMarker: string; ANameOff, ANameLen: Int; AIsIntf: Boolean;
    const AIntfKey, AImplKey: string; AIsVirtual, AIsOverride: Boolean);
  begin
    Decl.DeclKey := AKey;
    Decl.FileId := AFileId;
    Decl.UnitName := 'Shapes';
    Decl.OwnerName := AOwner;
    Decl.Name := AName;
    Decl.Signature := '';
    Decl.TypeName := '';
    Decl.DocComment := '';
    Decl.GenericOriginUnit := '';
    Decl.GenericOriginKey := '';
    Decl.Kind := AKind;
    Decl.Visibility := svPublic;
    Decl.IsInterfaceSection := AIsIntf;
    Decl.IsStatic := False;
    Decl.IsVirtual := AIsVirtual;
    Decl.IsOverride := AIsOverride;
    Decl.IsExternal := False;
    Decl.IsFromArtifactOnly := False;
    P := NavScanFor(ASource, AMarker, 0);
    Decl.Span := MakeByteSpan(P, P + Length(AMarker));
    Decl.NameSpan := MakeByteSpan(P + ANameOff, P + ANameOff + ANameLen);
    Decl.Line := 0;
    Decl.Col := 0;
    Decl.ImplDeclKey := AImplKey;
    Decl.IntfDeclKey := AIntfKey;
    Sem.Decls.Add(Decl);
  end;

begin
  if AContext <> nil then
    CtxId := AContext.ContextId
  else
    CtxId := 'default';
  if Copy(ASource, 0, 4) = 'unit' then
    Sem := TFileSemanticFacts.Create(AFileId, 'Shapes', CtxId, ARev)
  else
    Sem := TFileSemanticFacts.Create(AFileId, 'App', CtxId, ARev);
  Sem.InterfaceFingerprint := 'nav-fp';

  if Copy(ASource, 0, 4) = 'unit' then
  begin
    AddLibDecl('Shapes.TShape', 'TShape', '', sdkClass,
      'TShape = class', 0, 6, True, '', '', False, False);
    AddLibDecl('Shapes.TShape.Draw', 'Draw', 'TShape', sdkMethod,
      'Draw; virtual', 0, 4, True, '', 'Shapes.TShape.Draw.body', True, False);
    AddLibDecl('Shapes.TShape.Draw.body', 'Draw', 'TShape', sdkMethod,
      'procedure TShape.Draw;', 10, 11, False, 'Shapes.TShape.Draw', '', False, False);
    AddLibDecl('Shapes.TSquare', 'TSquare', '', sdkClass,
      'TSquare = class(TShape)', 0, 7, True, '', '', False, False);
    AddLibDecl('Shapes.TSquare.Draw', 'Draw', 'TSquare', sdkMethod,
      'Draw; override', 0, 4, True, '', 'Shapes.TSquare.Draw.body', False, True);
    AddLibDecl('Shapes.TSquare.Draw.body', 'Draw', 'TSquare', sdkMethod,
      'procedure TSquare.Draw;', 10, 12, False, 'Shapes.TSquare.Draw', '', False, True);
    P := NavScanFor(ASource, 'procedure PaintShape(S: TShape);', 0);
    P2 := NavScanFor(ASource, 'procedure PaintShape(S: TShape);', P + 1);
    Decl.DeclKey := 'Shapes.PaintShape';
    Decl.FileId := AFileId;
    Decl.UnitName := 'Shapes';
    Decl.OwnerName := '';
    Decl.Name := 'PaintShape';
    Decl.Signature := '';
    Decl.TypeName := '';
    Decl.DocComment := '';
    Decl.GenericOriginUnit := '';
    Decl.GenericOriginKey := '';
    Decl.Kind := sdkProcedure;
    Decl.Visibility := svPublic;
    Decl.IsInterfaceSection := True;
    Decl.IsStatic := False;
    Decl.IsVirtual := False;
    Decl.IsOverride := False;
    Decl.IsExternal := False;
    Decl.IsFromArtifactOnly := False;
    Decl.Span := MakeByteSpan(P, P + 31);
    Decl.NameSpan := MakeByteSpan(P + 10, P + 20);
    Decl.Line := 0;
    Decl.Col := 0;
    Decl.ImplDeclKey := 'Shapes.PaintShape.body';
    Decl.IntfDeclKey := '';
    Sem.Decls.Add(Decl);
    Decl.DeclKey := 'Shapes.PaintShape.body';
    Decl.IsInterfaceSection := False;
    Decl.Span := MakeByteSpan(P2, P2 + 31);
    Decl.NameSpan := MakeByteSpan(P2 + 10, P2 + 20);
    Decl.ImplDeclKey := '';
    Decl.IntfDeclKey := 'Shapes.PaintShape';
    Sem.Decls.Add(Decl);
    { A BIF-style symbol with no authored source: navigation must not
      invent a location for it. }
    Decl.DeclKey := 'System.WriteLn';
    Decl.FileId := 0;
    Decl.UnitName := 'System';
    Decl.OwnerName := '';
    Decl.Name := 'WriteLn';
    Decl.Signature := '';
    Decl.TypeName := '';
    Decl.DocComment := '';
    Decl.GenericOriginUnit := '';
    Decl.GenericOriginKey := '';
    Decl.Kind := sdkProcedure;
    Decl.Visibility := svPublic;
    Decl.IsInterfaceSection := True;
    Decl.IsStatic := False;
    Decl.IsVirtual := False;
    Decl.IsOverride := False;
    Decl.IsExternal := True;
    Decl.IsFromArtifactOnly := True;
    Decl.Span := MakeByteSpan(0, 0);
    Decl.NameSpan := MakeByteSpan(0, 0);
    Decl.Line := 0;
    Decl.Col := 0;
    Decl.ImplDeclKey := '';
    Decl.IntfDeclKey := '';
    Sem.Decls.Add(Decl);
    { A qualified self-use inside the implementation body: the heading
      is reachable from the body's qualified name. }
    P := NavScanFor(ASource, 'procedure TShape.Draw;', 0);
    Ref.FileId := AFileId;
    Ref.UnitName := 'Shapes';
    Ref.Name := 'TShape.Draw';
    Ref.TargetDeclKey := 'Shapes.TShape.Draw.body';
    Ref.TargetUnit := 'Shapes';
    Ref.TargetQualified := 'Shapes.TShape.Draw';
    Ref.ExprTypeName := '';
    Ref.ChosenOverloadKey := '';
    Ref.Kind := srkMemberAccess;
    Ref.Span := MakeByteSpan(P + 10, P + 21);
    Ref.Line := 0;
    Ref.Col := 0;
    Ref.IsVirtualCall := False;
    Sem.Refs.Add(Ref);
    { Override hierarchy edge for the square. }
    Rel.SubTypeKey := 'Shapes.TSquare';
    Rel.SuperTypeKey := 'Shapes.TShape';
    Rel.SubName := 'TSquare';
    Rel.SuperName := 'TShape';
    Rel.UnitName := 'Shapes';
    Rel.IsInterfaceImpl := False;
    Sem.TypeRels.Add(Rel);
  end
  else
  begin
    Decl.DeclKey := 'App.S';
    Decl.FileId := AFileId;
    Decl.UnitName := 'App';
    Decl.OwnerName := '';
    Decl.Name := 'S';
    Decl.Signature := '';
    Decl.TypeName := 'TShape';
    Decl.DocComment := '';
    Decl.GenericOriginUnit := '';
    Decl.GenericOriginKey := '';
    Decl.Kind := sdkGlobalVar;
    Decl.Visibility := svPublic;
    Decl.IsInterfaceSection := False;
    Decl.IsStatic := False;
    Decl.IsVirtual := False;
    Decl.IsOverride := False;
    Decl.IsExternal := False;
    Decl.IsFromArtifactOnly := False;
    P := NavScanFor(ASource, 'S: TShape', 0);
    Decl.Span := MakeByteSpan(P, P + 8);
    Decl.NameSpan := MakeByteSpan(P, P + 1);
    Decl.Line := 0;
    Decl.Col := 0;
    Decl.ImplDeclKey := '';
    Decl.IntfDeclKey := '';
    Sem.Decls.Add(Decl);

    P := NavScanFor(ASource, 'PaintShape(S)', 0);
    Ref.FileId := AFileId;
    Ref.UnitName := 'App';
    Ref.Name := 'PaintShape';
    Ref.TargetDeclKey := 'Shapes.PaintShape.body';
    Ref.TargetUnit := 'Shapes';
    Ref.TargetQualified := 'Shapes.PaintShape';
    Ref.ExprTypeName := '';
    Ref.ChosenOverloadKey := '';
    Ref.Kind := srkCall;
    Ref.Span := MakeByteSpan(P, P + 10);
    Ref.Line := 0;
    Ref.Col := 0;
    Ref.IsVirtualCall := False;
    Sem.Refs.Add(Ref);

    P := NavScanFor(ASource, 'S.Draw', 0);
    Ref.Name := 'Draw';
    Ref.TargetDeclKey := 'Shapes.TShape.Draw.body';
    Ref.TargetUnit := 'Shapes';
    Ref.TargetQualified := 'Shapes.TShape.Draw';
    Ref.ExprTypeName := 'TShape';
    Ref.ChosenOverloadKey := '';
    Ref.Kind := srkCall;
    Ref.Span := MakeByteSpan(P + 2, P + 6);
    Ref.IsVirtualCall := True;
    Sem.Refs.Add(Ref);

    Ref.Name := 'S';
    Ref.TargetDeclKey := 'App.S';
    Ref.TargetUnit := 'App';
    Ref.TargetQualified := 'App.S';
    Ref.ExprTypeName := 'TShape';
    Ref.ChosenOverloadKey := '';
    Ref.Kind := srkMemberAccess;
    Ref.Span := MakeByteSpan(P, P + 1);
    Ref.IsVirtualCall := False;
    Sem.Refs.Add(Ref);

    P := NavScanFor(ASource, 'WriteLn', 0);
    Ref.Name := 'WriteLn';
    Ref.TargetDeclKey := 'System.WriteLn';
    Ref.TargetUnit := 'System';
    Ref.TargetQualified := 'System.WriteLn';
    Ref.ExprTypeName := '';
    Ref.ChosenOverloadKey := '';
    Ref.Kind := srkCall;
    Ref.Span := MakeByteSpan(P, P + 7);
    Ref.IsVirtualCall := False;
    Sem.Refs.Add(Ref);

    P := NavScanFor(ASource, 'Bogus', 0);
    Ref.Name := 'Bogus';
    Ref.TargetDeclKey := '';
    Ref.TargetUnit := '';
    Ref.TargetQualified := '';
    Ref.ExprTypeName := '';
    Ref.ChosenOverloadKey := '';
    Ref.Kind := srkUnresolved;
    Ref.Span := MakeByteSpan(P, P + 5);
    Ref.IsVirtualCall := False;
    Sem.Refs.Add(Ref);
  end;

  Result := Sem;
end;

{ ------------------------- test helpers ------------------------- }

function TTestLspNavigate.OpenHost(out AHost: TAnalysisHost; out ALibId, AAppId: TFileId): TNavigateMockFrontend;
begin
  Result := TNavigateMockFrontend.Create();
  AHost := TAnalysisHost.Create(Result);
  ALibId := AHost.ApplyDocumentOpen(NAV_LIB_URI, 'blaise', 1, NAV_LIB_TEXT);
  AAppId := AHost.ApplyDocumentOpen(NAV_APP_URI, 'blaise', 1, NAV_APP_TEXT);
end;

function TTestLspNavigate.OpenNavStack(out AServer: TLspServer; out AHost: TAnalysisHost;
  out AFrontend: TNavigateMockFrontend; out ALibId, AAppId: TFileId;
  out AInStream: TMemoryInputStream; out AOutStream: TMemoryOutputStream): TNavigateHandler;
var
  Intf: ILspRequestHandler;
begin
  { The frontend object outlives the host: the host holds its interface
    reference while the test keeps the object reference for teardown. }
  AFrontend := OpenHost(AHost, ALibId, AAppId);
  AInStream := TMemoryInputStream.Create('');
  AOutStream := TMemoryOutputStream.Create();
  AServer := TLspServer.Create(AInStream, AOutStream, nil);
  Result := TNavigateHandler.Create(AServer, AHost);
  Intf := Result;
  AServer.Handler := Intf;
end;

function TTestLspNavigate.JsonEscape(const S: string): string;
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

function TTestLspNavigate.FrameMsg(const ABody: string): string;
begin
  Result := 'Content-Length: ' + IntToStr(Length(ABody)) + #13#10#13#10 + ABody;
end;

function TTestLspNavigate.ReadAllFrames(const AData: string): TStringList;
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

function TTestLspNavigate.CollectKeys(ATargets: TList<TNavigateTarget>): TStringList;
var
  I: Int;
begin
  Result := TStringList.Create();
  for I := 0 to ATargets.Count - 1 do
    Result.Add(ATargets[I].DeclKey);
end;

{ ------------------------- direct query tests ------------------------- }

procedure TTestLspNavigate.TestDeclarationFromQualifiedUse_ReachesHeading;
var
  Host: TAnalysisHost;
  Frontend: TNavigateMockFrontend;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Targets: TList<TNavigateTarget>;
  Offset, NamePos: Int;
begin
  Frontend := OpenHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Offset := ScanFor(NAV_APP_TEXT, 'S.Draw', 0) + 2;
      Targets := NavigateInSnapshot(Snap, AppId, Offset, navDeclaration);
      try
        AssertEquals('Declaration yields one target', Int64(1), Int64(Targets.Count));
        AssertEquals('Declaration reaches the interface heading',
          'Shapes.TShape.Draw', Targets[0].DeclKey);
        AssertEquals('Heading lives in the lib file', LibId, Targets[0].FileId);
        NamePos := ScanFor(NAV_LIB_TEXT, 'Draw; virtual', 0);
        AssertEquals('Heading selection starts at the name',
          Int64(NamePos), Int64(Targets[0].NameSpan.StartOffset));
        AssertEquals('Heading selection covers the name',
          Int64(NamePos + 4), Int64(Targets[0].NameSpan.EndOffset));
        AssertEquals('Origin selection covers the use',
          Int64(Offset), Int64(Targets[0].OriginSpan.StartOffset));
      finally
        Targets.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspNavigate.TestDefinitionFromQualifiedUse_ReachesBody;
var
  Host: TAnalysisHost;
  Frontend: TNavigateMockFrontend;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Targets: TList<TNavigateTarget>;
  Offset, BodyPos: Int;
begin
  Frontend := OpenHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Offset := ScanFor(NAV_APP_TEXT, 'S.Draw', 0) + 2;
      Targets := NavigateInSnapshot(Snap, AppId, Offset, navDefinition);
      try
        AssertEquals('Definition yields one target', Int64(1), Int64(Targets.Count));
        AssertEquals('Definition reaches the implementation body',
          'Shapes.TShape.Draw.body', Targets[0].DeclKey);
        BodyPos := ScanFor(NAV_LIB_TEXT, 'procedure TShape.Draw;', 0);
        AssertEquals('Body range starts at the body heading',
          Int64(BodyPos), Int64(Targets[0].Span.StartOffset));
        AssertEquals('Body selection covers the qualified name',
          Int64(BodyPos + 10), Int64(Targets[0].NameSpan.StartOffset));
        AssertEquals('Body selection covers the qualified name end',
          Int64(BodyPos + 21), Int64(Targets[0].NameSpan.EndOffset));
      finally
        Targets.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspNavigate.TestDeclarationFromBodyUse_ReachesHeading;
var
  Host: TAnalysisHost;
  Frontend: TNavigateMockFrontend;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Targets: TList<TNavigateTarget>;
  Offset, NamePos: Int;
begin
  Frontend := OpenHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Inside the implementation body 'procedure TShape.Draw;': the
        qualified name use resolves back to the interface heading. }
      Offset := ScanFor(NAV_LIB_TEXT, 'procedure TShape.Draw;', 0) + 12;
      Targets := NavigateInSnapshot(Snap, LibId, Offset, navDeclaration);
      try
        AssertEquals('Body use yields one declaration', Int64(1), Int64(Targets.Count));
        AssertEquals('Body use reaches the heading',
          'Shapes.TShape.Draw', Targets[0].DeclKey);
        NamePos := ScanFor(NAV_LIB_TEXT, 'Draw; virtual', 0);
        AssertEquals('Heading selection starts at the name',
          Int64(NamePos), Int64(Targets[0].NameSpan.StartOffset));
      finally
        Targets.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspNavigate.TestTypeDefinitionVariableUse_ReachesDeclaredType;
var
  Host: TAnalysisHost;
  Frontend: TNavigateMockFrontend;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Targets: TList<TNavigateTarget>;
  Offset, TypePos: Int;
begin
  Frontend := OpenHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Offset := ScanFor(NAV_APP_TEXT, 'S.Draw', 0);
      Targets := NavigateInSnapshot(Snap, AppId, Offset, navTypeDefinition);
      try
        AssertEquals('Type definition yields one target', Int64(1), Int64(Targets.Count));
        AssertEquals('Variable use reaches its declared type',
          'Shapes.TShape', Targets[0].DeclKey);
        AssertEquals('Declared type lives in the lib file', LibId, Targets[0].FileId);
        TypePos := ScanFor(NAV_LIB_TEXT, 'TShape = class', 0);
        AssertEquals('Type selection starts at the type name',
          Int64(TypePos), Int64(Targets[0].NameSpan.StartOffset));
      finally
        Targets.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspNavigate.TestTypeDefinitionRoutineCallWithoutType_IsEmpty;
var
  Host: TAnalysisHost;
  Frontend: TNavigateMockFrontend;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Targets: TList<TNavigateTarget>;
  Offset: Int;
begin
  Frontend := OpenHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { PaintShape has no declared result type: no invented location. }
      Offset := ScanFor(NAV_APP_TEXT, 'PaintShape(S)', 0) + 2;
      Targets := NavigateInSnapshot(Snap, AppId, Offset, navTypeDefinition);
      try
        AssertEquals('Typeless routine yields no type definition',
          Int64(0), Int64(Targets.Count));
      finally
        Targets.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspNavigate.TestImplementationInterfaceMethod_FindsBodiesAndOverrides;
var
  Host: TAnalysisHost;
  Frontend: TNavigateMockFrontend;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Targets: TList<TNavigateTarget>;
  Keys: TStringList;
  Offset: Int;
begin
  Frontend := OpenHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Offset := ScanFor(NAV_APP_TEXT, 'S.Draw', 0) + 2;
      Targets := NavigateInSnapshot(Snap, AppId, Offset, navImplementation);
      try
        Keys := CollectKeys(Targets);
        try
          AssertTrue('Primary body included',
            Keys.IndexOf('Shapes.TShape.Draw.body') >= 0);
          AssertTrue('Overriding member included',
            Keys.IndexOf('Shapes.TSquare.Draw') >= 0);
          AssertTrue('Overriding body included',
            Keys.IndexOf('Shapes.TSquare.Draw.body') >= 0);
          AssertEquals('Implementation yields three members', Int64(3), Int64(Keys.Count));
        finally
          Keys.Free();
        end;
      finally
        Targets.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspNavigate.TestImplementationPlainRoutine_FindsOnlyBody;
var
  Host: TAnalysisHost;
  Frontend: TNavigateMockFrontend;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Targets: TList<TNavigateTarget>;
  Offset: Int;
begin
  Frontend := OpenHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Offset := ScanFor(NAV_APP_TEXT, 'PaintShape(S)', 0) + 2;
      Targets := NavigateInSnapshot(Snap, AppId, Offset, navImplementation);
      try
        AssertEquals('Plain routine yields its body', Int64(1), Int64(Targets.Count));
        AssertEquals('Body reached', 'Shapes.PaintShape.body', Targets[0].DeclKey);
      finally
        Targets.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspNavigate.TestArtifactTarget_YieldsNoLocation;
var
  Host: TAnalysisHost;
  Frontend: TNavigateMockFrontend;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Targets: TList<TNavigateTarget>;
  Offset: Int;
  Kind: TNavigateKind;
begin
  Frontend := OpenHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Offset := ScanFor(NAV_APP_TEXT, 'WriteLn', 0) + 2;
      for Kind := navDeclaration to navImplementation do
      begin
        Targets := NavigateInSnapshot(Snap, AppId, Offset, Kind);
        try
          AssertEquals('Artifact-only symbol yields no target',
            Int64(0), Int64(Targets.Count));
        finally
          Targets.Free();
        end;
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspNavigate.TestUnknownBinding_YieldsNoLocation;
var
  Host: TAnalysisHost;
  Frontend: TNavigateMockFrontend;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Targets: TList<TNavigateTarget>;
  Offset: Int;
  Kind: TNavigateKind;
begin
  Frontend := OpenHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Offset := ScanFor(NAV_APP_TEXT, 'Bogus', 0) + 2;
      for Kind := navDeclaration to navImplementation do
      begin
        Targets := NavigateInSnapshot(Snap, AppId, Offset, Kind);
        try
          AssertEquals('Unknown binding yields no target',
            Int64(0), Int64(Targets.Count));
        finally
          Targets.Free();
        end;
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspNavigate.TestOffsetWithoutReference_IsEmpty;
var
  Host: TAnalysisHost;
  Frontend: TNavigateMockFrontend;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Targets: TList<TNavigateTarget>;
begin
  Frontend := OpenHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Targets := NavigateInSnapshot(Snap, AppId, 0, navDefinition);
      try
        AssertEquals('Offset outside any reference yields nothing',
          Int64(0), Int64(Targets.Count));
      finally
        Targets.Free();
      end;
      Targets := NavigateInSnapshot(Snap, 9999, 0, navDefinition);
      try
        AssertEquals('Unknown file yields nothing',
          Int64(0), Int64(Targets.Count));
      finally
        Targets.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ ------------------------- real-frontend cross-file tests ------------------------- }

const
  { Single-routine library: the minimal bound cross-file call. }
  REALNAV_LIB_TEXT =
    'unit NavLib;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'procedure PaintShape(Count: Int);'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'procedure PaintShape(Count: Int);'#10 +
    'begin'#10 +
    'end;'#10 +
    ''#10 +
    'end.';
  REALNAV_APP_TEXT =
    'program NavApp;'#10 +
    ''#10 +
    'uses NavLib;'#10 +
    ''#10 +
    'begin'#10 +
    '  PaintShape(1);'#10 +
    'end.';
  { Overloaded library: the call binds through overload choice. }
  REALNAV_OLIB_TEXT =
    'unit NavOLib;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'procedure PaintShape(Count: Int); overload;'#10 +
    'procedure PaintShape(Count: Int; Name: string); overload;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'procedure PaintShape(Count: Int);'#10 +
    'begin'#10 +
    'end;'#10 +
    ''#10 +
    'procedure PaintShape(Count: Int; Name: string);'#10 +
    'begin'#10 +
    'end;'#10 +
    ''#10 +
    'end.';
  REALNAV_OAPP_TEXT =
    'program NavOApp;'#10 +
    ''#10 +
    'uses NavOLib;'#10 +
    ''#10 +
    'begin'#10 +
    '  PaintShape(1);'#10 +
    'end.';

{ Analyses ALibText/ALibName + AAppText/AAppName with the real compiler
  frontend and pins both fact sets in one snapshot. The caller owns the
  snapshot and both maps; the snapshot borrows the facts. }
procedure BuildRealNavSnapshot(const ALibName, ALibText, AAppName,
  AAppText: string; ALibId, AAppId: TFileId;
  out ASnap: TAnalysisSnapshot;
  out ASemMap: TDictionary<string, TFileSemanticFacts>;
  out ASynMap: TDictionary<TFileId, TFileSyntaxFacts>;
  out ALibFacts, AAppFacts: TFileSemanticFacts);
var
  Provider: TSnapshotSourceProvider;
  Context: TCompilationContext;
  Resolver: TFileIdResolver;
  LibFile, AppFile: string;
begin
  LibFile := ALibName + '.pas';
  AppFile := AAppName + '.pas';
  Provider := TSnapshotSourceProvider.Create();
  Context := TCompilationContext.Create();
  try
    Provider.SetOverlay(LibFile, ALibText);
    Provider.SetOverlay(AppFile, AAppText);
    Context.UnitPaths.Add('.');
    Context.SourceDir := '.';
    Resolver := function(const APath: string): TFileId
    begin
      if (Pos('NavLib', APath) >= 0) or (Pos('NavOLib', APath) >= 0) then
        Result := 10
      else
        Result := 20;
    end;
    ALibFacts := TLspFrontend.AnalyseFileSemantics(ALibId, LibFile, ALibText,
      Context, Provider, 1, Resolver);
    AAppFacts := TLspFrontend.AnalyseFileSemantics(AAppId, AppFile, AAppText,
      Context, Provider, 2, Resolver);
  finally
    Context.Free();
    Provider.Free();
  end;
  ASynMap := TDictionary<TFileId, TFileSyntaxFacts>.Create();
  ASemMap := TDictionary<string, TFileSemanticFacts>.Create();
  ASemMap.Add('test:' + IntToStr(ALibId), ALibFacts);
  ASemMap.Add('test:' + IntToStr(AAppId), AAppFacts);
  ASnap := TAnalysisSnapshot.Create(1, nil, nil, nil, ASynMap, ASemMap);
end;

procedure TTestLspNavigate.TestRealFrontendCrossFileDefinition_ReachesBody;
var
  Snap: TAnalysisSnapshot;
  SemMap: TDictionary<string, TFileSemanticFacts>;
  SynMap: TDictionary<TFileId, TFileSyntaxFacts>;
  LibFacts, AppFacts: TFileSemanticFacts;
  Off: Int;
  Ref: TSemanticRef;
  Decl: TSemanticDecl;
  Targets: TList<TNavigateTarget>;
begin
  BuildRealNavSnapshot('NavLib', REALNAV_LIB_TEXT, 'NavApp', REALNAV_APP_TEXT,
    10, 20, Snap, SemMap, SynMap, LibFacts, AppFacts);
  try
    Off := ScanFor(REALNAV_APP_TEXT, 'PaintShape(1)', 0);
    AssertTrue('call site found', Off >= 0);
    AssertTrue('reference covers the call name',
      FindRefAtOffset(AppFacts, Off + 2, Ref));
    AssertTrue('call is bound', (Ref.Kind = srkCall) and
      (Ref.TargetDeclKey <> ''));
    AssertEquals('overload choice agrees with the bound target',
      Ref.TargetDeclKey, Ref.ChosenOverloadKey);
    AssertTrue('snapshot resolves the bound target',
      Snap.FindDeclByKey(Ref.TargetDeclKey, Decl));
    Targets := NavigateInSnapshot(Snap, 20, Off + 2, navDefinition);
    try
      AssertEquals('definition yields one target', Int64(1), Int64(Targets.Count));
      AssertEquals('definition lands in the library file', Int64(10),
        Int64(Targets[0].FileId));
      { Routines publish only a name span; the target must still carry a
        usable range (gap a: zero Span used to reject every routine). }
      AssertTrue('definition target range is usable',
        Targets[0].Span.EndOffset > Targets[0].Span.StartOffset);
      AssertTrue('definition target name range is usable',
        Targets[0].NameSpan.EndOffset > Targets[0].NameSpan.StartOffset);
      AssertTrue('definition resolves to the implementation body',
        Snap.FindDeclByKey(Targets[0].DeclKey, Decl) and
        (not Decl.IsInterfaceSection));
    finally
      Targets.Free();
    end;
  finally
    Snap.Free();
    SemMap.Free();
    SynMap.Free();
    LibFacts.Free();
    AppFacts.Free();
  end;
end;

procedure TTestLspNavigate.TestRealFrontendOverloadedCrossFileDefinition_ReachesBody;
var
  Snap: TAnalysisSnapshot;
  SemMap: TDictionary<string, TFileSemanticFacts>;
  SynMap: TDictionary<TFileId, TFileSyntaxFacts>;
  LibFacts, AppFacts: TFileSemanticFacts;
  Off: Int;
  Ref: TSemanticRef;
  Decl: TSemanticDecl;
  Targets: TList<TNavigateTarget>;
begin
  BuildRealNavSnapshot('NavOLib', REALNAV_OLIB_TEXT, 'NavOApp',
    REALNAV_OAPP_TEXT, 10, 20, Snap, SemMap, SynMap, LibFacts, AppFacts);
  try
    Off := ScanFor(REALNAV_OAPP_TEXT, 'PaintShape(1)', 0);
    AssertTrue('call site found', Off >= 0);
    AssertTrue('reference covers the call name',
      FindRefAtOffset(AppFacts, Off + 2, Ref));
    AssertTrue('call is bound', (Ref.Kind = srkCall) and
      (Ref.TargetDeclKey <> ''));
    AssertTrue('snapshot resolves the chosen overload',
      Snap.FindDeclByKey(Ref.ChosenOverloadKey, Decl));
    Targets := NavigateInSnapshot(Snap, 20, Off + 2, navDefinition);
    try
      AssertEquals('definition yields one target', Int64(1), Int64(Targets.Count));
      AssertEquals('definition lands in the library file', Int64(10),
        Int64(Targets[0].FileId));
      AssertTrue('definition target range is usable',
        Targets[0].Span.EndOffset > Targets[0].Span.StartOffset);
      AssertTrue('definition target name range is usable',
        Targets[0].NameSpan.EndOffset > Targets[0].NameSpan.StartOffset);
      AssertTrue('definition resolves to the implementation body',
        Snap.FindDeclByKey(Targets[0].DeclKey, Decl) and
        (not Decl.IsInterfaceSection));
    finally
      Targets.Free();
    end;
  finally
    Snap.Free();
    SemMap.Free();
    SynMap.Free();
    LibFacts.Free();
    AppFacts.Free();
  end;
end;

{ Declaration follows the interface link: the same call site must land on
  the library heading (which, like the body, carries only a name span). }
procedure TTestLspNavigate.TestRealFrontendCrossFileDeclaration_ReachesInterface;
var
  Snap: TAnalysisSnapshot;
  SemMap: TDictionary<string, TFileSemanticFacts>;
  SynMap: TDictionary<TFileId, TFileSyntaxFacts>;
  LibFacts, AppFacts: TFileSemanticFacts;
  Off: Int;
  Ref: TSemanticRef;
  Decl: TSemanticDecl;
  Targets: TList<TNavigateTarget>;
begin
  BuildRealNavSnapshot('NavLib', REALNAV_LIB_TEXT, 'NavApp', REALNAV_APP_TEXT,
    10, 20, Snap, SemMap, SynMap, LibFacts, AppFacts);
  try
    Off := ScanFor(REALNAV_APP_TEXT, 'PaintShape(1)', 0);
    AssertTrue('call site found', Off >= 0);
    AssertTrue('reference covers the call name',
      FindRefAtOffset(AppFacts, Off + 2, Ref));
    Targets := NavigateInSnapshot(Snap, 20, Off + 2, navDeclaration);
    try
      AssertEquals('declaration yields one target', Int64(1), Int64(Targets.Count));
      AssertEquals('declaration lands in the library file', Int64(10),
        Int64(Targets[0].FileId));
      AssertTrue('declaration target range is usable',
        Targets[0].Span.EndOffset > Targets[0].Span.StartOffset);
      AssertTrue('declaration resolves to the interface heading',
        Snap.FindDeclByKey(Targets[0].DeclKey, Decl) and
        Decl.IsInterfaceSection);
    finally
      Targets.Free();
    end;
  finally
    Snap.Free();
    SemMap.Free();
    SynMap.Free();
    LibFacts.Free();
    AppFacts.Free();
  end;
end;

{ ------------------------- adapter tests ------------------------- }

procedure TTestLspNavigate.TestCapabilitiesAdvertiseFourProviders;
var
  Server: TLspServer;
  Host: TAnalysisHost;
  Frontend: TNavigateMockFrontend;
  LibId, AppId: TFileId;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Handler: TNavigateHandler;
  CapsObj: TJSONObject;
  Node: TJSONData;
begin
  Handler := OpenNavStack(Server, Host, Frontend, LibId, AppId, InStream, OutStream);
  try
    CapsObj := TJSONObject.Create();
    try
      Handler.PopulateServerCapabilities(Server.ClientCaps, CapsObj);
      Node := CapsObj.FindPath('definitionProvider');
      AssertTrue('definitionProvider advertised',
        (Node <> nil) and (Node.JSONType = jtBoolean) and Node.AsBoolean);
      Node := CapsObj.FindPath('declarationProvider');
      AssertTrue('declarationProvider advertised',
        (Node <> nil) and (Node.JSONType = jtBoolean) and Node.AsBoolean);
      Node := CapsObj.FindPath('typeDefinitionProvider');
      AssertTrue('typeDefinitionProvider advertised',
        (Node <> nil) and (Node.JSONType = jtBoolean) and Node.AsBoolean);
      Node := CapsObj.FindPath('implementationProvider');
      AssertTrue('implementationProvider advertised',
        (Node <> nil) and (Node.JSONType = jtBoolean) and Node.AsBoolean);
    finally
      CapsObj.Free();
    end;
  finally
    Server.Free();
    Host.Free();
    Frontend.Free();
    OutStream.Free();
    InStream.Free();
  end;
end;

procedure TTestLspNavigate.TestAdapterDefinition_LocationLink;
var
  Server: TLspServer;
  Host: TAnalysisHost;
  Frontend: TNavigateMockFrontend;
  LibId, AppId: TFileId;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Handler: TNavigateHandler;
  Params, TextDoc, PosObj: TJSONObject;
  Doc: TDocumentRecord;
  LspPos: TLspPosition;
  Offset: Int;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  Item, Node: TJSONData;
begin
  Handler := OpenNavStack(Server, Host, Frontend, LibId, AppId, InStream, OutStream);
  try
    Server.Documents.DidOpen(NAV_LIB_URI, 'blaise', 1, NAV_LIB_TEXT);
    Server.Documents.DidOpen(NAV_APP_URI, 'blaise', 1, NAV_APP_TEXT);
    Server.ClientCaps.SupportsLocationLink := True;
    Doc := Server.Documents.GetDocument(Server.Documents.FindByUri(NAV_APP_URI));
    Offset := ScanFor(NAV_APP_TEXT, 'S.Draw', 0) + 3;
    LspPos := Doc.LineIndex.OffsetToPosition(Offset, peUtf16);
    Params := TJSONObject.Create();
    TextDoc := TJSONObject.Create();
    TextDoc.Add('uri', NAV_APP_URI);
    Params.Add('textDocument', TextDoc);
    PosObj := TJSONObject.Create();
    PosObj.Add('line', Int64(LspPos.Line));
    PosObj.Add('character', Int64(LspPos.Character));
    Params.Add('position', PosObj);
    try
      AssertTrue('Definition handled',
        Handler.HandleRequest('textDocument/definition', Params, nil, Res, ErrCode, ErrMsg));
      try
        AssertEquals('No error', Int64(0), Int64(ErrCode));
        AssertTrue('Array result', (Res <> nil) and (Res.JSONType = jtArray));
        AssertEquals('One target', Int64(1), Int64(TJSONArray(Res).Count));
        Item := TJSONArray(Res).Items[0];
        Node := Item.FindPath('targetUri');
        AssertTrue('LocationLink carries targetUri',
          (Node <> nil) and (Node.JSONType = jtString) and (Node.AsString = NAV_LIB_URI));
        Node := Item.FindPath('targetRange.start.line');
        AssertTrue('Target range starts on the body line',
          (Node <> nil) and (Node.JSONType = jtNumber) and (Node.AsInt64 = 23));
        Node := Item.FindPath('targetSelectionRange.start.line');
        AssertTrue('Target selection starts on the body line',
          (Node <> nil) and (Node.JSONType = jtNumber) and (Node.AsInt64 = 23));
        Node := Item.FindPath('targetSelectionRange.start.character');
        AssertTrue('Target selection starts at the qualified name',
          (Node <> nil) and (Node.JSONType = jtNumber) and (Node.AsInt64 = 10));
        Node := Item.FindPath('originSelectionRange.start.line');
        AssertTrue('Origin selection starts on the use line',
          (Node <> nil) and (Node.JSONType = jtNumber) and (Node.AsInt64 = 11));
      finally
        Res.Free();
      end;
    finally
      Params.Free();
    end;
  finally
    Server.Free();
    Host.Free();
  end;
end;

procedure TTestLspNavigate.TestAdapterDefinition_LocationFallback;
var
  Server: TLspServer;
  Host: TAnalysisHost;
  Frontend: TNavigateMockFrontend;
  LibId, AppId: TFileId;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Handler: TNavigateHandler;
  Params, TextDoc, PosObj: TJSONObject;
  Doc: TDocumentRecord;
  LspPos: TLspPosition;
  Offset: Int;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  Item, Node: TJSONData;
begin
  Handler := OpenNavStack(Server, Host, Frontend, LibId, AppId, InStream, OutStream);
  try
    Server.Documents.DidOpen(NAV_LIB_URI, 'blaise', 1, NAV_LIB_TEXT);
    Server.Documents.DidOpen(NAV_APP_URI, 'blaise', 1, NAV_APP_TEXT);
    Server.ClientCaps.SupportsLocationLink := False;
    Doc := Server.Documents.GetDocument(Server.Documents.FindByUri(NAV_APP_URI));
    Offset := ScanFor(NAV_APP_TEXT, 'S.Draw', 0) + 3;
    LspPos := Doc.LineIndex.OffsetToPosition(Offset, peUtf16);
    Params := TJSONObject.Create();
    TextDoc := TJSONObject.Create();
    TextDoc.Add('uri', NAV_APP_URI);
    Params.Add('textDocument', TextDoc);
    PosObj := TJSONObject.Create();
    PosObj.Add('line', Int64(LspPos.Line));
    PosObj.Add('character', Int64(LspPos.Character));
    Params.Add('position', PosObj);
    try
      AssertTrue('Definition handled',
        Handler.HandleRequest('textDocument/definition', Params, nil, Res, ErrCode, ErrMsg));
      try
        AssertEquals('No error', Int64(0), Int64(ErrCode));
        AssertTrue('Array result', (Res <> nil) and (Res.JSONType = jtArray));
        AssertEquals('One target', Int64(1), Int64(TJSONArray(Res).Count));
        Item := TJSONArray(Res).Items[0];
        Node := Item.FindPath('uri');
        AssertTrue('Location carries the document URI',
          (Node <> nil) and (Node.JSONType = jtString) and (Node.AsString = NAV_LIB_URI));
        Node := Item.FindPath('range.start.line');
        AssertTrue('Location range starts on the body line',
          (Node <> nil) and (Node.JSONType = jtNumber) and (Node.AsInt64 = 23));
        AssertTrue('No LocationLink targetUri in fallback',
          Item.FindPath('targetUri') = nil);
      finally
        Res.Free();
      end;
    finally
      Params.Free();
    end;
  finally
    Server.Free();
    Host.Free();
  end;
end;

procedure TTestLspNavigate.TestTranscriptDefinition_LocationLink;
var
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Host: TAnalysisHost;
  Frontend: TNavigateMockFrontend;
  LibId, AppId: TFileId;
  Handler: TNavigateHandler;
  Intf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  Found: Boolean;
  Item, Node: TJSONData;
begin
  InputData :=
    FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"textDocument":{"definition":{"linkSupport":true}}}}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + NAV_LIB_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(NAV_LIB_TEXT) + '"}}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + NAV_APP_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(NAV_APP_TEXT) + '"}}}') +
    FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/definition","params":{"textDocument":{"uri":"' + NAV_APP_URI + '"},"position":{"line":11,"character":5}}}') +
    FrameMsg('{"jsonrpc":"2.0","id":3,"method":"shutdown","params":null}') +
    FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

  { The host opens both documents ahead of the transcript so the pinned
    snapshot covers them; the server opens the same URIs via didOpen. }
  Frontend := OpenHost(Host, LibId, AppId);
  AssertTrue('Lib opened in host', LibId > 0);
  AssertTrue('App opened in host', AppId > 0);
  InStream := TMemoryInputStream.Create(InputData);
  OutStream := TMemoryOutputStream.Create();
  Server := TLspServer.Create(InStream, OutStream, nil);
  try
    Handler := TNavigateHandler.Create(Server, Host);
    Intf := Handler;
    Server.Handler := Intf;
    ExitCode := Server.Run();
    AssertEquals('Clean exit after shutdown', Int64(0), Int64(ExitCode));
  finally
    Server.Free();
  end;

  Frames := ReadAllFrames(OutStream.ToString());
  try
    Found := False;
    for I := 0 to Frames.Count - 1 do
    begin
      if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
        Continue;
      try
        if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
        begin
          AssertTrue('Definition response carries a result', Msg.Result <> nil);
          AssertTrue('Result is an array', Msg.Result.JSONType = jtArray);
          AssertEquals('One target', Int64(1), Int64(TJSONArray(Msg.Result).Count));
          Item := TJSONArray(Msg.Result).Items[0];
          Node := Item.FindPath('targetUri');
          AssertTrue('Transcript target reaches the lib file',
            (Node <> nil) and (Node.AsString = NAV_LIB_URI));
          Node := Item.FindPath('targetSelectionRange.start.line');
          AssertTrue('Transcript selection on the body line',
            (Node <> nil) and (Node.AsInt64 = 23));
          Node := Item.FindPath('originSelectionRange.start.line');
          AssertTrue('Transcript origin on the use line',
            (Node <> nil) and (Node.AsInt64 = 11));
          Found := True;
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
    AssertTrue('Definition response frame observed', Found);
  finally
    Frames.Free();
  end;
  OutStream.Free();
  InStream.Free();
  Host.Free();
  Frontend.Free();
end;

procedure TTestLspNavigate.TestTranscriptDefinition_LocationFallback;
var
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Host: TAnalysisHost;
  Frontend: TNavigateMockFrontend;
  LibId, AppId: TFileId;
  Handler: TNavigateHandler;
  Intf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  Found: Boolean;
  Item, Node: TJSONData;
begin
  { No definition linkSupport: the server must fall back to Location. }
  InputData :=
    FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + NAV_LIB_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(NAV_LIB_TEXT) + '"}}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + NAV_APP_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(NAV_APP_TEXT) + '"}}}') +
    FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/definition","params":{"textDocument":{"uri":"' + NAV_APP_URI + '"},"position":{"line":11,"character":5}}}') +
    FrameMsg('{"jsonrpc":"2.0","id":3,"method":"shutdown","params":null}') +
    FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

  { The host opens both documents ahead of the transcript so the pinned
    snapshot covers them; the server opens the same URIs via didOpen. }
  Frontend := OpenHost(Host, LibId, AppId);
  AssertTrue('Lib opened in host', LibId > 0);
  AssertTrue('App opened in host', AppId > 0);
  InStream := TMemoryInputStream.Create(InputData);
  OutStream := TMemoryOutputStream.Create();
  Server := TLspServer.Create(InStream, OutStream, nil);
  try
    Handler := TNavigateHandler.Create(Server, Host);
    Intf := Handler;
    Server.Handler := Intf;
    ExitCode := Server.Run();
    AssertEquals('Clean exit after shutdown', Int64(0), Int64(ExitCode));
  finally
    Server.Free();
  end;

  Frames := ReadAllFrames(OutStream.ToString());
  try
    Found := False;
    for I := 0 to Frames.Count - 1 do
    begin
      if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
        Continue;
      try
        if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
        begin
          AssertTrue('Definition response carries a result', Msg.Result <> nil);
          AssertEquals('One target', Int64(1), Int64(TJSONArray(Msg.Result).Count));
          Item := TJSONArray(Msg.Result).Items[0];
          Node := Item.FindPath('uri');
          AssertTrue('Fallback location carries the lib URI',
            (Node <> nil) and (Node.AsString = NAV_LIB_URI));
          Node := Item.FindPath('range.start.line');
          AssertTrue('Fallback range on the body line',
            (Node <> nil) and (Node.AsInt64 = 23));
          AssertTrue('No targetUri in fallback',
            Item.FindPath('targetUri') = nil);
          Found := True;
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
    AssertTrue('Definition response frame observed', Found);
  finally
    Frames.Free();
  end;
  OutStream.Free();
  InStream.Free();
  Host.Free();
  Frontend.Free();
end;

initialization
  RegisterTest(TTestLspNavigate);

end.
