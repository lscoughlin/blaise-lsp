{
  blaise-lsp - Tests for project-graph loading (card SV4).

  A real TLspServer and TServerAssembly run in-process against memory streams;
  PasBuild is replaced by a POSIX shell script in a temp directory that
  records its working directory and argv, prints a resolve result, and can be
  told to fail or sleep by marker files. The script is selected through the
  configuration the fake client replies with, so the whole path (reply ->
  settings -> loader -> worker -> graph) is exercised. Waits are bounded
  polls on the loader, never fixed sleeps.
}
unit Lsp.Test.Workspace;

interface

implementation

uses
  SysUtils, Classes, Streams, Generics.Collections,
  blaise.testing,
  IO.Files,
  Json.Types,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Project, Lsp.Config, Lsp.Server,
  Lsp.Analysis, Lsp.Ide, Lsp.Workspace;

const
  RESOLVE_JSON =
    '{' +
    '  "project": {' +
    '    "name": "demo-app",' +
    '    "version": "1.2.0",' +
    '    "projectType": "application",' +
    '    "projectDir": "/ws/demo-app",' +
    '    "mainSource": "DemoMain.pas",' +
    '    "executableName": "demo-app"' +
    '  },' +
    '  "activeProfiles": ["debug"],' +
    '  "compiler": {' +
    '    "executable": "/opt/blaise/bin/blaise",' +
    '    "compilerName": "blaise",' +
    '    "toolchainRevision": "0.17.0-abc123",' +
    '    "target": "x86_64-linux",' +
    '    "targetOs": "linux",' +
    '    "targetCpu": "x86_64",' +
    '    "options": ["--debug", "--debug-opdf"],' +
    '    "commandLine": "DO NOT EXECUTE THIS SHELL LINE"' +
    '  },' +
    '  "defines": ["DEBUG", "LINUX"],' +
    '  "unitPaths": ["src/main/pascal", "../shared/src", "vendor/a", "target/units"],' +
    '  "includePaths": ["target", "src/main/include"],' +
    '  "dependencies": [' +
    '    {"name": "core-lib", "version": "1.0.0", "type": "local",' +
    '     "projectDir": "/ws/core-lib", "sourceDir": "/ws/core-lib/src/main/pascal",' +
    '     "unitDir": "/ws/core-lib/target/units"}' +
    '  ],' +
    '  "test": {' +
    '    "testSource": "TestRunner.pas",' +
    '    "unitPaths": ["src/test/pascal", "src/main/pascal", "../shared/src", "target/units"],' +
    '    "includePaths": ["target", "src/test/include"],' +
    '    "defines": ["DEBUG", "TESTING"],' +
    '    "compilerOptions": ["--debug"]' +
    '  },' +
    '  "directories": {' +
    '    "source": "src/main/pascal",' +
    '    "testSource": "src/test/pascal",' +
    '    "resources": "src/main/resources",' +
    '    "testResources": "src/test/resources"' +
    '  },' +
    '  "output": {' +
    '    "directory": "target",' +
    '    "unitDirectory": "target/units",' +
    '    "executable": "target/demo-app"' +
    '  }' +
    '}';

