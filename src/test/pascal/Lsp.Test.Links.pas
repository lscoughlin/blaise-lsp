{
  blaise-lsp - Document links and link resolution (card F14).

  Direct snapshot queries and stdio transcripts. A program uses a plain
  unit, a dotted unit, a missing unit and an ambiguous unit (two search
  directories provide it), and embeds two present assets plus one missing
  asset through the EMBED and EMBEDSTR directives. The suite asserts resolution
  through the selected context's actual search path, canonical targets
  with spaces and escaped URI characters, exact source ranges, and that
  missing or ambiguous targets stay unresolved. The resource files under
  src/test/resources/links supply the on-disk search roots.
}
unit Lsp.Test.Links;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Server, Lsp.Project,
  Lsp.Facts, Lsp.Analysis, Lsp.Ide.Links;

const
  LINKS_APP_TEXT =
    'program AppMain;'#10 +
    'uses DemoLib, Vendor.Widget, GhostUnit, DupLib;'#10 +
    'const Greeting: string = {$EMBEDSTR ''data/version.txt''};'#10 +
    'const LogoBytes = {$EMBED ''data/my asset.dat''};'#10 +
    'const LostBytes = {$EMBED ''data/lost.bin''};'#10 +
    'begin'#10 +
    'end.'#10;

  LINKS_USE_NAMES: array[0..3] of string = (
    'DemoLib', 'Vendor.Widget', 'GhostUnit', 'DupLib'
  );

type
  { Scripted frontend publishing fixed link facts from the open buffer
    text. Uses edges carry the exact source span of each expected name and
    embed assets the exact directive span plus the quoted path, so every
    offset is exact. Real name resolution stays the compiler frontend's
    job; the query resolves names to files through the project search
    path only. }
  TLinkScriptFrontend = class(TObject, IAnalysisFrontend)
  public
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
  end;

  TTestLspLinks = class(TTestCase)
  private
    function OpenStandardHost(out Host: TAnalysisHost; out AppId: TFileId;
      out FixtureDir, AppUri: string): TLinkScriptFrontend;
    function FindLinksDir: string;
    function LinkOffset(const ASub: string; ANth: Int): Int;
    function FindLink(AList: TList<TDocumentLink>; const AName: string): Int;
    function ExpectedTarget(const AFixtureDir, ARel: string): string;
    function JsonEscape(const S: string): string;
    function FrameMsg(const ABody: string): string;
    function ReadAllFrames(const AData: string): TStringList;
    procedure LineCharOfOffset(const AText: string; AOffset: Int; out ALine, AChar: Int);
    function BuildLinkParams(const AUri: string): TJSONObject;
    function BuildResolveParams(const AUri: string; AOffset: Int;
      ALine, AChar, AEndLine, AEndChar: Int): TJSONObject;
    function CollectLinkTargets(AResult: TJSONData): TStringList;
    function FindLinkItem(AResult: TJSONData; AStartLine, AStartChar: Int): TJSONObject;
  published
    procedure TestDottedUsesResolvesThroughSearchPath;
    procedure TestAssetsResolveThroughSearchPath;
    procedure TestMissingAndAmbiguousStayUnresolved;
    procedure TestResolveAtOffset;
    procedure TestHandlerDocumentLinkDirect;
    procedure TestResolveRoundTripDirect;
    procedure TestTranscriptSupportedClient;
    procedure TestTranscriptReducedClient;
  end;

implementation

{ 0-based manual scan: Nth 1-based occurrence of N in H at/after From, or
  -1. Avoids any reliance on Pos return conventions. }
function ScanFindFrom(const H, N: string; ANth, AFrom: Int): Int;
var
  I, J, Seen: Int;
  Match: Boolean;
begin
  Result := -1;
  if (Length(N) = 0) or (ANth <= 0) or (AFrom < 0) then
    Exit;
  Seen := 0;
  I := AFrom;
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

function ScanFind(const H, N: string; ANth: Int): Int;
begin
  Result := ScanFindFrom(H, N, ANth, 0);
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

function IsLetterByte(const Ch: string): Boolean;
begin
  Result := ((Ch >= 'A') and (Ch <= 'Z')) or ((Ch >= 'a') and (Ch <= 'z'));
end;

{ TLinkScriptFrontend }

function TLinkScriptFrontend.ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
  ATextRev: Int64; ADefines: TStringList;
  const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
var
  I, NameOff: Int;
  Edge: TUsesEdge;
  Pos, Start, K, Q1, Q2, CloseBrace: Int;
  Keyword, AssetPath: string;
  Ref: TEmbedAssetRef;
