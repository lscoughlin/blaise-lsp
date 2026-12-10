{
  blaise-lsp - Bound occurrences: references and document highlights (card F4).

  Direct snapshot queries and stdio transcripts. Two overloads share the
  spelling Format, a shadowing local shares Count with its global, and one
  declaration is used from both a main and a test root. The suite asserts
  declaration-identity binding, the includeDeclaration toggle, read/write
  classification, document-local highlights, and the disappearance of a
  removed import's range. The resource files under
  src/test/resources/occurrences mirror the inline texts below.
}
unit Lsp.Test.Occurrences;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Server, Lsp.Project,
  Lsp.Facts, Lsp.Analysis, Lsp.Ide.Occurrences;

const
  OCC_LIB_TEXT =
    'unit DemoLib;'#10 +
    'interface'#10 +
    'procedure Format(Value: Int); overload;'#10 +
    'procedure Format(Value: Int; Width: Int); overload;'#10 +
    'var'#10 +
    '  Total: Int;'#10 +
    'implementation'#10 +
    'end.'#10;

  OCC_APP_TEXT =
    'program AppMain;'#10 +
    'uses DemoLib;'#10 +
    'var'#10 +
    '  Count: Int;'#10 +
    'begin'#10 +
    '  Count := 1;'#10 +
    '  Count := Count + 1;'#10 +
    '  Format(Count);'#10 +
    '  Format(Count, 2);'#10 +
    '  Mystery := 1;'#10 +
    '  Ambig := 2;'#10 +
    'end.'#10;

  OCC_APP_NOUSE_TEXT =
    'program AppMain;'#10 +
    'var'#10 +
    '  Count: Int;'#10 +
    'begin'#10 +
    '  Count := 1;'#10 +
    '  Count := Count + 1;'#10 +
    '  Format(Count);'#10 +
    '  Format(Count, 2);'#10 +
    '  Mystery := 1;'#10 +
    '  Ambig := 2;'#10 +
    'end.'#10;

  OCC_TEST_TEXT =
    'program AppTest;'#10 +
    'uses DemoLib;'#10 +
    'begin'#10 +
    '  Format(0);'#10 +
    'end.'#10;

  OCC_SHADOW_TEXT =
    'unit ShadowU;'#10 +
    'interface'#10 +
    'procedure Run;'#10 +
    'implementation'#10 +
    'var'#10 +
    '  Count: Int;'#10 +
    'procedure Run;'#10 +
    'var'#10 +
    '  Count: Int;'#10 +
    'begin'#10 +
    '  Count := 1;'#10 +
    'end;'#10 +
    'end.'#10;

  OCC_LIB_URI = 'file:///demolib.pas';
  OCC_APP_URI = 'file:///appmain.pas';
  OCC_TEST_URI = 'file:///apptest.pas';
  OCC_SHADOW_URI = 'file:///shadow.pas';

