{
  blaise-lsp - Protocol transcript, lifecycle, cancellation, and diagnostics unit tests.
}
unit Lsp.Test.Server;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Server;

type
  TMockServerHandler = class(ILspRequestHandler)
  public
    [Weak] FServer: TLspServer;
    FChangeCount: Int;
    FLastChangedFileId: TFileId;
    FLastChangedText: string;
    FClosedFileId: TFileId;
    FLastAddedCount: Int;
    FLastRemovedCount: Int;
    FObservedCancelledNum: Boolean;
    FObservedCancelledStr: Boolean;

    constructor Create;
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
  end;

  TTestLspServer = class(TTestCase)
  published
    procedure TestPreInitializeRejected;
    procedure TestLifecycleAndShutdown;
    procedure TestEarlyExitCode;
    procedure TestPositionEncodingNegotiation;
    procedure TestFramedDocumentOpenChangeClose;
    procedure TestMalformedJsonBadEnvelopeAndUnknowns;
    procedure TestCancelRequestNumericAndStringIds;
    procedure TestPublishDiagnosticsUtf16Utf8AndClear;
    procedure TestWorkspaceNotifications;
    procedure TestFramingErrorStopsCleanly;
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

{ TMockServerHandler }

constructor TMockServerHandler.Create;
begin
  inherited Create();
  FServer := nil;
  FChangeCount := 0;
  FLastChangedFileId := 0;
  FLastChangedText := '';
  FClosedFileId := 0;
  FLastAddedCount := 0;
  FLastRemovedCount := 0;
  FObservedCancelledNum := False;
  FObservedCancelledStr := False;
end;

procedure TMockServerHandler.PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
begin
  ACapsObj.Add('hoverProvider', True);
end;

function TMockServerHandler.HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
var
  Obj: TJSONObject;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;

  if AMethod = 'textDocument/hover' then
  begin
    Obj := TJSONObject.Create();
    Obj.Add('contents', 'mock hover');
    AResult := Obj;
    Exit(True);
  end
  else if AMethod = 'test/cancelNum' then
  begin
    if FServer <> nil then
      FServer.ProcessSingleMessage('{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":42}}');
    FObservedCancelledNum := ACancel.IsCancelled();
    AResult := TJSONString.Create('should-be-cancelled');
    Exit(True);
  end
  else if AMethod = 'test/cancelStr' then
  begin
    if FServer <> nil then
      FServer.ProcessSingleMessage('{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":"req-abc"}}');
    FObservedCancelledStr := ACancel.IsCancelled();
    Exit(False);
  end;

  Result := False;
end;

procedure TMockServerHandler.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
var
  Srv: TLspServer;
  Doc: TDocumentRecord;
begin
  Inc(FChangeCount);
  FLastChangedFileId := AFileId;
  if AServer is TLspServer then
  begin
    Srv := TLspServer(AServer);
    Doc := Srv.Documents.GetDocument(AFileId);
    if Doc <> nil then
      FLastChangedText := Doc.Text;
  end;
end;

procedure TMockServerHandler.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
  FClosedFileId := AFileId;
end;

procedure TMockServerHandler.OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
begin
  FLastAddedCount := AAdded.Count;
  FLastRemovedCount := ARemoved.Count;
end;

{ TTestLspServer }

