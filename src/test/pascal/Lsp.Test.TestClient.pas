{
  blaise-lsp - Language Server for Blaise (Object Pascal)
  T3 self-tests for Lsp.TestClient: fragmented and coalesced frames,
  typed ID matching with order-sensitive notifications, server-initiated
  requests with client replies, bounded timeouts, slow providers, stderr
  and exit separation, and the transcript harness in-process and over
  pipes. Pipe echo tests need POSIX cat and are ignored on Windows.
}
unit Lsp.Test.TestClient;

interface

uses
  SysUtils, Classes, Streams, StrUtils, Generics.Collections,
  blaise.testing,
  Json.Types, Lsp.Types, Lsp.Transport, Lsp.Server, Lsp.TestClient;

type
  { Minimal provider probe linked only into the transcript test: answers
    hover and publishes one diagnostic per opened document. }
  TProbeHandler = class(ILspRequestHandler)
  public
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
  end;

  TTestLspTestClient = class(TTestCase)
  published
    procedure TestFragmentedAndCoalescedFrames;
    procedure TestTypedIdMatchingAndNotificationOrder;
    procedure TestServerInitiatedRequestAndClientReply;
    procedure TestBoundedTimeouts;
    procedure TestSlowProviderWaitPoint;
    procedure TestStderrAndExitRecordedSeparately;
    procedure TestTranscriptInProcess;
    procedure TestTranscriptOverPipes;
    procedure TestRealExecutableLifecycle;
  end;

implementation

function OnWindows: Boolean;
begin
  Result := DirectorySeparator = '\';
end;

