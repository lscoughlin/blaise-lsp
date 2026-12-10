{
  blaise-lsp - Language Server for Blaise (Object Pascal)
  T3 test client and transcript harness. Spawns the real executable with
  pipes, delivers raw byte fragments, decodes frames, matches responses
  by typed ID and records stderr and exit status separately. The
  transcript runner drives scripted sessions both in-process (against a
  TLspServer) and over pipes (against a TLspTestClient).
}
unit Lsp.TestClient;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections, IO.Process,
  Json.Types, Json.Parser, Lsp.Types, Lsp.Transport, Lsp.Server;

const
  { Poll step for wait loops. Bounded waits are expressed as a poll count
    (ATimeoutMs div PollStepMs) so no wall clock is needed. }
  LspClientPollStepMs = 25;
  { Consecutive quiet polls before Drain stops early. }
  LspClientQuietPolls = 4;
  { Largest header block accepted from a child before giving up. }
  LspClientMaxHeaderBytes = 65536;

type
  { One message decoded from the child's stdout: the raw body plus its
    classification. Params/Result/ErrorData are NOT retained (the test
    re-parses Raw for deep assertions), so there is no JSON ownership. }
  TLspReceivedMessage = class
  private
    FRaw: string;
    FParseOk: Boolean;
    FKind: TJsonRpcKind;
    FId: TJsonRpcId;
    FMethod: string;
    FErrCode: Int32;
    FErrMsg: string;
  public
    constructor Create(const ARaw: string);
    property Raw: string read FRaw;
    property ParseOk: Boolean read FParseOk;
    property Kind: TJsonRpcKind read FKind;
    property Id: TJsonRpcId read FId;
    property Method: string read FMethod;
    property ErrCode: Int32 read FErrCode;
    property ErrMsg: string read FErrMsg;
  end;

  { Process driver for LSP stdio sessions. Owns a TSubprocess, accumulates
    its stdout/stderr separately, extracts complete LSP frames from the
    stdout byte stream (tolerating fragmentation and coalescing) and
    indexes what arrived. Notifications keep arrival order; responses are
    matched by typed ID. }
  TLspTestClient = class
  private
    FProc: TSubprocess;
    FArgs: TList<string>;
    FWorkingDirectory: string;
    FMaxContentLength: Int64;
    FStarted: Boolean;
    FPipesOpen: Boolean;
    FStdoutBuf: string;
    FStderrBuf: string;
    FReceived: TList<TLspReceivedMessage>;
    FNotifications: TList<TLspReceivedMessage>;
    FFramingError: Boolean;
    FFramingDetail: string;
    function ExtractFrames: Int;
  public
    constructor Create(const AExecutable: string);
    destructor Destroy; override;
    procedure Start;
    function Started: Boolean;
    { Whole framed message. }
    function SendFrame(const ABody: string): Boolean;
    { Raw bytes (a fragment, several coalesced frames, anything). }
    function SendBytes(const AData: string): Boolean;
    { Frame split into AChunkSize-byte writes. Returns chunks written. }
    function SendFragmented(const ABody: string; AChunkSize: Int): Int;
    procedure CloseStdin;
    { One read with timeout; returns newly decoded frames (0 = none yet). }
    function Pump(ATimeoutMs: Int32): Int;
    { Drain until quiet, closed pipes or budget spent. Returns new frames. }
    function Drain(ATimeoutMs: Int32): Int;
    { Index into Received, or -1 after ATimeoutMs. }
    function WaitForResponse(const AId: TJsonRpcId; ATimeoutMs: Int32): Int;
    { True once AExpected notifications with AMethod arrived. }
    function WaitForNotificationCount(const AMethod: string; AExpected: Int; ATimeoutMs: Int32): Boolean;
    { Index of the first response with this typed ID, or -1. }
    function FindResponse(const AId: TJsonRpcId): Int;
    function CountNotifications(const AMethod: string): Int;
    function ReceivedCount: Int;
    function ReceivedMessage(AIndex: Int): TLspReceivedMessage;
    function NotificationCount: Int;
    function NotificationAt(AIndex: Int): TLspReceivedMessage;
    { Reply to a server-initiated request. }
    procedure ReplyNull(const AId: TJsonRpcId);
    procedure ReplyJson(const AId: TJsonRpcId; const AResultJson: string);
    procedure ReplyError(const AId: TJsonRpcId; ACode: Int32; const AMessage: string);
    function Running: Boolean;
    function GetExitCode: Int32;
    function WaitForExit: Int32;
    procedure Terminate;
    procedure Kill;
    property Args: TList<string> read FArgs;
    property WorkingDirectory: string read FWorkingDirectory write FWorkingDirectory;
    property MaxContentLength: Int64 read FMaxContentLength write FMaxContentLength;
    property PipesOpen: Boolean read FPipesOpen;
    property StderrText: string read FStderrBuf;
    property StdoutPending: string read FStdoutBuf;
    property FramingError: Boolean read FFramingError;
    property FramingDetail: string read FFramingDetail;
    property ExitCode: Int32 read GetExitCode;
  end;

  { Scripted session: ordered message bodies plus expectations evaluated
    by the test. ChunkSize 0 sends whole frames; > 0 fragments every
    send over pipes. In-process runs ignore ChunkSize (framing there is
    T1's concern) and stop sending once the server exits. }
  TTestTranscript = class
  private
    FSends: TList<string>;
    FChunkSize: Int;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Add(const ABody: string);
    procedure Clear;
    function SendCount: Int;
    function SendAt(AIndex: Int): string;
    { Feeds Sends to AServer and decodes its output frames. The caller
      owns the appended AReceived items. }
    function RunInProcess(AHandler: ILspRequestHandler; AReceived: TList<TLspReceivedMessage>): Boolean;
    { Sends, drains, then appends owned copies of what the client decoded
      (the client keeps its own). The caller owns AReceived items. }
    function RunOver(AClient: TLspTestClient; AReceived: TList<TLspReceivedMessage>; ATimeoutMs: Int32): Boolean;
    property ChunkSize: Int read FChunkSize write FChunkSize;
  end;

{ Transcript assertions over a received list. Responses match by typed ID
  regardless of position; notifications are order-sensitive. }
function TranscriptFindResponse(AReceived: TList<TLspReceivedMessage>; const AId: TJsonRpcId): Int;
function TranscriptNotificationMethods(AReceived: TList<TLspReceivedMessage>): TStringList;
function TranscriptContainsOrdered(AReceived: TList<TLspReceivedMessage>; const AMethods: array of string): Boolean;
function TranscriptFrameOf(const ABody: string): string;

implementation

function IsDigit(B: Byte): Boolean;
begin
  Result := (B >= Ord('0')) and (B <= Ord('9'));
end;

{ TLspReceivedMessage }

constructor TLspReceivedMessage.Create(const ARaw: string);
var
  Msg: TJsonRpcMessage;
  C: Int32;
  E: string;
begin
  inherited Create();
  FRaw := ARaw;
  FParseOk := False;
  FKind := jrkNotification;
  FId := MakeNullId();
  FMethod := '';
  FErrCode := 0;
  FErrMsg := '';
  if ParseJsonRpcMessage(ARaw, Msg, C, E) then
  begin
    FParseOk := True;
    FKind := Msg.Kind;
    FId := Msg.Id;
    FMethod := Msg.Method;
    if Msg.Params <> nil then
      Msg.Params.Free();
    if Msg.Result <> nil then
      Msg.Result.Free();
    if Msg.ErrorData <> nil then
      Msg.ErrorData.Free();
  end
  else
  begin
    FErrCode := C;
    FErrMsg := E;
  end;
end;

{ TLspTestClient }

constructor TLspTestClient.Create(const AExecutable: string);
begin
  inherited Create();
  FProc := TSubprocess.Create(AExecutable);
  FArgs := TList<string>.Create();
  FWorkingDirectory := '';
  FMaxContentLength := LSP_MAX_CONTENT_LENGTH;
  FStarted := False;
  FPipesOpen := False;
  FStdoutBuf := '';
  FStderrBuf := '';
  FReceived := TList<TLspReceivedMessage>.Create();
  FNotifications := TList<TLspReceivedMessage>.Create();
  FFramingError := False;
  FFramingDetail := '';
end;

destructor TLspTestClient.Destroy;
var
  I: Int;
begin
  for I := 0 to FReceived.Count - 1 do
    FReceived[I].Free();
  FReceived.Free();
  FNotifications.Free();
  if FProc <> nil then
  begin
    if FProc.Running() then
      FProc.Kill();
    if FStarted then
      FProc.WaitForExit();
    FProc.Free();
  end;
  FArgs.Free();
  inherited Destroy();
end;

procedure TLspTestClient.Start;
var
  I: Int;
begin
  for I := 0 to FArgs.Count - 1 do
    FProc.Args.Add(FArgs[I]);
  if FWorkingDirectory <> '' then
    FProc.WorkingDirectory := FWorkingDirectory;
  FProc.Start();
  FStarted := True;
  FPipesOpen := True;
end;

function TLspTestClient.Started: Boolean;
begin
  Result := FStarted;
end;

function TLspTestClient.SendFrame(const ABody: string): Boolean;
begin
  Result := SendBytes(TranscriptFrameOf(ABody));
end;

function TLspTestClient.SendBytes(const AData: string): Boolean;
begin
  if not FStarted then
    Exit(False);
  Result := FProc.WriteInput(AData);
end;

function TLspTestClient.SendFragmented(const ABody: string; AChunkSize: Int): Int;
var
  Frame: string;
  Off, Step: Int;
begin
  Result := 0;
  Frame := TranscriptFrameOf(ABody);
  Step := AChunkSize;
  if Step < 1 then
    Step := Length(Frame);
  Off := 0;
  while Off < Length(Frame) do
  begin
    if Off + Step > Length(Frame) then
      Step := Length(Frame) - Off;
    if not SendBytes(Copy(Frame, Off, Step)) then
      Break;
    Result := Result + 1;
    Off := Off + Step;
  end;
end;

procedure TLspTestClient.CloseStdin;
begin
  if FStarted then
    FProc.CloseInput();
end;

{ Try to extract one frame from FStdoutBuf.
  Returns 1 with ABody set, 0 when more bytes are needed, -1 on a
  framing error (detail in AErr). Mirrors TLspFrameReader's rules:
  CRLF CRLF headers, ASCII Content-Length, exact byte body. }
function TryExtractFrame(var ABuf: string; AMaxLen: Int64; out ABody: string; out AErr: string): Int;
var
  HdrEnd: Int;
  Headers, Upper: string;
  KeyPos, ValStart, ValEnd: Int;
  Len: Int64;
  Total: Int;
  I: Int;
begin
  ABody := '';
  AErr := '';
  HdrEnd := Pos(#13#10#13#10, ABuf);
  if HdrEnd < 0 then
  begin
    if Length(ABuf) > LspClientMaxHeaderBytes then
    begin
      AErr := 'headers exceed limit without terminator';
      Exit(-1);
    end;
    Exit(0);
  end;
  Headers := Copy(ABuf, 0, HdrEnd);
  Upper := UpperCase(Headers);
  KeyPos := Pos('CONTENT-LENGTH:', Upper);
  if KeyPos < 0 then
  begin
    AErr := 'missing Content-Length';
    Exit(-1);
  end;
  ValStart := KeyPos + Length('CONTENT-LENGTH:');
  while (ValStart < Length(Headers)) and ((OrdAt(Headers, ValStart) = 32) or (OrdAt(Headers, ValStart) = 9)) do
    ValStart := ValStart + 1;
  ValEnd := ValStart;
  while (ValEnd < Length(Headers)) and (OrdAt(Headers, ValEnd) <> 13) and (OrdAt(Headers, ValEnd) <> 10) do
    ValEnd := ValEnd + 1;
  Len := 0;
  if ValEnd <= ValStart then
  begin
    AErr := 'empty Content-Length';
    Exit(-1);
  end;
  for I := ValStart to ValEnd - 1 do
  begin
    if not IsDigit(OrdAt(Headers, I)) then
    begin
      AErr := 'invalid Content-Length';
      Exit(-1);
    end;
    Len := Len * 10 + (OrdAt(Headers, I) - Ord('0'));
  end;
  if (Len < 0) or (Len > AMaxLen) then
  begin
    AErr := 'Content-Length out of range';
    Exit(-1);
  end;
  Total := HdrEnd + 4 + Int(Len);
  if Length(ABuf) < Total then
    Exit(0);
  ABody := Copy(ABuf, HdrEnd + 4, Int(Len));
  ABuf := Copy(ABuf, Total, Length(ABuf) - Total);
  Result := 1;
end;

function TLspTestClient.ExtractFrames: Int;
var
  Body, Err: string;
  Rc: Int;
  Msg: TLspReceivedMessage;
begin
  Result := 0;
  while True do
  begin
    Rc := TryExtractFrame(FStdoutBuf, FMaxContentLength, Body, Err);
    if Rc = 0 then
      Exit;
    if Rc < 0 then
    begin
      { Drop the offending header block so one bad frame cannot wedge
        the stream; without a terminator drop everything buffered. }
      FFramingError := True;
      FFramingDetail := Err;
      if Pos(#13#10#13#10, FStdoutBuf) >= 0 then
        FStdoutBuf := Copy(FStdoutBuf, Pos(#13#10#13#10, FStdoutBuf) + 4,
          Length(FStdoutBuf))
      else
        FStdoutBuf := '';
      Exit;
    end;
    Msg := TLspReceivedMessage.Create(Body);
    FReceived.Add(Msg);
    if (Msg.ParseOk) and (Msg.Kind = jrkNotification) then
      FNotifications.Add(Msg);
    Result := Result + 1;
  end;
end;

function TLspTestClient.Pump(ATimeoutMs: Int32): Int;
var
  O, E: string;
begin
  Result := 0;
  if (not FStarted) or (not FPipesOpen) then
    Exit(0);
  if FProc.Read(ATimeoutMs, O, E) then
  begin
    if O <> '' then
      FStdoutBuf := FStdoutBuf + O;
    if E <> '' then
      FStderrBuf := FStderrBuf + E;
    Result := ExtractFrames();
  end
  else
    FPipesOpen := False;
end;

function TLspTestClient.Drain(ATimeoutMs: Int32): Int;
var
  Budget, Quiet, Got: Int;
begin
  Result := 0;
  Budget := ATimeoutMs div LspClientPollStepMs;
  if Budget < 1 then
    Budget := 1;
  Quiet := 0;
  while (Quiet < LspClientQuietPolls) and (Budget > 0) and (FPipesOpen) do
  begin
    Got := Pump(LspClientPollStepMs);
    if Got > 0 then
    begin
      Result := Result + Got;
      Quiet := 0;
    end
    else
      Quiet := Quiet + 1;
    Budget := Budget - 1;
  end;
end;

function TLspTestClient.WaitForResponse(const AId: TJsonRpcId; ATimeoutMs: Int32): Int;
var
  Budget: Int;
begin
  Result := FindResponse(AId);
  Budget := ATimeoutMs div LspClientPollStepMs;
  if Budget < 1 then
    Budget := 1;
  while (Result < 0) and (Budget > 0) and (FPipesOpen) do
  begin
    Pump(LspClientPollStepMs);
    Result := FindResponse(AId);
    Budget := Budget - 1;
  end;
end;

function TLspTestClient.WaitForNotificationCount(const AMethod: string; AExpected: Int; ATimeoutMs: Int32): Boolean;
var
  Budget: Int;
begin
  Result := CountNotifications(AMethod) >= AExpected;
  Budget := ATimeoutMs div LspClientPollStepMs;
  if Budget < 1 then
    Budget := 1;
  while (not Result) and (Budget > 0) and (FPipesOpen) do
  begin
    Pump(LspClientPollStepMs);
    Result := CountNotifications(AMethod) >= AExpected;
    Budget := Budget - 1;
  end;
end;

function TLspTestClient.FindResponse(const AId: TJsonRpcId): Int;
var
  I: Int;
  M: TLspReceivedMessage;
begin
  for I := 0 to FReceived.Count - 1 do
  begin
    M := FReceived[I];
    if (M.ParseOk) and ((M.Kind = jrkResponse) or (M.Kind = jrkErrorResponse)) then
      if JsonRpcIdEquals(M.Id, AId) then
        Exit(I);
  end;
  Result := -1;
end;

function TLspTestClient.CountNotifications(const AMethod: string): Int;
var
  I: Int;
begin
  Result := 0;
  for I := 0 to FNotifications.Count - 1 do
    if FNotifications[I].Method = AMethod then
      Result := Result + 1;
end;

function TLspTestClient.ReceivedCount: Int;
begin
  Result := FReceived.Count;
end;

function TLspTestClient.ReceivedMessage(AIndex: Int): TLspReceivedMessage;
begin
  Result := FReceived[AIndex];
end;

function TLspTestClient.NotificationCount: Int;
begin
  Result := FNotifications.Count;
end;

function TLspTestClient.NotificationAt(AIndex: Int): TLspReceivedMessage;
begin
  Result := FNotifications[AIndex];
end;

procedure TLspTestClient.ReplyNull(const AId: TJsonRpcId);
begin
  SendFrame(BuildResponseJson(AId, nil));
end;

procedure TLspTestClient.ReplyJson(const AId: TJsonRpcId; const AResultJson: string);
var
  Parser: TJSONParser;
  Data: TJSONData;
begin
  Parser := TJSONParser.Create(AResultJson);
  try
    Data := Parser.Parse();
  finally
    Parser.Free();
  end;
  SendFrame(BuildResponseJson(AId, Data));
end;

procedure TLspTestClient.ReplyError(const AId: TJsonRpcId; ACode: Int32; const AMessage: string);
begin
  SendFrame(BuildErrorJson(AId, ACode, AMessage));
end;

function TLspTestClient.Running: Boolean;
begin
  if not FStarted then
    Exit(False);
  Result := FProc.Running();
end;

function TLspTestClient.GetExitCode: Int32;
begin
  Result := FProc.ExitCode;
end;

function TLspTestClient.WaitForExit: Int32;
begin
  Result := FProc.WaitForExit();
end;

procedure TLspTestClient.Terminate;
begin
  if FStarted then
    FProc.Terminate();
end;

procedure TLspTestClient.Kill;
begin
  if FStarted then
    FProc.Kill();
end;

{ TTestTranscript }

constructor TTestTranscript.Create;
begin
  inherited Create();
  FSends := TList<string>.Create();
  FChunkSize := 0;
end;

destructor TTestTranscript.Destroy;
begin
  FSends.Free();
  inherited Destroy();
end;

procedure TTestTranscript.Add(const ABody: string);
begin
  FSends.Add(ABody);
end;

procedure TTestTranscript.Clear;
begin
  FSends.Clear();
end;

function TTestTranscript.SendCount: Int;
begin
  Result := FSends.Count;
end;

function TTestTranscript.SendAt(AIndex: Int): string;
begin
  Result := FSends[AIndex];
end;

function TTestTranscript.RunInProcess(AHandler: ILspRequestHandler; AReceived: TList<TLspReceivedMessage>): Boolean;
var
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  I: Int;
  Alive: Boolean;
  Frames: TMemoryInputStream;
  Reader: TLspFrameReader;
  Body: string;
  Status: TLspFrameStatus;
begin
  Result := False;
  InStream := TMemoryInputStream.Create('');
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, AHandler);
    try
      Alive := True;
      for I := 0 to FSends.Count - 1 do
      begin
        if Alive then
          Alive := Server.ProcessSingleMessage(FSends[I]);
      end;
    finally
      Server.Free();
    end;
    Frames := TMemoryInputStream.Create(OutStream.ToString());
    try
      Reader := TLspFrameReader.Create(Frames);
      try
        while True do
        begin
          Status := Reader.ReadFrame(Body);
          if Status <> frOk then
            Break;
          AReceived.Add(TLspReceivedMessage.Create(Body));
        end;
      finally
        Reader.Free();
      end;
    finally
      Frames.Free();
    end;
    Result := True;
  finally
    OutStream.Free();
    InStream.Free();
  end;
end;

function TTestTranscript.RunOver(AClient: TLspTestClient; AReceived: TList<TLspReceivedMessage>; ATimeoutMs: Int32): Boolean;
var
  I: Int;
begin
  Result := False;
  for I := 0 to FSends.Count - 1 do
  begin
    if FChunkSize > 0 then
      AClient.SendFragmented(FSends[I], FChunkSize)
    else
      AClient.SendFrame(FSends[I]);
  end;
  AClient.Drain(ATimeoutMs);
  if AClient.FramingError then
    Exit(False);
  for I := 0 to AClient.ReceivedCount() - 1 do
    AReceived.Add(TLspReceivedMessage.Create(AClient.ReceivedMessage(I).Raw));
  Result := True;
end;

{ Transcript assertions }

function TranscriptFindResponse(AReceived: TList<TLspReceivedMessage>; const AId: TJsonRpcId): Int;
var
  I: Int;
  M: TLspReceivedMessage;
begin
  for I := 0 to AReceived.Count - 1 do
  begin
    M := AReceived[I];
    if (M.ParseOk) and ((M.Kind = jrkResponse) or (M.Kind = jrkErrorResponse)) then
      if JsonRpcIdEquals(M.Id, AId) then
        Exit(I);
  end;
  Result := -1;
end;

function TranscriptNotificationMethods(AReceived: TList<TLspReceivedMessage>): TStringList;
var
  I: Int;
  M: TLspReceivedMessage;
begin
  Result := TStringList.Create();
  for I := 0 to AReceived.Count - 1 do
  begin
    M := AReceived[I];
    if (M.ParseOk) and (M.Kind = jrkNotification) then
      Result.Add(M.Method);
  end;
end;

function TranscriptContainsOrdered(AReceived: TList<TLspReceivedMessage>; const AMethods: array of string): Boolean;
var
  I, Need: Int;
  M: TLspReceivedMessage;
begin
  Need := 0;
  if Length(AMethods) = 0 then
    Exit(True);
  for I := 0 to AReceived.Count - 1 do
  begin
    M := AReceived[I];
    if (M.ParseOk) and (M.Kind = jrkNotification) and (M.Method = AMethods[Need]) then
    begin
      Need := Need + 1;
      if Need >= Length(AMethods) then
        Exit(True);
    end;
  end;
  Result := False;
end;

function TranscriptFrameOf(const ABody: string): string;
begin
  Result := 'Content-Length: ' + IntToStr(Length(ABody)) + #13#10#13#10 + ABody;
end;

end.