begin
  Result := TFileSyntaxFacts.Create(AFileId, AFilePath, ATextRev);
  Result.IsUnit := False;
  Result.ModuleName := 'AppMain';
  for I := 0 to 3 do
  begin
    NameOff := ScanFind(ASource, LINKS_USE_NAMES[I], 1);
    if NameOff < 0 then
      Continue;
    Edge.UnitName := LINKS_USE_NAMES[I];
    Edge.Span := MakeByteSpan(NameOff, NameOff + Length(LINKS_USE_NAMES[I]));
    Edge.IsInterfaceSection := True;
    Result.UsesEdges.Add(Edge);
  end;
  { Generic directive scan: the EMBED 'path' and EMBEDSTR 'path' forms.
    The keyword after the opening brace decides the string-embed flag;
    the quoted text is the asset path and the whole directive is the
    source span. }
  Pos := 0;
  while True do
  begin
    Start := ScanFindFrom(ASource, '{$', 1, Pos);
    if Start < 0 then
      Break;
    Pos := Start + 2;
    K := Start + 2;
    while (K < Length(ASource)) and (Copy(ASource, K, 1) = ' ') do
      Inc(K);
    Keyword := '';
    while (K < Length(ASource)) and IsLetterByte(Copy(ASource, K, 1)) do
    begin
      Keyword := Keyword + Copy(ASource, K, 1);
      Inc(K);
    end;
    if (Keyword <> 'EMBED') and (Keyword <> 'EMBEDSTR') then
      Continue;
    Q1 := ScanFindFrom(ASource, '''', 1, K);
    if Q1 < 0 then
      Break;
    Q2 := ScanFindFrom(ASource, '''', 1, Q1 + 1);
    if Q2 < 0 then
      Break;
    CloseBrace := ScanFindFrom(ASource, '}', 1, Q2 + 1);
    if CloseBrace < 0 then
      Break;
    AssetPath := Copy(ASource, Q1 + 1, Q2 - Q1 - 1);
    Ref.DirectiveSpan := MakeByteSpan(Start, CloseBrace + 1);
    Ref.AssetPath := AssetPath;
    Ref.IsStringEmbed := Keyword = 'EMBEDSTR';
    Result.EmbedAssets.Add(Ref);
    Pos := CloseBrace + 1;
  end;
end;

function TLinkScriptFrontend.AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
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
  Result := TFileSemanticFacts.Create(AFileId, 'AppMain', CtxId, ARev);
  Result.InterfaceFingerprint := 'links-1';
  Result.ComputeInterfaceFingerprint();
end;

{ TTestLspLinks helpers }

function TTestLspLinks.FindLinksDir: string;
var
  ExeDir: string;

  function Probe(const APath: string; out AAbs: string): Boolean;
  begin
    Result := False;
    AAbs := '';
    if not FileExists(APath + '/my libs/demolib.pas') then
      Exit;
    AAbs := ExpandFileName(APath);
    Result := FileExists(AAbs + '/my libs/demolib.pas');
  end;

begin
  Result := '';
  if Probe('src/test/resources/links', Result) then
    Exit;
  if Probe('../blaise-lsp/src/test/resources/links', Result) then
    Exit;
  ExeDir := ExtractFilePath(ParamStr(0));
  if (ExeDir <> '') and Probe(ExeDir + '../src/test/resources/links', Result) then
    Exit;
  AssertTrue('links fixture directory found', False);
end;

function TTestLspLinks.OpenStandardHost(out Host: TAnalysisHost; out AppId: TFileId;
  out FixtureDir, AppUri: string): TLinkScriptFrontend;
var
  Graph: TProjectGraph;
  Ctx: TCompilationContext;
begin
  Result := TLinkScriptFrontend.Create();
  Host := TAnalysisHost.Create(Result);
  FixtureDir := FindLinksDir();
  Graph := TProjectGraph.Create();
  Ctx := TCompilationContext.Create();
  Ctx.ContextId := 'links:main';
  Ctx.SourceDir := FixtureDir;
  Ctx.UnitPaths.Add(FixtureDir + '/my libs');
  Ctx.UnitPaths.Add(FixtureDir + '/alt-a');
  Ctx.UnitPaths.Add(FixtureDir + '/alt-b');
  Graph.Contexts.Add(Ctx);
  AssertTrue('project graph applies', Host.ApplyProjectGraph(Graph));
  AppUri := FilePathToUri(FixtureDir + '/app main.pas');
  AppId := Host.ApplyDocumentOpen(AppUri, 'blaise', 1, LINKS_APP_TEXT);
end;

function TTestLspLinks.LinkOffset(const ASub: string; ANth: Int): Int;
begin
  Result := ScanFind(LINKS_APP_TEXT, ASub, ANth);
end;

function TTestLspLinks.FindLink(AList: TList<TDocumentLink>; const AName: string): Int;
var
  I: Int;
begin
  Result := -1;
  for I := 0 to AList.Count - 1 do
  begin
    if AList[I].Name = AName then
      Exit(I);
  end;
end;

function TTestLspLinks.ExpectedTarget(const AFixtureDir, ARel: string): string;
begin
  Result := FilePathToUri(CanonicalizePath(AFixtureDir + '/' + ARel));
end;

function TTestLspLinks.JsonEscape(const S: string): string;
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

function TTestLspLinks.FrameMsg(const ABody: string): string;
begin
  Result := 'Content-Length: ' + IntToStr(Length(ABody)) + #13#10#13#10 + ABody;
end;

function TTestLspLinks.ReadAllFrames(const AData: string): TStringList;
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

procedure TTestLspLinks.LineCharOfOffset(const AText: string; AOffset: Int; out ALine, AChar: Int);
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

function TTestLspLinks.BuildLinkParams(const AUri: string): TJSONObject;
var
  TextDoc: TJSONObject;
begin
  Result := TJSONObject.Create();
  TextDoc := TJSONObject.Create();
  TextDoc.Add('uri', AUri);
  Result.Add('textDocument', TextDoc);
end;

function TTestLspLinks.BuildResolveParams(const AUri: string; AOffset: Int;
  ALine, AChar, AEndLine, AEndChar: Int): TJSONObject;
var
  DataObj, RangeObj, StartObj, EndObj: TJSONObject;
begin
  Result := TJSONObject.Create();
  RangeObj := TJSONObject.Create();
  StartObj := TJSONObject.Create();
  StartObj.Add('line', Int64(ALine));
  StartObj.Add('character', Int64(AChar));
  RangeObj.Add('start', StartObj);
  EndObj := TJSONObject.Create();
  EndObj.Add('line', Int64(AEndLine));
  EndObj.Add('character', Int64(AEndChar));
  RangeObj.Add('end', EndObj);
  Result.Add('range', RangeObj);
  DataObj := TJSONObject.Create();
  DataObj.Add('uri', AUri);
  DataObj.Add('offset', Int64(AOffset));
  Result.Add('data', DataObj);
end;

function TTestLspLinks.CollectLinkTargets(AResult: TJSONData): TStringList;
var
  I: Int;
  Item, TargetNode: TJSONData;
begin
  Result := TStringList.Create();
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  for I := 0 to TJSONArray(AResult).Count - 1 do
  begin
    Item := TJSONArray(AResult).Items[I];
    if (Item = nil) or (Item.JSONType <> jtObject) then
      Continue;
    TargetNode := Item.FindPath('target');
    if (TargetNode <> nil) and (TargetNode.JSONType = jtString) then
      Result.Add(TargetNode.AsString)
    else
      Result.Add('');
  end;
end;

function TTestLspLinks.FindLinkItem(AResult: TJSONData; AStartLine, AStartChar: Int): TJSONObject;
var
  I: Int;
  Item, RangeNode, StartNode, LineNode, CharNode: TJSONData;
begin
  Result := nil;
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  for I := 0 to TJSONArray(AResult).Count - 1 do
  begin
    Item := TJSONArray(AResult).Items[I];
    if (Item = nil) or (Item.JSONType <> jtObject) then
      Continue;
    RangeNode := Item.FindPath('range');
    if (RangeNode = nil) or (RangeNode.JSONType <> jtObject) then
      Continue;
    StartNode := RangeNode.FindPath('start');
    if (StartNode = nil) or (StartNode.JSONType <> jtObject) then
      Continue;
    LineNode := StartNode.FindPath('line');
    CharNode := StartNode.FindPath('character');
    if (LineNode = nil) or (CharNode = nil) then
      Continue;
    if (LineNode.JSONType <> jtNumber) or (CharNode.JSONType <> jtNumber) then
      Continue;
    if (LineNode.AsInt64 = Int64(AStartLine)) and (CharNode.AsInt64 = Int64(AStartChar)) then
      Exit(TJSONObject(Item));
  end;
end;

{ Published tests }

procedure TTestLspLinks.TestDottedUsesResolvesThroughSearchPath;
var
  Frontend: TLinkScriptFrontend;
  Host: TAnalysisHost;
  AppId: TFileId;
  FixtureDir, AppUri: string;
  Snap: TAnalysisSnapshot;
  Links: TList<TDocumentLink>;
  Idx: Int;
  WantLib, WantWidget: string;
begin
  Frontend := OpenStandardHost(Host, AppId, FixtureDir, AppUri);
  try
    Snap := Host.CreateSnapshot();
    try
      Links := FindDocumentLinks(Snap, AppId);
      try
        AssertEquals('Four uses plus three assets', Int64(7), Int64(Links.Count));
        Idx := FindLink(Links, 'DemoLib');
        AssertTrue('DemoLib link present', Idx >= 0);
        WantLib := ExpectedTarget(FixtureDir, 'my libs/demolib.pas');
        AssertEquals('DemoLib canonical target', WantLib, Links[Idx].TargetUri);
        AssertTrue('Space directory is escaped', ScanContains(WantLib, '%20'));
        AssertEquals('DemoLib source start', Int64(LinkOffset('DemoLib', 1)),
          Int64(Links[Idx].SourceSpan.StartOffset));
        AssertEquals('DemoLib source end', Int64(LinkOffset('DemoLib', 1) + Length('DemoLib')),
          Int64(Links[Idx].SourceSpan.EndOffset));
        AssertFalse('DemoLib not ambiguous', Links[Idx].Ambiguous);
        Idx := FindLink(Links, 'Vendor.Widget');
        AssertTrue('Dotted use link present', Idx >= 0);
        WantWidget := ExpectedTarget(FixtureDir, 'my libs/vendor.widget.pas');
        AssertEquals('Dotted canonical target', WantWidget, Links[Idx].TargetUri);
        AssertEquals('Dotted source start', Int64(LinkOffset('Vendor.Widget', 1)),
          Int64(Links[Idx].SourceSpan.StartOffset));
        AssertEquals('Dotted source end',
          Int64(LinkOffset('Vendor.Widget', 1) + Length('Vendor.Widget')),
          Int64(Links[Idx].SourceSpan.EndOffset));
        AssertFalse('Dotted use not ambiguous', Links[Idx].Ambiguous);
      finally
        Links.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspLinks.TestAssetsResolveThroughSearchPath;
var
  Frontend: TLinkScriptFrontend;
  Host: TAnalysisHost;
  AppId: TFileId;
  FixtureDir, AppUri: string;
  Snap: TAnalysisSnapshot;
  Links: TList<TDocumentLink>;
  Idx: Int;
  WantAsset, WantVersion: string;
  DirOff, DirEnd: Int;
begin
  Frontend := OpenStandardHost(Host, AppId, FixtureDir, AppUri);
  try
    Snap := Host.CreateSnapshot();
    try
      Links := FindDocumentLinks(Snap, AppId);
      try
        Idx := FindLink(Links, 'data/my asset.dat');
        AssertTrue('Spaced asset link present', Idx >= 0);
        AssertTrue('Asset kind recorded', Links[Idx].Kind = lkAsset);
        WantAsset := ExpectedTarget(FixtureDir, 'data/my asset.dat');
        AssertEquals('Spaced asset canonical target', WantAsset, Links[Idx].TargetUri);
        AssertTrue('Space in asset name is escaped', ScanContains(WantAsset, '%20'));
        DirOff := LinkOffset('{$EMBED ''data/my asset.dat''}', 1);
        AssertTrue('Asset directive found', DirOff >= 0);
        DirEnd := DirOff + Length('{$EMBED ''data/my asset.dat''}');
        AssertEquals('Asset directive source start', Int64(DirOff),
          Int64(Links[Idx].SourceSpan.StartOffset));
        AssertEquals('Asset directive source end', Int64(DirEnd),
          Int64(Links[Idx].SourceSpan.EndOffset));
        AssertFalse('Asset not ambiguous', Links[Idx].Ambiguous);
        Idx := FindLink(Links, 'data/version.txt');
        AssertTrue('EMBEDSTR asset link present', Idx >= 0);
        WantVersion := ExpectedTarget(FixtureDir, 'data/version.txt');
        AssertEquals('EMBEDSTR canonical target', WantVersion, Links[Idx].TargetUri);
        Idx := FindLink(Links, 'data/lost.bin');
        AssertTrue('Missing asset link present', Idx >= 0);
        AssertEquals('Missing asset has no target', '', Links[Idx].TargetUri);
        AssertFalse('Missing asset not ambiguous', Links[Idx].Ambiguous);
      finally
        Links.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspLinks.TestMissingAndAmbiguousStayUnresolved;
var
  Frontend: TLinkScriptFrontend;
  Host: TAnalysisHost;
  AppId: TFileId;
  FixtureDir, AppUri: string;
  Snap: TAnalysisSnapshot;
  Links: TList<TDocumentLink>;
  Idx: Int;
begin
  Frontend := OpenStandardHost(Host, AppId, FixtureDir, AppUri);
  try
    Snap := Host.CreateSnapshot();
    try
      Links := FindDocumentLinks(Snap, AppId);
      try
        Idx := FindLink(Links, 'GhostUnit');
        AssertTrue('Missing use link present', Idx >= 0);
        AssertEquals('Missing use has no target', '', Links[Idx].TargetUri);
        AssertFalse('Missing use not ambiguous', Links[Idx].Ambiguous);
        AssertEquals('Missing use keeps its source span',
          Int64(LinkOffset('GhostUnit', 1)),
          Int64(Links[Idx].SourceSpan.StartOffset));
        Idx := FindLink(Links, 'DupLib');
        AssertTrue('Ambiguous use link present', Idx >= 0);
        AssertEquals('Ambiguous use has no target', '', Links[Idx].TargetUri);
        AssertTrue('Ambiguous use flagged', Links[Idx].Ambiguous);
      finally
        Links.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspLinks.TestResolveAtOffset;
var
  Frontend: TLinkScriptFrontend;
  Host: TAnalysisHost;
  AppId: TFileId;
  FixtureDir, AppUri: string;
  Snap: TAnalysisSnapshot;
  Link: TDocumentLink;
  Found: Boolean;
  WantLib: string;
begin
  Frontend := OpenStandardHost(Host, AppId, FixtureDir, AppUri);
  try
    Snap := Host.CreateSnapshot();
    try
      WantLib := ExpectedTarget(FixtureDir, 'my libs/demolib.pas');
      Found := ResolveDocumentLinkAt(Snap, AppId, LinkOffset('DemoLib', 1) + 2, Link);
      AssertTrue('Offset inside use resolves', Found);
      AssertEquals('Resolved name', 'DemoLib', Link.Name);
      AssertEquals('Resolved target', WantLib, Link.TargetUri);
      Found := ResolveDocumentLinkAt(Snap, AppId,
        LinkOffset('data/my asset.dat', 1), Link);
      AssertTrue('Offset inside asset path resolves', Found);
      AssertTrue('Asset kind returned', Link.Kind = lkAsset);
      Found := ResolveDocumentLinkAt(Snap, AppId, LinkOffset('GhostUnit', 1) + 1, Link);
      AssertTrue('Missing use still locates its link', Found);
      AssertEquals('Missing link has no target', '', Link.TargetUri);
      Found := ResolveDocumentLinkAt(Snap, AppId, 0, Link);
      AssertFalse('Offset in whitespace resolves nothing', Found);
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspLinks.TestHandlerDocumentLinkDirect;
var
  Frontend: TLinkScriptFrontend;
  Host: TAnalysisHost;
  AppId: TFileId;
  FixtureDir, AppUri: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TLinksHandler;
  HandlerIntf: ILspRequestHandler;
  Params: TJSONObject;
  CapsObj: TJSONObject;
  ClientCaps: TClientCapabilities;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  Targets: TStringList;
  WantLib: string;
  ProvNode: TJSONData;
  Item: TJSONObject;
  LibLine, LibChar: Int;
begin
  Frontend := OpenStandardHost(Host, AppId, FixtureDir, AppUri);
  try
    InStream := TMemoryInputStream.Create('');
    OutStream := TMemoryOutputStream.Create();
    try
      Server := TLspServer.Create(InStream, OutStream, nil);
      try
        Handler := TLinksHandler.Create(Server, Host);
        HandlerIntf := Handler;
        Server.Handler := HandlerIntf;
        Server.Documents.DidOpen(AppUri, 'blaise', 1, LINKS_APP_TEXT);

        CapsObj := TJSONObject.Create();
        try
          ClientCaps := TClientCapabilities.Create();
          try
            Handler.PopulateServerCapabilities(ClientCaps, CapsObj);
            ProvNode := CapsObj.FindPath('documentLinkProvider');
            AssertTrue('documentLinkProvider advertised', ProvNode <> nil);
            AssertTrue('resolveProvider advertised',
              (ProvNode.FindPath('resolveProvider') <> nil) and
              (ProvNode.FindPath('resolveProvider').JSONType = jtBoolean) and
              ProvNode.FindPath('resolveProvider').AsBoolean);
          finally
            ClientCaps.Free();
          end;
        finally
          CapsObj.Free();
        end;

        Params := BuildLinkParams(AppUri);
        try
          AssertTrue('documentLink handled',
            Handler.HandleRequest('textDocument/documentLink', Params, nil, Res, ErrCode, ErrMsg));
          try
            AssertEquals('No error', Int64(0), Int64(ErrCode));
            AssertTrue('Array result', (Res <> nil) and (Res.JSONType = jtArray));
            AssertEquals('Seven links', Int64(7), Int64(TJSONArray(Res).Count));
            Targets := CollectLinkTargets(Res);
            try
              WantLib := ExpectedTarget(FixtureDir, 'my libs/demolib.pas');
              AssertTrue('DemoLib target encoded', Targets.IndexOf(WantLib) >= 0);
              AssertTrue('Missing target not encoded', Targets.IndexOf('') >= 0);
            finally
              Targets.Free();
            end;
            LineCharOfOffset(LINKS_APP_TEXT, LinkOffset('DemoLib', 1), LibLine, LibChar);
            Item := FindLinkItem(Res, LibLine, LibChar);
            AssertTrue('DemoLib item found by range', Item <> nil);
            AssertTrue('Tooltip names the unit',
              (Item.FindPath('tooltip') <> nil) and
              (Item.FindPath('tooltip').AsString = 'unit DemoLib'));
            AssertTrue('Data carries the source identity',
              (Item.FindPath('data') <> nil) and
              (Item.FindPath('data').FindPath('uri') <> nil) and
              (Item.FindPath('data').FindPath('uri').AsString = AppUri) and
              (Item.FindPath('data').FindPath('offset') <> nil) and
              (Item.FindPath('data').FindPath('offset').AsInt64 = Int64(LinkOffset('DemoLib', 1))));
          finally
            Res.Free();
          end;
        finally
          Params.Free();
        end;

        Params := BuildLinkParams('file:///no-such-doc.pas');
        try
          AssertTrue('unknown document handled',
            Handler.HandleRequest('textDocument/documentLink', Params, nil, Res, ErrCode, ErrMsg));
          try
            AssertEquals('No error', Int64(0), Int64(ErrCode));
            AssertTrue('Empty array for unknown document',
              (Res <> nil) and (Res.JSONType = jtArray) and (TJSONArray(Res).Count = 0));
          finally
            Res.Free();
          end;
        finally
          Params.Free();
        end;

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
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspLinks.TestResolveRoundTripDirect;
var
  Frontend: TLinkScriptFrontend;
  Host: TAnalysisHost;
  AppId: TFileId;
  FixtureDir, AppUri: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TLinksHandler;
  HandlerIntf: ILspRequestHandler;
  Params: TJSONObject;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  WantWidget: string;
  UseOff, UseLine, UseChar, UseEndLine, UseEndChar: Int;
  GhostOff, GhostLine, GhostChar, GhostEndLine, GhostEndChar: Int;
begin
  Frontend := OpenStandardHost(Host, AppId, FixtureDir, AppUri);
  try
    InStream := TMemoryInputStream.Create('');
    OutStream := TMemoryOutputStream.Create();
    try
      Server := TLspServer.Create(InStream, OutStream, nil);
      try
        Handler := TLinksHandler.Create(Server, Host);
        HandlerIntf := Handler;
        Server.Handler := HandlerIntf;
        Server.Documents.DidOpen(AppUri, 'blaise', 1, LINKS_APP_TEXT);

        UseOff := LinkOffset('Vendor.Widget', 1);
        LineCharOfOffset(LINKS_APP_TEXT, UseOff, UseLine, UseChar);
        LineCharOfOffset(LINKS_APP_TEXT, UseOff + Length('Vendor.Widget'), UseEndLine, UseEndChar);
        Params := BuildResolveParams(AppUri, UseOff, UseLine, UseChar, UseEndLine, UseEndChar);
        try
          AssertTrue('resolve handled',
            Handler.HandleRequest('documentLink/resolve', Params, nil, Res, ErrCode, ErrMsg));
          try
            AssertEquals('No error', Int64(0), Int64(ErrCode));
            AssertTrue('Object result', (Res <> nil) and (Res.JSONType = jtObject));
            WantWidget := ExpectedTarget(FixtureDir, 'my libs/vendor.widget.pas');
            AssertTrue('Dotted target filled',
              (Res.FindPath('target') <> nil) and (Res.FindPath('target').AsString = WantWidget));
          finally
            Res.Free();
          end;
        finally
          Params.Free();
        end;

        GhostOff := LinkOffset('GhostUnit', 1);
        LineCharOfOffset(LINKS_APP_TEXT, GhostOff, GhostLine, GhostChar);
        LineCharOfOffset(LINKS_APP_TEXT, GhostOff + Length('GhostUnit'),
          GhostEndLine, GhostEndChar);
        Params := BuildResolveParams(AppUri, GhostOff, GhostLine, GhostChar,
          GhostEndLine, GhostEndChar);
        try
          AssertTrue('missing resolve handled',
            Handler.HandleRequest('documentLink/resolve', Params, nil, Res, ErrCode, ErrMsg));
          try
            AssertEquals('No error', Int64(0), Int64(ErrCode));
            AssertTrue('Object result', (Res <> nil) and (Res.JSONType = jtObject));
            AssertTrue('Missing target stays absent', Res.FindPath('target') = nil);
            AssertTrue('Range echoed',
              (Res.FindPath('range') <> nil) and
              (Res.FindPath('range').FindPath('start').FindPath('line').AsInt64 = Int64(GhostLine)));
          finally
            Res.Free();
          end;
        finally
          Params.Free();
        end;

        Params := TJSONObject.Create();
        try
          AssertTrue('resolve without identity rejected',
            Handler.HandleRequest('documentLink/resolve', Params, nil, Res, ErrCode, ErrMsg));
          AssertEquals('Invalid params', Int64(LSP_ERR_INVALID_PARAMS), Int64(ErrCode));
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
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspLinks.TestTranscriptSupportedClient;
var
  Frontend: TLinkScriptFrontend;
  Host: TAnalysisHost;
  AppId: TFileId;
  FixtureDir, AppUri: string;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TLinksHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  FoundCaps, FoundLinks, FoundResolve: Boolean;
  Targets: TStringList;
  WantLib, WantAsset: string;
  LibLine, LibChar: Int;
  Item: TJSONObject;
  UseOff: Int;
begin
  Frontend := OpenStandardHost(Host, AppId, FixtureDir, AppUri);
  try
    UseOff := LinkOffset('DemoLib', 1);
    WantLib := ExpectedTarget(FixtureDir, 'my libs/demolib.pas');
    WantAsset := ExpectedTarget(FixtureDir, 'data/my asset.dat');
    InputData :=
      FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + AppUri + '","languageId":"blaise","version":1,"text":"' + JsonEscape(LINKS_APP_TEXT) + '"}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/documentLink","params":{"textDocument":{"uri":"' + AppUri + '"}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":3,"method":"documentLink/resolve","params":{"range":{"start":{"line":1,"character":5},"end":{"line":1,"character":12}},"data":{"uri":"' + AppUri + '","offset":' + IntToStr(UseOff) + '}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":4,"method":"shutdown","params":null}') +
      FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

    InStream := TMemoryInputStream.Create(InputData);
    OutStream := TMemoryOutputStream.Create();
    try
      Server := TLspServer.Create(InStream, OutStream, nil);
      try
        Handler := TLinksHandler.Create(Server, Host);
        HandlerIntf := Handler;
        Server.Handler := HandlerIntf;
        ExitCode := Server.Run();
        AssertEquals('Clean exit after shutdown', Int64(0), Int64(ExitCode));
      finally
        Server.Free();
      end;
      Frames := ReadAllFrames(OutStream.ToString());
      try
        FoundCaps := False;
        FoundLinks := False;
        FoundResolve := False;
        for I := 0 to Frames.Count - 1 do
        begin
          if ScanContains(Frames[I], 'documentLinkProvider') and
             ScanContains(Frames[I], 'resolveProvider') then
            FoundCaps := True;
          if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
            Continue;
          try
            if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
            begin
              AssertTrue('Links response carries a result', Msg.Result <> nil);
              Targets := CollectLinkTargets(Msg.Result);
              try
                AssertEquals('Seven links', Int64(7), Int64(Targets.Count));
                AssertTrue('DemoLib target encoded', Targets.IndexOf(WantLib) >= 0);
                AssertTrue('Spaced asset target encoded', Targets.IndexOf(WantAsset) >= 0);
              finally
                Targets.Free();
              end;
              LineCharOfOffset(LINKS_APP_TEXT, UseOff, LibLine, LibChar);
              Item := FindLinkItem(Msg.Result, LibLine, LibChar);
              AssertTrue('DemoLib item found by range', Item <> nil);
              AssertTrue('DemoLib target exact',
                (Item.FindPath('target') <> nil) and
                (Item.FindPath('target').AsString = WantLib));
              Msg.Result.Free();
              Msg.Result := nil;
              FoundLinks := True;
            end;
            if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(3)) then
            begin
              AssertTrue('Resolve response carries a result', Msg.Result <> nil);
              AssertTrue('Resolve fills the target',
                (Msg.Result.FindPath('target') <> nil) and
                (Msg.Result.FindPath('target').AsString = WantLib));
              Msg.Result.Free();
              Msg.Result := nil;
              FoundResolve := True;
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
        AssertTrue('Capability advertised', FoundCaps);
        AssertTrue('Links response observed', FoundLinks);
        AssertTrue('Resolve response observed', FoundResolve);
      finally
        Frames.Free();
      end;
    finally
      OutStream.Free();
      InStream.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspLinks.TestTranscriptReducedClient;
