{
  blaise-lsp - End-to-end configuration transcripts (card SV5).

  Spawns the real blaise-lsp executable over pipes, answers
  workspace/configuration with the real PasBuild (BLAISE_LSP_TEST_PASBUILD)
  and the real Blaise compiler (BLAISE_LSP_TEST_COMPILER), and checks what the
  server asks for, what it reports and how it exits.  Each test copies its
  fixture into a temp directory first, so PasBuild never writes into the source
  tree.  A test whose inputs are missing skips with a printed reason.  Waits are
  bounded polls over the transcript, never fixed sleeps.
}
unit Lsp.Test.ConfigTranscript;

interface

implementation

uses
  SysUtils, Classes, Streams, Generics.Collections,
  blaise.testing,
  IO.Files,
  Json.Types, Json.Parser,
  Lsp.Transport, Lsp.Text, Lsp.Project, Lsp.TestClient;

const
  SvConfigMethod = 'workspace/configuration';
  SvRefreshMethod = 'workspace/diagnostic/refresh';
  SvBudgetMs = 30000;
  SvReplyMs = 8000;
  SvNames = 'src/main/pascal/Greeter.Names.pas';
  SvMessages = 'src/main/pascal/Greeter.Messages.pas';
  SvHello = 'src/main/pascal/Hello.pas';

{ JSON string literal for a path or other plain text. }
function SvQuote(const AText: string): string;
var
  I: Int;
  Ch: string;