type
  { A server plus assembly over memory streams, with temp folders and a fake
    pasbuild. Folder names are '|' separated and relative to Root. }
  TRig = class
  private
    FIn: TMemoryInputStream;
    FOut: TMemoryOutputStream;
  public
    Root: string;
    Script: string;
    LogPath: string;
    Server: TLspServer;
    Assembly: TServerAssembly;
    Folders: TStringList;
    constructor Create(const ATag, AFolderNames: string; AManifests, APull: Boolean);
    destructor Destroy; override;
    procedure Send(const ABody: string);
    { Any message: gives the server a chance to drain a finished load. }
    procedure Pump;
    procedure SendInitialized;
    function FolderUri(AIndex: Int): string;
    function Frames: TStringList;
    function CountMethod(const AMethod: string): Int;
    function LastRequestId(const AMethod: string): Int64;
    function FramesContain(const ASub: string): Boolean;
    procedure ReplyConfig(const AProfilesPerFolder: string);
    procedure SetMarker(const AName, AContent: string);
    procedure ClearMarker(const AName: string);
    function LogLines: TStringList;
    procedure OpenDoc(const AUri: string);
    function DocumentSymbolAnswered(AId: Int; const AName: string): Boolean;
  end;

  TTestWorkspace = class(TTestCase)
  private
    procedure SkipOnWindows;
  published
    procedure TestPullClientOneResolveWithRepliedProfiles;
    procedure TestSilentPullClientResolvesAfterTimeout;
    procedure TestIdenticalConfigurationTriggersNoReload;
    procedure TestChangedProfilesTriggerOneNewResolve;
    procedure TestTwoFoldersGetTheirOwnProfiles;
    procedure TestFolderAddedThenRemoved;
    procedure TestHeldReloadReleasedByUnchangedAnswer;
    procedure TestResolverFailureKeepsStaleGraphAndWarns;
    procedure TestFirstLoadFailureKeepsStandalone;
    procedure TestNoManifestStaysStandalone;
    procedure TestSlowResolverDoesNotBlockRequests;
    procedure TestOpenDocumentSurvivesGraphApply;
    procedure TestOlderResultIsDiscarded;
    procedure TestManifestTouchTriggersReload;
    procedure TestStopIsBoundedWithStuckResolver;
  end;

function Has(const ASub, AText: string): Boolean;
begin
  Result := Pos(ASub, AText) >= 0;
end;

{ Splits AText on ADelim, keeping empty parts. }
function SplitOn(const AText, ADelim: string): TStringList;
var
  I: Int;
  Cur: string;
begin
  Result := TStringList.Create();
  Cur := '';
  for I := 0 to Length(AText) - 1 do
  begin
    if Copy(AText, I, 1) = ADelim then
    begin
      Result.Add(Cur);
      Cur := '';
    end
    else
      Cur := Cur + Copy(AText, I, 1);
  end;
  Result.Add(Cur);
end;

{ TRig }

constructor TRig.Create(const ATag, AFolderNames: string; AManifests, APull: Boolean);
var
  Names: TStringList;
  I: Int;
  Dir, Uris, Caps, Init, Base: string;
