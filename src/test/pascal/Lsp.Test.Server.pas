{
  ja
  blaise-lsp - Protocol transcript and server lifecycle unit tests.
}
unit Lsp.Test.Server;

interface

uses
  SysUtils, Classes, Generics.Collections,
  blaise.testing,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Server;

type
  TTestLspServer = class(TTestCase)
  published
    procedure TestPreInitializeRejected;
    procedure TestLifecycleAndShutdown;
    procedure TestEarlyExitCode;
    procedure TestPositionEncodingNegotiation;
    procedure TestDocumentOpenChangeClose;
    procedure TestMalformedJsonAndErrors;
    procedure TestCancelRequest;
  end;

implementation

uses
  Json.Types, Json.Parser;

procedure TTestLspServer.TestPreInitializeRejected;
var
  InMem, OutMem: TMemoryStream;
  Server: TLspServer;
  Req, Resp: string;
  Reader: TLspFrameReader;
  Status: TLspFrameStatus;
begin
  InMem := TMemoryStream.Create();
  OutMem := TMemoryStream.Create();
  try
    Req := '{"jsonrpc":"2.0","id":1,"method":"textDocument/hover","params":{}}';
    InMem.Write(Pointer(Req), Length(Req));
    InMem.Position := 0;

    Server := TLspServer.Create(InMem, OutMem, nil);
    try
      { Process single message without initialize }
      Server.ProcessSingleMessage(Req);
    finally
      Server.Free();
    end;

    OutMem.Position := 0;
    Reader := TLspFrameReader.Create(OutMem);
    try
      Status := Reader.ReadFrame(Resp);
      AssertEquals('frOk', Ord(frOk), Ord(Status));
      AssertTrue('Contains error -32002', Pos('-32002', Resp) > 0);
    finally
      Reader.Free();
    end;
  finally
    OutMem.Free();
    InMem.Free();
  end;
end;

procedure TTestLspServer.TestLifecycleAndShutdown;
var
  InMem, OutMem: TMemoryStream;
  Server: TLspServer;
  InitReq, InitdNotif, ShutdownReq, ExitNotif: string;
  Reader: TLspFrameReader;
  Resp: string;
begin
  InMem := TMemoryStream.Create();
  OutMem := TMemoryStream.Create();
  try
    InitReq := '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}';
    InitdNotif := '{"jsonrpc":"2.0","method":"initialized","params":{}}';
    ShutdownReq := '{"jsonrpc":"2.0","id":2,"method":"shutdown","params":null}';
    ExitNotif := '{"jsonrpc":"2.0","method":"exit","params":null}';

    Server := TLspServer.Create(InMem, OutMem, nil);
    try
      Server.ProcessSingleMessage(InitReq);
      Server.ProcessSingleMessage(InitdNotif);
      Server.ProcessSingleMessage(ShutdownReq);
      Server.ProcessSingleMessage(ExitNotif);
      
      AssertEquals('ExitCode 0 after proper shutdown', 0, Server.ExitCode);
      AssertEquals('State exited', Ord(ssExited), Ord(Server.State));
    finally
      Server.Free();
    end;
  finally
    OutMem.Free();
    InMem.Free();
  end;
end;

procedure TTestLspServer.TestEarlyExitCode;
var
  Server: TLspServer;
  InMem, OutMem: TMemoryStream;
  ExitNotif: string;
begin
  InMem := TMemoryStream.Create();
  OutMem := TMemoryStream.Create();
  try
    ExitNotif := '{"jsonrpc":"2.0","method":"exit","params":null}';
    Server := TLspServer.Create(InMem, OutMem, nil);
    try
      Server.ProcessSingleMessage(ExitNotif);
      AssertEquals('ExitCode 1 on early exit without shutdown', 1, Server.ExitCode);
    finally
      Server.Free();
    end;
  finally
    OutMem.Free();
    InMem.Free();
  end;
end;

