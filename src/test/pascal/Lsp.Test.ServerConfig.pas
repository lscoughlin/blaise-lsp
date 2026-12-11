{
  blaise-lsp - In-process tests for client configuration routing (card SV2).

  A fake client drives the server message by message through
  ProcessSingleMessage and reads the server's outbound frames after each
  step: workspace/configuration requests, window/logMessage warnings, and the
  routing of client responses.
}
unit Lsp.Test.ServerConfig;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Transport, Lsp.Config, Lsp.Server;

type
  { Fake client wrapping an in-process server and its output stream. }
  TFakeClient = class
  private
    FIn: TMemoryInputStream;
    FOut: TMemoryOutputStream;
    FServer: TLspServer;
    FChangeCount: Int;
    FLastProfiles: string;
    FLastCompiler: string;
    FNextClientId: Int;
    procedure RecordChange(ASettings: TConfigSettings);
  public
    constructor Create(APull: Boolean; const AFoldersJson: string);
    destructor Destroy; override;

    procedure Send(const ABody: string);
    procedure SendInitialized;
    { Number of outbound frames carrying AMethod (requests or notifications). }
    function CountMethod(const AMethod: string): Int;
    { Nth outbound frame with AMethod: its id (0 for notifications) and params JSON. }
    function FindOutbound(const AMethod: string; ANth: Int; out AId: Int64; out AParams: string): Boolean;
    { Newest request id for AMethod, or -1. }
    function LastRequestId(const AMethod: string): Int64;
    function LastLogMessage: string;
    procedure Reply(AId: Int64; const AResultJson: string);
    procedure ReplyError(AId: Int64);
    procedure DidChangeConfiguration(const ASettingsJson: string);

    property Server: TLspServer read FServer;
    property ChangeCount: Int read FChangeCount;
    property LastProfiles: string read FLastProfiles;
    property LastCompiler: string read FLastCompiler;
  end;

  TTestServerConfig = class(TTestCase)
  published
    procedure TestPullCapabilityParsed;
    procedure TestOneRequestAfterInitializedWithItems;
    procedure TestReplyInvokesHookOnce;
    procedure TestIdenticalReplyDoesNotInvokeHook;
    procedure TestChangedReplyInvokesHookAgain;
    procedure TestWrongLengthReplyKeepsSettingsAndWarns;
    procedure TestTwoQuickChangesOneInFlightThenOneMore;
    procedure TestPushPayloadInvokesHook;
    procedure TestPushIdenticalPayloadInvokesHookOnce;
    procedure TestPullClientIgnoresPushPayload;
    procedure TestUnknownResponseIdIgnored;
    procedure TestErrorResponseWarnsAndKeepsSettings;
    procedure TestFolderAddedTriggersRequestWithNewFolder;
    procedure TestDiagnosticRefreshStillSentAndItsResponseIgnored;
    procedure TestNoRequestForClientWithoutPull;
  end;

implementation

function FrameMsg(const ABody: string): string;
begin
  Result := 'Content-Length: ' + IntToStr(Length(ABody)) + #13#10#13#10 + ABody;
end;

function ReadAllFrames(const AData: string): TStringList;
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

{ TFakeClient }

constructor TFakeClient.Create(APull: Boolean; const AFoldersJson: string);
var
  Caps, Init: string;
begin
  inherited Create();
  FChangeCount := 0;
  FLastProfiles := '';
  FLastCompiler := '';
  FNextClientId := 100;
  FIn := TMemoryInputStream.Create('');
  FOut := TMemoryOutputStream.Create();
  FServer := TLspServer.Create(FIn, FOut, nil);
  FServer.OnConfigurationChanged := procedure(ASettings: TConfigSettings)
  begin
    RecordChange(ASettings);
  end;

  if APull then
    Caps := '{"workspace":{"configuration":true}}'
  else
    Caps := '{}';
  Init := '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"workspaceFolders":' +
    AFoldersJson + ',"capabilities":' + Caps + '}}';
  Send(Init);
end;

destructor TFakeClient.Destroy;
begin
  FServer.Free();
  FOut.Free();
  FIn.Free();
  inherited Destroy();
end;

procedure TFakeClient.RecordChange(ASettings: TConfigSettings);
var
  I: Int;
  Joined: string;
  Key: string;
  Profiles: TStringList;
  Keys: TList<string>;