procedure TTestLspServer.TestPreInitializeRejected;
var
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
begin
  InputData :=
    FrameMsg('{"jsonrpc":"2.0","id":1,"method":"textDocument/hover","params":{}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///pre.pas","languageId":"blaise","version":1,"text":"unit Pre;"}}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

  InStream := TMemoryInputStream.Create(InputData);
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      ExitCode := Server.Run();
      AssertEquals('Exit code 1 without shutdown', Int64(1), Int64(ExitCode));
      AssertEquals('Pre-init didOpen ignored', Int64(0), Int64(Server.Documents.FindByUri('file:///pre.pas')));
    finally
      Server.Free();
    end;

    Frames := ReadAllFrames(OutStream.ToString());
    try
      AssertEquals('Exactly 1 error frame emitted', Int64(1), Int64(Frames.Count));
      AssertTrue('Parse pre-init error response', ParseJsonRpcMessage(Frames[0], Msg, ErrCode, ErrMsg));
      AssertEquals('Kind is error response', Int64(Ord(jrkErrorResponse)), Int64(Ord(Msg.Kind)));
      AssertEquals('Id matches 1', Int64(1), Msg.Id.IntValue);
      AssertEquals('Error code -32002', Int64(LSP_ERR_SERVER_NOT_INITIALIZED), Int64(Msg.ErrorCode));
      if Msg.ErrorData <> nil then
        Msg.ErrorData.Free();
    finally
      Frames.Free();
    end;
  finally
    OutStream.Free();
    InStream.Free();
  end;
end;

procedure TTestLspServer.TestLifecycleAndShutdown;
var
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Handler: TMockServerHandler;
  HandlerIntf: ILspRequestHandler;
  Server: TLspServer;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  Node: TJSONData;
begin
  InputData :=
    FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"rootUri":"file:///workspace","workspaceFolders":[{"uri":"file:///workspace","name":"ws"}],"capabilities":{}}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
    FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/hover","params":{}}') +
    FrameMsg('{"jsonrpc":"2.0","id":3,"method":"shutdown","params":null}') +
    FrameMsg('{"jsonrpc":"2.0","id":4,"method":"textDocument/hover","params":{}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

  InStream := TMemoryInputStream.Create(InputData);
  OutStream := TMemoryOutputStream.Create();
  Handler := TMockServerHandler.Create();
  HandlerIntf := Handler;
  try
    Server := TLspServer.Create(InStream, OutStream, HandlerIntf);
    try
      ExitCode := Server.Run();
      AssertEquals('ExitCode 0 after proper shutdown', Int64(0), Int64(ExitCode));
      AssertEquals('Server.ExitCode 0', Int64(0), Int64(Server.ExitCode));
      AssertEquals('State exited', Int64(Ord(ssExited)), Int64(Ord(Server.State)));
      AssertEquals('RootUri parsed', 'file:///workspace', Server.RootUri);
      AssertEquals('WorkspaceFolders count', Int64(1), Int64(Server.WorkspaceFolders.Count));
      AssertEquals('WorkspaceFolders[0]', 'file:///workspace', Server.WorkspaceFolders[0]);
    finally
      Server.Free();
    end;

    Frames := ReadAllFrames(OutStream.ToString());
    try
      AssertEquals('4 responses (init, hover, shutdown, post-shutdown error)', Int64(4), Int64(Frames.Count));

      { 1. initialize response }
      AssertTrue('Parse init response', ParseJsonRpcMessage(Frames[0], Msg, ErrCode, ErrMsg));
      try
        AssertEquals('Init response kind', Int64(Ord(jrkResponse)), Int64(Ord(Msg.Kind)));
        AssertEquals('Init response id', Int64(1), Msg.Id.IntValue);
        AssertNotNull('Init result present', Msg.Result);

        Node := Msg.Result.FindPath('capabilities.positionEncoding');
        AssertNotNull('positionEncoding present', Node);
        AssertEquals('default positionEncoding utf-16', 'utf-16', Node.AsString);

        Node := Msg.Result.FindPath('capabilities.textDocumentSync.change');
        AssertNotNull('textDocumentSync.change present', Node);
        AssertEquals('incremental sync (2)', Int64(2), Node.AsInt64);

        Node := Msg.Result.FindPath('capabilities.hoverProvider');
        AssertNotNull('handler populated hoverProvider', Node);
        AssertTrue('hoverProvider is true', Node.AsBoolean);
      finally
        if Msg.Result <> nil then Msg.Result.Free();
      end;

      { 2. hover response }
      AssertTrue('Parse hover response', ParseJsonRpcMessage(Frames[1], Msg, ErrCode, ErrMsg));
      try
        AssertEquals('Hover response kind', Int64(Ord(jrkResponse)), Int64(Ord(Msg.Kind)));
        AssertEquals('Hover response id', Int64(2), Msg.Id.IntValue);
        Node := Msg.Result.FindPath('contents');
        AssertNotNull('hover contents present', Node);
        AssertEquals('mock hover', Node.AsString);
      finally
        if Msg.Result <> nil then Msg.Result.Free();
      end;

      { 3. shutdown response -> JSON null }
      AssertTrue('Parse shutdown response', ParseJsonRpcMessage(Frames[2], Msg, ErrCode, ErrMsg));
      try
        AssertEquals('Shutdown response kind', Int64(Ord(jrkResponse)), Int64(Ord(Msg.Kind)));
        AssertEquals('Shutdown response id', Int64(3), Msg.Id.IntValue);
        AssertTrue('Shutdown result is JSON null', (Msg.Result <> nil) and Msg.Result.IsNull());
      finally
        if Msg.Result <> nil then Msg.Result.Free();
      end;

      { 4. post-shutdown request -> -32600 }
      AssertTrue('Parse post-shutdown error', ParseJsonRpcMessage(Frames[3], Msg, ErrCode, ErrMsg));
      try
        AssertEquals('Post-shutdown kind error', Int64(Ord(jrkErrorResponse)), Int64(Ord(Msg.Kind)));
        AssertEquals('Post-shutdown id', Int64(4), Msg.Id.IntValue);
        AssertEquals('Post-shutdown error -32600', Int64(LSP_ERR_INVALID_REQUEST), Int64(Msg.ErrorCode));
      finally
        if Msg.ErrorData <> nil then Msg.ErrorData.Free();
      end;
    finally
      Frames.Free();
    end;
  finally
    HandlerIntf := nil;
    Handler.Free();
    OutStream.Free();
    InStream.Free();
  end;
end;

procedure TTestLspServer.TestEarlyExitCode;
var
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  ExitCode: Int32;
begin
  { Exit before initialize }
  InputData := FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');
  InStream := TMemoryInputStream.Create(InputData);
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      ExitCode := Server.Run();
      AssertEquals('ExitCode 1 on early exit before init', Int64(1), Int64(ExitCode));
      AssertEquals('State exited', Int64(Ord(ssExited)), Int64(Ord(Server.State)));
    finally
      Server.Free();
    end;
  finally
    OutStream.Free();
    InStream.Free();
  end;

  { Exit after initialize without shutdown }
  InputData :=
    FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');
  InStream := TMemoryInputStream.Create(InputData);
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      ExitCode := Server.Run();
      AssertEquals('ExitCode 1 on exit without shutdown', Int64(1), Int64(ExitCode));
    finally
      Server.Free();
    end;
  finally
    OutStream.Free();
    InStream.Free();
  end;
end;

procedure TTestLspServer.TestPositionEncodingNegotiation;
var
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  Node: TJSONData;
  InitUtf16, InitUtf8: string;
begin
  { Case 1: client only lists utf-16 -> default peUtf16 }
  InitUtf16 := '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"general":{"positionEncodings":["utf-16"]}}}}';
  InStream := TMemoryInputStream.Create('');
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Server.ProcessSingleMessage(InitUtf16);
      AssertEquals('Negotiated peUtf16', Int64(Ord(peUtf16)), Int64(Ord(Server.ClientCaps.PositionEncoding)));
    finally
      Server.Free();
    end;

    Frames := ReadAllFrames(OutStream.ToString());
    try
      AssertEquals('1 frame', Int64(1), Int64(Frames.Count));
      AssertTrue('Parse utf-16 init response', ParseJsonRpcMessage(Frames[0], Msg, ErrCode, ErrMsg));
      try
        Node := Msg.Result.FindPath('capabilities.positionEncoding');
        AssertNotNull('positionEncoding node', Node);
        AssertEquals('utf-16', Node.AsString);
      finally
        if Msg.Result <> nil then Msg.Result.Free();
      end;
    finally
      Frames.Free();
    end;
  finally
    OutStream.Free();
    InStream.Free();
  end;

  { Case 2: client advertises utf-8 + extra capabilities -> peUtf8 }
  InitUtf8 :=
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{' +
    '"general":{"positionEncodings":["utf-8","utf-16"]},' +
    '"textDocument":{' +
    '"diagnostic":{},' +
    '"publishDiagnostics":{"versionSupport":true},' +
    '"hover":{"contentFormat":["markdown","plaintext"]},' +
    '"completion":{"completionItem":{"snippetSupport":true}}' +
    '}}}}';
  InStream := TMemoryInputStream.Create('');
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Server.ProcessSingleMessage(InitUtf8);
      AssertEquals('Negotiated peUtf8', Int64(Ord(peUtf8)), Int64(Ord(Server.ClientCaps.PositionEncoding)));
      AssertTrue('SupportsPullDiagnostics', Server.ClientCaps.SupportsPullDiagnostics);
      AssertTrue('SupportsPublishDiagnosticsVersion', Server.ClientCaps.SupportsPublishDiagnosticsVersion);
      AssertTrue('SupportsMarkdownHover', Server.ClientCaps.SupportsMarkdownHover);
      AssertTrue('SupportsSnippets', Server.ClientCaps.SupportsSnippets);
    finally
      Server.Free();
    end;

    Frames := ReadAllFrames(OutStream.ToString());
    try
      AssertEquals('1 frame', Int64(1), Int64(Frames.Count));
      AssertTrue('Parse utf-8 init response', ParseJsonRpcMessage(Frames[0], Msg, ErrCode, ErrMsg));
      try
        Node := Msg.Result.FindPath('capabilities.positionEncoding');
        AssertNotNull('positionEncoding node', Node);
        AssertEquals('utf-8', Node.AsString);
      finally
        if Msg.Result <> nil then Msg.Result.Free();
      end;
    finally
      Frames.Free();
    end;
  finally
    OutStream.Free();
    InStream.Free();
  end;
end;

procedure TTestLspServer.TestFramedDocumentOpenChangeClose;
var
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Handler: TMockServerHandler;
  HandlerIntf: ILspRequestHandler;
  Server: TLspServer;
  DocId: TFileId;
  Doc: TDocumentRecord;
  ExitCode: Int32;
begin
  { Framed session: initialize -> initialized -> didOpen (CRLF + emoji) ->
    didChange (2 sequential incremental UTF-16 edits around '😀') -> didClose -> shutdown -> exit }
  InputData :=
    FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///emoji.pas","languageId":"blaise","version":1,"text":"line1\r\nA 😀 B\r\nline3"}}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"file:///emoji.pas","version":2},"contentChanges":[' +
      '{"range":{"start":{"line":1,"character":0},"end":{"line":1,"character":1}},"text":"AA"},' +
      '{"range":{"start":{"line":1,"character":6},"end":{"line":1,"character":7}},"text":"BB"}' +
    ']}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didClose","params":{"textDocument":{"uri":"file:///emoji.pas"}}}') +
    FrameMsg('{"jsonrpc":"2.0","id":2,"method":"shutdown","params":null}') +
    FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

  InStream := TMemoryInputStream.Create(InputData);
  OutStream := TMemoryOutputStream.Create();
  Handler := TMockServerHandler.Create();
  HandlerIntf := Handler;
  try
    Server := TLspServer.Create(InStream, OutStream, HandlerIntf);
    try
      ExitCode := Server.Run();
      AssertEquals('Clean shutdown exit code 0', Int64(0), Int64(ExitCode));

      DocId := Server.Documents.FindByUri('file:///emoji.pas');
      AssertTrue('Document interned', DocId > 0);

      AssertEquals('OnDocumentChanged fired twice (open + change)', Int64(2), Int64(Handler.FChangeCount));
      AssertEquals('Two incremental edits around emoji in CRLF applied cleanly',
        'line1'#13#10'AA 😀 BB'#13#10'line3', Handler.FLastChangedText);

      AssertEquals('OnDocumentClosed fired for file', Int64(DocId), Int64(Handler.FClosedFileId));
      Doc := Server.Documents.GetDocument(DocId);
      AssertNotNull('Document record exists', Doc);
      AssertFalse('Document marked closed', Doc.IsOpen);
    finally
      Server.Free();
    end;
  finally
    HandlerIntf := nil;
    Handler.Free();
    OutStream.Free();
    InStream.Free();
  end;
end;

procedure TTestLspServer.TestMalformedJsonBadEnvelopeAndUnknowns;
var
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
begin
  InputData :=
    FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
    FrameMsg('{invalid json...') +
    FrameMsg('{"id":10,"method":"foo"}') +
    FrameMsg('{"jsonrpc":"2.0","id":11,"method":"blaise/unknownMethod","params":{}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"blaise/unknownNotification","params":{}}') +
    FrameMsg('{"jsonrpc":"2.0","id":12,"method":"shutdown","params":null}') +
    FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

  InStream := TMemoryInputStream.Create(InputData);
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      ExitCode := Server.Run();
      AssertEquals('Clean exit code 0', Int64(0), Int64(ExitCode));
    finally
      Server.Free();
    end;

    Frames := ReadAllFrames(OutStream.ToString());
    try
      { Expected 5 frames: init, parse error (-32700), bad envelope (-32600),
        unknown request (-32601), shutdown. Unknown notification emits NOTHING. }
      AssertEquals('5 response frames (unknown notification ignored)', Int64(5), Int64(Frames.Count));

      { Frame 1: malformed JSON -> -32700 }
      AssertTrue('Parse -32700 frame', ParseJsonRpcMessage(Frames[1], Msg, ErrCode, ErrMsg));
      AssertEquals('Parse error kind', Int64(Ord(jrkErrorResponse)), Int64(Ord(Msg.Kind)));
      AssertEquals('Parse error code -32700', Int64(LSP_ERR_PARSE_ERROR), Int64(Msg.ErrorCode));
      if Msg.ErrorData <> nil then Msg.ErrorData.Free();

      { Frame 2: bad envelope -> -32600 }
      AssertTrue('Parse -32600 frame', ParseJsonRpcMessage(Frames[2], Msg, ErrCode, ErrMsg));
      AssertEquals('Invalid request kind', Int64(Ord(jrkErrorResponse)), Int64(Ord(Msg.Kind)));
      AssertEquals('Invalid request code -32600', Int64(LSP_ERR_INVALID_REQUEST), Int64(Msg.ErrorCode));
      if Msg.ErrorData <> nil then Msg.ErrorData.Free();

      { Frame 3: unknown request -> -32601 }
      AssertTrue('Parse -32601 frame', ParseJsonRpcMessage(Frames[3], Msg, ErrCode, ErrMsg));
      AssertEquals('Method not found kind', Int64(Ord(jrkErrorResponse)), Int64(Ord(Msg.Kind)));
      AssertEquals('Method not found id 11', Int64(11), Msg.Id.IntValue);
      AssertEquals('Method not found code -32601', Int64(LSP_ERR_METHOD_NOT_FOUND), Int64(Msg.ErrorCode));
      if Msg.ErrorData <> nil then Msg.ErrorData.Free();

      { Frame 4: shutdown null }
      AssertTrue('Parse shutdown frame', ParseJsonRpcMessage(Frames[4], Msg, ErrCode, ErrMsg));
      AssertEquals('Shutdown id 12', Int64(12), Msg.Id.IntValue);
      AssertTrue('Shutdown null result', (Msg.Result <> nil) and Msg.Result.IsNull());
      if Msg.Result <> nil then Msg.Result.Free();
    finally
      Frames.Free();
    end;
  finally
    OutStream.Free();
    InStream.Free();
  end;
end;

procedure TTestLspServer.TestCancelRequestNumericAndStringIds;
var
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Handler: TMockServerHandler;
  HandlerIntf: ILspRequestHandler;
  Server: TLspServer;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
begin
  InputData :=
    FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":999}}') +
    FrameMsg('{"jsonrpc":"2.0","id":42,"method":"test/cancelNum","params":{}}') +
    FrameMsg('{"jsonrpc":"2.0","id":"req-abc","method":"test/cancelStr","params":{}}') +
    FrameMsg('{"jsonrpc":"2.0","id":2,"method":"shutdown","params":null}') +
    FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

  InStream := TMemoryInputStream.Create(InputData);
  OutStream := TMemoryOutputStream.Create();
  Handler := TMockServerHandler.Create();
  HandlerIntf := Handler;
  try
    Server := TLspServer.Create(InStream, OutStream, HandlerIntf);
    Handler.FServer := Server;
    try
      ExitCode := Server.Run();
      AssertEquals('Clean exit code 0', Int64(0), Int64(ExitCode));
      AssertTrue('Numeric request token cancelled', Handler.FObservedCancelledNum);
      AssertTrue('String request token cancelled', Handler.FObservedCancelledStr);
    finally
      Handler.FServer := nil;
      Server.Free();
    end;

    Frames := ReadAllFrames(OutStream.ToString());
    try
      { Expected 4 frames: init, cancelNum (-32800), cancelStr (-32800), shutdown }
      AssertEquals('4 response frames', Int64(4), Int64(Frames.Count));

      { Frame 1: numeric ID 42 cancelled -> -32800 }
      AssertTrue('Parse numeric cancel response', ParseJsonRpcMessage(Frames[1], Msg, ErrCode, ErrMsg));
      AssertEquals('Numeric cancel error kind', Int64(Ord(jrkErrorResponse)), Int64(Ord(Msg.Kind)));
      AssertEquals('Numeric cancel id kind', Int64(Ord(jikInt)), Int64(Ord(Msg.Id.Kind)));
      AssertEquals('Numeric cancel id 42', Int64(42), Msg.Id.IntValue);
      AssertEquals('Numeric cancel code -32800', Int64(LSP_ERR_REQUEST_CANCELLED), Int64(Msg.ErrorCode));
      if Msg.ErrorData <> nil then Msg.ErrorData.Free();

      { Frame 2: string ID "req-abc" cancelled -> -32800 }
      AssertTrue('Parse string cancel response', ParseJsonRpcMessage(Frames[2], Msg, ErrCode, ErrMsg));
      AssertEquals('String cancel error kind', Int64(Ord(jrkErrorResponse)), Int64(Ord(Msg.Kind)));
      AssertEquals('String cancel id kind', Int64(Ord(jikString)), Int64(Ord(Msg.Id.Kind)));
      AssertEquals('String cancel id req-abc', 'req-abc', Msg.Id.StrValue);
      AssertEquals('String cancel code -32800', Int64(LSP_ERR_REQUEST_CANCELLED), Int64(Msg.ErrorCode));
      if Msg.ErrorData <> nil then Msg.ErrorData.Free();
    finally
      Frames.Free();
    end;
  finally
    HandlerIntf := nil;
    Handler.Free();
    OutStream.Free();
    InStream.Free();
  end;
end;

procedure TTestLspServer.TestPublishDiagnosticsUtf16Utf8AndClear;
var
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  DocId: TFileId;
  Diags, EmptyDiags: array of TLspDiagnostic;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  SampleText: string;
  Node, DiagsNode, RelNode: TJSONData;
begin
  { Bytes:
      0..9:  'var s := ''' (10 ASCII bytes)
      10..13: '😀'         (4 UTF-8 bytes, 2 UTF-16 units)
      14..16: '''; '       (3 ASCII bytes)
      17:     'x'          (UTF-16 col 15, UTF-8 col 17)
      18..22: ' := 1;' }
  SampleText := 'var s := ' + #39 + '😀' + #39 + '; x := 1;';

  { --- Subtest 1: UTF-16 (default) + relatedInformation + empty clear + refresh --- }
  InStream := TMemoryInputStream.Create('');
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      DocId := Server.Documents.DidOpen('file:///diag.pas', 'blaise', 1, SampleText);

      SetLength(Diags, 1);
      Diags[0].FileId := DocId;
      Diags[0].Span := MakeByteSpan(17, 18);
      Diags[0].Severity := LSP_DIAG_WARNING;
      Diags[0].Code := 'W001';
      Diags[0].Source := 'blaise';
      Diags[0].Message := 'unused variable x';
      SetLength(Diags[0].Related, 1);
      Diags[0].Related[0].FileId := DocId;
      Diags[0].Related[0].Span := MakeByteSpan(4, 5);
      Diags[0].Related[0].Message := 'declared here';

      Server.PublishDiagnostics('file:///diag.pas', 1, True, Diags);

      SetLength(EmptyDiags, 0);
      Server.PublishDiagnostics('file:///diag.pas', 2, True, EmptyDiags);

      Server.RequestDiagnosticRefresh();
    finally
      Server.Free();
    end;

    Frames := ReadAllFrames(OutStream.ToString());
    try
      AssertEquals('3 frames (utf16 diag, empty clear, refresh)', Int64(3), Int64(Frames.Count));

      { Frame 0: UTF-16 publishDiagnostics }
      AssertTrue('Parse UTF-16 diagnostics', ParseJsonRpcMessage(Frames[0], Msg, ErrCode, ErrMsg));
      try
        AssertEquals('Notification kind', Int64(Ord(jrkNotification)), Int64(Ord(Msg.Kind)));
        AssertEquals('textDocument/publishDiagnostics', Msg.Method);
        AssertNotNull('Params present', Msg.Params);

        AssertEquals('file:///diag.pas', Msg.Params.FindPath('uri').AsString);
        AssertEquals(Int64(1), Msg.Params.FindPath('version').AsInt64);

        DiagsNode := Msg.Params.FindPath('diagnostics');
        AssertNotNull('diagnostics array present', DiagsNode);
        AssertEquals('diagnostics count 1', Int64(1), Int64(DiagsNode.Count));

        AssertEquals('UTF-16 start line', Int64(0), Msg.Params.FindPath('diagnostics[0].range.start.line').AsInt64);
        AssertEquals('UTF-16 start char 15', Int64(15), Msg.Params.FindPath('diagnostics[0].range.start.character').AsInt64);
        AssertEquals('UTF-16 end line', Int64(0), Msg.Params.FindPath('diagnostics[0].range.end.line').AsInt64);
        AssertEquals('UTF-16 end char 16', Int64(16), Msg.Params.FindPath('diagnostics[0].range.end.character').AsInt64);

        AssertEquals('severity warning', Int64(LSP_DIAG_WARNING), Msg.Params.FindPath('diagnostics[0].severity').AsInt64);
        AssertEquals('W001', Msg.Params.FindPath('diagnostics[0].code').AsString);
        AssertEquals('blaise', Msg.Params.FindPath('diagnostics[0].source').AsString);
        AssertEquals('unused variable x', Msg.Params.FindPath('diagnostics[0].message').AsString);

        RelNode := Msg.Params.FindPath('diagnostics[0].relatedInformation');
        AssertNotNull('relatedInformation present', RelNode);
        AssertEquals('relatedInformation count 1', Int64(1), Int64(RelNode.Count));
        AssertEquals('file:///diag.pas', Msg.Params.FindPath('diagnostics[0].relatedInformation[0].location.uri').AsString);
        AssertEquals('related start char 4', Int64(4), Msg.Params.FindPath('diagnostics[0].relatedInformation[0].location.range.start.character').AsInt64);
        AssertEquals('related end char 5', Int64(5), Msg.Params.FindPath('diagnostics[0].relatedInformation[0].location.range.end.character').AsInt64);
        AssertEquals('declared here', Msg.Params.FindPath('diagnostics[0].relatedInformation[0].message').AsString);
      finally
        if Msg.Params <> nil then Msg.Params.Free();
      end;

      { Frame 1: empty diagnostics clear }
      AssertTrue('Parse empty diagnostics clear', ParseJsonRpcMessage(Frames[1], Msg, ErrCode, ErrMsg));
      try
        AssertEquals('textDocument/publishDiagnostics', Msg.Method);
        AssertEquals('file:///diag.pas', Msg.Params.FindPath('uri').AsString);
        AssertEquals(Int64(2), Msg.Params.FindPath('version').AsInt64);
        DiagsNode := Msg.Params.FindPath('diagnostics');
        AssertNotNull('empty diagnostics array present', DiagsNode);
        AssertEquals('empty diagnostics JSONType array', Int64(Ord(jtArray)), Int64(Ord(DiagsNode.JSONType)));
        AssertEquals('empty diagnostics count 0', Int64(0), Int64(DiagsNode.Count));
      finally
        if Msg.Params <> nil then Msg.Params.Free();
      end;

      { Frame 2: workspace/diagnostic/refresh request }
      AssertTrue('Parse diagnostic refresh request', ParseJsonRpcMessage(Frames[2], Msg, ErrCode, ErrMsg));
      try
        AssertEquals('Request kind', Int64(Ord(jrkRequest)), Int64(Ord(Msg.Kind)));
        AssertEquals('workspace/diagnostic/refresh', Msg.Method);
        AssertEquals('Server request id 1', Int64(1), Msg.Id.IntValue);
      finally
        if Msg.Params <> nil then Msg.Params.Free();
      end;
    finally
      Frames.Free();
    end;
  finally
    OutStream.Free();
    InStream.Free();
  end;

  { --- Subtest 2: UTF-8 negotiated position encoding --- }
  InStream := TMemoryInputStream.Create('');
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Server.ProcessSingleMessage('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"general":{"positionEncodings":["utf-8"]}}}}');
      DocId := Server.Documents.DidOpen('file:///diag.pas', 'blaise', 1, SampleText);

      SetLength(Diags, 1);
      Diags[0].FileId := DocId;
      Diags[0].Span := MakeByteSpan(17, 18);
      Diags[0].Severity := LSP_DIAG_ERROR;
      Diags[0].Code := '';
      Diags[0].Source := '';
      Diags[0].Message := 'utf8 check';
      SetLength(Diags[0].Related, 0);

      Server.PublishDiagnostics('file:///diag.pas', 1, False, Diags);
    finally
      Server.Free();
    end;

    Frames := ReadAllFrames(OutStream.ToString());
    try
      AssertEquals('2 frames (init + utf8 diag)', Int64(2), Int64(Frames.Count));
      AssertTrue('Parse UTF-8 diagnostics', ParseJsonRpcMessage(Frames[1], Msg, ErrCode, ErrMsg));
      try
        AssertEquals('textDocument/publishDiagnostics', Msg.Method);
        Node := Msg.Params.FindPath('version');
        AssertNull('version omitted when AHasVersion is False', Node);
        AssertEquals('UTF-8 start char 17', Int64(17), Msg.Params.FindPath('diagnostics[0].range.start.character').AsInt64);
        AssertEquals('UTF-8 end char 18', Int64(18), Msg.Params.FindPath('diagnostics[0].range.end.character').AsInt64);
        AssertEquals('default source blaise', 'blaise', Msg.Params.FindPath('diagnostics[0].source').AsString);
      finally
        if Msg.Params <> nil then Msg.Params.Free();
      end;
    finally
      Frames.Free();
    end;
  finally
    OutStream.Free();
    InStream.Free();
  end;
end;

procedure TTestLspServer.TestWorkspaceNotifications;
var
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Handler: TMockServerHandler;
  HandlerIntf: ILspRequestHandler;
  Server: TLspServer;
  ExitCode: Int32;
begin
  InputData :=
    FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"workspaceFolders":[{"uri":"file:///ws1","name":"ws1"}],"capabilities":{}}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"workspace/didChangeWorkspaceFolders","params":{"event":{"added":[{"uri":"file:///ws2","name":"ws2"}],"removed":[{"uri":"file:///ws1","name":"ws1"}]}}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{"settings":{"blaise":{"strict":true}}}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"workspace/didChangeWatchedFiles","params":{"changes":[{"uri":"file:///nonexistent.pas","type":2}]}}') +
    FrameMsg('{"jsonrpc":"2.0","id":2,"method":"shutdown","params":null}') +
    FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

  InStream := TMemoryInputStream.Create(InputData);
  OutStream := TMemoryOutputStream.Create();
  Handler := TMockServerHandler.Create();
  HandlerIntf := Handler;
  try
    Server := TLspServer.Create(InStream, OutStream, HandlerIntf);
    try
      ExitCode := Server.Run();
      AssertEquals('Clean exit code 0', Int64(0), Int64(ExitCode));
      AssertEquals('1 workspace folder remaining', Int64(1), Int64(Server.WorkspaceFolders.Count));
      AssertEquals('Remaining folder is ws2', 'file:///ws2', Server.WorkspaceFolders[0]);
      AssertEquals('Handler saw 1 added', Int64(1), Int64(Handler.FLastAddedCount));
      AssertEquals('Handler saw 1 removed', Int64(1), Int64(Handler.FLastRemovedCount));
    finally
      Server.Free();
    end;
  finally
    HandlerIntf := nil;
    Handler.Free();
    OutStream.Free();
    InStream.Free();
  end;
end;

procedure TTestLspServer.TestFramingErrorStopsCleanly;
var
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  ExitCode: Int32;
begin
  InStream := TMemoryInputStream.Create('Content-Length: 500'#13#10#13#10'truncated');
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      ExitCode := Server.Run();
      AssertEquals('Framing error stops loop with exit code 1', Int64(1), Int64(ExitCode));
      AssertEquals('State not exited cleanly', Int64(Ord(ssUninitialized)), Int64(Ord(Server.State)));
    finally
      Server.Free();
    end;
  finally
    OutStream.Free();
    InStream.Free();
  end;
end;

initialization
  RegisterTest(TTestLspServer);

end.