type
  { Scripted frontend deriving fixed fact shapes from the open buffer text.
    Spans are computed from the same texts the tests query, so every offset
    is exact. The DemoLib use reference is emitted only while the buffer
    still names DemoLib, which lets a uses-removal edit prove stale ranges
    disappear. Real name resolution stays the compiler frontend's job. }
  TOccurrenceScriptFrontend = class(TObject, IAnalysisFrontend)
  public
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
  end;

  TTestLspOccurrences = class(TTestCase)
  private
    function OpenStandardHost(out Host: TAnalysisHost; out LibId, AppId, TestId, ShadowId: TFileId): TOccurrenceScriptFrontend;
    function OccOffset(const AText, ASub: string; ANth: Int): Int;
    function CountKind(AList: TList<TOccurrence>; AKind: TOccurrenceKind): Int;
    function CountFile(AList: TList<TOccurrence>; AFileId: TFileId): Int;
    function CountDecls(AList: TList<TOccurrence>): Int;
    function HasSpan(AList: TList<TOccurrence>; AFileId: TFileId; AStart: Int): Boolean;
    function JsonEscape(const S: string): string;
    function FrameMsg(const ABody: string): string;
    function ReadAllFrames(const AData: string): TStringList;
    function CollectUriLines(AResult: TJSONData): TStringList;
    function HasHighlightKind(AResult: TJSONData; AKind: Int64): Boolean;
    function HighlightCount(AResult: TJSONData): Int;
    function BuildRefParams(const AUri: string; ALine, AChar: Int; AIncludeDecl: Boolean): TJSONObject;
    function BuildHighlightParams(const AUri: string; ALine, AChar: Int): TJSONObject;
    procedure LineCharOfOffset(const AText: string; AOffset: Int; out ALine, AChar: Int);
  published
    procedure TestOverloadsResolveByIdentity;
    procedure TestShadowingLocalIsolated;
    procedure TestIncludeDeclarationToggle;
    procedure TestReadWriteClassification;
    procedure TestHighlightsStayInDocument;
    procedure TestMainAndTestRoots;
    procedure TestUnboundReferenceYieldsEmpty;
    procedure TestStaleRangeRemovedAfterUseRemoved;
    procedure TestHandlerReferencesDirect;
    procedure TestTranscriptReferencesAndHighlight;
    procedure TestTranscriptUtf8NoDeclaration;
  end;

implementation

{ 0-based manual scan: Nth 1-based occurrence of N in H, or -1. Avoids any
  reliance on Pos return conventions. }
function ScanFind(const H, N: string; ANth: Int): Int;
var
  I, J, Seen: Int;
  Match: Boolean;
begin
  Result := -1;
  if (Length(N) = 0) or (ANth <= 0) then
    Exit;
  Seen := 0;
  I := 0;
  while I + Length(N) <= Length(H) do
  begin
    Match := True;
    for J := 0 to Length(N) - 1 do
    begin
      if Copy(H, I + J, 1) <> Copy(N, J, 1) then
      begin
        Match := False;
        Break;
      end;
    end;
    if Match then
    begin
      Seen := Seen + 1;
      if Seen = ANth then
        Exit(I);
      I := I + Length(N);
    end
    else
      I := I + 1;
  end;
end;

function ScanContains(const H, N: string): Boolean;
begin
  Result := ScanFind(H, N, 1) >= 0;
end;

function EndsWithStr(const P, Suffix: string): Boolean;
begin
  if Length(P) < Length(Suffix) then
    Exit(False);
  Result := Copy(P, Length(P) - Length(Suffix), Length(Suffix)) = Suffix;
end;

function MakeOccSpan(const AText, ASub: string; ANth: Int): TByteSpan;
var
  P: Int;
begin
  P := ScanFind(AText, ASub, ANth);
  Result := MakeByteSpan(P, P + Length(ASub));
end;

procedure AddDecl(AFacts: TFileSemanticFacts; const AKey, AName: string;
  AKind: TSemanticDeclKind; const ASpan: TByteSpan);
var
  D: TSemanticDecl;
begin
  D.DeclKey := AKey;
  D.FileId := AFacts.FileId;
  D.UnitName := AFacts.UnitName;
  D.OwnerName := '';
  D.Name := AName;
  D.Signature := '';
  D.TypeName := '';
  D.DocComment := '';
  D.GenericOriginUnit := '';
  D.GenericOriginKey := '';
  D.Kind := AKind;
  D.Visibility := svPublic;
  D.IsInterfaceSection := True;
  D.IsStatic := False;
  D.IsVirtual := False;
  D.IsOverride := False;
  D.IsExternal := False;
  D.IsFromArtifactOnly := False;
  D.Span := ASpan;
  D.NameSpan := ASpan;
  D.Line := 1;
  D.Col := 1;
  D.ImplDeclKey := '';
  D.IntfDeclKey := '';
  AFacts.Decls.Add(D);
end;

procedure AddRef(AFacts: TFileSemanticFacts; const AName, ATarget: string;
  AKind: TSemanticRefKind; const ASpan: TByteSpan);
var
  R: TSemanticRef;
begin
  R.FileId := AFacts.FileId;
  R.UnitName := AFacts.UnitName;
  R.Name := AName;
  R.TargetDeclKey := ATarget;
  R.TargetUnit := '';
  R.TargetQualified := '';
  R.ExprTypeName := '';
  R.ChosenOverloadKey := '';
  R.Kind := AKind;
  R.Span := ASpan;
  R.Line := 1;
  R.Col := 1;
  R.IsVirtualCall := False;
  AFacts.Refs.Add(R);
end;

{ TOccurrenceScriptFrontend }

function TOccurrenceScriptFrontend.ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
  ATextRev: Int64; ADefines: TStringList;
  const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
begin
  Result := TFileSyntaxFacts.Create(AFileId, AFilePath, ATextRev);
  Result.IsUnit := not (EndsWithStr(AFilePath, 'appmain.pas') or EndsWithStr(AFilePath, 'apptest.pas'));
  if EndsWithStr(AFilePath, 'demolib.pas') then
    Result.ModuleName := 'DemoLib'
  else if EndsWithStr(AFilePath, 'appmain.pas') then
    Result.ModuleName := 'AppMain'
  else if EndsWithStr(AFilePath, 'apptest.pas') then
    Result.ModuleName := 'AppTest'
  else
    Result.ModuleName := 'ShadowU';
end;

function TOccurrenceScriptFrontend.AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
  AContext: TCompilationContext;
  const AOverlays: TDictionary<string, string>;
  ARev: Int64): TFileSemanticFacts;
var
  CtxId: string;