begin
  Inc(FChangeCount);
  FLastCompiler := ASettings.ToolchainCompiler;
  Joined := '';
  for I := 0 to ASettings.GlobalProfiles.Count - 1 do
    Joined := Joined + ASettings.GlobalProfiles.Get(I) + ',';
  Keys := ASettings.FolderProfiles.Keys();
  try
    for I := 0 to Keys.Count - 1 do
    begin
      Key := Keys.Get(I);
      Profiles := nil;
      if ASettings.FolderProfiles.TryGetValue(Key, Profiles) then
        Joined := Joined + Key + '=' + Profiles.Get(0) + ';';
    end;
  finally
    Keys.Free();
  end;
  FLastProfiles := Joined;
end;

procedure TFakeClient.Send(const ABody: string);
begin
  FServer.ProcessSingleMessage(ABody);
end;

procedure TFakeClient.SendInitialized;
begin
  Send('{"jsonrpc":"2.0","method":"initialized","params":{}}');
end;

function TFakeClient.CountMethod(const AMethod: string): Int;
var
  Id: Int64;
  Params: string;
begin
  Result := 0;
  while FindOutbound(AMethod, Result, Id, Params) do
    Inc(Result);
end;

function TFakeClient.FindOutbound(const AMethod: string; ANth: Int; out AId: Int64; out AParams: string): Boolean;
var
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  I, Seen: Int;
begin
  Result := False;
  AId := 0;
  AParams := '';
  Seen := 0;
  Frames := ReadAllFrames(FOut.ToString());
  try
    for I := 0 to Frames.Count - 1 do
    begin
      if not ParseJsonRpcMessage(Frames.Get(I), Msg, ErrCode, ErrMsg) then
        Continue;
      if (Msg.Method = AMethod) and
         ((Msg.Kind = jrkRequest) or (Msg.Kind = jrkNotification)) then
      begin
        if Seen = ANth then
        begin
          if Msg.Id.Kind = jikInt then
            AId := Msg.Id.IntValue;
          if Msg.Params <> nil then
            AParams := Msg.Params.AsJSON();
          Result := True;
        end;
        Inc(Seen);
      end;
      if Msg.Params <> nil then
        Msg.Params.Free();
      if Msg.Result <> nil then
        Msg.Result.Free();
      if Msg.ErrorData <> nil then
        Msg.ErrorData.Free();
      if Result then
        Break;
    end;
  finally
    Frames.Free();
  end;
end;

function TFakeClient.LastRequestId(const AMethod: string): Int64;
var
  N: Int;
  Id: Int64;
  Params: string;
begin
  Result := -1;
  N := CountMethod(AMethod);
  if N = 0 then
    Exit;
  if FindOutbound(AMethod, N - 1, Id, Params) then
    Result := Id;
end;

function TFakeClient.LastLogMessage: string;
var
  N: Int;
  Id: Int64;
  Params: string;
begin
  Result := '';
  N := CountMethod('window/logMessage');
  if N = 0 then
    Exit;
  if FindOutbound('window/logMessage', N - 1, Id, Params) then
    Result := Params;
end;

procedure TFakeClient.Reply(AId: Int64; const AResultJson: string);
begin
  Send('{"jsonrpc":"2.0","id":' + IntToStr(AId) + ',"result":' + AResultJson + '}');
end;

procedure TFakeClient.ReplyError(AId: Int64);
begin
  Send('{"jsonrpc":"2.0","id":' + IntToStr(AId) +
    ',"error":{"code":-32603,"message":"client says no"}}');
end;

procedure TFakeClient.DidChangeConfiguration(const ASettingsJson: string);
begin
  Send('{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{"settings":' +
    ASettingsJson + '}}');
end;

{ TTestServerConfig }

const
  OneFolder = '[{"uri":"file:///ws/a","name":"a"}]';
  SettingsDebug = '[{"pasbuildPath":"/opt/pb","compilerPath":"/opt/blaise"},{"profiles":["debug"]}]';
  SettingsRelease = '[{"pasbuildPath":"/opt/pb","compilerPath":"/opt/blaise"},{"profiles":["release"]}]';

procedure TTestServerConfig.TestPullCapabilityParsed;
var
  Pull, NoPull: TFakeClient;