var
  Frontend: TLinkScriptFrontend;
  Host: TAnalysisHost;
  AppId: TFileId;
  FixtureDir, AppUri: string;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TLinksHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  FoundLinks, FoundResolve, FoundEmpty: Boolean;
  Targets: TStringList;
  GhostOff, GhostLine, GhostChar, GhostEndLine, GhostEndChar: Int;
begin
  Frontend := OpenStandardHost(Host, AppId, FixtureDir, AppUri);
  try
    { UTF-8 client: unresolved and unknown documents exercise the
      reduced-coverage paths while positions still encode. }
    GhostOff := LinkOffset('GhostUnit', 1);
    LineCharOfOffset(LINKS_APP_TEXT, GhostOff, GhostLine, GhostChar);
    LineCharOfOffset(LINKS_APP_TEXT, GhostOff + Length('GhostUnit'),
      GhostEndLine, GhostEndChar);
    InputData :=
      FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"general":{"positionEncodings":["utf-8"]}}}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + AppUri + '","languageId":"blaise","version":1,"text":"' + JsonEscape(LINKS_APP_TEXT) + '"}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/documentLink","params":{"textDocument":{"uri":"' + AppUri + '"}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":3,"method":"documentLink/resolve","params":{"range":{"start":{"line":' + IntToStr(GhostLine) + ',"character":' + IntToStr(GhostChar) + '},"end":{"line":' + IntToStr(GhostEndLine) + ',"character":' + IntToStr(GhostEndChar) + '}},"data":{"uri":"' + AppUri + '","offset":' + IntToStr(GhostOff) + '}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":4,"method":"textDocument/documentLink","params":{"textDocument":{"uri":"file:///no-such-doc.pas"}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":5,"method":"shutdown","params":null}') +
      FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

    InStream := TMemoryInputStream.Create(InputData);
    OutStream := TMemoryOutputStream.Create();
    try
      Server := TLspServer.Create(InStream, OutStream, nil);
      try
        Handler := TLinksHandler.Create(Server, Host);
        HandlerIntf := Handler;
        Server.Handler := HandlerIntf;
        ExitCode := Server.Run();
        AssertEquals('Clean exit after shutdown', Int64(0), Int64(ExitCode));
      finally
        Server.Free();
      end;
      Frames := ReadAllFrames(OutStream.ToString());
      try
        FoundLinks := False;
        FoundResolve := False;
        FoundEmpty := False;
        for I := 0 to Frames.Count - 1 do
        begin
          if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
            Continue;
          try
            if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
            begin
              AssertTrue('Links response carries a result', Msg.Result <> nil);
              Targets := CollectLinkTargets(Msg.Result);
              try
                AssertEquals('Seven links under utf-8 too', Int64(7), Int64(Targets.Count));
              finally
                Targets.Free();
              end;
              Msg.Result.Free();
              Msg.Result := nil;
              FoundLinks := True;
            end;
            if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(3)) then
            begin
              AssertTrue('Resolve response carries a result', Msg.Result <> nil);
              AssertTrue('Missing target stays absent', Msg.Result.FindPath('target') = nil);
              AssertTrue('Range echoed for unresolved link',
                (Msg.Result.FindPath('range') <> nil) and
                (Msg.Result.FindPath('range').FindPath('start').FindPath('line').AsInt64 = Int64(GhostLine)));
              Msg.Result.Free();
              Msg.Result := nil;
              FoundResolve := True;
            end;
            if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(4)) then
            begin
              AssertTrue('Unknown document yields empty array',
                (Msg.Result <> nil) and (Msg.Result.JSONType = jtArray) and
                (TJSONArray(Msg.Result).Count = 0));
              Msg.Result.Free();
              Msg.Result := nil;
              FoundEmpty := True;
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
        AssertTrue('Links response observed', FoundLinks);
        AssertTrue('Unresolved resolve observed', FoundResolve);
        AssertTrue('Empty array observed', FoundEmpty);
      finally
        Frames.Free();
      end;
    finally
      OutStream.Free();
      InStream.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

initialization
  RegisterTest(TTestLspLinks);

end.