procedure TTestLspServer.TestPositionEncodingNegotiation;
var
  Server: TLspServer;
  InMem, OutMem: TMemoryStream;
  InitReq: string;
begin
  InMem := TMemoryStream.Create();
  OutMem := TMemoryStream.Create();
  try
    { Client advertises utf-8 preference }
    InitReq := '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"general":{"positionEncodings":["utf-8","utf-16"]}}}}';
    Server := TLspServer.Create(InMem, OutMem, nil);
    try
      Server.ProcessSingleMessage(InitReq);
      AssertEquals('Negotiated peUtf8', Ord(peUtf8), Ord(Server.ClientCaps.PositionEncoding));
    finally
      Server.Free();
    end;
  finally
    OutMem.Free();
    InMem.Free();
  end;
end;

procedure TTestLspServer.TestDocumentOpenChangeClose;
var
  Server: TLspServer;
  InMem, OutMem: TMemoryStream;
  OpenMsg, ChangeMsg, CloseMsg: string;
  DocId: TFileId;
  Doc: TDocumentRecord;
begin
  InMem := TMemoryStream.Create();
  OutMem := TMemoryStream.Create();
  try
    OpenMsg := '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///test.pas","languageId":"pascal","version":1,"text":"program Test;\nbegin\n  WriteLn(''Hello 😀'');\nend."}}}';
    ChangeMsg := '{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"file:///test.pas","version":2},"contentChanges":[{"text":"program TestModified;\n"}]}}';
    CloseMsg := '{"jsonrpc":"2.0","method":"textDocument/didClose","params":{"textDocument":{"uri":"file:///test.pas"}}}';

    Server := TLspServer.Create(InMem, OutMem, nil);
    try
      Server.ProcessSingleMessage(OpenMsg);
      DocId := Server.Documents.FindByUri('file:///test.pas');
      AssertTrue('Document is opened', DocId > 0);

      Server.ProcessSingleMessage(ChangeMsg);
      Doc := Server.Documents.GetDocument(DocId);
      AssertTrue('Text updated', Pos('TestModified', Doc.Text) > 0);

      Server.ProcessSingleMessage(CloseMsg);
      Doc := Server.Documents.GetDocument(DocId);
      AssertTrue('Document closed', not Doc.IsOpen);
    finally
      Server.Free();
    end;
  finally
    OutMem.Free();
    InMem.Free();
  end;
end;

procedure TTestLspServer.TestMalformedJsonAndErrors;
var
  Server: TLspServer;
  InMem, OutMem: TMemoryStream;
  BadJson: string;
  Reader: TLspFrameReader;
  Resp: string;
begin
  InMem := TMemoryStream.Create();
  OutMem := TMemoryStream.Create();
  try
    BadJson := '{invalid json...';
    Server := TLspServer.Create(InMem, OutMem, nil);
    try
      Server.ProcessSingleMessage(BadJson);
    finally
      Server.Free();
    end;

    OutMem.Position := 0;
    Reader := TLspFrameReader.Create(OutMem);
    try
      Reader.ReadFrame(Resp);
      AssertTrue('Returns parse error -32700', Pos('-32700', Resp) > 0);
    finally
      Reader.Free();
    end;
  finally
    OutMem.Free();
    InMem.Free();
  end;
end;

procedure TTestLspServer.TestCancelRequest;
var
  Server: TLspServer;
  InMem, OutMem: TMemoryStream;
  CancelMsg: string;
begin
  InMem := TMemoryStream.Create();
  OutMem := TMemoryStream.Create();
  try
    CancelMsg := '{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":123}}';
    Server := TLspServer.Create(InMem, OutMem, nil);
    try
      { Should handle cancellation safely without crashing }
      Server.ProcessSingleMessage(CancelMsg);
    finally
      Server.Free();
    end;
  finally
    OutMem.Free();
    InMem.Free();
  end;
end;

initialization
  RegisterTest(TTestLspServer);

end.
