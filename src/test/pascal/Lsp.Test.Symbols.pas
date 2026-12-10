{
  blaise-lsp - Workspace symbols (card F5).

  Direct snapshot queries and stdio transcripts. A library unit carries two
  overloads sharing the spelling Format, an artifact-only declaration with
  no authored source, and a same-line non-ASCII comment that separates the
  UTF-8 and UTF-16 character offsets of the Quota declaration. An
  application unit carries a shadowing local sharing Count with its global.
  The suite asserts case-insensitive matching with original spellings,
  distinct scopes and overloads, current ranges after inserting a line, and
  the position encoding negotiated by the client. The resource files under
  src/test/resources/symbols mirror the inline texts below.
}
unit Lsp.Test.Symbols;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Server, Lsp.Project,
  Lsp.Facts, Lsp.Analysis, Lsp.Ide.Symbols;

const
  SYM_LIB_TEXT =
    'unit AlphaLib;'#10 +
    'interface'#10 +
    'const'#10 +
    '  Greeting = ''hi'';'#10 +
    'procedure Format(Value: Int); overload;'#10 +
    'procedure Format(Value: Int; Width: Int); overload;'#10 +
    'var'#10 +
    '  Total: Int;'#10 +
    '  Pad: Int; {é} Quota: Int;'#10 +
    'implementation'#10 +
    'end.'#10;

  SYM_APP_TEXT =
    'program BetaApp;'#10 +
    'uses AlphaLib;'#10 +
    'var'#10 +
    '  Count: Int;'#10 +
    'procedure Run;'#10 +
    'var'#10 +
    '  Count: Int;'#10 +
    'begin'#10 +
    '  Count := 1;'#10 +
    'end;'#10 +
    'begin'#10 +
    'end.'#10;

  SYM_LIB_URI = 'file:///alpha.pas';
  SYM_APP_URI = 'file:///beta.pas';

