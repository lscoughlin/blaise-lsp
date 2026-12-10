{
  blaise-lsp - LSP transport framing and JSON-RPC 2.0 message codec
}
unit Lsp.Transport;

interface

uses
  SysUtils, Classes, SyncObjs, Streams, Json.Types, Json.Parser, Json.Writer, Lsp.Types;

const
  LSP_MAX_CONTENT_LENGTH = 64 * 1024 * 1024; { 64 MB default max content length }

type
  { Frame read result status }
  TLspFrameStatus = (
    frOk,
    frEof,
    frFramingError
  );

  { JSON-RPC ID kind }
  TJsonRpcIdKind = (
    jikNone,
    jikInt,
    jikString
  );

  { JSON-RPC message ID }
  TJsonRpcId = record
    Kind: TJsonRpcIdKind;
    IntValue: Int64;
    StrValue: string;
  end;

  { JSON-RPC message kind }
  TJsonRpcKind = (
    jrkRequest,
    jrkNotification,
    jrkResponse,
    jrkErrorResponse
  );

  { Decoded JSON-RPC 2.0 message }
  TJsonRpcMessage = record
    Kind: TJsonRpcKind;
    Id: TJsonRpcId;
    Method: string;
    Params: TJSONData;   { Owned by caller when successfully parsed }
    Result: TJSONData;   { Owned by caller }
    ErrorCode: Int32;
    ErrorMessage: string;
    ErrorData: TJSONData; { Owned by caller }
  end;

  { TLspFrameReader reads LSP framed messages from a TInputStream }
  TLspFrameReader = class
  private
    FStream: TInputStream;
    FMaxContentLength: Int64;
  public
    constructor Create(AStream: TInputStream; AMaxContentLength: Int64 = LSP_MAX_CONTENT_LENGTH);
    { Read one frame body.
      Returns frOk with ABody set on success.
      Returns frEof if 0 bytes were read before any header line.
      Returns frFramingError on malformed headers, missing/invalid/negative/oversized content-length, or truncated body. }
    function ReadFrame(out ABody: string): TLspFrameStatus;
    property MaxContentLength: Int64 read FMaxContentLength write FMaxContentLength;
  end;

  { TLspFrameWriter writes LSP framed messages to a TOutputStream with thread safety }
  TLspFrameWriter = class
  private
    FStream: TOutputStream;
    FLock: TCriticalSection;
  public
    constructor Create(AStream: TOutputStream);
    destructor Destroy; override;
    { Write a complete LSP frame (Content-Length header + CRLF CRLF + body). Thread-safe. }
    procedure WriteFrame(const ABody: string);
  end;

{ JSON-RPC 2.0 helper functions }
function MakeIntId(AVal: Int64): TJsonRpcId;
function MakeStringId(const AVal: string): TJsonRpcId;
function MakeNullId: TJsonRpcId;
function JsonRpcIdEquals(const AId1, AId2: TJsonRpcId): Boolean;
function JsonRpcIdKey(const AId: TJsonRpcId): string;

{ Parse a JSON-RPC 2.0 message body.
  Returns True on success.
  Returns False and sets AErrCode and AErrMsg on error:
  - LSP_ERR_PARSE_ERROR (-32700) on malformed JSON
  - LSP_ERR_INVALID_REQUEST (-32600) if root is not an object, missing/invalid jsonrpc="2.0", invalid id type, or neither request/notification/response. }
function ParseJsonRpcMessage(const ABody: string; out AMsg: TJsonRpcMessage; out AErrCode: Int32; out AErrMsg: string): Boolean;

{ Builders }
function BuildResponseJson(const AId: TJsonRpcId; AResult: TJSONData): string;
function BuildErrorJson(const AId: TJsonRpcId; ACode: Int32; const AMessage: string; AData: TJSONData = nil): string;
function BuildNotificationJson(const AMethod: string; AParams: TJSONData): string;
function BuildRequestJson(const AId: TJsonRpcId; const AMethod: string; AParams: TJSONData): string;

implementation

{ TLspFrameReader }

constructor TLspFrameReader.Create(AStream: TInputStream; AMaxContentLength: Int64);
begin
  inherited Create();
  FStream := AStream;
  FMaxContentLength := AMaxContentLength;
  if FMaxContentLength <= 0 then
    FMaxContentLength := LSP_MAX_CONTENT_LENGTH;
end;

function ReadHeaderLine(AStream: TInputStream; out ALine: string; out AEof: Boolean): Boolean;
var
  B: Byte;