{ S with each CR LF made LF, as a Windows child ends its lines. }
function LF(const S: string): string;
begin
  Result := ReplaceAll(S, #13#10, #10);
end;

function TryReadFile(const APath: string; out AText: string): Boolean;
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

{ Transcript fixture body, or '' when no candidate path reads. The
  TestRunner may run with the project root or target/ as CWD;
  LSP_TEST_RESOURCES overrides both elsewhere. }
function T3Fixture(const AName: string): string;
var
  Env: string;
begin
  Env := GetEnvironmentVariable('LSP_TEST_RESOURCES');
  if (Env <> '') and TryReadFile(Env + '/' + AName, Result) then
    Exit;
  if TryReadFile('src/test/resources/T3/' + AName, Result) then
    Exit;
  if TryReadFile('../src/test/resources/T3/' + AName, Result) then
    Exit;
  if TryReadFile('test-resources/T3/' + AName, Result) then
    Exit;
  if TryReadFile('../test-resources/T3/' + AName, Result) then
    Exit;
  Result := '';
end;

{ Re-parse helpers for deep assertions on one raw body. }

function BodyResultIsNull(const ABody: string): Boolean;
var
  Msg: TJsonRpcMessage;
  C: Int32;
  E: string;
begin
  Result := False;
  if not ParseJsonRpcMessage(ABody, Msg, C, E) then
    Exit;
  try
    Result := (Msg.Kind = jrkResponse) and (Msg.Result <> nil) and Msg.Result.IsNull();
  finally
    if Msg.Params <> nil then
      Msg.Params.Free();
    if Msg.Result <> nil then
      Msg.Result.Free();
    if Msg.ErrorData <> nil then
      Msg.ErrorData.Free();
  end;
end;

function BodyResultPath(const ABody, APath: string): string;
var
  Msg: TJsonRpcMessage;
  C: Int32;
  E: string;
  Node: TJSONData;
begin
  Result := '';
  if not ParseJsonRpcMessage(ABody, Msg, C, E) then
    Exit;
  try
    if Msg.Result = nil then
      Exit;
    Node := Msg.Result.FindPath(APath);
    if Node = nil then
      Exit;
    Result := Node.AsString;
  finally
    if Msg.Params <> nil then
      Msg.Params.Free();
    if Msg.Result <> nil then
      Msg.Result.Free();
    if Msg.ErrorData <> nil then
      Msg.ErrorData.Free();
  end;
end;

function BodyErrorCode(const ABody: string): Int64;
var
  Msg: TJsonRpcMessage;
  C: Int32;
  E: string;
begin
  Result := 0;
  if not ParseJsonRpcMessage(ABody, Msg, C, E) then
    Exit;
  try
    if Msg.Kind = jrkErrorResponse then
      Result := Msg.ErrorCode;
  finally
    if Msg.Params <> nil then
      Msg.Params.Free();
    if Msg.Result <> nil then
      Msg.Result.Free();
    if Msg.ErrorData <> nil then
      Msg.ErrorData.Free();
  end;
end;

function NewCatClient: TLspTestClient;
begin
  Result := TLspTestClient.Create('cat');
end;

function ShellClient(const APosix, AWindows: string): TLspTestClient;
begin
  if OnWindows() then
  begin
    Result := TLspTestClient.Create(GetEnvironmentVariable('ComSpec'));
    Result.Args.Add('/d');
    Result.Args.Add('/c');
    Result.Args.Add(AWindows);
  end
  else
  begin
    Result := TLspTestClient.Create('/bin/sh');
    Result.Args.Add('-c');
    Result.Args.Add(APosix);
  end;
end;

{ TProbeHandler }

procedure TProbeHandler.PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
begin
  ACapsObj.Add('hoverProvider', True);
end;

function TProbeHandler.HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
var
  Obj: TJSONObject;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  if AMethod = 'textDocument/hover' then
  begin
    Obj := TJSONObject.Create();
    Obj.Add('contents', 'probe hover');
    AResult := Obj;
    Exit(True);
  end;
  Result := False;
end;

procedure TProbeHandler.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
var
  Srv: TLspServer;
  Diags: array of TLspDiagnostic;
begin
  if AServer is TLspServer then
  begin
    Srv := TLspServer(AServer);
    SetLength(Diags, 1);
    Diags[0].FileId := AFileId;
    Diags[0].Span := MakeByteSpan(0, 4);
    Diags[0].Severity := LSP_DIAG_INFORMATION;
    Diags[0].Code := 'T3';
    Diags[0].Source := 'probe';
    Diags[0].Message := 'probe diag';
    SetLength(Diags[0].Related, 0);
    Srv.PublishDiagnostics('file:///demo.pas', 1, True, Diags);
  end;
end;

procedure TProbeHandler.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
  { no-op }
end;

procedure TProbeHandler.OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
begin
  { no-op }
end;

{ TTestLspTestClient }

procedure TTestLspTestClient.TestFragmentedAndCoalescedFrames;
var
  C: TLspTestClient;
  Body1, Body2, Body3: string;
begin
  if OnWindows() then
    Ignore('byte-transparent echo needs POSIX cat');
  C := NewCatClient();
  try
    C.Start();
    { Multibyte body: the emoji is 4 UTF-8 bytes; lengths are byte counts. }
    Body1 := '{"jsonrpc":"2.0","id":1,"method":"echo","params":{"text":"😀"}}';
    Body2 := '{"jsonrpc":"2.0","id":2,"method":"echo","params":{}}';
    Body3 := '{"jsonrpc":"2.0","id":3,"method":"ping","params":null}';
    AssertTrue('1-byte fragments written', C.SendFragmented(Body1, 1) > 0);
    AssertTrue('coalesced write', C.SendBytes(TranscriptFrameOf(Body2) + TranscriptFrameOf(Body3)));
    C.CloseStdin();
    AssertEquals('3 frames decoded', Int64(3), Int64(C.Drain(5000)));
    AssertEquals('fragmented body byte-exact', Body1, C.ReceivedMessage(0).Raw);
    AssertEquals('coalesced body 2 in order', Body2, C.ReceivedMessage(1).Raw);
    AssertEquals('coalesced body 3 in order', Body3, C.ReceivedMessage(2).Raw);
    AssertFalse('no framing error', C.FramingError);
    AssertEquals('clean exit', Int64(0), Int64(C.WaitForExit()));
  finally
    C.Free();
  end;
end;

procedure TTestLspTestClient.TestTypedIdMatchingAndNotificationOrder;
var
  C: TLspTestClient;
  All: string;
  Bad: TLspReceivedMessage;
begin
  if OnWindows() then
    Ignore('byte-transparent echo needs POSIX cat');
  C := NewCatClient();
  try
    C.Start();
    All :=
      TranscriptFrameOf('{"jsonrpc":"2.0","id":42,"result":{"ok":true}}') +
      TranscriptFrameOf('{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///a.pas","diagnostics":[]}}') +
      TranscriptFrameOf('{"jsonrpc":"2.0","id":"req-abc","result":null}') +
      TranscriptFrameOf('{"jsonrpc":"2.0","id":7,"error":{"code":-32601,"message":"Method not found"}}') +
      TranscriptFrameOf('{oops, not json') +
      TranscriptFrameOf('{"jsonrpc":"2.0","method":"window/logMessage","params":{"message":"hi"}}') +
      TranscriptFrameOf('{"jsonrpc":"2.0","id":"42","result":"string forty-two"}');
    AssertTrue('all frames written at once', C.SendBytes(All));
    C.CloseStdin();
    AssertEquals('7 frames decoded', Int64(7), Int64(C.Drain(5000)));
    { Responses match by typed ID regardless of position. }
    AssertEquals('int 42 at 0', Int64(0), Int64(C.FindResponse(MakeIntId(42))));
    AssertEquals('string req-abc at 2', Int64(2), Int64(C.FindResponse(MakeStringId('req-abc'))));
    AssertEquals('int 7 error at 3', Int64(3), Int64(C.FindResponse(MakeIntId(7))));
    AssertEquals('string 42 at 6', Int64(6), Int64(C.FindResponse(MakeStringId('42'))));
    AssertTrue('int 42 and string 42 differ',
      C.FindResponse(MakeIntId(42)) <> C.FindResponse(MakeStringId('42')));
    AssertEquals('missing id is -1', Int64(-1), Int64(C.FindResponse(MakeIntId(999))));
    { Malformed bodies are flagged but do not wedge the stream. }
    Bad := C.ReceivedMessage(4);
    AssertFalse('malformed body ParseOk', Bad.ParseOk);
    AssertEquals('malformed code -32700', Int64(LSP_ERR_PARSE_ERROR), Int64(Bad.ErrCode));
    { Notifications keep arrival order. }
    AssertEquals('2 notifications', Int64(2), Int64(C.NotificationCount()));
    AssertEquals('first notification', 'textDocument/publishDiagnostics', C.NotificationAt(0).Method);
    AssertEquals('second notification', 'window/logMessage', C.NotificationAt(1).Method);
    AssertEquals('one diagnostics notification', Int64(1),
      Int64(C.CountNotifications('textDocument/publishDiagnostics')));
    AssertFalse('no framing error', C.FramingError);
    AssertEquals('clean exit', Int64(0), Int64(C.WaitForExit()));
  finally
    C.Free();
  end;
end;

procedure TTestLspTestClient.TestServerInitiatedRequestAndClientReply;
var
  C: TLspTestClient;
  Req, Raw: string;
  M: TLspReceivedMessage;
begin
  if OnWindows() then
    Ignore('byte-transparent echo needs POSIX cat');
  Req := T3Fixture('server-ping-request.json');
  AssertTrue('server-ping fixture loads', Req <> '');

  { Phase A: an incoming server request is received and classified. }
  C := NewCatClient();
  try
    C.Start();
    AssertTrue('request bytes sent', C.SendFrame(Req));
    C.CloseStdin();
    AssertEquals('1 frame decoded', Int64(1), Int64(C.Drain(5000)));
    M := C.ReceivedMessage(0);
    AssertTrue('request parsed', M.ParseOk);
    AssertEquals('request kind', Int64(Ord(jrkRequest)), Int64(Ord(M.Kind)));
    AssertEquals('request id kind string', Int64(Ord(jikString)), Int64(Ord(M.Id.Kind)));
    AssertEquals('request id srv-1', 'srv-1', M.Id.StrValue);
    AssertEquals('request method', 'test/serverPing', M.Method);
    AssertEquals('clean exit', Int64(0), Int64(C.WaitForExit()));
  finally
    C.Free();
  end;

  { Phase B: replies to that request travel back over the pipes. }
  C := NewCatClient();
  try
    C.Start();
    C.ReplyNull(MakeStringId('srv-1'));
    C.ReplyError(MakeIntId(99), LSP_ERR_METHOD_NOT_FOUND, 'Method not found');
    C.ReplyJson(MakeIntId(7), '{"greeting":"hello"}');
    C.CloseStdin();
    AssertEquals('3 replies decoded', Int64(3), Int64(C.Drain(5000)));
    Raw := C.ReceivedMessage(C.FindResponse(MakeStringId('srv-1'))).Raw;
    AssertTrue('null reply for srv-1', BodyResultIsNull(Raw));
    AssertEquals('error reply code -32601', Int64(LSP_ERR_METHOD_NOT_FOUND),
      BodyErrorCode(C.ReceivedMessage(C.FindResponse(MakeIntId(99))).Raw));
    AssertEquals('json reply value', 'hello',
      BodyResultPath(C.ReceivedMessage(C.FindResponse(MakeIntId(7))).Raw, 'greeting'));
    AssertEquals('clean exit', Int64(0), Int64(C.WaitForExit()));
  finally
    C.Free();
  end;
end;

procedure TTestLspTestClient.TestBoundedTimeouts;
var
  C: TLspTestClient;
begin
  { sleep 30 (POSIX) / waitfor (Windows): a child with no output. }
  if OnWindows() then
  begin
    C := TLspTestClient.Create('waitfor');
    C.Args.Add('/t');
    C.Args.Add('30');
    C.Args.Add('BlaiseLspT3Timeout');
  end
  else
    C := ShellClient('sleep 30', '');
  try
    C.Start();
    AssertEquals('missing response times out', Int64(-1),
      Int64(C.WaitForResponse(MakeIntId(999), 200)));
    AssertFalse('missing notification times out',
      C.WaitForNotificationCount('never/sent', 1, 200));
    AssertEquals('nothing received', Int64(0), Int64(C.ReceivedCount()));
    AssertFalse('no framing error', C.FramingError);
    AssertTrue('child still running after timeouts', C.Running());
  finally
    C.Terminate();
    C.WaitForExit();
    C.Free();
  end;
end;

procedure TTestLspTestClient.TestSlowProviderWaitPoint;
var
  C: TLspTestClient;
  RespBody, Frame: string;
  Idx: Int;
begin
  if OnWindows() then
    Ignore('slow provider uses POSIX sleep/printf');
  RespBody := '{"jsonrpc":"2.0","id":77,"result":{"slow":true}}';
  Frame := TranscriptFrameOf(RespBody);
  { Single-quote the frame: its JSON uses double quotes only. }
  C := ShellClient('sleep 2; printf ' + #39 + '%s' + #39 + ' ' + #39 + Frame + #39, '');
  try
    C.Start();
    { No input: the provider answers late but inside the deadline. }
    Idx := C.WaitForResponse(MakeIntId(77), 10000);
    AssertTrue('slow response arrives', Idx >= 0);
    AssertEquals('slow body exact', RespBody, C.ReceivedMessage(Idx).Raw);
    AssertEquals('no stderr', '', C.StderrText);
    AssertEquals('clean exit', Int64(0), Int64(C.WaitForExit()));
  finally
    C.Free();
  end;
end;

procedure TTestLspTestClient.TestStderrAndExitRecordedSeparately;
var
  C: TLspTestClient;
  WantOut, WantErr: string;
begin
  { POSIX printf emits no line end; Windows echo emits CRLF. }
  if OnWindows() then
  begin
    WantOut := 'out' + #10;
    WantErr := 'err' + #10;
  end
  else
  begin
    WantOut := 'out';
    WantErr := 'err';
  end;
  C := ShellClient('printf out; printf err 1>&2; exit 3',
    'echo out& 1>&2 echo err& exit 3');
  try
    C.Start();
    C.CloseStdin();
    C.Drain(5000);
    AssertEquals('stdout kept', WantOut, LF(C.StdoutPending));
    AssertEquals('stderr separate', WantErr, LF(C.StderrText));
    AssertEquals('no frames', Int64(0), Int64(C.ReceivedCount()));
    AssertFalse('no framing error', C.FramingError);
    AssertEquals('exit code 3', Int64(3), Int64(C.WaitForExit()));
    AssertEquals('exit code property', Int64(3), Int64(C.ExitCode));
  finally
    C.Free();
  end;
end;

procedure TTestLspTestClient.TestTranscriptInProcess;
var
  Tx: TTestTranscript;
  Received: TList<TLspReceivedMessage>;
  Handler: TProbeHandler;
  HandlerIntf: ILspRequestHandler;
  Methods: TStringList;
  Body: string;
  I: Int;
begin
  Body := T3Fixture('initialize-request.json');
  AssertTrue('initialize fixture loads', Body <> '');
  Tx := TTestTranscript.Create();
  Received := TList<TLspReceivedMessage>.Create();
  Handler := TProbeHandler.Create();
  HandlerIntf := Handler;
  try
    Tx.Add(Body);
    Tx.Add(T3Fixture('didopen-demo.json'));
    Tx.Add(T3Fixture('hover-request.json'));
    Tx.Add(T3Fixture('shutdown-request.json'));
    Tx.Add(T3Fixture('exit-notif.json'));
    AssertTrue('transcript sends non-empty', Tx.SendCount() = 5);
    AssertTrue('transcript runs', Tx.RunInProcess(HandlerIntf, Received));
    { init response, probe diagnostic notification, hover response,
      shutdown null; exit ends the session with no output. }
    AssertEquals('4 outputs', Int64(4), Int64(Received.Count));
    AssertEquals('init response first', Int64(0),
      Int64(TranscriptFindResponse(Received, MakeIntId(1))));
    AssertEquals('hover response third', Int64(2),
      Int64(TranscriptFindResponse(Received, MakeIntId(2))));
    AssertEquals('shutdown response fourth', Int64(3),
      Int64(TranscriptFindResponse(Received, MakeIntId(3))));
    AssertTrue('diagnostic notification ordered',
      TranscriptContainsOrdered(Received, ['textDocument/publishDiagnostics']));
    AssertFalse('absent notification not contained',
      TranscriptContainsOrdered(Received, ['window/logMessage']));
    Methods := TranscriptNotificationMethods(Received);
    try
      AssertEquals('one notification', Int64(1), Int64(Methods.Count));
      AssertEquals('notification method', 'textDocument/publishDiagnostics', Methods[0]);
    finally
      Methods.Free();
    end;
    AssertEquals('utf-16 default', 'utf-16',
      BodyResultPath(Received[0].Raw, 'capabilities.positionEncoding'));
    AssertEquals('probe hover answer', 'probe hover',
      BodyResultPath(Received[2].Raw, 'contents'));
    AssertTrue('shutdown null', BodyResultIsNull(Received[3].Raw));
  finally
    HandlerIntf := nil;
    Handler.Free();
    for I := 0 to Received.Count - 1 do
      Received[I].Free();
    Received.Free();
    Tx.Free();
  end;
end;

procedure TTestLspTestClient.TestTranscriptOverPipes;
var
  Tx: TTestTranscript;
  Received: TList<TLspReceivedMessage>;
  C: TLspTestClient;
  Methods: TStringList;
  I: Int;
begin
  if OnWindows() then
    Ignore('byte-transparent echo needs POSIX cat');
  Tx := TTestTranscript.Create();
  Received := TList<TLspReceivedMessage>.Create();
  C := NewCatClient();
  try
    Tx.Add(T3Fixture('initialize-request.json'));
    Tx.Add(T3Fixture('initialized.json'));
    Tx.Add(T3Fixture('shutdown-request.json'));
    Tx.Add(T3Fixture('exit-notif.json'));
    Tx.ChunkSize := 2;
    C.Start();
    AssertTrue('transcript runs over pipes', Tx.RunOver(C, Received, 5000));
    AssertEquals('4 outputs', Int64(4), Int64(Received.Count));
    { Echoes arrive as sent: requests stay requests, in order. }
    AssertEquals('initialize first', 'initialize', Received[0].Method);
    AssertEquals('initialized second', 'initialized', Received[1].Method);
    AssertEquals('shutdown third', 'shutdown', Received[2].Method);
    AssertEquals('exit fourth', 'exit', Received[3].Method);
    AssertTrue('echoed notifications in order',
      TranscriptContainsOrdered(Received, ['initialized', 'exit']));
    AssertFalse('reversed order is not a subsequence',
      TranscriptContainsOrdered(Received, ['exit', 'initialized']));
    AssertFalse('requests do not match as notifications',
      TranscriptContainsOrdered(Received, ['shutdown']));
    Methods := TranscriptNotificationMethods(Received);
    try
      AssertEquals('two notification echoes', Int64(2), Int64(Methods.Count));
      AssertEquals('first notification echo', 'initialized', Methods[0]);
      AssertEquals('second notification echo', 'exit', Methods[1]);
    finally
      Methods.Free();
    end;
    C.CloseStdin();
    AssertEquals('clean exit', Int64(0), Int64(C.WaitForExit()));
  finally
    for I := 0 to Received.Count - 1 do
      Received[I].Free();
    Received.Free();
    Tx.Free();
    C.Free();
  end;
end;

{ Absolute env path wins; otherwise look for the binary the test run
  just built, from either the project root or target/ CWD. }
function ServerExePath: string;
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
  Result := '';
end;

procedure TTestLspTestClient.TestRealExecutableLifecycle;
var
  C: TLspTestClient;
  Exe, Init, Shutdown: string;
  Idx: Int;
begin
  Exe := ServerExePath();
  if not FileExists(Exe) then
    Ignore('blaise-lsp executable not found at ' + Exe + ' (set BLAISE_LSP_EXE)');
  Init := T3Fixture('initialize-request.json');
  Shutdown := T3Fixture('shutdown-request.json');
  AssertTrue('fixtures load', (Init <> '') and (Shutdown <> ''));
  C := TLspTestClient.Create(Exe);
  try
    C.Args.Add('--stdio');
    C.Start();
    AssertTrue('initialize sent', C.SendFrame(Init));
    Idx := C.WaitForResponse(MakeIntId(1), 8000);
    AssertTrue('initialize answered', Idx >= 0);
    AssertEquals('server name', 'blaise-lsp',
      BodyResultPath(C.ReceivedMessage(Idx).Raw, 'serverInfo.name'));
    AssertTrue('initialized sent', C.SendFrame(T3Fixture('initialized.json')));
    AssertTrue('shutdown sent', C.SendFrame(Shutdown));
    Idx := C.WaitForResponse(MakeIntId(3), 8000);
    AssertTrue('shutdown answered', Idx >= 0);
    AssertTrue('shutdown null', BodyResultIsNull(C.ReceivedMessage(Idx).Raw));
    AssertTrue('exit sent', C.SendFrame(T3Fixture('exit-notif.json')));
    AssertEquals('exit status 0', Int64(0), Int64(C.WaitForExit()));
    AssertTrue('logs stay off stdout', Pos('Content-Length', C.StderrText) < 0);
  finally
    C.Free();
  end;
end;

initialization
  RegisterTest(TTestLspTestClient);

end.