begin
  if AContext <> nil then
    CtxId := AContext.ContextId
  else
    CtxId := 'default';
  if EndsWithStr(AFilePath, 'demolib.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'DemoLib', CtxId, ARev);
    Result.InterfaceFingerprint := 'occ-lib-1';
    AddDecl(Result, 'DemoLib', 'DemoLib', sdkUnit, MakeOccSpan(ASource, 'DemoLib', 1));
    AddDecl(Result, 'DemoLib.Format$1', 'Format', sdkProcedure, MakeOccSpan(ASource, 'Format', 1));
    AddDecl(Result, 'DemoLib.Format$2', 'Format', sdkProcedure, MakeOccSpan(ASource, 'Format', 2));
    AddDecl(Result, 'DemoLib.Total', 'Total', sdkGlobalVar, MakeOccSpan(ASource, 'Total', 1));
  end
  else if EndsWithStr(AFilePath, 'appmain.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'AppMain', CtxId, ARev);
    Result.InterfaceFingerprint := 'occ-app-1';
    AddDecl(Result, 'AppMain.Count', 'Count', sdkGlobalVar, MakeOccSpan(ASource, 'Count', 1));
    if ScanContains(ASource, 'DemoLib') then
      AddRef(Result, 'DemoLib', 'DemoLib', srkUnitRef, MakeOccSpan(ASource, 'DemoLib', 1));
    AddRef(Result, 'Count', 'AppMain.Count', srkWrite, MakeOccSpan(ASource, 'Count', 2));
    AddRef(Result, 'Count', 'AppMain.Count', srkWrite, MakeOccSpan(ASource, 'Count', 3));
    AddRef(Result, 'Count', 'AppMain.Count', srkRead, MakeOccSpan(ASource, 'Count', 4));
    AddRef(Result, 'Format', 'DemoLib.Format$1', srkCall, MakeOccSpan(ASource, 'Format', 1));
    AddRef(Result, 'Count', 'AppMain.Count', srkRead, MakeOccSpan(ASource, 'Count', 5));
    AddRef(Result, 'Format', 'DemoLib.Format$2', srkCall, MakeOccSpan(ASource, 'Format', 2));
    AddRef(Result, 'Count', 'AppMain.Count', srkRead, MakeOccSpan(ASource, 'Count', 6));
    AddRef(Result, 'Mystery', '', srkUnresolved, MakeOccSpan(ASource, 'Mystery', 1));
    AddRef(Result, 'Ambig', 'DemoLib.Format$1', srkAmbiguous, MakeOccSpan(ASource, 'Ambig', 1));
  end
  else if EndsWithStr(AFilePath, 'apptest.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'AppTest', CtxId, ARev);
    Result.InterfaceFingerprint := 'occ-test-1';
    if ScanContains(ASource, 'DemoLib') then
      AddRef(Result, 'DemoLib', 'DemoLib', srkUnitRef, MakeOccSpan(ASource, 'DemoLib', 1));
    AddRef(Result, 'Format', 'DemoLib.Format$1', srkCall, MakeOccSpan(ASource, 'Format', 1));
  end
  else
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'ShadowU', CtxId, ARev);
    Result.InterfaceFingerprint := 'occ-shadow-1';
    AddDecl(Result, 'ShadowU.Run', 'Run', sdkProcedure, MakeOccSpan(ASource, 'Run', 1));
    AddDecl(Result, 'ShadowU.Count', 'Count', sdkGlobalVar, MakeOccSpan(ASource, 'Count', 1));
    AddDecl(Result, 'ShadowU.Run.Count', 'Count', sdkLocalVar, MakeOccSpan(ASource, 'Count', 2));
    AddRef(Result, 'Count', 'ShadowU.Run.Count', srkWrite, MakeOccSpan(ASource, 'Count', 3));
  end;
  Result.ComputeInterfaceFingerprint();
end;

{ TTestLspOccurrences helpers }

function TTestLspOccurrences.OpenStandardHost(out Host: TAnalysisHost; out LibId, AppId, TestId, ShadowId: TFileId): TOccurrenceScriptFrontend;
begin
  Result := TOccurrenceScriptFrontend.Create();
  Host := TAnalysisHost.Create(Result);
  LibId := Host.ApplyDocumentOpen(OCC_LIB_URI, 'blaise', 1, OCC_LIB_TEXT);
  AppId := Host.ApplyDocumentOpen(OCC_APP_URI, 'blaise', 1, OCC_APP_TEXT);
  TestId := Host.ApplyDocumentOpen(OCC_TEST_URI, 'blaise', 1, OCC_TEST_TEXT);
  ShadowId := Host.ApplyDocumentOpen(OCC_SHADOW_URI, 'blaise', 1, OCC_SHADOW_TEXT);
end;

function TTestLspOccurrences.OccOffset(const AText, ASub: string; ANth: Int): Int;
begin
  Result := ScanFind(AText, ASub, ANth);
end;

function TTestLspOccurrences.CountKind(AList: TList<TOccurrence>; AKind: TOccurrenceKind): Int;
var
  I: Int;
begin
  Result := 0;
  for I := 0 to AList.Count - 1 do
  begin
    if AList[I].Kind = AKind then
      Inc(Result);
  end;
end;

function TTestLspOccurrences.CountFile(AList: TList<TOccurrence>; AFileId: TFileId): Int;
var
  I: Int;
begin
  Result := 0;
  for I := 0 to AList.Count - 1 do
  begin
    if AList[I].FileId = AFileId then
      Inc(Result);
  end;
end;

function TTestLspOccurrences.CountDecls(AList: TList<TOccurrence>): Int;
var
  I: Int;
begin
  Result := 0;
  for I := 0 to AList.Count - 1 do
  begin
    if AList[I].IsDeclaration then
      Inc(Result);
  end;
end;

function TTestLspOccurrences.HasSpan(AList: TList<TOccurrence>; AFileId: TFileId; AStart: Int): Boolean;
var
  I: Int;
begin
  Result := False;
  for I := 0 to AList.Count - 1 do
  begin
    if (AList[I].FileId = AFileId) and (AList[I].Span.StartOffset = AStart) then
      Exit(True);
  end;
end;

function TTestLspOccurrences.JsonEscape(const S: string): string;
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

function TTestLspOccurrences.FrameMsg(const ABody: string): string;
begin
  Result := 'Content-Length: ' + IntToStr(Length(ABody)) + #13#10#13#10 + ABody;
end;

function TTestLspOccurrences.ReadAllFrames(const AData: string): TStringList;
var
  Rest, LenStr, Body: string;
  I, Len: Int;
begin
  Result := TStringList.Create();
  Rest := AData;
  while Length(Rest) > 0 do
  begin
    if Copy(Rest, 0, 16) <> 'Content-Length: ' then
      Break;
    I := 16;
    LenStr := '';
    while (I < Length(Rest)) and (Copy(Rest, I, 1) <> #13) do
    begin
      LenStr := LenStr + Copy(Rest, I, 1);
      I := I + 1;
    end;
    Len := StrToIntDef(LenStr, -1);
    if Len < 0 then
      Break;
    I := I + 4;
    Body := Copy(Rest, I, Len);
    Result.Add(Body);
    Rest := Copy(Rest, I + Len, Length(Rest) - I - Len);
  end;
end;

procedure TTestLspOccurrences.LineCharOfOffset(const AText: string; AOffset: Int; out ALine, AChar: Int);
var
  I: Int;
begin
  ALine := 0;
  AChar := AOffset;
  for I := 0 to AOffset - 1 do
  begin
    if Copy(AText, I, 1) = #10 then
    begin
      ALine := ALine + 1;
      AChar := AOffset - I - 1;
    end;
  end;
end;

function TTestLspOccurrences.CollectUriLines(AResult: TJSONData): TStringList;
var
  I: Int;
  Item, UriNode, RangeNode, StartNode, LineNode, CharNode: TJSONData;
begin
  Result := TStringList.Create();
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  for I := 0 to TJSONArray(AResult).Count - 1 do
  begin
    Item := TJSONArray(AResult).Items[I];
    if (Item = nil) or (Item.JSONType <> jtObject) then
      Continue;
    UriNode := Item.FindPath('uri');
    RangeNode := Item.FindPath('range');
    if (UriNode = nil) or (RangeNode = nil) then
      Continue;
    StartNode := RangeNode.FindPath('start');
    if StartNode = nil then
      Continue;
    LineNode := StartNode.FindPath('line');
    CharNode := StartNode.FindPath('character');
    if (LineNode = nil) or (CharNode = nil) then
      Continue;
    Result.Add(UriNode.AsString + '#' + IntToStr(LineNode.AsInt64) + ':' + IntToStr(CharNode.AsInt64));
  end;
end;

function TTestLspOccurrences.HasHighlightKind(AResult: TJSONData; AKind: Int64): Boolean;
var
  I: Int;
  Item, KindNode: TJSONData;
begin
  Result := False;
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  for I := 0 to TJSONArray(AResult).Count - 1 do
  begin
    Item := TJSONArray(AResult).Items[I];
    if (Item = nil) or (Item.JSONType <> jtObject) then
      Continue;
    KindNode := Item.FindPath('kind');
    if (KindNode <> nil) and (KindNode.JSONType = jtNumber) and (KindNode.AsInt64 = AKind) then
      Exit(True);
  end;
end;

function TTestLspOccurrences.HighlightCount(AResult: TJSONData): Int;
begin
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit(0);
  Result := TJSONArray(AResult).Count;
end;

function TTestLspOccurrences.BuildRefParams(const AUri: string; ALine, AChar: Int; AIncludeDecl: Boolean): TJSONObject;
var
  TextDoc, PosObj, CtxObj: TJSONObject;
begin
  Result := TJSONObject.Create();
  TextDoc := TJSONObject.Create();
  TextDoc.Add('uri', AUri);
  Result.Add('textDocument', TextDoc);
  PosObj := TJSONObject.Create();
  PosObj.Add('line', Int64(ALine));
  PosObj.Add('character', Int64(AChar));
  Result.Add('position', PosObj);
  CtxObj := TJSONObject.Create();
  CtxObj.Add('includeDeclaration', AIncludeDecl);
  Result.Add('context', CtxObj);
end;

function TTestLspOccurrences.BuildHighlightParams(const AUri: string; ALine, AChar: Int): TJSONObject;
var
  TextDoc, PosObj: TJSONObject;
begin
  Result := TJSONObject.Create();
  TextDoc := TJSONObject.Create();
  TextDoc.Add('uri', AUri);
  Result.Add('textDocument', TextDoc);
  PosObj := TJSONObject.Create();
  PosObj.Add('line', Int64(ALine));
  PosObj.Add('character', Int64(AChar));
  Result.Add('position', PosObj);
end;

{ Published tests }

procedure TTestLspOccurrences.TestOverloadsResolveByIdentity;
var
  Frontend: TOccurrenceScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId: TFileId;
  Snap: TAnalysisSnapshot;
  Occs: TList<TOccurrence>;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId);
  try
    Snap := Host.CreateSnapshot();
    try
      { First overload call: declaration plus its own call sites, and none
        of the sibling overload. }
      Occs := FindOccurrences(Snap, AppId, OccOffset(OCC_APP_TEXT, 'Format', 1), True);
      try
        AssertEquals('Overload $1 has declaration plus two calls', Int64(3), Int64(Occs.Count));
        AssertTrue('Overload $1 declaration present',
          HasSpan(Occs, LibId, OccOffset(OCC_LIB_TEXT, 'Format', 1)));
        AssertTrue('Overload $1 call present',
          HasSpan(Occs, AppId, OccOffset(OCC_APP_TEXT, 'Format', 1)));
        AssertTrue('Overload $1 test-root call present',
          HasSpan(Occs, TestId, OccOffset(OCC_TEST_TEXT, 'Format', 1)));
        AssertTrue('Overload $2 declaration absent',
          not HasSpan(Occs, LibId, OccOffset(OCC_LIB_TEXT, 'Format', 2)));
        AssertTrue('Overload $2 call absent',
          not HasSpan(Occs, AppId, OccOffset(OCC_APP_TEXT, 'Format', 2)));
      finally
        Occs.Free();
      end;
      { Second overload call: mirror image. }
      Occs := FindOccurrences(Snap, AppId, OccOffset(OCC_APP_TEXT, 'Format', 2), True);
      try
        AssertEquals('Overload $2 has declaration plus one call', Int64(2), Int64(Occs.Count));
        AssertTrue('Overload $2 declaration present',
          HasSpan(Occs, LibId, OccOffset(OCC_LIB_TEXT, 'Format', 2)));
        AssertTrue('Overload $2 call present',
          HasSpan(Occs, AppId, OccOffset(OCC_APP_TEXT, 'Format', 2)));
      finally
        Occs.Free();
      end;
      { From the declaration name itself: declaration plus every bound call. }
      Occs := FindOccurrences(Snap, LibId, OccOffset(OCC_LIB_TEXT, 'Format', 1), True);
      try
        AssertEquals('Overload $1 from decl: decl plus two calls', Int64(3), Int64(Occs.Count));
        AssertTrue('Call in main root present',
          HasSpan(Occs, AppId, OccOffset(OCC_APP_TEXT, 'Format', 1)));
        AssertTrue('Call in test root present',
          HasSpan(Occs, TestId, OccOffset(OCC_TEST_TEXT, 'Format', 1)));
      finally
        Occs.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspOccurrences.TestShadowingLocalIsolated;
var
  Frontend: TOccurrenceScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId: TFileId;
  Snap: TAnalysisSnapshot;
  Occs: TList<TOccurrence>;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId);
  try
    Snap := Host.CreateSnapshot();
    try
      Occs := FindOccurrences(Snap, ShadowId, OccOffset(OCC_SHADOW_TEXT, 'Count', 3), True);
      try
        AssertEquals('Local write sees local decl plus itself', Int64(2), Int64(Occs.Count));
        AssertTrue('Local declaration present',
          HasSpan(Occs, ShadowId, OccOffset(OCC_SHADOW_TEXT, 'Count', 2)));
        AssertTrue('No leak into the main-root global',
          CountFile(Occs, AppId) = 0);
      finally
        Occs.Free();
      end;
      Occs := FindOccurrences(Snap, ShadowId, OccOffset(OCC_SHADOW_TEXT, 'Count', 1), True);
      try
        AssertEquals('Global decl has no bound uses here', Int64(1), Int64(Occs.Count));
        AssertTrue('Only the global declaration', CountDecls(Occs) = 1);
      finally
        Occs.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspOccurrences.TestIncludeDeclarationToggle;
var
  Frontend: TOccurrenceScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId: TFileId;
  Snap: TAnalysisSnapshot;
  Occs: TList<TOccurrence>;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId);
  try
    Snap := Host.CreateSnapshot();
    try
      Occs := FindOccurrences(Snap, AppId, OccOffset(OCC_APP_TEXT, 'Count', 2), True);
      try
        AssertEquals('Count with declaration: decl plus five uses', Int64(6), Int64(Occs.Count));
        AssertEquals('Exactly one declaration', Int64(1), Int64(CountDecls(Occs)));
      finally
        Occs.Free();
      end;
      Occs := FindOccurrences(Snap, AppId, OccOffset(OCC_APP_TEXT, 'Count', 2), False);
      try
        AssertEquals('Count without declaration: five uses', Int64(5), Int64(Occs.Count));
        AssertEquals('No declaration entry', Int64(0), Int64(CountDecls(Occs)));
      finally
        Occs.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspOccurrences.TestReadWriteClassification;