begin
  Pull := TFakeClient.Create(True, OneFolder);
  NoPull := TFakeClient.Create(False, OneFolder);
  try
    AssertTrue('pull advertised', Pull.Server.ClientCaps.SupportsConfigurationPull);
    AssertFalse('pull not advertised', NoPull.Server.ClientCaps.SupportsConfigurationPull);
  finally
    NoPull.Free();
    Pull.Free();
  end;
end;

procedure TTestServerConfig.TestOneRequestAfterInitializedWithItems;
var
  C: TFakeClient;
  Id: Int64;
  Params: string;
begin
  C := TFakeClient.Create(True, OneFolder);
  try
    AssertEquals('no request before initialized', Int64(0),
      Int64(C.CountMethod('workspace/configuration')));
    C.SendInitialized();
    AssertEquals('exactly one request after initialized', Int64(1),
      Int64(C.CountMethod('workspace/configuration')));
    AssertTrue('request found', C.FindOutbound('workspace/configuration', 0, Id, Params));
    AssertEquals('S-D2 items',
      '{"items":[{"section":"blaise.toolchain"},' +
      '{"scopeUri":"file:///ws/a","section":"blaise.project"}]}', Params);
  finally
    C.Free();
  end;
end;

procedure TTestServerConfig.TestReplyInvokesHookOnce;
var
  C: TFakeClient;
begin
  C := TFakeClient.Create(True, OneFolder);
  try
    C.SendInitialized();
    C.Reply(C.LastRequestId('workspace/configuration'), SettingsDebug);
    AssertEquals('hook invoked once', Int64(1), Int64(C.ChangeCount));
    AssertEquals('compiler passed', '/opt/blaise', C.LastCompiler);
    AssertEquals('folder profile passed', 'file:///ws/a=debug;', C.LastProfiles);
  finally
    C.Free();
  end;
end;

procedure TTestServerConfig.TestIdenticalReplyDoesNotInvokeHook;
var
  C: TFakeClient;
begin
  C := TFakeClient.Create(True, OneFolder);
  try
    C.SendInitialized();
    C.Reply(C.LastRequestId('workspace/configuration'), SettingsDebug);
    C.Send('{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{"settings":null}}');
    AssertEquals('second request sent', Int64(2), Int64(C.CountMethod('workspace/configuration')));
    C.Reply(C.LastRequestId('workspace/configuration'), SettingsDebug);
    AssertEquals('identical settings do not invoke hook again', Int64(1), Int64(C.ChangeCount));
  finally
    C.Free();
  end;
end;

procedure TTestServerConfig.TestChangedReplyInvokesHookAgain;
var
  C: TFakeClient;
begin
  C := TFakeClient.Create(True, OneFolder);
  try
    C.SendInitialized();
    C.Reply(C.LastRequestId('workspace/configuration'), SettingsDebug);
    C.Send('{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{}}');
    C.Reply(C.LastRequestId('workspace/configuration'), SettingsRelease);
    AssertEquals('changed settings invoke hook', Int64(2), Int64(C.ChangeCount));
    AssertEquals('new profile', 'file:///ws/a=release;', C.LastProfiles);
  finally
    C.Free();
  end;
end;

procedure TTestServerConfig.TestWrongLengthReplyKeepsSettingsAndWarns;
var
  C: TFakeClient;
begin
  C := TFakeClient.Create(True, OneFolder);
  try
    C.SendInitialized();
    C.Reply(C.LastRequestId('workspace/configuration'), SettingsDebug);
    C.Send('{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{}}');
    C.Reply(C.LastRequestId('workspace/configuration'), '[{"pasbuildPath":"/x"}]');
    AssertEquals('hook not invoked for a bad reply', Int64(1), Int64(C.ChangeCount));
    AssertEquals('previous settings kept', 'file:///ws/a=debug;', C.LastProfiles);
    AssertEquals('one warning logged', Int64(1), Int64(C.CountMethod('window/logMessage')));
    AssertTrue('warning type 2 naming the reason',
      Pos('"type":2', C.LastLogMessage()) >= 0);
    AssertTrue('reason mentions entries', Pos('entries', C.LastLogMessage()) >= 0);
    { The same settings sent again afterwards are still recognised as unchanged. }
    C.Send('{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{}}');
    C.Reply(C.LastRequestId('workspace/configuration'), SettingsDebug);
    AssertEquals('still unchanged after a failure', Int64(1), Int64(C.ChangeCount));
  finally
    C.Free();
  end;