type
  { Scripted frontend deriving fixed fact shapes from the open buffer text.
    Spans are computed from the same texts the tests query, so every offset
    is exact. Real name resolution stays the compiler frontend's job. }
  TSymbolScriptFrontend = class(TObject, IAnalysisFrontend)
  public
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
  end;

  TTestLspSymbols = class(TTestCase)
  private
    function OpenStandardHost(out Host: TAnalysisHost; out LibId, AppId: TFileId): TSymbolScriptFrontend;
    function CountFile(AList: TList<TWorkspaceSymbolEntry>; AFileId: TFileId): Int;
    function CountName(AList: TList<TWorkspaceSymbolEntry>; const AName: string): Int;
    function FindEntry(AList: TList<TWorkspaceSymbolEntry>; const AName, AContainer: string): TWorkspaceSymbolEntry;
    function HasEntry(AList: TList<TWorkspaceSymbolEntry>; const AName, AContainer: string): Boolean;
    function JsonEscape(const S: string): string;
    function FrameMsg(const ABody: string): string;
    function ReadAllFrames(const AData: string): TStringList;
    function BuildSymbolParams(const AQuery: string): TJSONObject;
    function CollectNames(AResult: TJSONData): TStringList;
    function CollectStarts(AResult: TJSONData; const AName, AContainer: string): TStringList;
    function SymbolRangeStart(AResult: TJSONData; const AName, AContainer: string; out ALine, AChar: Int64): Boolean;
    function SymbolKindOf(AResult: TJSONData; const AName, AContainer: string): Int64;
  published
    procedure TestCaseInsensitiveFindsOriginalSpelling;
    procedure TestDistinctScopesAndOverloads;
    procedure TestRefsDoNotLeakIntoSymbols;
    procedure TestArtifactOnlyExcluded;
    procedure TestEmptyAndNoMatch;
    procedure TestCrossUnitQuery;
    procedure TestEncodingDeltaOnNonAsciiLine;
    procedure TestCurrentRangesAfterLineInsert;
    procedure TestSymbolKindMapping;
    procedure TestHandlerDirect;
    procedure TestTranscriptSupported;
    procedure TestTranscriptReducedUtf8;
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

function MakeSymSpan(const AText, ASub: string; ANth: Int): TByteSpan;
var
  P: Int;
begin
  P := ScanFind(AText, ASub, ANth);
  Result := MakeByteSpan(P, P + Length(ASub));
end;

function EndsWithStr(const P, Suffix: string): Boolean;
begin
  if Length(P) < Length(Suffix) then
    Exit(False);
  Result := Copy(P, Length(P) - Length(Suffix), Length(Suffix)) = Suffix;
end;

procedure AddSymDecl(AFacts: TFileSemanticFacts; const AKey, AName, AOwner: string;
  AKind: TSemanticDeclKind; const ASpan, ANameSpan: TByteSpan);
var
  D: TSemanticDecl;
begin
  D.DeclKey := AKey;
  D.FileId := AFacts.FileId;
  D.UnitName := AFacts.UnitName;
  D.OwnerName := AOwner;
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
  D.NameSpan := ANameSpan;
  D.Line := 1;
  D.Col := 1;
  D.ImplDeclKey := '';
  D.IntfDeclKey := '';
  AFacts.Decls.Add(D);
end;

procedure AddSymDeclSame(AFacts: TFileSemanticFacts; const AKey, AName: string;
  AKind: TSemanticDeclKind; const ASpan: TByteSpan);
begin
  AddSymDecl(AFacts, AKey, AName, '', AKind, ASpan, ASpan);
end;

procedure AddSymDeclOwned(AFacts: TFileSemanticFacts; const AKey, AName, AOwner: string;
  AKind: TSemanticDeclKind; const ASpan: TByteSpan);
begin
  AddSymDecl(AFacts, AKey, AName, AOwner, AKind, ASpan, ASpan);
end;

procedure AddSymRef(AFacts: TFileSemanticFacts; const AName, ATarget: string;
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

{ TSymbolScriptFrontend }

function TSymbolScriptFrontend.ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
  ATextRev: Int64; ADefines: TStringList;
  const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
begin
  Result := TFileSyntaxFacts.Create(AFileId, AFilePath, ATextRev);
  Result.IsUnit := not EndsWithStr(AFilePath, 'beta.pas');
  if EndsWithStr(AFilePath, 'alpha.pas') then
    Result.ModuleName := 'AlphaLib'
  else
    Result.ModuleName := 'BetaApp';
end;

function TSymbolScriptFrontend.AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
  AContext: TCompilationContext;
  const AOverlays: TDictionary<string, string>;
  ARev: Int64): TFileSemanticFacts;
var
  CtxId: string;
  Artifact: TSemanticDecl;
  GreetingSpan, GreetingName: TByteSpan;
begin
  if AContext <> nil then
    CtxId := AContext.ContextId
  else
    CtxId := 'default';
  if EndsWithStr(AFilePath, 'alpha.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'AlphaLib', CtxId, ARev);
    Result.InterfaceFingerprint := 'sym-lib-1';
    AddSymDeclSame(Result, 'AlphaLib', 'AlphaLib', sdkUnit, MakeSymSpan(ASource, 'AlphaLib', 1));
    { Greeting carries a full-line span with the identifier as its name
      span, so result locations prove the declaration extent is used. }
    GreetingName := MakeSymSpan(ASource, 'Greeting', 1);
    { Line 3 is '  Greeting = ''hi'';': two indent bytes, then the name,
      then ' = ''hi'';' (eight bytes). The span covers the whole line. }
    GreetingSpan := MakeByteSpan(GreetingName.StartOffset - 2, GreetingName.EndOffset + 8);
    AddSymDecl(Result, 'AlphaLib.Greeting', 'Greeting', '', sdkConst, GreetingSpan, GreetingName);
    AddSymDeclSame(Result, 'AlphaLib.Format$1', 'Format', sdkProcedure, MakeSymSpan(ASource, 'Format', 1));
    AddSymDeclSame(Result, 'AlphaLib.Format$2', 'Format', sdkProcedure, MakeSymSpan(ASource, 'Format', 2));
    AddSymDeclSame(Result, 'AlphaLib.Total', 'Total', sdkGlobalVar, MakeSymSpan(ASource, 'Total', 1));
    AddSymDeclSame(Result, 'AlphaLib.Pad', 'Pad', sdkGlobalVar, MakeSymSpan(ASource, 'Pad', 1));
    AddSymDeclSame(Result, 'AlphaLib.Quota', 'Quota', sdkGlobalVar, MakeSymSpan(ASource, 'Quota', 1));
    { An artifact-only declaration with an authored-looking span: workspace
      results must still exclude it. }
    Artifact.DeclKey := 'Rtl.Helper';
    Artifact.FileId := AFileId;
    Artifact.UnitName := 'Rtl';
    Artifact.OwnerName := '';
    Artifact.Name := 'Helper';
    Artifact.Signature := '';
    Artifact.TypeName := '';
    Artifact.DocComment := '';
    Artifact.GenericOriginUnit := '';
    Artifact.GenericOriginKey := '';
    Artifact.Kind := sdkFunction;
    Artifact.Visibility := svPublic;
    Artifact.IsInterfaceSection := True;
    Artifact.IsStatic := False;
    Artifact.IsVirtual := False;
    Artifact.IsOverride := False;
    Artifact.IsExternal := False;
    Artifact.IsFromArtifactOnly := True;
    Artifact.Span := GreetingName;
    Artifact.NameSpan := GreetingName;
    Artifact.Line := 1;
    Artifact.Col := 1;
    Artifact.ImplDeclKey := '';
    Artifact.IntfDeclKey := '';
    Result.Decls.Add(Artifact);
  end
  else
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'BetaApp', CtxId, ARev);
    Result.InterfaceFingerprint := 'sym-app-1';
    AddSymDeclSame(Result, 'BetaApp', 'BetaApp', sdkProgram, MakeSymSpan(ASource, 'BetaApp', 1));
    AddSymDeclSame(Result, 'BetaApp.Count', 'Count', sdkGlobalVar, MakeSymSpan(ASource, 'Count', 1));
    AddSymDeclSame(Result, 'BetaApp.Run', 'Run', sdkProcedure, MakeSymSpan(ASource, 'Run', 1));
    AddSymDeclOwned(Result, 'BetaApp.Run.Count', 'Count', 'Run', sdkLocalVar,
      MakeSymSpan(ASource, 'Count', 2));
    AddSymRef(Result, 'AlphaLib', 'AlphaLib', srkUnitRef, MakeSymSpan(ASource, 'AlphaLib', 1));
  end;
  Result.ComputeInterfaceFingerprint();
end;

{ TTestLspSymbols helpers }

function TTestLspSymbols.OpenStandardHost(out Host: TAnalysisHost; out LibId, AppId: TFileId): TSymbolScriptFrontend;
begin
  Result := TSymbolScriptFrontend.Create();
  Host := TAnalysisHost.Create(Result);
  LibId := Host.ApplyDocumentOpen(SYM_LIB_URI, 'blaise', 1, SYM_LIB_TEXT);
  AppId := Host.ApplyDocumentOpen(SYM_APP_URI, 'blaise', 1, SYM_APP_TEXT);
end;

function TTestLspSymbols.CountFile(AList: TList<TWorkspaceSymbolEntry>; AFileId: TFileId): Int;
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

function TTestLspSymbols.CountName(AList: TList<TWorkspaceSymbolEntry>; const AName: string): Int;
var
  I: Int;
begin
  Result := 0;
  for I := 0 to AList.Count - 1 do
  begin
    if AList[I].Name = AName then
      Inc(Result);
  end;
end;

function TTestLspSymbols.FindEntry(AList: TList<TWorkspaceSymbolEntry>; const AName, AContainer: string): TWorkspaceSymbolEntry;
var
  I: Int;
begin
  for I := 0 to AList.Count - 1 do
  begin
    if (AList[I].Name = AName) and (AList[I].ContainerName = AContainer) then
      Exit(AList[I]);
  end;
  Result.FileId := 0;
  Result.DeclKey := '';
  Result.UnitName := '';
  Result.OwnerName := '';
  Result.ContainerName := '';
  Result.Name := '';
  Result.Kind := 0;
  Result.Span := MakeByteSpan(-1, -1);
  Result.NameSpan := MakeByteSpan(-1, -1);
end;

function TTestLspSymbols.HasEntry(AList: TList<TWorkspaceSymbolEntry>; const AName, AContainer: string): Boolean;
var
  E: TWorkspaceSymbolEntry;
begin
  E := FindEntry(AList, AName, AContainer);
  Result := E.FileId > 0;
end;

function TTestLspSymbols.JsonEscape(const S: string): string;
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

function TTestLspSymbols.FrameMsg(const ABody: string): string;
begin
  Result := 'Content-Length: ' + IntToStr(Length(ABody)) + #13#10#13#10 + ABody;
end;

function TTestLspSymbols.ReadAllFrames(const AData: string): TStringList;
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

function TTestLspSymbols.BuildSymbolParams(const AQuery: string): TJSONObject;
begin
  Result := TJSONObject.Create();
  Result.Add('query', AQuery);
end;

function TTestLspSymbols.CollectNames(AResult: TJSONData): TStringList;
var
  I: Int;
  Item, NameNode: TJSONData;
begin
  Result := TStringList.Create();
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  for I := 0 to TJSONArray(AResult).Count - 1 do
  begin
    Item := TJSONArray(AResult).Items[I];
    if (Item = nil) or (Item.JSONType <> jtObject) then
      Continue;
    NameNode := Item.FindPath('name');
    if (NameNode <> nil) and (NameNode.JSONType = jtString) then
      Result.Add(NameNode.AsString);
  end;
end;

function TTestLspSymbols.CollectStarts(AResult: TJSONData; const AName, AContainer: string): TStringList;
var
  I: Int;
  Item, NameNode, ContNode, LocNode, RangeNode, StartNode, LineNode, CharNode: TJSONData;
begin
  Result := TStringList.Create();
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  for I := 0 to TJSONArray(AResult).Count - 1 do
  begin
    Item := TJSONArray(AResult).Items[I];
    if (Item = nil) or (Item.JSONType <> jtObject) then
      Continue;
    NameNode := Item.FindPath('name');
    ContNode := Item.FindPath('containerName');
    if (NameNode = nil) or (ContNode = nil) then
      Continue;
    if (NameNode.AsString <> AName) or (ContNode.AsString <> AContainer) then
      Continue;
    LocNode := Item.FindPath('location');
    if (LocNode = nil) or (LocNode.JSONType <> jtObject) then
      Continue;
    RangeNode := LocNode.FindPath('range');
    if (RangeNode = nil) or (RangeNode.JSONType <> jtObject) then
      Continue;
    StartNode := RangeNode.FindPath('start');
    if (StartNode = nil) or (StartNode.JSONType <> jtObject) then
      Continue;
    LineNode := StartNode.FindPath('line');
    CharNode := StartNode.FindPath('character');
    if (LineNode = nil) or (CharNode = nil) then
      Continue;
    Result.Add(IntToStr(LineNode.AsInt64) + ':' + IntToStr(CharNode.AsInt64));
  end;
end;

function TTestLspSymbols.SymbolRangeStart(AResult: TJSONData; const AName, AContainer: string; out ALine, AChar: Int64): Boolean;
var
  I: Int;
  Item, NameNode, ContNode, LocNode, RangeNode, StartNode, LineNode, CharNode: TJSONData;
begin
  Result := False;
  ALine := -1;
  AChar := -1;
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  for I := 0 to TJSONArray(AResult).Count - 1 do
  begin
    Item := TJSONArray(AResult).Items[I];
    if (Item = nil) or (Item.JSONType <> jtObject) then
      Continue;
    NameNode := Item.FindPath('name');
    ContNode := Item.FindPath('containerName');
    if (NameNode = nil) or (ContNode = nil) then
      Continue;
    if (NameNode.AsString <> AName) or (ContNode.AsString <> AContainer) then
      Continue;
    LocNode := Item.FindPath('location');
    if (LocNode = nil) or (LocNode.JSONType <> jtObject) then
      Continue;
    RangeNode := LocNode.FindPath('range');
    if (RangeNode = nil) or (RangeNode.JSONType <> jtObject) then
      Continue;
    StartNode := RangeNode.FindPath('start');
    if (StartNode = nil) or (StartNode.JSONType <> jtObject) then
      Continue;
    LineNode := StartNode.FindPath('line');
    CharNode := StartNode.FindPath('character');
    if (LineNode = nil) or (CharNode = nil) then
      Continue;
    ALine := LineNode.AsInt64;
    AChar := CharNode.AsInt64;
    Exit(True);
  end;
end;

function TTestLspSymbols.SymbolKindOf(AResult: TJSONData; const AName, AContainer: string): Int64;
var
  I: Int;
  Item, NameNode, ContNode, KindNode: TJSONData;
begin
  Result := -1;
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  for I := 0 to TJSONArray(AResult).Count - 1 do
  begin
    Item := TJSONArray(AResult).Items[I];
    if (Item = nil) or (Item.JSONType <> jtObject) then
      Continue;
    NameNode := Item.FindPath('name');
    ContNode := Item.FindPath('containerName');
    if (NameNode = nil) or (ContNode = nil) then
      Continue;
    if (NameNode.AsString <> AName) or (ContNode.AsString <> AContainer) then
      Continue;
    KindNode := Item.FindPath('kind');
    if (KindNode <> nil) and (KindNode.JSONType = jtNumber) then
      Exit(KindNode.AsInt64);
  end;
end;

{ Published tests }

procedure TTestLspSymbols.TestCaseInsensitiveFindsOriginalSpelling;
var
  Frontend: TSymbolScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Syms: TList<TWorkspaceSymbolEntry>;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Syms := FindWorkspaceSymbols(Snap, 'format', nil);
      try
        AssertEquals('Lowercase query finds both overloads', Int64(2), Int64(Syms.Count));
        AssertEquals('Both spellings original', Int64(2), Int64(CountName(Syms, 'Format')));
      finally
        Syms.Free();
      end;
      Syms := FindWorkspaceSymbols(Snap, 'FORMAT', nil);
      try
        AssertEquals('Uppercase query finds both overloads', Int64(2), Int64(Syms.Count));
      finally
        Syms.Free();
      end;
      Syms := FindWorkspaceSymbols(Snap, 'TOTAL', nil);
      try
        AssertEquals('Uppercase query finds Total', Int64(1), Int64(Syms.Count));
        AssertTrue('Original spelling kept', HasEntry(Syms, 'Total', 'AlphaLib'));
      finally
        Syms.Free();
      end;
      Syms := FindWorkspaceSymbols(Snap, 'ALPHALIB', nil);
      try
        AssertEquals('Unit declaration found', Int64(1), Int64(Syms.Count));
        AssertTrue('Unit spelling kept', HasEntry(Syms, 'AlphaLib', 'AlphaLib'));
      finally
        Syms.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspSymbols.TestDistinctScopesAndOverloads;
var
  Frontend: TSymbolScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Syms: TList<TWorkspaceSymbolEntry>;
  E: TWorkspaceSymbolEntry;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Syms := FindWorkspaceSymbols(Snap, 'count', nil);
      try
        AssertEquals('Global and local Count both match', Int64(2), Int64(Syms.Count));
        AssertTrue('Global in unit container', HasEntry(Syms, 'Count', 'BetaApp'));
        AssertTrue('Local in owner container', HasEntry(Syms, 'Count', 'Run'));
        E := FindEntry(Syms, 'Count', 'BetaApp');
        AssertTrue('Global key differs from local',
          FindEntry(Syms, 'Count', 'Run').DeclKey <> E.DeclKey);
        AssertTrue('Global lives in the app file', E.FileId = AppId);
      finally
        Syms.Free();
      end;
      Syms := FindWorkspaceSymbols(Snap, 'format', nil);
      try
        AssertTrue('First overload present',
          FindEntry(Syms, 'Format', 'AlphaLib').DeclKey = 'AlphaLib.Format$1');
        AssertEquals('Overloads share one container entry each', Int64(2), Int64(Syms.Count));
        AssertTrue('Overload keys distinct',
          Syms[0].DeclKey <> Syms[1].DeclKey);
        AssertTrue('Overload spans distinct',
          Syms[0].Span.StartOffset <> Syms[1].Span.StartOffset);
      finally
        Syms.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspSymbols.TestRefsDoNotLeakIntoSymbols;
var
  Frontend: TSymbolScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Syms: TList<TWorkspaceSymbolEntry>;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { The application file holds an AlphaLib uses reference; only the
        unit declaration itself may match. }
      Syms := FindWorkspaceSymbols(Snap, 'alpha', nil);
      try
        AssertEquals('Uses reference is not a symbol', Int64(1), Int64(Syms.Count));
        AssertTrue('Unit declaration present', HasEntry(Syms, 'AlphaLib', 'AlphaLib'));
      finally
        Syms.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspSymbols.TestArtifactOnlyExcluded;
var
  Frontend: TSymbolScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Syms: TList<TWorkspaceSymbolEntry>;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Syms := FindWorkspaceSymbols(Snap, 'help', nil);
      try
        AssertEquals('Artifact-only declaration yields nothing', Int64(0), Int64(Syms.Count));
      finally
        Syms.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspSymbols.TestEmptyAndNoMatch;
var
  Frontend: TSymbolScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Syms: TList<TWorkspaceSymbolEntry>;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Syms := FindWorkspaceSymbols(Snap, '', nil);
      try
        AssertEquals('Empty query matches nothing', Int64(0), Int64(Syms.Count));
      finally
        Syms.Free();
      end;
      Syms := FindWorkspaceSymbols(Snap, 'zzz-no-such-symbol', nil);
      try
        AssertEquals('Unknown query matches nothing', Int64(0), Int64(Syms.Count));
      finally
        Syms.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspSymbols.TestCrossUnitQuery;
var
  Frontend: TSymbolScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Syms: TList<TWorkspaceSymbolEntry>;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { 'o' matches Format x2, Total and Quota in the library plus both
        Counts in the application: one query across both units. }
      Syms := FindWorkspaceSymbols(Snap, 'o', nil);
      try
        AssertEquals('Six matches across two units', Int64(6), Int64(Syms.Count));
        AssertEquals('Four library matches', Int64(4), Int64(CountFile(Syms, LibId)));
        AssertEquals('Two application matches', Int64(2), Int64(CountFile(Syms, AppId)));
      finally
        Syms.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspSymbols.TestEncodingDeltaOnNonAsciiLine;
var
  Frontend: TSymbolScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Syms: TList<TWorkspaceSymbolEntry>;
  E: TWorkspaceSymbolEntry;
  Idx: TLineIndex;
  R8, R16: TLspRange;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Syms := FindWorkspaceSymbols(Snap, 'quota', nil);
      try
        AssertEquals('One Quota declaration', Int64(1), Int64(Syms.Count));
        E := Syms[0];
        Idx := Snap.GetLineIndex(E.FileId);
        (* Line 8 is '  Pad: Int; {é} Quota: Int;': Quota starts at byte 17
          of the line. UTF-8 counts bytes (17); UTF-16 counts the two-byte
          é as one unit (16). *)
        R8 := Idx.ByteSpanToRange(E.NameSpan, peUtf8);
        R16 := Idx.ByteSpanToRange(E.NameSpan, peUtf16);
        AssertEquals('UTF-8 and UTF-16 differ by one', Int64(1),
          Int64(R8.StartPos.Character - R16.StartPos.Character));
        AssertEquals('UTF-8 character is byte-based', Int64(17), Int64(R8.StartPos.Character));
        AssertEquals('UTF-16 character folds the é', Int64(16), Int64(R16.StartPos.Character));
      finally
        Syms.Free();
      end;
      { An ASCII-line symbol encodes identically in both encodings. }
      Syms := FindWorkspaceSymbols(Snap, 'total', nil);
      try
        AssertEquals('One Total declaration', Int64(1), Int64(Syms.Count));
        E := Syms[0];
        Idx := Snap.GetLineIndex(E.FileId);
        R8 := Idx.ByteSpanToRange(E.NameSpan, peUtf8);
        R16 := Idx.ByteSpanToRange(E.NameSpan, peUtf16);
        AssertEquals('ASCII offsets agree', Int64(R8.StartPos.Character), Int64(R16.StartPos.Character));
      finally
        Syms.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspSymbols.TestCurrentRangesAfterLineInsert;
var
  Frontend: TSymbolScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  SnapA, SnapC: TAnalysisSnapshot;
  Syms: TList<TWorkspaceSymbolEntry>;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
  OldLine, NewLine: Int;
  Idx: TLineIndex;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    SnapA := Host.CreateSnapshot();
    try
      Syms := FindWorkspaceSymbols(SnapA, 'format', nil);
      try
        AssertEquals('Two overloads before the edit', Int64(2), Int64(Syms.Count));
        Idx := SnapA.GetLineIndex(LibId);
        OldLine := Idx.ByteSpanToRange(Syms[0].Span, peUtf16).StartPos.Line;
        AssertEquals('First overload starts on line 4', Int64(4), Int64(OldLine));
      finally
        Syms.Free();
      end;
    finally
      SnapA.Free();
    end;
    { Insert one line at the top with a full-buffer replacement. }
    Changes[0].HasRange := False;
    Changes[0].NewText := '// inserted'#10 + SYM_LIB_TEXT;
    AssertTrue('Change applies', Host.ApplyDocumentChange(SYM_LIB_URI, 2, Changes, peUtf16, Err));
    SnapC := Host.CreateSnapshot();
    try
      Syms := FindWorkspaceSymbols(SnapC, 'format', nil);
      try
        AssertEquals('Two overloads after the edit', Int64(2), Int64(Syms.Count));
        Idx := SnapC.GetLineIndex(LibId);
        NewLine := Idx.ByteSpanToRange(Syms[0].Span, peUtf16).StartPos.Line;
        AssertEquals('Ranges follow the inserted line', Int64(OldLine + 1), Int64(NewLine));
        NewLine := Idx.ByteSpanToRange(Syms[1].Span, peUtf16).StartPos.Line;
        AssertEquals('Second overload follows too', Int64(6), Int64(NewLine));
        AssertTrue('Overload keys survive the edit',
          Syms[0].DeclKey <> Syms[1].DeclKey);
      finally
        Syms.Free();
      end;
    finally
      SnapC.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspSymbols.TestSymbolKindMapping;
begin
  AssertEquals('Unit maps to Module', Int64(2), Int64(SymbolKindOfDecl(sdkUnit)));
  AssertEquals('Class maps to Class', Int64(5), Int64(SymbolKindOfDecl(sdkClass)));
  AssertEquals('Method maps to Method', Int64(6), Int64(SymbolKindOfDecl(sdkMethod)));
  AssertEquals('Constructor maps to Constructor', Int64(9), Int64(SymbolKindOfDecl(sdkConstructor)));
  AssertEquals('Function maps to Function', Int64(12), Int64(SymbolKindOfDecl(sdkFunction)));
  AssertEquals('Procedure maps to Function', Int64(12), Int64(SymbolKindOfDecl(sdkProcedure)));
  AssertEquals('Local maps to Variable', Int64(13), Int64(SymbolKindOfDecl(sdkLocalVar)));
  AssertEquals('Const maps to Constant', Int64(14), Int64(SymbolKindOfDecl(sdkConst)));
  AssertEquals('EnumMember maps to EnumMember', Int64(22), Int64(SymbolKindOfDecl(sdkEnumMember)));
end;

procedure TTestLspSymbols.TestHandlerDirect;
var
  Frontend: TSymbolScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TSymbolsHandler;
  HandlerIntf: ILspRequestHandler;
  Params: TJSONObject;
  CapsObj: TJSONObject;
  ClientCaps: TClientCapabilities;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  Names: TStringList;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      InStream := TMemoryInputStream.Create('');
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TSymbolsHandler.Create(Server);
          HandlerIntf := Handler;
          Server.Handler := HandlerIntf;
          Handler.Snapshot := Snap;

          CapsObj := TJSONObject.Create();
          try
            ClientCaps := TClientCapabilities.Create();
            try
              Handler.PopulateServerCapabilities(ClientCaps, CapsObj);
              AssertTrue('workspaceSymbolProvider advertised',
                (CapsObj.FindPath('workspaceSymbolProvider') <> nil) and
                (CapsObj.FindPath('workspaceSymbolProvider').JSONType = jtBoolean) and
                CapsObj.FindPath('workspaceSymbolProvider').AsBoolean);
            finally
              ClientCaps.Free();
            end;
          finally
            CapsObj.Free();
          end;

          Params := BuildSymbolParams('format');
          try
            AssertTrue('workspace/symbol handled',
              Handler.HandleRequest('workspace/symbol', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              Names := CollectNames(Res);
              try
                AssertEquals('Two overloads encoded', Int64(2), Int64(Names.Count));
                AssertTrue('Original spelling encoded', Names.IndexOf('Format') >= 0);
              finally
                Names.Free();
              end;
              AssertEquals('Function kind encoded', Int64(12),
                Int64(SymbolKindOf(Res, 'Format', 'AlphaLib')));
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
              not Handler.HandleRequest('workspaceSymbol/resolve', Params, nil, Res, ErrCode, ErrMsg));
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

procedure TTestLspSymbols.TestTranscriptSupported;
var
  Frontend: TSymbolScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TSymbolsHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  FoundFormat, FoundGreeting, FoundCount: Boolean;
  LineNum, CharNum: Int64;
  EndLine, EndChar: Int64;
  Item, LocNode, RangeNode, EndNode, LineNode, CharNode: TJSONData;
  Starts: TStringList;
  J: Int;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Default UTF-16 client: format overloads, the full-line Greeting
        range and both Count scopes. }
      InputData :=
        FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + SYM_LIB_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(SYM_LIB_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + SYM_APP_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(SYM_APP_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":2,"method":"workspace/symbol","params":{"query":"format"}}') +
        FrameMsg('{"jsonrpc":"2.0","id":3,"method":"workspace/symbol","params":{"query":"greeting"}}') +
        FrameMsg('{"jsonrpc":"2.0","id":4,"method":"workspace/symbol","params":{"query":"count"}}') +
        FrameMsg('{"jsonrpc":"2.0","id":5,"method":"shutdown","params":null}') +
        FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

      InStream := TMemoryInputStream.Create(InputData);
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TSymbolsHandler.Create(Server);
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
          FoundFormat := False;
          FoundGreeting := False;
          FoundCount := False;
          for I := 0 to Frames.Count - 1 do
          begin
            if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
              Continue;
            try
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
              begin
                AssertTrue('Format response carries a result', Msg.Result <> nil);
                Starts := CollectStarts(Msg.Result, 'Format', 'AlphaLib');
                try
                  AssertEquals('Two overloads', Int64(2), Int64(Starts.Count));
                  AssertTrue('First overload on line 4', Starts.IndexOf('4:10') >= 0);
                  AssertTrue('Second overload on line 5', Starts.IndexOf('5:10') >= 0);
                finally
                  Starts.Free();
                end;
                Msg.Result.Free();
                Msg.Result := nil;
                FoundFormat := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(3)) then
              begin
                AssertTrue('Greeting response carries a result', Msg.Result <> nil);
                AssertTrue('Greeting start encoded',
                  SymbolRangeStart(Msg.Result, 'Greeting', 'AlphaLib', LineNum, CharNum));
                AssertEquals('Greeting starts on line 3', Int64(3), Int64(LineNum));
                AssertEquals('Greeting span starts at the indent', Int64(0), Int64(CharNum));
                { The full-line span ends at character 18 on the same line. }
                EndLine := -1;
                EndChar := -1;
                for J := 0 to TJSONArray(Msg.Result).Count - 1 do
                begin
                  Item := TJSONArray(Msg.Result).Items[J];
                  if (Item = nil) or (Item.JSONType <> jtObject) then
                    Continue;
                  LocNode := Item.FindPath('location');
                  if (LocNode = nil) or (LocNode.JSONType <> jtObject) then
                    Continue;
                  RangeNode := LocNode.FindPath('range');
                  if (RangeNode = nil) or (RangeNode.JSONType <> jtObject) then
                    Continue;
                  EndNode := RangeNode.FindPath('end');
                  if (EndNode = nil) or (EndNode.JSONType <> jtObject) then
                    Continue;
                  LineNode := EndNode.FindPath('line');
                  CharNode := EndNode.FindPath('character');
                  if (LineNode = nil) or (CharNode = nil) then
                    Continue;
                  EndLine := LineNode.AsInt64;
                  EndChar := CharNode.AsInt64;
                end;
                AssertEquals('Greeting ends on line 3', Int64(3), Int64(EndLine));
                AssertEquals('Greeting ends at line length', Int64(18), Int64(EndChar));
                Msg.Result.Free();
                Msg.Result := nil;
                FoundGreeting := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(4)) then
              begin
                AssertTrue('Count response carries a result', Msg.Result <> nil);
                AssertTrue('Global Count in unit container',
                  SymbolRangeStart(Msg.Result, 'Count', 'BetaApp', LineNum, CharNum));
                AssertTrue('Local Count in owner container',
                  SymbolRangeStart(Msg.Result, 'Count', 'Run', LineNum, CharNum));
                Msg.Result.Free();
                Msg.Result := nil;
                FoundCount := True;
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
          AssertTrue('Format response observed', FoundFormat);
          AssertTrue('Greeting response observed', FoundGreeting);
          AssertTrue('Count response observed', FoundCount);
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

procedure TTestLspSymbols.TestTranscriptReducedUtf8;
var
  Frontend: TSymbolScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TSymbolsHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  Found: Boolean;
  LineNum, CharNum: Int64;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { UTF-8 client: the same Quota symbol encodes at character 17
        (bytes) instead of the UTF-16 16. }
      InputData :=
        FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"general":{"positionEncodings":["utf-8"]}}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + SYM_LIB_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(SYM_LIB_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + SYM_APP_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(SYM_APP_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":2,"method":"workspace/symbol","params":{"query":"quota"}}') +
        FrameMsg('{"jsonrpc":"2.0","id":3,"method":"shutdown","params":null}') +
        FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

      InStream := TMemoryInputStream.Create(InputData);
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TSymbolsHandler.Create(Server);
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
                AssertTrue('Quota response carries a result', Msg.Result <> nil);
                AssertTrue('Quota start encoded',
                  SymbolRangeStart(Msg.Result, 'Quota', 'AlphaLib', LineNum, CharNum));
                AssertEquals('Quota on line 8', Int64(8), Int64(LineNum));
                AssertEquals('UTF-8 character counts bytes', Int64(17), Int64(CharNum));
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
          AssertTrue('Quota response observed', Found);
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
  RegisterTest(TTestLspSymbols);

end.