var
  Frontend: TOccurrenceScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId: TFileId;
  Snap: TAnalysisSnapshot;
  Occs: TList<TOccurrence>;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId);
  try
    Snap := Host.CreateSnapshot();
    try
      Occs := FindOccurrences(Snap, AppId, OccOffset(OCC_APP_TEXT, 'Count', 2), True);
      try
        AssertEquals('Two writes: the two assignments', Int64(2), Int64(CountKind(Occs, ockWrite)));
        AssertEquals('Four reads: decl plus three read uses', Int64(4), Int64(CountKind(Occs, ockRead)));
      finally
        Occs.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspOccurrences.TestHighlightsStayInDocument;
var
  Frontend: TOccurrenceScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId: TFileId;
  Snap: TAnalysisSnapshot;
  Occs: TList<TOccurrence>;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Format $1 is used in two files; highlights keep only this one. }
      Occs := FindDocumentHighlights(Snap, AppId, OccOffset(OCC_APP_TEXT, 'Format', 1));
      try
        AssertTrue('Highlight set is nonempty', Occs.Count > 0);
        AssertEquals('Highlights stay in the requested document',
          Int64(Occs.Count), Int64(CountFile(Occs, AppId)));
        AssertTrue('No highlight leaks into the test root', CountFile(Occs, TestId) = 0);
        AssertTrue('No highlight leaks into the library', CountFile(Occs, LibId) = 0);
      finally
        Occs.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspOccurrences.TestMainAndTestRoots;