end;

procedure TTestServerConfig.TestTwoQuickChangesOneInFlightThenOneMore;
var
  C: TFakeClient;
begin
  C := TFakeClient.Create(True, OneFolder);
  try
    C.SendInitialized();
    { The initial request is still unanswered. }
    C.Send('{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{}}');
    C.Send('{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{}}');
    AssertEquals('never two in flight', Int64(1), Int64(C.CountMethod('workspace/configuration')));
    C.Reply(C.LastRequestId('workspace/configuration'), SettingsDebug);
    AssertEquals('exactly one more after the reply', Int64(2),
      Int64(C.CountMethod('workspace/configuration')));
    C.Reply(C.LastRequestId('workspace/configuration'), SettingsDebug);
    AssertEquals('no further request', Int64(2), Int64(C.CountMethod('workspace/configuration')));
    AssertEquals('hook once for identical replies', Int64(1), Int64(C.ChangeCount));
  finally
    C.Free();
  end;
end;

procedure TTestServerConfig.TestPushPayloadInvokesHook;
var
  C: TFakeClient;
begin
  C := TFakeClient.Create(False, OneFolder);
  try
    C.SendInitialized();
    C.DidChangeConfiguration('{"blaise":{"toolchain":{"compilerPath":"/opt/blaise"},"project":{"profiles":["debug"]}}}');
    AssertEquals('hook invoked from push', Int64(1), Int64(C.ChangeCount));
    AssertEquals('compiler from push', '/opt/blaise', C.LastCompiler);
    AssertEquals('global profiles from push', 'debug,', C.LastProfiles);
    AssertEquals('push client never receives a request', Int64(0),
      Int64(C.CountMethod('workspace/configuration')));
  finally
    C.Free();
  end;
end;

procedure TTestServerConfig.TestPushIdenticalPayloadInvokesHookOnce;
var
  C: TFakeClient;
begin
  C := TFakeClient.Create(False, OneFolder);
  try
    C.SendInitialized();
    C.DidChangeConfiguration('{"blaise":{"project":{"profiles":["debug"]}}}');
    C.DidChangeConfiguration('{"blaise":{"project":{"profiles":["debug"]}}}');
    AssertEquals('identical push invokes hook once', Int64(1), Int64(C.ChangeCount));
    C.DidChangeConfiguration('{"blaise":{"project":{"profiles":["release"]}}}');
    AssertEquals('changed push invokes hook again', Int64(2), Int64(C.ChangeCount));
  finally
    C.Free();
  end;
end;

procedure TTestServerConfig.TestPullClientIgnoresPushPayload;
var
  C: TFakeClient;
begin
  C := TFakeClient.Create(True, OneFolder);
  try
    C.SendInitialized();
    C.Reply(C.LastRequestId('workspace/configuration'), SettingsDebug);
    C.DidChangeConfiguration('{"blaise":{"project":{"profiles":["ignored"]}}}');
    AssertEquals('payload not used, hook not invoked', Int64(1), Int64(C.ChangeCount));
    AssertEquals('a new request was made instead', Int64(2),
      Int64(C.CountMethod('workspace/configuration')));
  finally
    C.Free();
  end;
end;

procedure TTestServerConfig.TestUnknownResponseIdIgnored;
var
  C: TFakeClient;
begin
  C := TFakeClient.Create(True, OneFolder);
  try
    C.SendInitialized();
    C.Reply(9999, SettingsDebug);
    AssertEquals('unknown id: no hook', Int64(0), Int64(C.ChangeCount));
    AssertEquals('unknown id: no log', Int64(0), Int64(C.CountMethod('window/logMessage')));
    C.Send('{"jsonrpc":"2.0","id":"abc","result":null}');
    AssertEquals('string id: no hook', Int64(0), Int64(C.ChangeCount));
    { The real request is still pending and is answered normally. }
    C.Reply(C.LastRequestId('workspace/configuration'), SettingsDebug);
    AssertEquals('real reply still works', Int64(1), Int64(C.ChangeCount));
    { A repeated reply for the same id is dropped. }
    C.Reply(1, SettingsRelease);
    AssertEquals('a second reply with the same id is dropped', Int64(1), Int64(C.ChangeCount));
  finally
    C.Free();
  end;
