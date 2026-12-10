{
  blaise-lsp - Unit tests for Lsp.Transport (framing and JSON-RPC codec)
}
unit Lsp.Test.Transport;

interface

uses
  SysUtils, Classes, blaise.testing, Streams, Json.Types, Lsp.Types, Lsp.Transport;

type
  { Custom chunked input stream for testing fragmentation (e.g. 1-3 bytes per Read) }
  TChunkedInputStream = class(TInputStream)
  private
    FData: string;
    FPos: Int;
    FChunkSize: Int;
  public
    constructor Create(const AData: string; AChunkSize: Int);
    procedure Close; override;
    function Read(ABuffer: Pointer; ACount: Int): Int; override;
  end;

  { Transport unit tests using TTestCase and published methods }
  TTestLspTransport = class(TTestCase)
  published
    procedure TestTransportRoundTrip;
    procedure TestTransportFragmented;
    procedure TestTransportAdjacentFrames;
    procedure TestTransportFramingErrors;
    procedure TestJsonRpcCodec;
  end;

implementation

constructor TChunkedInputStream.Create(const AData: string; AChunkSize: Int);
begin
  inherited Create();
  FData := AData;
  FPos := 0;
  FChunkSize := AChunkSize;
  if FChunkSize < 1 then
    FChunkSize := 1;
end;

procedure TChunkedInputStream.Close;
begin
  { no-op }
end;

function TChunkedInputStream.Read(ABuffer: Pointer; ACount: Int): Int;
var
  Rem, ToRead: Int;
  I: Int;
  SrcByte: Byte;
  DestPtr: PByte;
begin
  Rem := Length(FData) - FPos;
  if Rem <= 0 then
    Exit(0);
  ToRead := ACount;
  if ToRead > FChunkSize then
    ToRead := FChunkSize;
  if ToRead > Rem then
    ToRead := Rem;

  DestPtr := PByte(ABuffer);
  for I := 0 to ToRead - 1 do
  begin
    SrcByte := Byte(OrdAt(FData, FPos + I));
    DestPtr^ := SrcByte;
    DestPtr := DestPtr + 1;
  end;
  FPos := FPos + ToRead;
  Result := ToRead;
end;

procedure TTestLspTransport.TestTransportRoundTrip;
var
  OutStream: TMemoryOutputStream;
  Writer: TLspFrameWriter;
  Reader: TLspFrameReader;
  InStream: TMemoryInputStream;
  Body, ReadBody: string;
  Status: TLspFrameStatus;
begin
  OutStream := TMemoryOutputStream.Create();
  try
    Writer := TLspFrameWriter.Create(OutStream);
    try
      Body := '{"jsonrpc":"2.0","method":"initialize","params":{}}';
      Writer.WriteFrame(Body);

      InStream := TMemoryInputStream.Create(OutStream.ToString());
      try
        Reader := TLspFrameReader.Create(InStream);
        Status := Reader.ReadFrame(ReadBody);
        AssertEquals('Status should be frOk', Ord(frOk), Ord(Status));
        AssertEquals('Body should match', Body, ReadBody);
      finally
        Reader.Free();
        InStream.Free();
      end;
    finally
      Writer.Free();
    end;
  finally
    OutStream.Free();
  end;
end;

procedure TTestLspTransport.TestTransportFragmented;
var
  RawData, ReadBody: string;
  InStream: TChunkedInputStream;
  Reader: TLspFrameReader;
  Status: TLspFrameStatus;
  Utf8Body: string;
begin
  Utf8Body := '{"content":"Hello, 世界! 🚀"}';
  RawData := 'Content-Length: ' + IntToStr(Length(Utf8Body)) + #13#10 +
             'Content-Type: application/vscode-jsonrpc; charset=utf-8' + #13#10#13#10 +
             Utf8Body;

  InStream := TChunkedInputStream.Create(RawData, 2);
  try
    Reader := TLspFrameReader.Create(InStream);
    Status := Reader.ReadFrame(ReadBody);
    AssertEquals('Fragmented status frOk', Ord(frOk), Ord(Status));
    AssertEquals('Fragmented body match', Utf8Body, ReadBody);
  finally
    Reader.Free();
    InStream.Free();
  end;
end;

procedure TTestLspTransport.TestTransportAdjacentFrames;
var
  RawData, Body1, Body2, ReadBody1, ReadBody2: string;
  InStream: TMemoryInputStream;
  Reader: TLspFrameReader;
begin
  Body1 := '{"id":1,"method":"one"}';
  Body2 := '{"id":2,"method":"two"}';
  RawData := 'Content-Length: ' + IntToStr(Length(Body1)) + #13#10#13#10 + Body1 +
             'Content-Length: ' + IntToStr(Length(Body2)) + #13#10#13#10 + Body2;

  InStream := TMemoryInputStream.Create(RawData);
  try
    Reader := TLspFrameReader.Create(InStream);
    AssertEquals('Frame 1 ok', Ord(frOk), Ord(Reader.ReadFrame(ReadBody1)));
    AssertEquals('Body 1', Body1, ReadBody1);

    AssertEquals('Frame 2 ok', Ord(frOk), Ord(Reader.ReadFrame(ReadBody2)));
    AssertEquals('Body 2', Body2, ReadBody2);

    AssertEquals('Eof after frames', Ord(frEof), Ord(Reader.ReadFrame(ReadBody1)));
  finally
    Reader.Free();
    InStream.Free();
  end;
end;