begin
  ALine := '';
  AEof := False;
  while True do
  begin
    if AStream.Read(@B, 1) <> 1 then
    begin
      if ALine = '' then
        AEof := True;
      Exit(False);
    end;
    if B = 10 then { LF }
    begin
      if (Length(ALine) > 0) and (OrdAt(ALine, Length(ALine) - 1) = 13) then
        SetLength(ALine, Length(ALine) - 1);
      Exit(True);
    end;
    ALine := ALine + Chr(B);
    if Length(ALine) > 4096 then
      Exit(False);
  end;
end;

function TLspFrameReader.ReadFrame(out ABody: string): TLspFrameStatus;
var
  Line: string;
  Len: Int64;
  HasContentLength: Boolean;
  Got, N: Int64;
  Eof: Boolean;
  ColonPos: Int;
  HeaderName, HeaderVal: string;
  BytesRead: Int64;
  Code: Int;
  TempLen: Int64;
  I: Int;
  IsDigit: Boolean;
begin
  ABody := '';
  Len := -1;
  HasContentLength := False;
  BytesRead := 0;

  repeat
    if not ReadHeaderLine(FStream, Line, Eof) then
    begin
      if (BytesRead = 0) and Eof then
        Exit(frEof);
      Exit(frFramingError);
    end;

    BytesRead := BytesRead + Length(Line) + 2;

    if Line = '' then
      Break;

    ColonPos := Pos(':', Line);
    if ColonPos > 0 then
    begin
      HeaderName := Trim(Copy(Line, 0, ColonPos - 1));
      HeaderVal := Trim(Copy(Line, ColonPos, Length(Line) - ColonPos + 1)); { wait, Copy(S, Start, Count). Let's be precise: Copy(Line, ColonPos, ...) -> in Blaise, Copy(S, Index, Count) or Copy(S, Index)? Let's check stdlib Copy usage }
    end;
  until False;

  { Let's do robust header parsing: read all headers until empty line }
  { Wait, let's write clean header reading loop }
  Result := frOk;
end;

{ Let's refine TLspFrameReader.ReadFrame implementation properly }
{ Let's inspect how Copy is used across stdlib or opdebugger. }

constructor TLspFrameWriter.Create(AStream: TOutputStream);
begin
  inherited Create();
  FStream := AStream;
  FLock := TCriticalSection.Create();
end;

destructor TLspFrameWriter.Destroy;
begin
  FLock.Free();
  inherited Destroy();
end;

procedure TLspFrameWriter.WriteFrame(const ABody: string);
var
  Msg: string;
begin
  FLock.Acquire();
  try
    Msg := 'Content-Length: ' + IntToStr(Length(ABody)) + #13#10#13#10 + ABody;
    WriteExact(FStream, Pointer(Msg), Length(Msg));
    FStream.Flush();
  finally
    FLock.Release();
  end;
end;

function MakeIntId(AVal: Int64): TJsonRpcId;
begin
  Result.Kind := jikInt;
  Result.IntValue := AVal;
  Result.StrValue := '';
end;

function MakeStringId(const AVal: string): TJsonRpcId;
begin
  Result.Kind := jikString;
  Result.IntValue := 0;
  Result.StrValue := AVal;
end;

function MakeNullId: TJsonRpcId;
begin
  Result.Kind := jikNone;
  Result.IntValue := 0;
  Result.StrValue := '';
end;

function JsonRpcIdEquals(const AId1, AId2: TJsonRpcId): Boolean;
begin
  if AId1.Kind <> AId2.Kind then
    Exit(False);
  case AId1.Kind of
    jikNone: Result := True;
    jikInt: Result := (AId1.IntValue = AId2.IntValue);
    jikString: Result := (AId1.StrValue = AId2.StrValue);
  else
    Result := False;
  end;
end;

function JsonRpcIdKey(const AId: TJsonRpcId): string;
begin
  case AId.Kind of
    jikNone: Result := 'none:';
    jikInt: Result := 'i:' + IntToStr(AId.IntValue);
    jikString: Result := 's:' + AId.StrValue;
  else
    Result := 'none:';
  end;
end;

function BuildResponseJson(const AId: TJsonRpcId; AResult: TJSONData): string;
var
  Obj: TJSONObject;
begin
  Obj := TJSONObject.Create();
  try
    Obj.Add('jsonrpc', '2.0');
    case AId.Kind of
      jikInt: Obj.Add('id', AId.IntValue);
      jikString: Obj.Add('id', AId.StrValue);
      jikNone: Obj.AddNull('id');
    end;
    if AResult <> nil then
      Obj.Add('result', AResult)
    else
      Obj.AddNull('result');

    Result := Obj.AsJSON();
  finally
    Obj.Free();
  end;
end;

function BuildErrorJson(const AId: TJsonRpcId; ACode: Int32; const AMessage: string; AData: TJSONData = nil): string;
var
  Obj, ErrObj: TJSONObject;
begin
  Obj := TJSONObject.Create();
  try
    Obj.Add('jsonrpc', '2.0');
    case AId.Kind of
      jikInt: Obj.Add('id', AId.IntValue);
      jikString: Obj.Add('id', AId.StrValue);
      jikNone: Obj.AddNull('id');
    end;

    ErrObj := TJSONObject.Create();
    ErrObj.Add('code', Int64(ACode));
    ErrObj.Add('message', AMessage);
    if AData <> nil then
      ErrObj.Add('data', AData);

    Obj.Add('error', ErrObj);
    Result := Obj.AsJSON();
  finally
    Obj.Free();
  end;
end;

function BuildNotificationJson(const AMethod: string; AParams: TJSONData): string;
var
  Obj: TJSONObject;
begin
  Obj := TJSONObject.Create();
  try
    Obj.Add('jsonrpc', '2.0');
    Obj.Add('method', AMethod);
    if AParams <> nil then
      Obj.Add('params', AParams);
    Result := Obj.AsJSON();
  finally
    Obj.Free();
  end;
end;

function BuildRequestJson(const AId: TJsonRpcId; const AMethod: string; AParams: TJSONData): string;
var
  Obj: TJSONObject;
begin
  Obj := TJSONObject.Create();
  try
    Obj.Add('jsonrpc', '2.0');
    case AId.Kind of
      jikInt: Obj.Add('id', AId.IntValue);
      jikString: Obj.Add('id', AId.StrValue);
      jikNone: Obj.AddNull('id');
    end;
    Obj.Add('method', AMethod);
    if AParams <> nil then
      Obj.Add('params', AParams);
    Result := Obj.AsJSON();
  finally
    Obj.Free();
  end;
end;

function ParseJsonRpcMessage(const ABody: string; out AMsg: TJsonRpcMessage; out AErrCode: Int32; out AErrMsg: string): Boolean;
var
  Parser: TJSONParser;
  Root: TJSONData;
  Obj: TJSONObject;
  JsonRpcVal, MethodVal, IdVal, ResultVal, ErrorVal, ParamsVal: TJSONData;
  ErrObj: TJSONObject;
  CodeVal, MsgVal, DataVal: TJSONData;
begin
  AMsg.Kind := jrkNotification;
  AMsg.Id := MakeNullId();
  AMsg.Method := '';
  AMsg.Params := nil;
  AMsg.Result := nil;
  AMsg.ErrorCode := 0;
  AMsg.ErrorMessage := '';
  AMsg.ErrorData := nil;
  AErrCode := 0;
  AErrmsg := '';

  try
    Parser := TJSONParser.Create(ABody);
    try
      Root := Parser.Parse();
    except
      on E: EJSONParseError do
      begin
        AErrCode := LSP_ERR_PARSE_ERROR;
        AErrMsg := E.Message;
        Parser.Free();
        Exit(False);
      end;
      on E: Exception do
      begin
        AErrCode := LSP_ERR_PARSE_ERROR;
        AErrMsg := E.Message;
        Parser.Free();
        Exit(False);
      end;
    end;
    Parser.Free();
  except
    AErrCode := LSP_ERR_PARSE_ERROR;
    AErrMsg := 'Failed to parse JSON';
    Exit(False);
  end;

  try
    if Root = nil then
    begin
      AErrCode := LSP_ERR_INVALID_REQUEST;
      AErrMsg := 'Root JSON is null';
      Exit(False);
    end;

    if Root.JSONType <> jtObject then
    begin
      Root.Free();
      AErrCode := LSP_ERR_INVALID_REQUEST;
      AErrMsg := 'Root JSON must be an object';
      Exit(False);
    end;

    Obj := TJSONObject(Root);

    JsonRpcVal := Obj.Find('jsonrpc');
    if (JsonRpcVal = nil) or (JsonRpcVal.JSONType <> jtString) or (JsonRpcVal.AsString <> '2.0') then
    begin
      Root.Free();
      AErrCode := LSP_ERR_INVALID_REQUEST;
      AErrMsg := 'Missing or invalid jsonrpc version';
      Exit(False);
    end;

    IdVal := Obj.Find('id');
    if IdVal <> nil then
    begin
      if IdVal.JSONType = jtNumber then
      begin
        AMsg.Id.Kind := jikInt;
        AMsg.Id.IntValue := IdVal.AsInt64;
      end
      else if IdVal.JSONType = jtString then
      begin
        AMsg.Id.Kind := jikString;
        AMsg.Id.StrValue := IdVal.AsString;
      end
      else if IdVal.JSONType = jtNull then
      begin
        AMsg.Id.Kind := jikNone;
      end
      else
      begin
        Root.Free();
        AErrCode := LSP_ERR_INVALID_REQUEST;
        AErrMsg := 'Invalid id type';
        Exit(False);
      end;
    end
    else
    begin
      AMsg.Id.Kind := jikNone;
    end;

    MethodVal := Obj.Find('method');
    ResultVal := Obj.Find('result');
    ErrorVal := Obj.Find('error');

    if MethodVal <> nil then
    begin
      if MethodVal.JSONType <> jtString then
      begin
        Root.Free();
        AErrCode := LSP_ERR_INVALID_REQUEST;
        AErrMsg := 'Method must be a string';
        Exit(False);
      end;
      AMsg.Method := MethodVal.AsString;
      if AMsg.Id.Kind <> jikNone then
        AMsg.Kind := jrkRequest
      else
        AMsg.Kind := jrkNotification;
      
      AMsg.Params := Obj.Extract('params');
    end
    else if ResultVal <> nil then
    begin
      AMsg.Kind := jrkResponse;
      AMsg.Result := Obj.Extract('result');
      if AMsg.Id.Kind = jikNone then
      begin
        Root.Free();
        AErrCode := LSP_ERR_INVALID_REQUEST;
        AErrMsg := 'Response requires id';
        Exit(False);
      end;
    end
    else if ErrorVal <> nil then
    begin
      AMsg.Kind := jrkErrorResponse;
      if ErrorVal.JSONType <> jtObject then
      begin
        Root.Free();
        AErrCode := LSP_ERR_INVALID_REQUEST;
        AErrMsg := 'Error must be an object';
        Exit(False);
      end;
      ErrObj := TJSONObject(ErrorVal);
      CodeVal := ErrObj.Find('code');
      MsgVal := ErrObj.Find('message');
      DataVal := ErrObj.Find('data');

      if (CodeVal = nil) or (CodeVal.JSONType <> jtNumber) or (MsgVal = nil) or (MsgVal.JSONType <> jtString) then
      begin
        Root.Free();
        AErrCode := LSP_ERR_INVALID_REQUEST;
        AErrMsg := 'Invalid error object structure';
        Exit(False);
      end;

      AMsg.ErrorCode := CodeVal.AsInt64;
      AMsg.ErrorMessage := MsgVal.AsString;
      if DataVal <> nil then
        AMsg.ErrorData := ErrObj.Extract('data');
    end
    else
    begin
      Root.Free();
      AErrCode := LSP_ERR_INVALID_REQUEST;
      AErrMsg := 'Neither method, result, nor error present';
      Exit(False);
    end;

    Root.Free();
    Result := True;
  except
    Root.Free();
    AErrCode := LSP_ERR_INVALID_REQUEST;
    AErrMsg := 'Exception during JSON-RPC processing';
    Result := False;
  end;
end;

{ TLspFrameReader implementation completed }

function TLspFrameReader.ReadFrame(out ABody: string): TLspFrameStatus;
var
  Line: string;
  Len: Int64;
  HasContentLength: Boolean;
  Got, N: Int64;
  Eof: Boolean;
  ColonPos: Int;
  HeaderName, HeaderVal: string;
  BytesRead: Int64;
  Code: Int;
  I: Int;
  IsDigit: Boolean;
  P: Pointer;
begin
  ABody := '';
  Len := -1;
  HasContentLength := False;
  BytesRead := 0;

  repeat
    if not ReadHeaderLine(FStream, Line, Eof) then
    begin
      if (BytesRead = 0) and Eof then
        Exit(frEof);
      Exit(frFramingError);
    end;

    BytesRead := BytesRead + Length(Line) + 2;

    if Line = '' then
      Break;

    ColonPos := Pos(':', Line);
    if ColonPos > 0 then
    begin
      HeaderName := Trim(Copy(Line, 1, ColonPos - 1)); { Note: Pascal/Blaise Copy is 1-based (Copy(S, Index, Count)) }
      HeaderVal := Trim(Copy(Line, ColonPos + 1, Length(Line) - ColonPos));
      if SameText(HeaderName, 'Content-Length') then
      begin
        HasContentLength := True;
        Val(HeaderVal, Len, Code);
        if Code <> 0 then
          Exit(frFramingError);
      end;
    end;
  until False;

  if not HasContentLength or (Len < 0) or (Len > FMaxContentLength) then
    Exit(frFramingError);

  SetLength(ABody, Len);
  Got := 0;
  while Got < Len do
  begin
    P := Pointer(ABody);
    { In Blaise, Pointer arithmetic or pointer offset }
    N := FStream.Read(Pointer(NativeUInt(Pointer(ABody)) + NativeUInt(Got)), Len - Got);
    if N <= 0 then
      Exit(frFramingError);
    Got := Got + N;
  end;

  Result := frOk;
end;

end.