end;

procedure TTestServerConfig.TestErrorResponseWarnsAndKeepsSettings;
var
  C: TFakeClient;
begin
  C := TFakeClient.Create(True, OneFolder);
  try
    C.SendInitialized();
    C.Reply(C.LastRequestId('workspace/configuration'), SettingsDebug);
    C.Send('{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{}}');
    C.ReplyError(C.LastRequestId('workspace/configuration'));
    AssertEquals('hook not invoked on error', Int64(1), Int64(C.ChangeCount));
    AssertEquals('previous settings kept', 'file:///ws/a=debug;', C.LastProfiles);
    AssertTrue('warning names the client error',
      Pos('client says no', C.LastLogMessage()) >= 0);
    { The in-flight slot was released: another change sends another request. }
    C.Send('{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{}}');
    AssertEquals('request possible after an error', Int64(3),
      Int64(C.CountMethod('workspace/configuration')));
  finally
    C.Free();
  end;
end;

procedure TTestServerConfig.TestFolderAddedTriggersRequestWithNewFolder;
var
  C: TFakeClient;
  Id: Int64;
  Params: string;
begin
  C := TFakeClient.Create(True, OneFolder);
  try
    C.SendInitialized();
    C.Reply(C.LastRequestId('workspace/configuration'), SettingsDebug);
    C.Send('{"jsonrpc":"2.0","method":"workspace/didChangeWorkspaceFolders","params":{"event":' +
      '{"added":[{"uri":"file:///ws/b","name":"b"}],"removed":[]}}}');
    AssertEquals('new request after folder change', Int64(2),
      Int64(C.CountMethod('workspace/configuration')));
    AssertTrue('second request found', C.FindOutbound('workspace/configuration', 1, Id, Params));
    AssertEquals('items include the new folder',
      '{"items":[{"section":"blaise.toolchain"},' +
      '{"scopeUri":"file:///ws/a","section":"blaise.project"},' +
      '{"scopeUri":"file:///ws/b","section":"blaise.project"}]}', Params);
    { The reply is parsed with the folder list captured at send time. }
    C.Reply(Id, '[{"pasbuildPath":"/opt/pb","compilerPath":"/opt/blaise"},' +
      '{"profiles":["debug"]},{"profiles":["release"]}]');
    AssertEquals('hook invoked for the new folder set', Int64(2), Int64(C.ChangeCount));
  finally
    C.Free();
  end;
end;

procedure TTestServerConfig.TestDiagnosticRefreshStillSentAndItsResponseIgnored;
var
  C: TFakeClient;
  Id: Int64;
begin
  C := TFakeClient.Create(True, OneFolder);
  try
    C.SendInitialized();
    C.Server.RequestDiagnosticRefresh();
    AssertEquals('refresh request sent', Int64(1), Int64(C.CountMethod('workspace/diagnostic/refresh')));
    Id := C.LastRequestId('workspace/diagnostic/refresh');
    AssertTrue('refresh id differs from the configuration id',
      Id <> C.LastRequestId('workspace/configuration'));
    C.Reply(Id, 'null');
    AssertEquals('refresh response causes no hook', Int64(0), Int64(C.ChangeCount));
    AssertEquals('refresh response causes no log', Int64(0), Int64(C.CountMethod('window/logMessage')));
    { It does not release the in-flight configuration request. }
    C.Send('{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{}}');
    AssertEquals('configuration request still in flight', Int64(1),
      Int64(C.CountMethod('workspace/configuration')));
  finally
    C.Free();
  end;
end;

procedure TTestServerConfig.TestNoRequestForClientWithoutPull;
var
  C: TFakeClient;
begin
  C := TFakeClient.Create(False, OneFolder);
  try
    C.SendInitialized();
    C.Send('{"jsonrpc":"2.0","method":"workspace/didChangeWorkspaceFolders","params":{"event":' +
      '{"added":[{"uri":"file:///ws/b","name":"b"}],"removed":[]}}}');
    AssertEquals('no workspace/configuration request', Int64(0),
      Int64(C.CountMethod('workspace/configuration')));
  finally
    C.Free();
  end;
end;

initialization
  RegisterTest(TTestServerConfig);

end.