procedure TTestLspTransport.TestTransportFramingErrors;
var
  RawData, ReadBody: string;
  InStream: TMemoryInputStream;
  Reader: TLspFrameReader;
begin
  { Oversized Content-Length }
  RawData := 'Content-Length: 1000000000' + #13#10#13#10 + '{}';
  InStream := TMemoryInputStream.Create(RawData);
  try
    Reader := TLspFrameReader.Create(InStream, 1024);
    AssertEquals('Oversized should error', Ord(frFramingError), Ord(Reader.ReadFrame(ReadBody)));
  finally
    Reader.Free();
    InStream.Free();
  end;

  { Missing Content-Length }
  RawData := 'Content-Type: application/json' + #13#10#13#10 + '{}';
  InStream := TMemoryInputStream.Create(RawData);
  try
    Reader := TLspFrameReader.Create(InStream);
    AssertEquals('Missing Content-Length should error', Ord(frFramingError), Ord(Reader.ReadFrame(ReadBody)));
  finally
    Reader.Free();
    InStream.Free();
  end;

  { Negative Content-Length }
  RawData := 'Content-Length: -5' + #13#10#13#10 + '{}';
  InStream := TMemoryInputStream.Create(RawData);
  try
    Reader := TLspFrameReader.Create(InStream);
    AssertEquals('Negative Content-Length should error', Ord(frFramingError), Ord(Reader.ReadFrame(ReadBody)));
  finally
    Reader.Free();
    InStream.Free();
  end;

  { Truncated body }
  RawData := 'Content-Length: 50' + #13#10#13#10 + 'short';
  InStream := TMemoryInputStream.Create(RawData);
  try
    Reader := TLspFrameReader.Create(InStream);
    AssertEquals('Truncated body should error', Ord(frFramingError), Ord(Reader.ReadFrame(ReadBody)));
  finally
    Reader.Free();
    InStream.Free();
  end;
end;

procedure TTestLspTransport.TestJsonRpcCodec;
var
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  JsonStr: string;
  Id: TJsonRpcId;
  Res: TJSONData;
begin
  { Request with numeric ID }
  JsonStr := '{"jsonrpc":"2.0","id":42,"method":"textDocument/hover","params":{}}';
  AssertTrue('Parse request', ParseJsonRpcMessage(JsonStr, Msg, ErrCode, ErrMsg));
  AssertEquals('Kind request', Ord(jrkRequest), Ord(Msg.Kind));
  AssertEquals('Id kind int', Ord(jikInt), Ord(Msg.Id.Kind));
  AssertEquals('Id value 42', Int64(42), Msg.Id.IntValue);
  AssertEquals('Method hover', 'textDocument/hover', Msg.Method);
  if Msg.Params <> nil then
    Msg.Params.Free();

  { Request with string ID }
  JsonStr := '{"jsonrpc":"2.0","id":"req-abc","method":"workspace/symbol","params":null}';
  AssertTrue('Parse string ID request', ParseJsonRpcMessage(JsonStr, Msg, ErrCode, ErrMsg));
  AssertEquals('Kind request', Ord(jrkRequest), Ord(Msg.Kind));
  AssertEquals('Id kind string', Ord(jikString), Ord(Msg.Id.Kind));
  AssertEquals('Id value req-abc', 'req-abc', Msg.Id.StrValue);
  AssertEquals('Method symbol', 'workspace/symbol', Msg.Method);

  { Response with null result (shutdown) }
  Id := MakeIntId(1);
  JsonStr := BuildResponseJson(Id, nil);
  AssertTrue('Parse response', ParseJsonRpcMessage(JsonStr, Msg, ErrCode, ErrMsg));
  AssertEquals('Kind response', Ord(jrkResponse), Ord(Msg.Kind));
  AssertTrue('Result is null', (Msg.Result = nil) or Msg.Result.IsNull());
  if Msg.Result <> nil then
    Msg.Result.Free();

  { Error response }
  JsonStr := '{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"Method not found"}}';
  AssertTrue('Parse error response', ParseJsonRpcMessage(JsonStr, Msg, ErrCode, ErrMsg));
  AssertEquals('Kind error response', Ord(jrkErrorResponse), Ord(Msg.Kind));
  AssertEquals('Error code -32601', Int32(-32601), Msg.ErrorCode);
  AssertEquals('Error message', 'Method not found', Msg.ErrorMessage);

  { Malformed JSON }
  JsonStr := '{"jsonrpc":"2.0", invalid json';
  AssertFalse('Parse malformed JSON', ParseJsonRpcMessage(JsonStr, Msg, ErrCode, ErrMsg));
  AssertEquals('Parse error code', LSP_ERR_PARSE_ERROR, ErrCode);

  { Bad envelope (missing jsonrpc 2.0) }
  JsonStr := '{"id":1,"method":"foo"}';
  AssertFalse('Parse bad envelope', ParseJsonRpcMessage(JsonStr, Msg, ErrCode, ErrMsg));
  AssertEquals('Invalid request code', LSP_ERR_INVALID_REQUEST, ErrCode);

  { Server-initiated request & notification serialization }
  JsonStr := BuildNotificationJson('window/logMessage', TJSONString.Create('hello'));
  AssertTrue('Parse notification', ParseJsonRpcMessage(JsonStr, Msg, ErrCode, ErrMsg));
  AssertEquals('Kind notification', Ord(jrkNotification), Ord(Msg.Kind));
  AssertEquals('Method notification', 'window/logMessage', Msg.Method);
  if Msg.Params <> nil then
    Msg.Params.Free();
end;

initialization
  RegisterTest(TTestLspTransport);

end.
