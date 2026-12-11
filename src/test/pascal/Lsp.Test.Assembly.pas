{
  blaise-lsp - Composite fan-out refusal-preservation tests.

  A leaf that refuses a request (rename collision, no target, bad
  identifier) reports False with its own error code and message. Later
  leaves reset the out-params to the method-not-found default on entry,
  which used to clobber the refusal into a -32601. These tests pin the
  fan-out contract: the first refusal survives when no leaf answers, a
  True answer still wins, and unknown methods still report
  method-not-found.
}
unit Lsp.Test.Assembly;

interface

implementation

uses
  SysUtils, Classes,
  blaise.testing,
  Json.Types,
  Lsp.Types, Lsp.Transport, Lsp.Server, Lsp.Ide;

type
  { Reports False with a refusal error, like a rename leaf refusing a
    collision. }
  TRefusingLeaf = class(ILspRequestHandler)
  public
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
  end;

  { Mimics leaf entry: resets the out-params to the method-not-found
    default and reports False. }
  TResettingLeaf = class(ILspRequestHandler)
  public
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
  end;

  { Answers True with an empty object result. }
  TAnsweringLeaf = class(ILspRequestHandler)
  public
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
  end;

  TTestAssembly = class(TTestCase)
  published
    procedure TestRefusalSurvivesLaterLeaves;
    procedure TestAnswerStillWins;
    procedure TestUnknownMethodStaysNotFound;
  end;

procedure TRefusingLeaf.PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
begin
end;

function TRefusingLeaf.HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
begin
  AResult := nil;
  AErrCode := LSP_ERR_REQUEST_FAILED;
  AErrMsg := 'New name collides with an existing declaration';
  Result := False;
end;

procedure TRefusingLeaf.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
begin
end;

procedure TRefusingLeaf.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
end;

procedure TRefusingLeaf.OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
begin
end;

procedure TResettingLeaf.PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
begin
end;

function TResettingLeaf.HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  Result := False;
end;

procedure TResettingLeaf.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
begin
end;

procedure TResettingLeaf.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
end;

procedure TResettingLeaf.OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
begin
end;

procedure TAnsweringLeaf.PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
begin
end;

function TAnsweringLeaf.HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
begin
  AResult := TJSONObject.Create();
  AErrCode := 0;
  AErrMsg := '';
  Result := True;
end;

procedure TAnsweringLeaf.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
begin
end;

procedure TAnsweringLeaf.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
end;

procedure TAnsweringLeaf.OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
begin
end;

procedure TTestAssembly.TestRefusalSurvivesLaterLeaves;
var
  Composite: TIdeCompositeHandler;
  Res: TJSONData;
  Code: Int32;
  Msg: string;
  Handled: Boolean;
begin
  Composite := TIdeCompositeHandler.Create();
  try
    Composite.Add(TRefusingLeaf.Create() as ILspRequestHandler);
    Composite.Add(TResettingLeaf.Create() as ILspRequestHandler);
    Composite.Add(TResettingLeaf.Create() as ILspRequestHandler);
    Res := nil;
    Handled := Composite.HandleRequest('textDocument/rename', nil, nil, Res, Code, Msg);
    AssertFalse('Refused request reports unhandled', Handled);
    AssertEquals('Refusal code preserved', Int64(LSP_ERR_REQUEST_FAILED), Int64(Code));
    AssertEquals('Refusal message preserved', 'New name collides with an existing declaration', Msg);
    AssertTrue('No result on refusal', Res = nil);
  finally
    Composite.Free();
  end;
end;

procedure TTestAssembly.TestAnswerStillWins;
var
  Composite: TIdeCompositeHandler;
  Res: TJSONData;
  Code: Int32;
  Msg: string;
  Handled: Boolean;
begin
  Composite := TIdeCompositeHandler.Create();
  try
    Composite.Add(TRefusingLeaf.Create() as ILspRequestHandler);
    Composite.Add(TAnsweringLeaf.Create() as ILspRequestHandler);
    Res := nil;
    Handled := Composite.HandleRequest('textDocument/rename', nil, nil, Res, Code, Msg);
    AssertTrue('Answering leaf wins', Handled);
    AssertTrue('Answer carries a result', Res <> nil);
    Res.Free();
  finally
    Composite.Free();
  end;
end;

procedure TTestAssembly.TestUnknownMethodStaysNotFound;
var
  Composite: TIdeCompositeHandler;
  Res: TJSONData;
  Code: Int32;
  Msg: string;
  Handled: Boolean;
begin
  Composite := TIdeCompositeHandler.Create();
  try
    Composite.Add(TResettingLeaf.Create() as ILspRequestHandler);
    Res := nil;
    Handled := Composite.HandleRequest('unknown/method', nil, nil, Res, Code, Msg);
    AssertFalse('Unknown method reports unhandled', Handled);
    AssertEquals('Unknown method code', Int64(LSP_ERR_METHOD_NOT_FOUND), Int64(Code));
    AssertEquals('Unknown method message', 'Method not found: unknown/method', Msg);
  finally
    Composite.Free();
  end;
end;

initialization
  RegisterTest(TTestAssembly);

end.