begin
  inherited Create();
  Base := NormalizeProjectPath(GetTempDir());
  Root := Base + '/blaise-lsp-workspace-test-' + ATag;
  if DirectoryExists(Root) then
    DeleteTree(Root);
  ForceDirectories(Root);

  Folders := TStringList.Create();
  Names := SplitOn(AFolderNames, '|');
  try
    Uris := '';
    for I := 0 to Names.Count - 1 do
    begin
      Dir := Root + '/' + Names.Get(I);
      ForceDirectories(Dir);
      if AManifests then
        WriteFile(Dir + '/project.xml', '<project><name>p' + IntToStr(I) + '</name></project>');
      Folders.Add(Dir);
      if Uris <> '' then
        Uris := Uris + ',';
      Uris := Uris + '{"uri":"' + FilePathToUri(Dir) + '","name":"f' + IntToStr(I) + '"}';
    end;
  finally
    Names.Free();
  end;

  LogPath := Root + '/argv.log';
  WriteFile(Root + '/resolve.json', RESOLVE_JSON);
  Script := Root + '/fake-pasbuild';
  WriteFile(Script,
    '#!/bin/sh' + #10 +
    'echo "$(pwd)|$*" >> ''' + LogPath + '''' + #10 +
    'if [ -f ''' + Root + '/fail'' ]; then echo "boom from fake" >&2; exit 3; fi' + #10 +
    'if [ -f ''' + Root + '/sleep'' ]; then sleep "$(cat ''' + Root + '/sleep'')"; fi' + #10 +
    'cat ''' + Root + '/resolve.json''' + #10);
  SetPermissions(Script, $1ED);

  FIn := TMemoryInputStream.Create('');
  FOut := TMemoryOutputStream.Create();
  Server := TLspServer.Create(FIn, FOut, nil);
  Assembly := TServerAssembly.Create();
  Assembly.AttachToServer(Server);
  Assembly.WireWorkspace();

  Caps := '"textDocument":{"diagnostic":{}}';
  if APull then
    Caps := Caps + ',"workspace":{"configuration":true}';
  Init := '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"workspaceFolders":[' +
    Uris + '],"capabilities":{' + Caps + '}}}';
  Send(Init);
end;

destructor TRig.Destroy;
begin
  Assembly.Free();
  Server.Free();
  FOut.Free();
  FIn.Free();
  Folders.Free();
  if DirectoryExists(Root) then
    DeleteTree(Root);
  inherited Destroy();
end;

procedure TRig.Send(const ABody: string);
begin
  Server.ProcessSingleMessage(ABody);
end;

procedure TRig.Pump;
begin
  Send('{"jsonrpc":"2.0","method":"$/pump","params":{}}');
end;

procedure TRig.SendInitialized;
begin
  Send('{"jsonrpc":"2.0","method":"initialized","params":{}}');
end;

function TRig.FolderUri(AIndex: Int): string;
begin
  Result := FilePathToUri(Folders.Get(AIndex));
end;

function TRig.Frames: TStringList;
var
  InStream: TMemoryInputStream;
  Reader: TLspFrameReader;
  Body: string;
begin
  Result := TStringList.Create();
  InStream := TMemoryInputStream.Create(FOut.ToString());
  try
    Reader := TLspFrameReader.Create(InStream);
    try
      while Reader.ReadFrame(Body) = frOk do
        Result.Add(Body);
    finally
      Reader.Free();
    end;
  finally
    InStream.Free();
  end;
end;

function TRig.CountMethod(const AMethod: string): Int;
var
  F: TStringList;
  I: Int;
begin
  Result := 0;
  F := Frames();
  try
    for I := 0 to F.Count - 1 do
      if Has('"method":"' + AMethod + '"', F.Get(I)) then
        Inc(Result);
  finally
    F.Free();
  end;
end;

function TRig.FramesContain(const ASub: string): Boolean;
var
  F: TStringList;
  I: Int;
begin
  Result := False;
  F := Frames();
  try
    for I := 0 to F.Count - 1 do
      if Has(ASub, F.Get(I)) then
        Result := True;
  finally
    F.Free();
  end;
end;

function TRig.LastRequestId(const AMethod: string): Int64;
var
  F: TStringList;
  I: Int;
  Msg: TJsonRpcMessage;
  Code: Int32;
  Err: string;
begin
  Result := -1;
  F := Frames();
  try
    for I := 0 to F.Count - 1 do
    begin
      if not ParseJsonRpcMessage(F.Get(I), Msg, Code, Err) then
        Continue;
      if (Msg.Kind = jrkRequest) and (Msg.Method = AMethod) and (Msg.Id.Kind = jikInt) then
        Result := Msg.Id.IntValue;
      if Msg.Params <> nil then
        Msg.Params.Free();
      if Msg.Result <> nil then
        Msg.Result.Free();
      if Msg.ErrorData <> nil then
        Msg.ErrorData.Free();
    end;
  finally
    F.Free();
  end;
end;

{ AProfilesPerFolder: '|' separated, one entry per folder; each entry is a
  comma list of profiles (empty means none). }
procedure TRig.ReplyConfig(const AProfilesPerFolder: string);
var
  Per, Items: TStringList;
  I, J: Int;
  Reply, One: string;
  Id: Int64;
begin
  Id := LastRequestId('workspace/configuration');
  if Id < 0 then
    raise Exception.Create('no workspace/configuration request is outstanding');
  Per := SplitOn(AProfilesPerFolder, '|');
  try
    Reply := '[{"pasbuildPath":"' + Script + '","compilerPath":""}';
    for I := 0 to Per.Count - 1 do
    begin
      Items := SplitOn(Per.Get(I), ',');
      try
        One := '';
        for J := 0 to Items.Count - 1 do
        begin
          if Items.Get(J) = '' then
            Continue;
          if One <> '' then
            One := One + ',';
          One := One + '"' + Items.Get(J) + '"';
        end;
      finally
        Items.Free();
      end;
      Reply := Reply + ',{"profiles":[' + One + ']}';
    end;
    Reply := Reply + ']';
  finally
    Per.Free();
  end;
  Send('{"jsonrpc":"2.0","id":' + IntToStr(Id) + ',"result":' + Reply + '}');
end;

procedure TRig.SetMarker(const AName, AContent: string);
begin
  WriteFile(Root + '/' + AName, AContent);
end;

procedure TRig.ClearMarker(const AName: string);
begin
  if FileExists(Root + '/' + AName) then
    DeleteFile(Root + '/' + AName);
end;

function TRig.LogLines: TStringList;
begin
  Result := TStringList.Create();
  if FileExists(LogPath) then
    Result.LoadFromFile(LogPath);
end;

procedure TRig.OpenDoc(const AUri: string);
begin
  Send('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' +
    AUri + '","languageId":"blaise","version":1,"text":' +
    '"unit U;\ninterface\nprocedure Foo;\nimplementation\nprocedure Foo;\nbegin\nend;\nend.\n"}}}');
end;

function TRig.DocumentSymbolAnswered(AId: Int; const AName: string): Boolean;
var
  F: TStringList;
  I: Int;
begin
  Send('{"jsonrpc":"2.0","id":' + IntToStr(AId) +
    ',"method":"textDocument/documentSymbol","params":{"textDocument":{"uri":"' +
    FilePathToUri(Root + '/proj/U.pas') + '"}}}');
  Result := False;
  F := Frames();
  try
    for I := 0 to F.Count - 1 do
      if Has('"id":' + IntToStr(AId) + ',', F.Get(I)) and Has(AName, F.Get(I)) then
        Result := True;
  finally
    F.Free();
  end;
end;

{ TTestWorkspace }

procedure TTestWorkspace.SkipOnWindows;
begin
  if DirectorySeparator = '\' then
    Ignore('fake pasbuild is a POSIX shell script');
end;

procedure TTestWorkspace.TestPullClientOneResolveWithRepliedProfiles;
var
  R: TRig;
  Lines: TStringList;
begin
  SkipOnWindows();
  R := TRig.Create('pull-one', 'proj', True, True);
  try
    R.SendInitialized();
    AssertEquals('one configuration request', Int64(1), Int64(R.CountMethod('workspace/configuration')));
    AssertEquals('load is held until the answer: nothing resolved yet', Int64(0), Int64(R.Assembly.Loader.LoadCount));
    R.ReplyConfig('debug');
    AssertTrue('load finished', R.Assembly.Loader.WaitCompleted(1, 8000));
    Lines := R.LogLines();
    try
      AssertEquals('exactly one resolve at startup', Int64(1), Int64(Lines.Count));
      AssertTrue('argv carries the replied profile: ' + Lines.Get(0),
        Has('/proj|resolve -p debug', Lines.Get(0)));
    finally
      Lines.Free();
    end;
    AssertEquals('one LoadWorkspace call', Int64(1), Int64(R.Assembly.Loader.LoadCount));
    R.Pump();
    AssertTrue('graph applied on the next message', R.Assembly.Loader.CurrentGraph <> nil);
    AssertEquals('main and test contexts', Int64(2), Int64(R.Assembly.Loader.CurrentGraph.Contexts.Count));
    AssertEquals('a diagnostics refresh was requested', Int64(1),
      Int64(R.CountMethod('workspace/diagnostic/refresh')));
  finally
    R.Free();
  end;
end;

procedure TTestWorkspace.TestSilentPullClientResolvesAfterTimeout;
var
  R: TRig;
  Lines: TStringList;
begin
  SkipOnWindows();
  R := TRig.Create('pull-silent', 'proj', True, True);
  try
    R.Assembly.Loader.ConfigWaitMs := 150;
    R.Assembly.Loader.Config.PasBuildExecutable := R.Script;
    R.SendInitialized();
    AssertTrue('load finished by itself', R.Assembly.Loader.WaitCompleted(1, 8000));
    Lines := R.LogLines();
    try
      AssertEquals('one resolve with defaults', Int64(1), Int64(Lines.Count));
      AssertTrue('default argv has no -p: ' + Lines.Get(0), not Has(' -p ', Lines.Get(0)));
    finally
      Lines.Free();
    end;
  finally
    R.Free();
  end;
end;

procedure TTestWorkspace.TestIdenticalConfigurationTriggersNoReload;
var
  R: TRig;
  Gen: Int64;
begin
  SkipOnWindows();
  R := TRig.Create('same-config', 'proj', True, True);
  try
    R.SendInitialized();
    R.ReplyConfig('debug');
    AssertTrue('first load finished', R.Assembly.Loader.WaitCompleted(1, 8000));
    Gen := R.Assembly.Loader.Generation;
    R.Send('{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{"settings":null}}');
    AssertEquals('server asked again', Int64(2), Int64(R.CountMethod('workspace/configuration')));
    R.ReplyConfig('debug');
    AssertEquals('no reload requested', Gen, R.Assembly.Loader.Generation);
    AssertEquals('still one resolve', Int64(1), Int64(R.Assembly.Loader.LoadCount));
  finally
    R.Free();
  end;
end;

procedure TTestWorkspace.TestChangedProfilesTriggerOneNewResolve;
var
  R: TRig;
  Lines: TStringList;
begin
  SkipOnWindows();
  R := TRig.Create('new-profiles', 'proj', True, True);
  try
    R.SendInitialized();
    R.ReplyConfig('debug');
    AssertTrue('first load finished', R.Assembly.Loader.WaitCompleted(1, 8000));
    R.Send('{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{"settings":null}}');
    R.ReplyConfig('release,fast');
    AssertTrue('second load finished', R.Assembly.Loader.WaitCompleted(2, 8000));
    Lines := R.LogLines();
    try
      AssertEquals('one new resolve', Int64(2), Int64(Lines.Count));
      AssertTrue('new -p list: ' + Lines.Get(1), Has('resolve -p release,fast', Lines.Get(1)));
    finally
      Lines.Free();
    end;
  finally
    R.Free();
  end;
end;

procedure TTestWorkspace.TestTwoFoldersGetTheirOwnProfiles;
var
  R: TRig;
  Lines: TStringList;
begin
  SkipOnWindows();
  R := TRig.Create('two-folders', 'alpha|folder with space/beta', True, True);
  try
    R.SendInitialized();
    AssertEquals('one request carries both folders', Int64(1), Int64(R.CountMethod('workspace/configuration')));
    R.ReplyConfig('debug|release');
    AssertTrue('load finished', R.Assembly.Loader.WaitCompleted(1, 8000));
    Lines := R.LogLines();
    try
      AssertEquals('one resolve per project root', Int64(2), Int64(Lines.Count));
      AssertTrue('alpha: ' + Lines.Get(0), Has('/alpha|resolve -p debug', Lines.Get(0)));
      AssertTrue('beta: ' + Lines.Get(1), Has('folder with space/beta|resolve -p release', Lines.Get(1)));
    finally
      Lines.Free();
    end;
  finally
    R.Free();
  end;
end;

procedure TTestWorkspace.TestFolderAddedThenRemoved;
var
  R: TRig;
  Lines: TStringList;
  NewDir: string;
begin
  SkipOnWindows();
  R := TRig.Create('add-remove', 'alpha', True, True);
  try
    R.SendInitialized();
    R.ReplyConfig('p');
    AssertTrue('first load finished', R.Assembly.Loader.WaitCompleted(1, 8000));
    R.Pump();
    AssertEquals('alpha only', Int64(2), Int64(R.Assembly.Loader.CurrentGraph.Contexts.Count));

    NewDir := R.Root + '/beta';
    ForceDirectories(NewDir);
    WriteFile(NewDir + '/project.xml', '<project><name>b</name></project>');
    R.Send('{"jsonrpc":"2.0","method":"workspace/didChangeWorkspaceFolders","params":{"event":' +
      '{"added":[{"uri":"' + FilePathToUri(NewDir) + '","name":"beta"}],"removed":[]}}}');
    AssertEquals('configuration asked for the new folder set', Int64(2),
      Int64(R.CountMethod('workspace/configuration')));
    R.ReplyConfig('p|q');
    AssertTrue('reload finished', R.Assembly.Loader.WaitCompleted(2, 8000));
    Lines := R.LogLines();
    try
      AssertEquals('first load plus one reload of both folders', Int64(3), Int64(Lines.Count));
      AssertTrue('alpha again: ' + Lines.Get(1), Has('/alpha|resolve -p p', Lines.Get(1)));
      AssertTrue('beta with its profile: ' + Lines.Get(2), Has('/beta|resolve -p q', Lines.Get(2)));
    finally
      Lines.Free();
    end;
    R.Pump();
    AssertEquals('contexts of both folders', Int64(4), Int64(R.Assembly.Loader.CurrentGraph.Contexts.Count));

    R.Send('{"jsonrpc":"2.0","method":"workspace/didChangeWorkspaceFolders","params":{"event":' +
      '{"added":[],"removed":[{"uri":"' + FilePathToUri(NewDir) + '","name":"beta"}]}}}');
    R.ReplyConfig('p');
    AssertTrue('removal reload finished', R.Assembly.Loader.WaitCompleted(3, 8000));
    R.Pump();
    AssertEquals('removed folder dropped its contexts', Int64(2),
      Int64(R.Assembly.Loader.CurrentGraph.Contexts.Count));
  finally
    R.Free();
  end;
end;

procedure TTestWorkspace.TestHeldReloadReleasedByUnchangedAnswer;
var
  R: TRig;
begin
  SkipOnWindows();
  R := TRig.Create('held', 'alpha', True, True);
  try
    R.Assembly.Loader.ConfigWaitMs := 60000;
    R.SendInitialized();
    R.ReplyConfig('p');
    AssertTrue('first load finished', R.Assembly.Loader.WaitCompleted(1, 8000));
    { A folder event holds its reload; an answer that changes nothing must
      release it long before the 60 s fallback. }
    R.Send('{"jsonrpc":"2.0","method":"workspace/didChangeWorkspaceFolders","params":{"event":' +
      '{"added":[{"uri":"' + FilePathToUri(R.Root + '/gone') + '","name":"gone"}],"removed":[]}}}');
    R.ReplyConfig('p|');
    AssertTrue('held reload ran without waiting for the timeout',
      R.Assembly.Loader.WaitCompleted(2, 8000));
  finally
    R.Free();
  end;
end;

procedure TTestWorkspace.TestResolverFailureKeepsStaleGraphAndWarns;
var
  R: TRig;
begin
  SkipOnWindows();
  R := TRig.Create('fails', 'proj', True, True);
  try
    R.SendInitialized();
    R.ReplyConfig('debug');
    AssertTrue('first load finished', R.Assembly.Loader.WaitCompleted(1, 8000));
    R.Pump();
    AssertFalse('good graph is not stale', R.Assembly.Loader.CurrentGraph.Stale);

    R.SetMarker('fail', '1');
    R.Send('{"jsonrpc":"2.0","method":"workspace/didChangeWatchedFiles","params":{"changes":[' +
      '{"uri":"' + R.FolderUri(0) + '/project.xml","type":2}]}}');
    AssertTrue('failing load finished', R.Assembly.Loader.WaitCompleted(2, 8000));
    R.Pump();
    AssertTrue('previous graph kept, now stale', R.Assembly.Loader.CurrentGraph.Stale);
    AssertEquals('previous contexts kept', Int64(2), Int64(R.Assembly.Loader.CurrentGraph.Contexts.Count));
    AssertTrue('contexts labelled stale', R.Assembly.Loader.CurrentGraph.Contexts[0].IsStale);
    AssertTrue('warning logged with the resolver message',
      R.FramesContain('window/logMessage') and R.FramesContain('boom from fake'));
    AssertTrue('exit code reported', R.FramesContain('exited with code 3'));

    { Recovery: the next good resolve replaces the stale graph. }
    R.ClearMarker('fail');
    R.Send('{"jsonrpc":"2.0","method":"workspace/didChangeWatchedFiles","params":{"changes":[' +
      '{"uri":"' + R.FolderUri(0) + '/project.xml","type":2}]}}');
    AssertTrue('recovery load finished', R.Assembly.Loader.WaitCompleted(3, 8000));
    R.Pump();
    AssertFalse('graph fresh again', R.Assembly.Loader.CurrentGraph.Stale);
  finally
    R.Free();
  end;
end;

procedure TTestWorkspace.TestFirstLoadFailureKeepsStandalone;
var
  R: TRig;
begin
  SkipOnWindows();
  R := TRig.Create('first-fails', 'proj', True, False);
  try
    R.SetMarker('fail', '1');
    R.Assembly.Loader.Config.PasBuildExecutable := R.Script;
    R.SendInitialized();
    AssertTrue('load finished', R.Assembly.Loader.WaitCompleted(1, 8000));
    R.Pump();
    AssertTrue('no graph applied', R.Assembly.Loader.CurrentGraph = nil);
    AssertTrue('warning logged', R.FramesContain('boom from fake'));
    R.OpenDoc(FilePathToUri(R.Root + '/proj/U.pas'));
    AssertTrue('standalone analysis still answers', R.DocumentSymbolAnswered(50, 'Foo'));
  finally
    R.Free();
  end;
end;

procedure TTestWorkspace.TestNoManifestStaysStandalone;
var
  R: TRig;
  Lines: TStringList;
begin
  SkipOnWindows();
  R := TRig.Create('no-manifest', 'proj', False, False);
  try
    R.Assembly.Loader.Config.PasBuildExecutable := R.Script;
    R.SendInitialized();
    AssertTrue('load finished', R.Assembly.Loader.WaitCompleted(1, 8000));
    R.Pump();
    Lines := R.LogLines();
    try
      AssertEquals('no resolve without a project.xml', Int64(0), Int64(Lines.Count));
    finally
      Lines.Free();
    end;
    AssertTrue('no graph', R.Assembly.Loader.CurrentGraph = nil);
    AssertEquals('no refresh requested', Int64(0), Int64(R.CountMethod('workspace/diagnostic/refresh')));
    R.OpenDoc(FilePathToUri(R.Root + '/proj/U.pas'));
    AssertTrue('standalone analysis answers', R.DocumentSymbolAnswered(51, 'Foo'));
  finally
    R.Free();
  end;
end;

procedure TTestWorkspace.TestSlowResolverDoesNotBlockRequests;
var
  R: TRig;
begin
  SkipOnWindows();
  R := TRig.Create('slow', 'proj', True, False);
  try
    R.SetMarker('sleep', '2');
    R.Assembly.Loader.Config.PasBuildExecutable := R.Script;
    R.SendInitialized();
    R.OpenDoc(FilePathToUri(R.Root + '/proj/U.pas'));
    AssertTrue('request answered while the resolver runs', R.DocumentSymbolAnswered(52, 'Foo'));
    AssertFalse('the resolve is still in flight', R.Assembly.Loader.IsIdle());
    AssertTrue('load finished', R.Assembly.Loader.WaitCompleted(1, 15000));
  finally
    R.Free();
  end;
end;

procedure TTestWorkspace.TestOpenDocumentSurvivesGraphApply;
var
  R: TRig;
begin
  SkipOnWindows();
  R := TRig.Create('reanalyse', 'proj', True, True);
  try
    R.SendInitialized();
    R.OpenDoc(FilePathToUri(R.Root + '/proj/U.pas'));
    R.ReplyConfig('debug');
    AssertTrue('load finished', R.Assembly.Loader.WaitCompleted(1, 8000));
    R.Pump();
    AssertTrue('graph applied', R.Assembly.Loader.CurrentGraph <> nil);
    AssertTrue('open document still answers after re-analysis', R.DocumentSymbolAnswered(53, 'Foo'));
  finally
    R.Free();
  end;
end;

procedure TTestWorkspace.TestOlderResultIsDiscarded;
var
  R: TRig;
  Old, Fresh: TProjectGraph;
  Err: string;
begin
  SkipOnWindows();
  R := TRig.Create('discard', 'proj', True, False);
  try
    R.Assembly.Loader.ConfigWaitMs := 60000;
    R.Assembly.Loader.Reload(True);
    R.Assembly.Loader.Reload(True);
    AssertEquals('two generations requested', Int64(2), R.Assembly.Loader.Generation);
    Old := TProjectGraph.Create();
    AssertTrue('seed', TProjectLoader.ParseResolveJson(RESOLVE_JSON, '/ws/old', Old, Err));
    AssertFalse('older result refused', R.Assembly.Loader.DeliverResult(1, Old, False, ''));
    R.Pump();
    AssertTrue('nothing applied', R.Assembly.Loader.CurrentGraph = nil);
    Fresh := TProjectGraph.Create();
    AssertTrue('seed 2', TProjectLoader.ParseResolveJson(RESOLVE_JSON, '/ws/new', Fresh, Err));
    AssertTrue('newest result accepted', R.Assembly.Loader.DeliverResult(2, Fresh, False, ''));
    R.Pump();
    AssertTrue('newest applied', R.Assembly.Loader.CurrentGraph <> nil);
  finally
    R.Free();
  end;
end;

procedure TTestWorkspace.TestManifestTouchTriggersReload;
var
  R: TRig;
  Gen: Int64;
begin
  SkipOnWindows();
  R := TRig.Create('manifest', 'proj', True, False);
  try
    R.Assembly.Loader.Config.PasBuildExecutable := R.Script;
    R.SendInitialized();
    AssertTrue('first load finished', R.Assembly.Loader.WaitCompleted(1, 8000));
    Gen := R.Assembly.Loader.Generation;
    R.Send('{"jsonrpc":"2.0","method":"workspace/didChangeWatchedFiles","params":{"changes":[' +
      '{"uri":"' + R.FolderUri(0) + '/src/U.pas","type":2}]}}');
    AssertEquals('a source file change does not reload', Gen, R.Assembly.Loader.Generation);
    R.Send('{"jsonrpc":"2.0","method":"workspace/didChangeWatchedFiles","params":{"changes":[' +
      '{"uri":"' + R.FolderUri(0) + '/project.xml","type":2}]}}');
    AssertEquals('a project.xml change reloads', Gen + 1, R.Assembly.Loader.Generation);
    AssertTrue('reload finished', R.Assembly.Loader.WaitCompleted(2, 8000));
  finally
    R.Free();
  end;
end;

procedure TTestWorkspace.TestStopIsBoundedWithStuckResolver;
var
  R: TRig;
  Loader: TWorkspaceLoader;
  Spins: Int;
begin
  SkipOnWindows();
  R := TRig.Create('stuck', 'proj', True, False);
  try
    R.SetMarker('sleep', '3');
    R.Assembly.Loader.Config.PasBuildExecutable := R.Script;
    R.SendInitialized();
    Spins := 0;
    while (R.Assembly.Loader.LoadCount = 0) and (Spins < 400) do
    begin
      R.Assembly.Loader.WaitCompleted(1000000, 10);
      Inc(Spins);
    end;
    AssertEquals('resolve started', Int64(1), Int64(R.Assembly.Loader.LoadCount));
    Loader := R.Assembly.Loader;
    AssertFalse('stop gives up on a stuck resolver', Loader.Stop(200));
    { The assembly abandons the loader when it is freed (the process would
      exit next); the worker is left to finish on its own. }
  finally
    R.Free();
  end;
end;

initialization
  RegisterTest(TTestWorkspace);

end.