begin
  Result := '"';
  for I := 0 to Length(AText) - 1 do
  begin
    Ch := Copy(AText, I, 1);
    if (Ch = '"') or (Ch = '\') then
      Result := Result + '\' + Ch
    else
      Result := Result + Ch;
  end;
  Result := Result + '"';
end;

{ Fixture root, relative to the project root or to target/; '' when absent. }
function SvResourceDir: string;
begin
  Result := 'src/test/resources/SV5';
  if DirectoryExists(Result) then
    Exit;
  Result := '../src/test/resources/SV5';
  if DirectoryExists(Result) then
    Exit;
  Result := '';
end;

{ Same search order as the process-level lifecycle test. }
function SvServerExe: string;
begin
  Result := GetEnvironmentVariable('BLAISE_LSP_EXE');
  if Result <> '' then
    Exit;
  Result := 'target' + DirectorySeparator + 'blaise-lsp';
  if DirectorySeparator = '\' then
    Result := Result + '.exe';
  if FileExists(Result) then
    Exit;
  Result := '..' + DirectorySeparator + 'target' + DirectorySeparator + 'blaise-lsp';
  if DirectorySeparator = '\' then
    Result := Result + '.exe';
  if FileExists(Result) then
    Exit;
  { The test runner and the server both land in target/. }
  Result := ExtractFilePath(ParamStr(0)) + 'blaise-lsp';
  if DirectorySeparator = '\' then
    Result := Result + '.exe';
  if FileExists(Result) then
    Exit;
  Result := '';
end;

function SvParse(const ABody: string): TJSONData;
var
  Parser: TJSONParser;
begin
  Parser := TJSONParser.Create(ABody);
  try
    Result := Parser.Parse();
  finally
    Parser.Free();
  end;
end;

function SvFind(ARoot: TJSONData; const APath: string): TJSONData;
begin
  Result := nil;
  if ARoot <> nil then
    Result := ARoot.FindPath(APath);
end;

{ Element count of an array node, or -1 when the node is not an array. }
function SvCount(ANode: TJSONData): Int;
begin
  Result := -1;
  if (ANode <> nil) and (ANode.JSONType = jtArray) then
    Result := TJSONArray(ANode).Count;
end;

function SvItemAt(ANode: TJSONData; AIndex: Int): TJSONData;
begin
  Result := nil;
  if SvCount(ANode) > AIndex then
    Result := TJSONArray(ANode).Items[AIndex];
end;

function SvHas(ANode: TJSONData; const AKey: string): Boolean;
begin
  Result := (ANode <> nil) and (ANode.JSONType = jtObject) and
    (TJSONObject(ANode).Find(AKey) <> nil);
end;

{ String member of an object node, '' when absent or not a string. }
function SvStr(ANode: TJSONData; const AKey: string): string;
var
  Member: TJSONData;
begin
  Result := '';
  if (ANode <> nil) and (ANode.JSONType = jtObject) then
  begin
    Member := TJSONObject(ANode).Find(AKey);
    if (Member <> nil) and (Member.JSONType = jtString) then
      Result := Member.AsString;
  end;
end;

{ True when a DocumentSymbol or SymbolInformation with this name appears at
  any depth (children are searched too). }
function SvHasNamed(ANode: TJSONData; const AName: string): Boolean;
var
  I: Int;
  Children: TJSONData;
begin
  Result := False;
  if ANode = nil then
    Exit;
  if ANode.JSONType = jtArray then
  begin
    for I := 0 to TJSONArray(ANode).Count - 1 do
      if SvHasNamed(TJSONArray(ANode).Items[I], AName) then
        Exit(True);
  end
  else if ANode.JSONType = jtObject then
  begin
    if SvStr(ANode, 'name') = AName then
      Exit(True);
    Children := TJSONObject(ANode).Find('children');
    if SvHasNamed(Children, AName) then
      Exit(True);
  end;
end;

{ One PasBuild-free session against the real executable: a temp copy of each
  folder fixture, the server process, and helpers that answer its requests and
  wait on its transcript.  Every wait is a bounded number of polls. }
type
  TSvSession = class
  public
    Client: TLspTestClient;
    constructor Create(const ATag, AExe, ARes: string);
    destructor Destroy; override;
    { Copies ARes/AFixture into the temp root; returns the folder index. }
    function AddFolder(const AFixture: string): Int;
    function FolderUri(AIndex: Int): string;
    procedure StartServer;
    { Sends initialize and initialized and returns the index of the first
      workspace/configuration request, or -1. }
    function Boot: Int;
    function Request(const AMethod, AParamsJson: string): Int64;
    { didOpen for a file of folder AIndex; AUri gets its URI. }
    function OpenFile(AIndex: Int; const ARel: string; out AUri: string): Boolean;
    { Replies to the configuration request at AIndex: one toolchain entry, then
      one profile list per folder ('' means no profile). }
    procedure AnswerConfig(AIndex: Int; const APasBuild, ACompiler: string;
      const AProfiles: array of string);
    function NthRequest(const AMethod: string; AOrdinal: Int): Int;
    function CountRequests(const AMethod: string): Int;
    { Index of the AOrdinal-th server request with this method, or -1 after
      ATimeoutMs. Sends a cheap request now and then so the server drains its
      loader results (they are applied when the next message arrives). }
    function WaitForOrdinal(const AMethod: string; AOrdinal: Int; ATimeoutMs: Int): Int;
    { True when textDocument/diagnostic for AUri returns an item whose range
      starts on ALine (0-based) within ATimeoutMs. }
    function PullHasLine(const AUri: string; ALine: Int; ATimeoutMs: Int): Boolean;
    { Log messages and stderr so far, for assertion messages. }
    function Evidence: string;
    function SymbolNamed(const AUri, AName: string; ATimeoutMs: Int): Boolean;
    { shutdown, exit, then the exit code; -1 when the process did not end. }
    function StopServer(out AAnswered: Boolean): Int;
  private
    FRoot: string;
    FRes: string;
    FFolders: TStringList;
    FUris: TStringList;
    FNextId: Int64;
    FNudgeUri: string;
    procedure SendNudge;
  end;

  TTestConfigTranscript = class(TTestCase)
  private
    FPasBuild: string;
    FCompiler: string;
    FExe: string;
    FRes: string;
    procedure RequireToolchain(const ATest: string);
  published
    procedure Transcript_ConfigRequestItemsMatchSD2;
    procedure Transcript_DocumentSymbolListsRoutines;
    procedure Transcript_DeliberateErrorReportsDiagnostics;
    procedure Transcript_ConfigChangeReloadsAndRefreshes;
    procedure Transcript_TwoFoldersAskedWithOwnScope;
    procedure Transcript_ShutdownExitsZeroAfterLoad;
  end;

{ TSvSession }

constructor TSvSession.Create(const ATag, AExe, ARes: string);
var
  Base: string;
begin
  inherited Create();
  Base := NormalizeProjectPath(GetTempDir());
  FRoot := Base + '/blaise-lsp-sv5-' + ATag;
  if DirectoryExists(FRoot) then
    DeleteTree(FRoot);
  ForceDirectories(FRoot);
  FRes := ARes;
  FFolders := TStringList.Create();
  FUris := TStringList.Create();
  FNextId := 2;
  FNudgeUri := '';
  Client := TLspTestClient.Create(AExe);
end;

destructor TSvSession.Destroy;
begin
  { The client first: it kills the server before the files it may write go. }
  Client.Free();
  FFolders.Free();
  FUris.Free();
  if DirectoryExists(FRoot) then
    DeleteTree(FRoot);
  inherited Destroy();
end;

function TSvSession.AddFolder(const AFixture: string): Int;
var
  Dir: string;
begin
  Dir := FRoot + '/f' + IntToStr(FFolders.Count);
  CopyTree(FRes + '/' + AFixture, Dir);
  FFolders.Add(Dir);
  FUris.Add(FilePathToUri(Dir));
  Result := FFolders.Count - 1;
end;

function TSvSession.FolderUri(AIndex: Int): string;
begin
  Result := FUris.Get(AIndex);
end;

procedure TSvSession.StartServer;
begin
  Client.Args.Add('--stdio');
  Client.Start();
end;

function TSvSession.Boot: Int;
var
  Folders: string;
  I: Int;
begin
  Result := -1;
  Folders := '';
  for I := 0 to FFolders.Count - 1 do
  begin
    if I > 0 then
      Folders := Folders + ',';
    Folders := Folders + '{"uri":' + SvQuote(FUris.Get(I)) + ',"name":' +
      SvQuote('f' + IntToStr(I)) + '}';
  end;
  Client.SendFrame('{"jsonrpc":"2.0","id":1,"method":"initialize","params":' +
    '{"capabilities":{"workspace":{"configuration":true,"workspaceFolders":true},' +
    '"textDocument":{"diagnostic":{"dynamicRegistration":false},' +
    '"publishDiagnostics":{"versionSupport":true}}},' +
    '"workspaceFolders":[' + Folders + ']}}');
  if Client.WaitForResponse(MakeIntId(1), SvReplyMs) < 0 then
    Exit;
  Client.SendFrame('{"jsonrpc":"2.0","method":"initialized","params":{}}');
  Result := WaitForOrdinal(SvConfigMethod, 1, SvReplyMs);
end;

function TSvSession.Request(const AMethod, AParamsJson: string): Int64;
begin
  Result := FNextId;
  FNextId := FNextId + 1;
  Client.SendFrame('{"jsonrpc":"2.0","id":' + IntToStr(Result) + ',"method":' +
    SvQuote(AMethod) + ',"params":' + AParamsJson + '}');
end;

function TSvSession.OpenFile(AIndex: Int; const ARel: string; out AUri: string): Boolean;
var
  Path, Body: string;
  Doc, Params: TJSONObject;
begin
  Result := False;
  Path := FFolders.Get(AIndex) + '/' + ARel;
  AUri := FilePathToUri(Path);
  if not ReadFileBytes(Path, Body) then
    Exit;
  Doc := TJSONObject.Create();
  Doc.Add('uri', AUri);
  Doc.Add('languageId', 'blaise');
  Doc.Add('version', Int64(1));
  Doc.Add('text', Body);
  Params := TJSONObject.Create();
  Params.Add('textDocument', Doc);
  Client.SendFrame(BuildNotificationJson('textDocument/didOpen', Params));
  Params.Free();
  FNudgeUri := AUri;
  Result := True;
end;

procedure TSvSession.AnswerConfig(AIndex: Int; const APasBuild, ACompiler: string;
  const AProfiles: array of string);
var
  Json: string;
  I: Int;
begin
  Json := '[{"pasbuildPath":' + SvQuote(APasBuild) + ',"compilerPath":' +
    SvQuote(ACompiler) + '}';
  for I := 0 to Length(AProfiles) - 1 do
  begin
    if AProfiles[I] = '' then
      Json := Json + ',{"profiles":[]}'
    else
      Json := Json + ',{"profiles":[' + SvQuote(AProfiles[I]) + ']}';
  end;
  Json := Json + ']';
  Client.ReplyJson(Client.ReceivedMessage(AIndex).Id, Json);
end;

function TSvSession.NthRequest(const AMethod: string; AOrdinal: Int): Int;
var
  I, Seen: Int;
  M: TLspReceivedMessage;
begin
  Seen := 0;
  for I := 0 to Client.ReceivedCount() - 1 do
  begin
    M := Client.ReceivedMessage(I);
    if M.ParseOk and (M.Kind = jrkRequest) and (M.Method = AMethod) then
    begin
      Seen := Seen + 1;
      if Seen = AOrdinal then
        Exit(I);
    end;
  end;
  Result := -1;
end;

function TSvSession.CountRequests(const AMethod: string): Int;
var
  I: Int;
  M: TLspReceivedMessage;
begin
  Result := 0;
  for I := 0 to Client.ReceivedCount() - 1 do
  begin
    M := Client.ReceivedMessage(I);
    if M.ParseOk and (M.Kind = jrkRequest) and (M.Method = AMethod) then
      Result := Result + 1;
  end;
end;

procedure TSvSession.SendNudge;
begin
  if FNudgeUri = '' then
    Exit;
  Request('textDocument/documentSymbol', '{"textDocument":{"uri":' +
    SvQuote(FNudgeUri) + '}}');
end;

function TSvSession.WaitForOrdinal(const AMethod: string; AOrdinal: Int; ATimeoutMs: Int): Int;
var
  Polls, Ticks: Int;
begin
  Polls := ATimeoutMs div LspClientPollStepMs;
  Ticks := 0;
  Result := NthRequest(AMethod, AOrdinal);
  while (Result < 0) and (Polls > 0) and Client.PipesOpen do
  begin
    Client.Pump(LspClientPollStepMs);
    Polls := Polls - 1;
    Ticks := Ticks + 1;
    if (Ticks mod 40 = 0) then
      SendNudge();
    Result := NthRequest(AMethod, AOrdinal);
  end;
end;

function TSvSession.PullHasLine(const AUri: string; ALine: Int; ATimeoutMs: Int): Boolean;
var
  Polls, Ticks, Idx, I: Int;
  Id: Int64;
  Root, Items, Item, Range, Start: TJSONData;
begin
  Result := False;
  Polls := ATimeoutMs div LspClientPollStepMs;
  Ticks := 0;
  while (not Result) and (Polls > 0) and Client.PipesOpen do
  begin
    if Ticks mod 40 = 0 then
    begin
      Id := Request('textDocument/diagnostic', '{"textDocument":{"uri":' +
        SvQuote(AUri) + '}}');
      Idx := Client.WaitForResponse(MakeIntId(Id), 2000);
      if Idx >= 0 then
      begin
        Root := SvParse(Client.ReceivedMessage(Idx).Raw);
        try
          Items := SvFind(Root, 'result.items');
          for I := 0 to SvCount(Items) - 1 do
          begin
            Item := SvItemAt(Items, I);
            Range := SvFind(Item, 'range.start');
            if (Range <> nil) and (Range.JSONType = jtObject) and
               (TJSONObject(Range).Find('line') <> nil) and
               (TJSONObject(Range).Find('line').AsInt64 = ALine) then
              Result := True;
          end;
        finally
          Root.Free();
        end;
      end;
    end;
    Client.Pump(LspClientPollStepMs);
    Polls := Polls - 1;
    Ticks := Ticks + 1;
  end;
end;

{ At most the first 400 bytes of AText. }
function SvHead(const AText: string): string;
begin
  if Length(AText) > 400 then
    Result := Copy(AText, 0, 400)
  else
    Result := AText;
end;

function TSvSession.Evidence: string;
var
  I: Int;
  M: TLspReceivedMessage;
begin
  Result := '';
  for I := 0 to Client.NotificationCount() - 1 do
  begin
    M := Client.NotificationAt(I);
    if M.Method = 'window/logMessage' then
      Result := Result + ' [log: ' + SvHead(M.Raw) + ']';
  end;
  if Client.StderrText <> '' then
    Result := Result + ' [stderr: ' + SvHead(Client.StderrText) + ']';
end;

function TSvSession.SymbolNamed(const AUri, AName: string; ATimeoutMs: Int): Boolean;
var
  Polls, Ticks, Idx: Int;
  Id: Int64;
  Root: TJSONData;
begin
  Result := False;
  Polls := ATimeoutMs div LspClientPollStepMs;
  Ticks := 0;
  while (not Result) and (Polls > 0) and Client.PipesOpen do
  begin
    if Ticks mod 40 = 0 then
    begin
      Id := Request('textDocument/documentSymbol', '{"textDocument":{"uri":' +
        SvQuote(AUri) + '}}');
      Idx := Client.WaitForResponse(MakeIntId(Id), 2000);
      if Idx >= 0 then
      begin
        Root := SvParse(Client.ReceivedMessage(Idx).Raw);
        try
          Result := SvHasNamed(SvFind(Root, 'result'), AName);
        finally
          Root.Free();
        end;
      end;
    end;
    Client.Pump(LspClientPollStepMs);
    Polls := Polls - 1;
    Ticks := Ticks + 1;
  end;
end;

function TSvSession.StopServer(out AAnswered: Boolean): Int;
var
  Id: Int64;
  Idx, Polls: Int;
  Raw: string;
begin
  AAnswered := False;
  Id := FNextId;
  FNextId := FNextId + 1;
  Client.SendFrame('{"jsonrpc":"2.0","id":' + IntToStr(Id) + ',"method":"shutdown"}');
  Idx := Client.WaitForResponse(MakeIntId(Id), SvReplyMs);
  if Idx >= 0 then
  begin
    Raw := Client.ReceivedMessage(Idx).Raw;
    AAnswered := (Pos('"result"', Raw) >= 0) and (Pos('null', Raw) >= 0);
  end;
  Client.SendFrame('{"jsonrpc":"2.0","method":"exit"}');
  { The server closes its stdout when it ends; wait for that, bounded. }
  Polls := SvBudgetMs div LspClientPollStepMs;
  while Client.PipesOpen and (Polls > 0) do
  begin
    Client.Pump(LspClientPollStepMs);
    Polls := Polls - 1;
  end;
  if Client.PipesOpen then
  begin
    Client.Kill();
    Result := -1;
  end
  else
    Result := Client.WaitForExit();
end;

{ TTestConfigTranscript }

procedure TTestConfigTranscript.RequireToolchain(const ATest: string);
var
  Reason: string;
begin
  FPasBuild := GetEnvironmentVariable('BLAISE_LSP_TEST_PASBUILD');
  FCompiler := GetEnvironmentVariable('BLAISE_LSP_TEST_COMPILER');
  FExe := SvServerExe();
  FRes := SvResourceDir();
  Reason := '';
  if FPasBuild = '' then
    Reason := 'BLAISE_LSP_TEST_PASBUILD is not set'
  else if FCompiler = '' then
    Reason := 'BLAISE_LSP_TEST_COMPILER is not set'
  else if not FileExists(FPasBuild) then
    Reason := 'pasbuild not found at ' + FPasBuild
  else if not FileExists(FCompiler) then
    Reason := 'Blaise compiler not found at ' + FCompiler
  else if FExe = '' then
    Reason := 'blaise-lsp executable not built (target/blaise-lsp)'
  else if FRes = '' then
    Reason := 'SV5 fixtures not found under src/test/resources/SV5';
  if Reason <> '' then
  begin
    WriteLn('SKIP ' + ATest + ': ' + Reason);
    Ignore(Reason);
  end;
  WriteLn('RUN ' + ATest);
end;

procedure TTestConfigTranscript.Transcript_ConfigRequestItemsMatchSD2;
var
  S: TSvSession;
  Idx, N, Code: Int;
  Answered: Boolean;
  Root, Items, Item0, Item1: TJSONData;
begin
  RequireToolchain('Transcript_ConfigRequestItemsMatchSD2');
  S := TSvSession.Create('items', FExe, FRes);
  try
    S.AddFolder('good');
    S.StartServer();
    Idx := S.Boot();
    AssertTrue('workspace/configuration requested after initialized', Idx >= 0);
    Root := SvParse(S.Client.ReceivedMessage(Idx).Raw);
    try
      Items := SvFind(Root, 'params.items');
      N := SvCount(Items);
      AssertEquals('one toolchain item plus one per folder', Int64(2), Int64(N));
      Item0 := SvItemAt(Items, 0);
      Item1 := SvItemAt(Items, 1);
      AssertEquals('toolchain section', 'blaise.toolchain', SvStr(Item0, 'section'));
      AssertFalse('toolchain item has no scopeUri', SvHas(Item0, 'scopeUri'));
      AssertEquals('project section', 'blaise.project', SvStr(Item1, 'section'));
      AssertEquals('project item scopeUri is the folder', S.FolderUri(0), SvStr(Item1, 'scopeUri'));
    finally
      Root.Free();
    end;
    S.AnswerConfig(Idx, FPasBuild, FCompiler, ['debug']);
    { The server asks once at startup; nothing else must ask until a change. }
    S.Client.Drain(500);
    AssertEquals('exactly one configuration request at startup', Int64(1),
      Int64(S.CountRequests(SvConfigMethod)));
    Code := S.StopServer(Answered);
    AssertTrue('shutdown answered', Answered);
    AssertEquals('exit code after shutdown and exit', Int64(0), Int64(Code));
  finally
    S.Free();
  end;
end;

procedure TTestConfigTranscript.Transcript_DocumentSymbolListsRoutines;
var
  S: TSvSession;
  Idx, Code: Int;
  Uri: string;
  Answered: Boolean;
begin
  RequireToolchain('Transcript_DocumentSymbolListsRoutines');
  S := TSvSession.Create('symbols', FExe, FRes);
  try
    S.AddFolder('good');
    S.StartServer();
    Idx := S.Boot();
    AssertTrue('workspace/configuration requested after initialized', Idx >= 0);
    S.AnswerConfig(Idx, FPasBuild, FCompiler, ['debug']);
    AssertTrue('unit opened', S.OpenFile(0, SvNames, Uri));
    AssertTrue('documentSymbol lists the routine Shout', S.SymbolNamed(Uri, 'Shout', SvBudgetMs));
    Code := S.StopServer(Answered);
    AssertTrue('shutdown answered', Answered);
    AssertEquals('exit code after shutdown and exit', Int64(0), Int64(Code));
  finally
    S.Free();
  end;
end;

procedure TTestConfigTranscript.Transcript_DeliberateErrorReportsDiagnostics;
var
  S: TSvSession;
  Idx, Code, I: Int;
  Uri: string;
  Answered, Pulled, Pushed: Boolean;
begin
  RequireToolchain('Transcript_DeliberateErrorReportsDiagnostics');
  S := TSvSession.Create('diagnostics', FExe, FRes);
  try
    S.AddFolder('bad');
    S.StartServer();
    Idx := S.Boot();
    AssertTrue('workspace/configuration requested after initialized' + S.Evidence(), Idx >= 0);
    S.AnswerConfig(Idx, FPasBuild, FCompiler, ['debug']);
    AssertTrue('unit with the type error opened', S.OpenFile(0, SvMessages, Uri));
    { Line 19 (0-based) is the Result := 42 line of the bad fixture. }
    Pulled := S.PullHasLine(Uri, 19, SvBudgetMs);
    { Push fallback: a publishDiagnostics for that line. }
    Pushed := False;
    for I := 0 to S.Client.NotificationCount() - 1 do
      if (S.Client.NotificationAt(I).Method = 'textDocument/publishDiagnostics') and
         (Pos('"line":19', S.Client.NotificationAt(I).Raw) >= 0) then
        Pushed := True;
    AssertTrue('deliberate type error on line 19 is reported (pull or push)' + S.Evidence(),
      Pulled or Pushed);
    Code := S.StopServer(Answered);
    AssertTrue('shutdown answered', Answered);
    AssertEquals('exit code after shutdown and exit', Int64(0), Int64(Code));
  finally
    S.Free();
  end;
end;

procedure TTestConfigTranscript.Transcript_ConfigChangeReloadsAndRefreshes;
var
  S: TSvSession;
  Idx, Idx2, Baseline, Code: Int;
  Uri: string;
  Answered: Boolean;
begin
  RequireToolchain('Transcript_ConfigChangeReloadsAndRefreshes');
  S := TSvSession.Create('change', FExe, FRes);
  try
    S.AddFolder('good');
    S.StartServer();
    Idx := S.Boot();
    AssertTrue('workspace/configuration requested after initialized', Idx >= 0);
    S.AnswerConfig(Idx, FPasBuild, FCompiler, ['']);
    AssertTrue('file opened', S.OpenFile(0, SvHello, Uri));
    AssertTrue('first load applied and refreshed' + S.Evidence(),
      S.WaitForOrdinal(SvRefreshMethod, 1, SvBudgetMs) >= 0);
    { Let a late refresh from the first load arrive before the baseline. }
    S.Client.Drain(500);
    Baseline := S.CountRequests(SvRefreshMethod);

    S.Client.SendFrame('{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{"settings":{}}}');
    Idx2 := S.WaitForOrdinal(SvConfigMethod, 2, SvReplyMs);
    AssertTrue('changed configuration asks the client again', Idx2 >= 0);
    S.AnswerConfig(Idx2, FPasBuild, FCompiler, ['debug']);
    AssertTrue('changed profiles reload and refresh diagnostics' + S.Evidence(),
      S.WaitForOrdinal(SvRefreshMethod, Baseline + 1, SvBudgetMs) >= 0);
    AssertEquals('exactly two configuration requests', Int64(2), Int64(S.CountRequests(SvConfigMethod)));

    Code := S.StopServer(Answered);
    AssertTrue('shutdown answered', Answered);
    AssertEquals('exit code after shutdown and exit', Int64(0), Int64(Code));
  finally
    S.Free();
  end;
end;

procedure TTestConfigTranscript.Transcript_TwoFoldersAskedWithOwnScope;
var
  S: TSvSession;
  Idx, N, Code: Int;
  Uri: string;
  Answered: Boolean;
  Root, Items, Item1, Item2: TJSONData;
begin
  RequireToolchain('Transcript_TwoFoldersAskedWithOwnScope');
  S := TSvSession.Create('folders', FExe, FRes);
  try
    S.AddFolder('good');
    S.AddFolder('bad');
    S.StartServer();
    Idx := S.Boot();
    AssertTrue('workspace/configuration requested after initialized', Idx >= 0);
    Root := SvParse(S.Client.ReceivedMessage(Idx).Raw);
    try
      Items := SvFind(Root, 'params.items');
      N := SvCount(Items);
      AssertEquals('toolchain item plus one per folder', Int64(3), Int64(N));
      Item1 := SvItemAt(Items, 1);
      Item2 := SvItemAt(Items, 2);
      AssertEquals('first folder section', 'blaise.project', SvStr(Item1, 'section'));
      AssertEquals('first folder scopeUri', S.FolderUri(0), SvStr(Item1, 'scopeUri'));
      AssertEquals('second folder section', 'blaise.project', SvStr(Item2, 'section'));
      AssertEquals('second folder scopeUri', S.FolderUri(1), SvStr(Item2, 'scopeUri'));
    finally
      Root.Free();
    end;
    S.AnswerConfig(Idx, FPasBuild, FCompiler, ['debug', 'release']);
    AssertTrue('file of the first folder opened', S.OpenFile(0, SvHello, Uri));
    AssertTrue('both folders loaded and refreshed' + S.Evidence(),
      S.WaitForOrdinal(SvRefreshMethod, 1, SvBudgetMs) >= 0);
    Code := S.StopServer(Answered);
    AssertTrue('shutdown answered', Answered);
    AssertEquals('exit code after shutdown and exit', Int64(0), Int64(Code));
  finally
    S.Free();
  end;
end;

procedure TTestConfigTranscript.Transcript_ShutdownExitsZeroAfterLoad;
var
  S: TSvSession;
  Idx, Code: Int;
  Uri: string;
  Answered: Boolean;
begin
  RequireToolchain('Transcript_ShutdownExitsZeroAfterLoad');
  S := TSvSession.Create('shutdown', FExe, FRes);
  try
    S.AddFolder('good');
    S.StartServer();
    Idx := S.Boot();
    AssertTrue('workspace/configuration requested after initialized', Idx >= 0);
    S.AnswerConfig(Idx, FPasBuild, FCompiler, ['debug']);
    AssertTrue('file opened', S.OpenFile(0, SvHello, Uri));
    { The loader thread has run and applied its graph before shutdown. }
    AssertTrue('load applied before shutdown' + S.Evidence(),
      S.WaitForOrdinal(SvRefreshMethod, 1, SvBudgetMs) >= 0);
    Code := S.StopServer(Answered);
    AssertTrue('shutdown answered', Answered);
    AssertEquals('exit code 0 with the loader thread finished', Int64(0), Int64(Code));
  finally
    S.Free();
  end;
end;

initialization
  RegisterTest(TTestConfigTranscript);

end.