var
  Frontend: TOccurrenceScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId: TFileId;
  Snap: TAnalysisSnapshot;
  Occs: TList<TOccurrence>;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId);
  try
    Snap := Host.CreateSnapshot();
    try
      Occs := FindOccurrences(Snap, AppId, OccOffset(OCC_APP_TEXT, 'Format', 1), True);
      try
        AssertTrue('Main-root call present',
          HasSpan(Occs, AppId, OccOffset(OCC_APP_TEXT, 'Format', 1)));
        AssertTrue('Test-root call present',
          HasSpan(Occs, TestId, OccOffset(OCC_TEST_TEXT, 'Format', 1)));
      finally
        Occs.Free();
      end;
      { The unit reference itself is bound across both roots too. }
      Occs := FindOccurrences(Snap, AppId, OccOffset(OCC_APP_TEXT, 'DemoLib', 1), True);
      try
        AssertEquals('Unit decl plus two uses', Int64(3), Int64(Occs.Count));
        AssertTrue('Main-root use present',
          HasSpan(Occs, AppId, OccOffset(OCC_APP_TEXT, 'DemoLib', 1)));
        AssertTrue('Test-root use present',
          HasSpan(Occs, TestId, OccOffset(OCC_TEST_TEXT, 'DemoLib', 1)));
      finally
        Occs.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspOccurrences.TestUnboundReferenceYieldsEmpty;
var
  Frontend: TOccurrenceScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId: TFileId;
  Snap: TAnalysisSnapshot;
  Occs: TList<TOccurrence>;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId);
  try
    Snap := Host.CreateSnapshot();
    try
      Occs := FindOccurrences(Snap, AppId, OccOffset(OCC_APP_TEXT, 'Mystery', 1), True);
      try
        AssertEquals('Unresolved reference yields nothing', Int64(0), Int64(Occs.Count));
      finally
        Occs.Free();
      end;
      Occs := FindOccurrences(Snap, AppId, OccOffset(OCC_APP_TEXT, 'Ambig', 1), True);
      try
        AssertEquals('Ambiguous reference yields nothing', Int64(0), Int64(Occs.Count));
      finally
        Occs.Free();
      end;
      Occs := FindOccurrences(Snap, AppId, 0, True);
      try
        AssertEquals('Whitespace outside every span yields nothing', Int64(0), Int64(Occs.Count));
      finally
        Occs.Free();
      end;
      Occs := FindDocumentHighlights(Snap, AppId, OccOffset(OCC_APP_TEXT, 'Mystery', 1));
      try
        AssertEquals('Unresolved highlight yields nothing', Int64(0), Int64(Occs.Count));
      finally
        Occs.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspOccurrences.TestStaleRangeRemovedAfterUseRemoved;
var
  Frontend: TOccurrenceScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId: TFileId;
  SnapA, SnapC: TAnalysisSnapshot;
  Occs: TList<TOccurrence>;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
  UseOff: Int;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId);
  try
    UseOff := OccOffset(OCC_APP_TEXT, 'DemoLib', 1);
    SnapA := Host.CreateSnapshot();
    try
      Occs := FindOccurrences(SnapA, LibId, OccOffset(OCC_LIB_TEXT, 'DemoLib', 1), True);
      try
        AssertEquals('Before removal: unit decl plus two uses', Int64(3), Int64(Occs.Count));
        AssertTrue('Main-root use range present', HasSpan(Occs, AppId, UseOff));
      finally
        Occs.Free();
      end;
    finally
      SnapA.Free();
    end;
    { Remove the imported use with a full-buffer replacement. }
    Changes[0].HasRange := False;
    Changes[0].NewText := OCC_APP_NOUSE_TEXT;
    AssertTrue('Change applies', Host.ApplyDocumentChange(OCC_APP_URI, 2, Changes, peUtf16, Err));
    SnapC := Host.CreateSnapshot();
    try
      Occs := FindOccurrences(SnapC, LibId, OccOffset(OCC_LIB_TEXT, 'DemoLib', 1), True);
      try
        AssertEquals('After removal: unit decl plus test use only', Int64(2), Int64(Occs.Count));
        AssertTrue('Removed range is gone', not HasSpan(Occs, AppId, UseOff));
        AssertTrue('Test-root use survives',
          HasSpan(Occs, TestId, OccOffset(OCC_TEST_TEXT, 'DemoLib', 1)));
      finally
        Occs.Free();
      end;
    finally
      SnapC.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspOccurrences.TestHandlerReferencesDirect;
var
  Frontend: TOccurrenceScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId: TFileId;
  Snap: TAnalysisSnapshot;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TOccurrencesHandler;
  HandlerIntf: ILspRequestHandler;
  Doc: TDocumentRecord;
  LspPos: TLspPosition;
  Params: TJSONObject;
  CapsObj: TJSONObject;
  ClientCaps: TClientCapabilities;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  Lines: TStringList;
  LineNum, CharNum: Int;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId);
  try
    Snap := Host.CreateSnapshot();
    try
      InStream := TMemoryInputStream.Create('');
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TOccurrencesHandler.Create(Server);
          HandlerIntf := Handler;
          Server.Handler := HandlerIntf;
          Handler.Snapshot := Snap;
          Server.Documents.DidOpen(OCC_LIB_URI, 'blaise', 1, OCC_LIB_TEXT);
          Server.Documents.DidOpen(OCC_APP_URI, 'blaise', 1, OCC_APP_TEXT);
          Server.Documents.DidOpen(OCC_TEST_URI, 'blaise', 1, OCC_TEST_TEXT);
          Server.Documents.DidOpen(OCC_SHADOW_URI, 'blaise', 1, OCC_SHADOW_TEXT);

          CapsObj := TJSONObject.Create();
          try
            ClientCaps := TClientCapabilities.Create();
            try
              Handler.PopulateServerCapabilities(ClientCaps, CapsObj);
              AssertTrue('referencesProvider advertised',
                (CapsObj.FindPath('referencesProvider') <> nil) and
                (CapsObj.FindPath('referencesProvider').JSONType = jtBoolean) and
                CapsObj.FindPath('referencesProvider').AsBoolean);
              AssertTrue('documentHighlightProvider advertised',
                (CapsObj.FindPath('documentHighlightProvider') <> nil) and
                (CapsObj.FindPath('documentHighlightProvider').JSONType = jtBoolean) and
                CapsObj.FindPath('documentHighlightProvider').AsBoolean);
            finally
              ClientCaps.Free();
            end;
          finally
            CapsObj.Free();
          end;

          { references with includeDeclaration at the $1 call site. }
          Doc := Server.Documents.GetDocument(Server.Documents.FindByUri(OCC_APP_URI));
          LspPos := Doc.LineIndex.OffsetToPosition(OccOffset(OCC_APP_TEXT, 'Format', 1), peUtf16);
          Params := BuildRefParams(OCC_APP_URI, LspPos.Line, LspPos.Character, True);
          try
            AssertTrue('references handled',
              Handler.HandleRequest('textDocument/references', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              Lines := CollectUriLines(Res);
              try
                AssertEquals('Decl plus two calls', Int64(3), Int64(Lines.Count));
                LineCharOfOffset(OCC_TEST_TEXT, OccOffset(OCC_TEST_TEXT, 'Format', 1), LineNum, CharNum);
                AssertTrue('Test-root call encoded',
                  Lines.IndexOf(OCC_TEST_URI + '#' + IntToStr(LineNum) + ':' + IntToStr(CharNum)) >= 0);
              finally
                Lines.Free();
              end;
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          { documentHighlight at a write: write and read kinds both appear. }
          LspPos := Doc.LineIndex.OffsetToPosition(OccOffset(OCC_APP_TEXT, 'Count', 2), peUtf16);
          Params := BuildHighlightParams(OCC_APP_URI, LspPos.Line, LspPos.Character);
          try
            AssertTrue('highlight handled',
              Handler.HandleRequest('textDocument/documentHighlight', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertEquals('Decl plus five uses in one document', Int64(6), Int64(HighlightCount(Res)));
              AssertTrue('A write highlight present', HasHighlightKind(Res, 3));
              AssertTrue('A read highlight present', HasHighlightKind(Res, 2));
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          { Unknown methods are not claimed. }
          Params := TJSONObject.Create();
          try
            AssertTrue('Unknown method declined',
              not Handler.HandleRequest('textDocument/hover', Params, nil, Res, ErrCode, ErrMsg));
            if Res <> nil then
              Res.Free();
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
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspOccurrences.TestTranscriptReferencesAndHighlight;
var
  Frontend: TOccurrenceScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId: TFileId;
  Snap: TAnalysisSnapshot;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TOccurrencesHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  FoundRefs, FoundHl: Boolean;
  Lines: TStringList;
  LineNum, CharNum: Int;
  DeclLine, DeclChar: Int;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Default UTF-16 client. Reference at the $1 call with the declaration
        included, then a highlight at a Count write. }
      LineCharOfOffset(OCC_APP_TEXT, OccOffset(OCC_APP_TEXT, 'Format', 1), LineNum, CharNum);
      LineCharOfOffset(OCC_LIB_TEXT, OccOffset(OCC_LIB_TEXT, 'Format', 1), DeclLine, DeclChar);
      InputData :=
        FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + OCC_LIB_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(OCC_LIB_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + OCC_APP_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(OCC_APP_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + OCC_TEST_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(OCC_TEST_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/references","params":{"textDocument":{"uri":"' + OCC_APP_URI + '"},"position":{"line":' + IntToStr(LineNum) + ',"character":' + IntToStr(CharNum) + '},"context":{"includeDeclaration":true}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":3,"method":"textDocument/documentHighlight","params":{"textDocument":{"uri":"' + OCC_APP_URI + '"},"position":{"line":6,"character":2}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":4,"method":"shutdown","params":null}') +
        FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

      InStream := TMemoryInputStream.Create(InputData);
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TOccurrencesHandler.Create(Server);
          HandlerIntf := Handler;
          Server.Handler := HandlerIntf;
          Handler.Snapshot := Snap;
          ExitCode := Server.Run();
          AssertEquals('Clean exit after shutdown', Int64(0), Int64(ExitCode));
        finally
          Server.Free();
        end;
        Frames := ReadAllFrames(OutStream.ToString());
        try
          FoundRefs := False;
          FoundHl := False;
          for I := 0 to Frames.Count - 1 do
          begin
            if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
              Continue;
            try
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
              begin
                AssertTrue('References response carries a result', Msg.Result <> nil);
                Lines := CollectUriLines(Msg.Result);
                try
                  AssertEquals('Decl plus main and test calls', Int64(3), Int64(Lines.Count));
                  AssertTrue('Library declaration encoded',
                    Lines.IndexOf(OCC_LIB_URI + '#' + IntToStr(DeclLine) + ':' + IntToStr(DeclChar)) >= 0);
                  LineCharOfOffset(OCC_TEST_TEXT, OccOffset(OCC_TEST_TEXT, 'Format', 1), LineNum, CharNum);
                  AssertTrue('Test-root call encoded',
                    Lines.IndexOf(OCC_TEST_URI + '#' + IntToStr(LineNum) + ':' + IntToStr(CharNum)) >= 0);
                finally
                  Lines.Free();
                end;
                Msg.Result.Free();
                Msg.Result := nil;
                FoundRefs := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(3)) then
              begin
                AssertTrue('Highlight response carries a result', Msg.Result <> nil);
                AssertEquals('Decl plus five uses highlighted', Int64(6), Int64(HighlightCount(Msg.Result)));
                AssertTrue('Write kind present', HasHighlightKind(Msg.Result, 3));
                AssertTrue('Read kind present', HasHighlightKind(Msg.Result, 2));
                Msg.Result.Free();
                Msg.Result := nil;
                FoundHl := True;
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
          AssertTrue('References response observed', FoundRefs);
          AssertTrue('Highlight response observed', FoundHl);
        finally
          Frames.Free();
        end;
      finally
        OutStream.Free();
        InStream.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspOccurrences.TestTranscriptUtf8NoDeclaration;
var
  Frontend: TOccurrenceScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId: TFileId;
  Snap: TAnalysisSnapshot;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TOccurrencesHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  Found: Boolean;
  Lines: TStringList;
  LineNum, CharNum: Int;
  DeclLine, DeclChar: Int;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId);
  try
    Snap := Host.CreateSnapshot();
    try
      { UTF-8 client, declaration excluded: only the two call sites return. }
      LineCharOfOffset(OCC_APP_TEXT, OccOffset(OCC_APP_TEXT, 'Format', 1), LineNum, CharNum);
      LineCharOfOffset(OCC_LIB_TEXT, OccOffset(OCC_LIB_TEXT, 'Format', 1), DeclLine, DeclChar);
      InputData :=
        FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"general":{"positionEncodings":["utf-8"]}}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + OCC_LIB_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(OCC_LIB_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + OCC_APP_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(OCC_APP_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + OCC_TEST_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(OCC_TEST_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/references","params":{"textDocument":{"uri":"' + OCC_APP_URI + '"},"position":{"line":' + IntToStr(LineNum) + ',"character":' + IntToStr(CharNum) + '},"context":{"includeDeclaration":false}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":3,"method":"shutdown","params":null}') +
        FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

      InStream := TMemoryInputStream.Create(InputData);
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TOccurrencesHandler.Create(Server);
          HandlerIntf := Handler;
          Server.Handler := HandlerIntf;
          Handler.Snapshot := Snap;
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
                AssertTrue('References response carries a result', Msg.Result <> nil);
                Lines := CollectUriLines(Msg.Result);
                try
                  AssertEquals('Two calls, no declaration', Int64(2), Int64(Lines.Count));
                  AssertTrue('Declaration excluded by toggle',
                    Lines.IndexOf(OCC_LIB_URI + '#' + IntToStr(DeclLine) + ':' + IntToStr(DeclChar)) < 0);
                  AssertTrue('UTF-8 positions match UTF-16 for ASCII text',
                    Lines.IndexOf(OCC_APP_URI + '#' + IntToStr(LineNum) + ':' + IntToStr(CharNum)) >= 0);
                finally
                  Lines.Free();
                end;
                Msg.Result.Free();
                Msg.Result := nil;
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
          AssertTrue('References response observed', Found);
        finally
          Frames.Free();
        end;
      finally
        OutStream.Free();
        InStream.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

initialization
  RegisterTest(TTestLspOccurrences);

end.
