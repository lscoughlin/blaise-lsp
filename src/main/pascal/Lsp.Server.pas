{
  "blaise-lsp - Server and protocol engine design"
}
unit Lsp.Server;

interface

uses
  SysUtils, Classes, Streams, StrUtils, Generics.Collections, Json.Types, Json.Parser, Json.Writer,
  Lsp.Types, Lsp.Transport, Lsp.Text;

type
  TServerState = (
    ssUninitialized,
    ssInitialized,
    ssShutdown,
    ssExited
  );

  TClientCapabilities = class
  private
    FPositionEncoding: TPositionEncoding;
    FSupportsPullDiagnostics: Boolean;
    FSupportsWorkspaceDiagnostics: Boolean;
    FSupportsPublishDiagnosticsVersion: Boolean;
    FSupportsSnippets: Boolean;
    FSupportsMarkdownHover: Boolean;
    FSupportsHierarchicalDocumentSymbols: Boolean;
    FSupportsLocationLink: Boolean;
    FSupportsWorkDoneProgress: Boolean;
    FSupportsVersionedDocumentChanges: Boolean;
    FSupportsResourceOperations: Boolean;
    FSupportsDynamicFileWatchers: Boolean;
    FSupportsCompletionResolve: Boolean;
    FSupportsCodeActionResolve: Boolean;
    FSemanticTokenTypes: TStringList;
    FSemanticTokenModifiers: TStringList;
  public
    constructor Create;
    destructor Destroy; override;
    procedure ParseFromInitialize(AParams: TJSONObject);

    property PositionEncoding: TPositionEncoding read FPositionEncoding write FPositionEncoding;
    property SupportsPullDiagnostics: Boolean read FSupportsPullDiagnostics write FSupportsPullDiagnostics;
    property SupportsWorkspaceDiagnostics: Boolean read FSupportsWorkspaceDiagnostics write FSupportsWorkspaceDiagnostics;
    property SupportsPublishDiagnosticsVersion: Boolean read FSupportsPublishDiagnosticsVersion write FSupportsPublishDiagnosticsVersion;
    property SupportsSnippets: Boolean read FSupportsSnippets write FSupportsSnippets;
    property SupportsMarkdownHover: Boolean read FSupportsMarkdownHover write FSupportsMarkdownHover;
    property SupportsHierarchicalDocumentSymbols: Boolean read FSupportsHierarchicalDocumentSymbols write FSupportsHierarchicalDocumentSymbols;
    property SupportsLocationLink: Boolean read FSupportsLocationLink write FSupportsLocationLink;
    property SupportsWorkDoneProgress: Boolean read FSupportsWorkDoneProgress write FSupportsWorkDoneProgress;
    property SupportsVersionedDocumentChanges: Boolean read FSupportsVersionedDocumentChanges write FSupportsVersionedDocumentChanges;
    property SupportsResourceOperations: Boolean read FSupportsResourceOperations write FSupportsResourceOperations;
    property SupportsDynamicFileWatchers: Boolean read FSupportsDynamicFileWatchers write FSupportsDynamicFileWatchers;
    property SupportsCompletionResolve: Boolean read FSupportsCompletionResolve write FSupportsCompletionResolve;
    property SupportsCodeActionResolve: Boolean read FSupportsCodeActionResolve write FSupportsCodeActionResolve;
    property SemanticTokenTypes: TStringList read FSemanticTokenTypes;
    property SemanticTokenModifiers: TStringList read FSemanticTokenModifiers;
  end;

  ILspRequestHandler = interface
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
  end;

  TLspServer = class
  private
    FDocuments: TDocumentStore;
    FReader: TLspFrameReader;
    FWriter: TLspFrameWriter;
    FClientCaps: TClientCapabilities;
    FState: TServerState;
    FExitCode: Int32;
    FWorkspaceFolders: TStringList;
    FRootUri: string;
    FActiveRequests: TDictionary<string, TCancelToken>;
    FActiveRequestsLock: TCriticalSection;
    FHandler: ILspRequestHandler;
    FNextServerReqId: Int64;
    
    function HandleInitialize(const AId: TJsonRpcId; AParams: TJSONData): string;
    function HandleInitialized(AParams: TJSONData): string;
    function HandleShutdown(const AId: TJsonRpcId): string;
    function HandleExit: string;
    function HandleCancelRequest(AParams: TJSONData): string;
    function HandleDidOpen(AParams: TJSONData): string;
    function HandleDidChange(AParams: TJSONData): string;
    function HandleDidSave(AParams: TJSONData): string;
    function HandleDidClose(AParams: TJSONData): string;
    function HandleWorkspaceFolders(AParams: TJSONData): string;
    function HandleDidChangeWatchedFiles(AParams: TJSONData): string;
    
    procedure RegisterActiveRequest(const AIdKey: string; AToken: TCancelToken);
    procedure UnregisterActiveRequest(const AIdKey: string);
  public
    constructor Create(AInStream: TInputStream; AOutStream: TOutputStream; AHandler: ILspRequestHandler = nil);
    destructor Destroy; override;

    function ProcessSingleMessage(const ABody: string): Boolean;
    function Run(): Int32;

    procedure PublishDiagnostics(const AUri: string; AVersion: Int64; AHasVersion: Boolean; const ADiags: array of TLspDiagnostic);
    procedure RequestDiagnosticRefresh();

    property Documents: TDocumentStore read FDocuments;
    property ClientCaps: TClientCapabilities read FClientCaps;
    property State: TServerState read FState;
    property ExitCode: Int32 read FExitCode;
    property WorkspaceFolders: TStringList read FWorkspaceFolders;
    property RootUri: string read FRootUri;
    property Handler: ILspRequestHandler read FHandler write FHandler;
    property Writer: TLspFrameWriter read FWriter;
  end;

implementation

{ TClientCapabilities }

constructor TClientCapabilities.Create;
begin
  inherited Create();
  FPositionEncoding := peUtf16;
  FSupportsPullDiagnostics := False;
  FSupportsWorkspaceDiagnostics := False;
  FSupportsPublishDiagnosticsVersion := False;
  FSupportsSnippets := False;
  FSupportsMarkdownHover := False;
  FSupportsHierarchicalDocumentSymbols := False;
  FSupportsLocationLink := False;
  FSupportsWorkDoneProgress := False;
  FSupportsVersionedDocumentChanges := False;
  FSupportsResourceOperations := False;
  FSupportsDynamicFileWatchers := False;
  FSupportsCompletionResolve := False;
  FSupportsCodeActionResolve := False;
  FSemanticTokenTypes := TStringList.Create();
  FSemanticTokenModifiers := TStringList.Create();
end;

destructor TClientCapabilities.Destroy;
begin
  FSemanticTokenTypes.Free();
  FSemanticTokenModifiers.Free();
  inherited Destroy();
end;

procedure TClientCapabilities.ParseFromInitialize(AParams: TJSONObject);
var
  GeneralObj, CapsObj, TextDocObj, GenEncArr, Item: TJSONData;
  I: Int;
  EncStr: string;
begin
  if AParams = nil then
    Exit;
    
  CapsObj := AParams.FindPath('capabilities');
  if (CapsObj <> nil) and (CapsObj is TJSONObject) then
  begin
    { positionEncodings in general }
    GeneralObj := CapsObj.FindPath('general');
    if (GeneralObj <> nil) and (GeneralObj is TJSONObject) then
    begin
      GenEncArr := GeneralObj.FindPath('positionEncodings');
      if (GenEncArr <> nil) and (GenEncArr is TJSONArray) then
      begin
        for I := 0 to TJSONArray(GenEncArr).Count - 1 do
        begin
          Item := TJSONArray(GenEncArr).Items[I];
          if Item is TJSONString then
          begin
            EncStr := TJSONString(Item).Value;
            if EncStr = 'utf-8' then
            begin
              FPositionEncoding := peUtf8;
              Break;
            end;
          end;
        end;
      end;
    end;

    TextDocObj := CapsObj.FindPath('textDocument');
    if (TextDocObj <> nil) and (TextDocObj is TJSONObject) then
    begin
      if TextDocObj.FindPath('diagnostic') <> nil then
        FSupportsPullDiagnostics := True;
      if TextDocObj.FindPath('synchronization.didSave') <> nil then
        { sync save };
    end;
  end;
end;

{ TLspServer }

constructor TLspServer.Create(AInStream: TInputStream; AOutStream: TOutputStream; AHandler: ILspRequestHandler);
begin
  inherited Create();
  FDocuments := TDocumentStore.Create();
  FReader := TLspFrameReader.Create(AInStream);
  FWriter := TLspFrameWriter.Create(AOutStream);
  FClientCaps := TClientCapabilities.Create();
  FState := ssUninitialized;
  FExitCode := 0;
  FWorkspaceFolders := TStringList.Create();
  FRootUri := '';
  FActiveRequests := TDictionary<string, TCancelToken>.Create();
  FActiveRequestsLock := TCriticalSection.Create();
  FHandler := AHandler;
  FNextServerReqId := 1;
end;

destructor TLspServer.Destroy;
begin
  FActiveRequestsLock.Free();
  FActiveRequests.Free();
  FWorkspaceFolders.Free();
  FClientCaps.Free();
  FWriter.Free();
  FReader.Free();
  FDocuments.Free();
  inherited Destroy();
end;

procedure TLspServer.RegisterActiveRequest(const AIdKey: string; AToken: TCancelToken);
begin
  FActiveRequestsLock.Enter();
  try
    FActiveRequests.AddOrSetValue(AIdKey, AToken);
  finally
    FActiveRequestsLock.Leave();
  end;
end;

procedure TLspServer.UnregisterActiveRequest(const AIdKey: string);
begin
  FActiveRequestsLock.Enter();
  try
    FActiveRequests.Remove(AIdKey);
  finally
    FActiveRequestsLock.Leave();
  end;
end;

function TLspServer.HandleInitialize(const AId: TJsonRpcId; AParams: TJSONData): string;
var
  RootUriNode, RootPathNode, FoldersNode, Item: TJSONData;
  I: Int;
  RespObj: TJSONObject;
  CapsObj: TJSONObject;
  ServerInfoObj: TJSONObject;
  TextDocSyncObj: TJSONObject;
begin
  if FState <> ssUninitialized then
    Exit(BuildErrorJson(AId, LSP_ERR_INVALID_REQUEST, 'Server already initialized'));

  if AParams is TJSONObject then
  begin
    FClientCaps.ParseFromInitialize(TJSONObject(AParams));
    
    RootUriNode := TJSONObject(AParams).FindPath('rootUri');
    if RootUriNode is TJSONString then
      FRootUri := TJSONString(RootUriNode).Value;
      
    if FRootUri = '' then
    begin
      RootPathNode := TJSONObject(AParams).FindPath('rootPath');
      if RootPathNode is TJSONString then
        FRootUri := FilePathToUri(TJSONString(RootPathNode).Value);
    end;

    FoldersNode := TJSONObject(AParams).FindPath('workspaceFolders');
    if FoldersNode is TJSONArray then
    begin
      for I := 0 to TJSONArray(FoldersNode).Count - 1 do
      begin
        Item := TJSONArray(FoldersNode).Items[I];
        if (Item is TJSONObject) and (TJSONObject(Item).FindPath('uri') is TJSONString) then
          FWorkspaceFolders.Add(TJSONString(TJSONObject(Item).FindPath('uri')).Value);
      end;
    end;
  end;

  RespObj := TJSONObject.Create();
  try
    CapsObj := TJSONObject.Create();
    
    { positionEncoding }
    if FClientCaps.PositionEncoding = peUtf8 then
      CapsObj.Add('positionEncoding', TJSONString.Create('utf-8'))
    else
      CapsObj.Add('positionEncoding', TJSONString.Create('utf-16'));

    { textDocumentSync: incremental (2) + openClose + save }
    TextDocSyncObj := TJSONObject.Create();
    TextDocSyncObj.Add('openClose', TJSONBoolean.Create(True));
    TextDocSyncObj.Add('change', Int64(2)); { 2 = Incremental }
    TextDocSyncObj.Add('save', TJSONBoolean.Create(True));
    CapsObj.Add('textDocumentSync', TextDocSyncObj);

    if FHandler <> nil then
      FHandler.PopulateServerCapabilities(FClientCaps, CapsObj);

    RespObj.Add('capabilities', CapsObj);

    ServerInfoObj := TJSONObject.Create();
    ServerInfoObj.Add('name', TJSONString.Create('blaise-lsp'));
    ServerInfoObj.Add('version', TJSONString.Create('0.1.0-SNAPSHOT'));
    RespObj.Add('serverInfo', ServerInfoObj);

    Result := BuildResponseJson(AId, RespObj);
  except
    RespObj.Free();
    raise;
  end;
end;

function TLspServer.HandleInitialized(AParams: TJSONData): string;
begin
  if FState = ssUninitialized then
    FState := ssInitialized;
  Result := '';
end;

function TLspServer.HandleShutdown(const AId: TJsonRpcId): string;
begin
  if FState = ssExited then
    Exit(BuildErrorJson(AId, LSP_ERR_INVALID_REQUEST, 'Server already exited'));
    
  FState := ssShutdown;
  Result := BuildResponseJson(AId, nil); { JSON null }
end;

function TLspServer.HandleExit: string;
begin
  if FState = ssShutdown then
    FExitCode := 0
  else
    FExitCode := 1;
    
  FState := ssExited;
  Result := '';
end;

function TLspServer.HandleCancelRequest(AParams: TJSONData): string;
var
  IdNode: TJSONData;
  IdKey: string;
  Token: TCancelToken;
begin
  if (AParams is TJSONObject) then
  begin
    IdNode := TJSONObject(AParams).FindPath('id');
    if IdNode is TJSONNumber then
      IdKey := IntToStr(TJSONNumber(IdNode).Value)
    else if IdNode is TJSONString then
      IdKey := TJSONString(IdNode).Value;

    if IdKey <> '' then
    begin
      FActiveRequestsLock.Enter();
      try
        if FActiveRequests.TryGetValue(IdKey, Token) then
          Token.Cancel();
      finally
        FActiveRequestsLock.Leave();
      end;
    end;
  end;
  Result := '';
end;

function TLspServer.HandleDidOpen(AParams: TJSONData): string;
var
  TextDoc: TJSONData;
  UriNode, LangNode, VersionNode, TextNode: TJSONData;
  Uri, LangId, Text: string;
  Version: Int64;
  FileId: TFileId;
begin
  Result := '';
  if not (AParams is TJSONObject) then
    Exit;
    
  TextDoc := TJSONObject(AParams).FindPath('textDocument');
  if not (TextDoc is TJSONObject) then
    Exit;

  UriNode := TJSONObject(TextDoc).FindPath('uri');
  LangNode := TJSONObject(TextDoc).FindPath('languageId');
  VersionNode := TJSONObject(TextDoc).FindPath('version');
  TextNode := TJSONObject(TextDoc).FindPath('text');

  if UriNode is TJSONString then
    Uri := TJSONString(UriNode).Value;
  if LangNode is TJSONString then
    LangId := TJSONString(LangNode).Value;
  if VersionNode is TJSONNumber then
    Version := TJSONNumber(VersionNode).Value
  else
    Version := 0;
  if TextNode is TJSONString then
    Text := TJSONString(TextNode).Value;

  if Uri <> '' then
  begin
    FileId := FDocuments.DidOpen(Uri, LangId, Version, Text);
    if (FHandler <> nil) and (FileId > 0) then
      FHandler.OnDocumentChanged(FileId, Self);
  end;
end;

function TLspServer.HandleDidChange(AParams: TJSONData): string;
var
  TextDoc, ContentChanges: TJSONData;
  UriNode, VersionNode, Item, RangeNode, StartNode, EndNode, NewTextNode: TJSONData;
  Uri, Err: string;
  Version: Int64;
  Edits: array of TTextContentChange;
  I, Count: Int;
  FileId: TFileId;
begin
  Result := '';
  if not (AParams is TJSONObject) then
    Exit;

  TextDoc := TJSONObject(AParams).FindPath('textDocument');
  ContentChanges := TJSONObject(AParams).FindPath('contentChanges');

  if not (TextDoc is TJSONObject) then
    Exit;

  UriNode := TJSONObject(TextDoc).FindPath('uri');
  VersionNode := TJSONObject(TextDoc).FindPath('version');

  if UriNode is TJSONString then
    Uri := TJSONString(UriNode).Value;
  if VersionNode is TJSONNumber then
    Version := TJSONNumber(VersionNode).Value
  else
    Version := 0;

  if (ContentChanges is TJSONArray) and (Uri <> '') then
  begin
    Count := TJSONArray(ContentChanges).Count;
    SetLength(Edits, Count);
    for I := 0 to Count - 1 do
    begin
      Item := TJSONArray(ContentChanges).Items[I];
      if Item is TJSONObject then
      begin
        RangeNode := TJSONObject(Item).FindPath('range');
        NewTextNode := TJSONObject(Item).FindPath('text');
        
        if NewTextNode is TJSONString then
          Edits[I].NewText := TJSONString(NewTextNode).Value
        else
          Edits[I].NewText := '';

        if RangeNode is TJSONObject then
        begin
          Edits[I].HasRange := True;
          { Parse range }
          StartNode := TJSONObject(RangeNode).FindPath('start');
          EndNode := TJSONObject(RangeNode).FindPath('end');
          
          if StartNode is TJSONObject then
          begin
            if TJSONObject(StartNode).FindPath('line') is TJSONNumber then
              Edits[I].Range.StartPos.Line := TJSONNumber(TJSONObject(StartNode).FindPath('line')).Value;
            if TJSONObject(StartNode).FindPath('character') is TJSONNumber then
              Edits[I].Range.StartPos.Character := TJSONNumber(TJSONObject(StartNode).FindPath('character')).Value;
          end;

          if EndNode is TJSONObject then
          begin
            if TJSONObject(EndNode).FindPath('line') is TJSONNumber then
              Edits[I].Range.EndPos.Line := TJSONNumber(TJSONObject(EndNode).FindPath('line')).Value;
            if TJSONObject(EndNode).FindPath('character') is TJSONNumber then
              Edits[I].Range.EndPos.Character := TJSONNumber(TJSONObject(EndNode).FindPath('character')).Value;
          end;
        end
        else
          Edits[I].HasRange := False;
      end;
    end;

    if FDocuments.DidChange(Uri, Version, Edits, FClientCaps.PositionEncoding, Err) then
    begin
      FileId := FDocuments.FindByUri(Uri);
      if (FHandler <> nil) and (FileId > 0) then
        FHandler.OnDocumentChanged(FileId, Self);
    end
    else
    begin
      WriteLn(StdErr, 'LSP document sync error for ' + Uri + ': ' + Err);
    end;
  end;
end;

function TLspServer.HandleDidSave(AParams: TJSONData): string;
var
  TextDoc, UriNode, TextNode: TJSONData;
  Uri, Text: string;
  HasText: Boolean;
begin
  Result := '';
  if not (AParams is TJSONObject) then
    Exit;
  TextDoc := TJSONObject(AParams).FindPath('textDocument');
  if not (TextDoc is TJSONObject) then
    Exit;
  UriNode := TJSONObject(TextDoc).FindPath('uri');
  TextNode := TJSONObject(TextDoc).FindPath('text');
  if UriNode is TJSONString then
    Uri := TJSONString(UriNode).Value;
  HasText := (TextNode is TJSONString);
  if HasText then
    Text := TJSONString(TextNode).Value
  else
    Text := '';

  if Uri <> '' then
    FDocuments.DidSave(Uri, HasText, Text);
end;

function TLspServer.HandleDidClose(AParams: TJSONData): string;
var
  TextDoc, UriNode: TJSONData;
  Uri: string;
  FileId: TFileId;
begin
  Result := '';
  if not (AParams is TJSONObject) then
    Exit;
  TextDoc := TJSONObject(AParams).FindPath('textDocument');
  if not (TextDoc is TJSONObject) then
    Exit;
  UriNode := TJSONObject(TextDoc).FindPath('uri');
  if UriNode is TJSONString then
    Uri := TJSONString(UriNode).Value;

  if Uri <> '' then
  begin
    FileId := FDocuments.FindByUri(Uri);
    if FDocuments.DidClose(Uri) and (FHandler <> nil) and (FileId > 0) then
      FHandler.OnDocumentClosed(FileId, Self);
  end;
end;

function TLspServer.HandleWorkspaceFolders(AParams: TJSONData): string;
var
  EventNode, AddedNode, RemovedNode, Item: TJSONData;
  I: Int;
  AddedList, RemovedList: TStringList;
begin
  Result := '';
  if not (AParams is TJSONObject) then
    Exit;
  EventNode := TJSONObject(AParams).FindPath('event');
  if not (EventNode is TJSONObject) then
    Exit;

  AddedList := TStringList.Create();
  RemovedList := TStringList.Create();
  try
    AddedNode := TJSONObject(EventNode).FindPath('added');
    if AddedNode is TJSONArray then
    begin
      for I := 0 to TJSONArray(AddedNode).Count - 1 do
      begin
        Item := TJSONArray(AddedNode).Items[I];
        if (Item is TJSONObject) and (TJSONObject(Item).FindPath('uri') is TJSONString) then
        begin
          AddedList.Add(TJSONString(TJSONObject(Item).FindPath('uri')).Value);
          FWorkspaceFolders.Add(TJSONString(TJSONObject(Item).FindPath('uri')).Value);
        end;
      end;
    end;

    RemovedNode := TJSONObject(EventNode).FindPath('removed');
    if RemovedNode is TJSONArray then
    begin
      for I := 0 to TJSONArray(RemovedNode).Count - 1 do
      begin
        Item := TJSONArray(RemovedNode).Items[I];
        if (Item is TJSONObject) and (TJSONObject(Item).FindPath('uri') is TJSONString) then
        begin
          RemovedList.Add(TJSONString(TJSONObject(Item).FindPath('uri')).Value);
          FWorkspaceFolders.Remove(TJSONString(TJSONObject(Item).FindPath('uri')).Value);
        end;
      end;
    end;

    if FHandler <> nil then
      FHandler.OnWorkspaceChanged(AddedList, RemovedList, Self);
  finally
    AddedList.Free();
    RemovedList.Free();
  end;
end;

function TLspServer.HandleDidChangeWatchedFiles(AParams: TJSONData): string;
begin
  Result := '';
  { Handled if needed }
end;

function TLspServer.ProcessSingleMessage(const ABody: string): Boolean;
var
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  RespBody: string;
  Method: string;
  CancelToken: TCancelToken;
  IdKey: string;
  HandlerResult: TJSONData;
  HandlerErrCode: Int32;
  HandlerErrMsg: string;
  FileId: TFileId;
begin
  Result := True;
  if not ParseJsonRpcMessage(ABody, Msg, ErrCode, ErrMsg) then
  begin
    RespBody := BuildErrorJson(MakeNullId(), ErrCode, ErrMsg);
    FWriter.WriteFrame(RespBody);
    Exit(True);
  end;

  try
    { Handle lifecycle enforcement }
    if FState = ssExited then
    begin
      Exit(False);
    end;

    if Msg.Kind = jrkRequest then
    begin
      Method := Msg.Method;
      if Msg.Id.Kind = jikInt then
        IdKey := IntToStr(Msg.Id.IntValue)
      else if Msg.Id.Kind = jikString then
        IdKey := Msg.Id.StrValue
      else
        IdKey := '';

      { Check initialization state }
      if (Method <> 'initialize') and (Method <> 'exit') and (FState = ssUninitialized) then
      begin
        RespBody := BuildErrorJson(Msg.Id, LSP_ERR_SERVER_NOT_INITIALIZED, 'Server not initialized');
        FWriter.WriteFrame(RespBody);
        Exit(True);
      end;

      if (FState = ssShutdown) and (Method <> 'exit') then
      begin
        RespBody := BuildErrorJson(Msg.Id, LSP_ERR_INVALID_REQUEST, 'Server is shutdown');
        FWriter.WriteFrame(RespBody);
        Exit(True);
      end;

      CancelToken := TCancelToken.Create();
      if IdKey <> '' then
        RegisterActiveRequest(IdKey, CancelToken);
      try
        if Method = 'initialize' then
        begin
          RespBody := HandleInitialize(Msg.Id, Msg.Params);
          FWriter.WriteFrame(RespBody);
        end
        else if Method = 'shutdown' then
        begin
          RespBody := HandleShutdown(Msg.Id);
          FWriter.WriteFrame(RespBody);
        end
        else
        begin
          { Delegate to handler or custom request }
          if FHandler <> nil then
          begin
            if FHandler.HandleRequest(Method, Msg.Params, CancelToken, HandlerResult, HandlerErrCode, HandlerErrMsg) then
            begin
              if CancelToken.IsCancelled() then
                RespBody := BuildErrorJson(Msg.Id, LSP_ERR_REQUEST_CANCELLED, 'Request cancelled')
              else
                RespBody := BuildResponseJson(Msg.Id, HandlerResult);
              FWriter.WriteFrame(RespBody);
            end
            else
            begin
              RespBody := BuildErrorJson(Msg.Id, HandlerErrCode, HandlerErrMsg);
              FWriter.WriteFrame(RespBody);
            end;
          end
          else
          begin
            RespBody := BuildErrorJson(Msg.Id, LSP_ERR_METHOD_NOT_FOUND, 'Method not found: ' + Method);
            FWriter.WriteFrame(RespBody);
          end;
        end;
      finally
        if IdKey <> '' then
          UnregisterActiveRequest(IdKey);
        CancelToken.Free();
      end;
    end
    else if Msg.Kind = jrkNotification then
    begin
      Method := Msg.Method;
      if (FState = ssUninitialized) and (Method <> 'exit') then
      begin
        { Ignore notifications before initialize }
        Exit(True);
      end;

      if Method = 'initialized' then
        HandleInitialized(Msg.Params)
      else if Method = 'exit' then
      begin
        HandleExit();
        Result := False; { Stop loop }
      end
      else if Method = '$/cancelRequest' then
        HandleCancelRequest(Msg.Params)
      else if Method = 'textDocument/didOpen' then
        HandleDidOpen(Msg.Params)
      else if Method = 'textDocument/didChange' then
        HandleDidChange(Msg.Params)
      else if Method = 'textDocument/didSave' then
        HandleDidSave(Msg.Params)
      else if Method = 'textDocument/didClose' then
        HandleDidClose(Msg.Params)
      else if Method = 'workspace/didChangeWorkspaceFolders' then
        HandleWorkspaceFolders(Msg.Params)
      else if Method = 'workspace/didChangeWatchedFiles' then
        HandleDidChangeWatchedFiles(Msg.Params);
    end;
  finally
    { Free parsed JSON data }
    if Msg.Params <> nil then Msg.Params.Free();
    if Msg.Result <> nil then Msg.Result.Free();
    if Msg.ErrorData <> nil then Msg.ErrorData.Free();
  end;
end;

function TLspServer.Run(): Int32;
var
  Status: TLspFrameStatus;
  Body: string;
begin
  while FState <> ssExited do
  begin
    Status := FReader.ReadFrame(Body);
    if Status = frEof then
      Break;
    if Status = frFramingError then
    begin
      WriteLn(StdErr, 'LSP framing error');
      Break;
    end;
    if Status = frOk then
    begin
      if not ProcessSingleMessage(Body) then
        Break;
    end;
  end;

  if FState <> ssExited then
    FExitCode := 1;

  Result := FExitCode;
end;

procedure TLspServer.PublishDiagnostics(const AUri: string; AVersion: Int64; AHasVersion: Boolean; const ADiags: array of TLspDiagnostic);
var
  Doc: TDocumentRecord;
  FileId: TFileId;
  Index: TLineIndex;
  DiagsArr: TJSONArray;
  ParamsObj: TJSONObject;
  DiagObj: TJSONObject;
  RangeObj: TJSONObject;
  I, J: Int;
  Range: TLspRange;
  RelatedArr: TJSONArray;
  RelObj: TJSONObject;
  RelRangeObj: TJSONObject;
  SourceStr: string;
  CodeStr: string;
  NotificationJson: string;
begin
  FileId := FDocuments.FindByUri(AUri);
  if FileId <= 0 then
    Index := nil
  else
  begin
    Doc := FDocuments.GetDocument(FileId);
    if Doc <> nil then
      Index := Doc.LineIndex
    else
      Index := nil;
  end;

  DiagsArr := TJSONArray.Create();
  try
    for I := 0 to High(ADiags) do
    begin
      DiagObj := TJSONObject.Create();
      
      { Convert span to range }
      if Index <> nil then
        Range := Index.ByteSpanToRange(ADiags[I].Span, FClientCaps.PositionEncoding)
      else
      begin
        Range.StartPos.Line := 0;
        Range.StartPos.Character := 0;
        Range.EndPos.Line := 0;
        Range.EndPos.Character := 0;
      end;

      RangeObj := TJSONObject.Create();
      begin
        var StartObj := TJSONObject.Create();
        StartObj.Add('line', Int64(Range.StartPos.Line));
        StartObj.Add('character', Int64(Range.StartPos.Character));
        RangeObj.Add('start', StartObj);

        var EndObj := TJSONObject.Create();
        EndObj.Add('line', Int64(Range.EndPos.Line));
        EndObj.Add('character', Int64(Range.EndPos.Character));
        RangeObj.Add('end', EndObj);
      end;
      DiagObj.Add('range', RangeObj);
      DiagObj.Add('severity', Int64(ADiags[I].Severity));

      CodeStr := ADiags[I].Code;
      if CodeStr <> '' then
        DiagObj.Add('code', TJSONString.Create(CodeStr));

      SourceStr := ADiags[I].Source;
      if SourceStr = '' then
        SourceStr := 'blaise';
      DiagObj.Add('source', TJSONString.Create(SourceStr));
      DiagObj.Add('message', TJSONString.Create(ADiags[I].Message));

      if Length(ADiags[I].Related) > 0 then
      begin
        RelatedArr := TJSONArray.Create();
        for J := 0 to High(ADiags[I].Related) do
        begin
          RelObj := TJSONObject.Create();
          RelObj.Add('message', TJSONString.Create(ADiags[I].Related[J].Message));
          RelatedArr.Add(RelObj);
        end;
        DiagObj.Add('relatedInformation', RelatedArr);
      end;

      DiagsArr.Add(DiagObj);
    end;

    ParamsObj := TJSONObject.Create();
    try
      ParamsObj.Add('uri', TJSONString.Create(AUri));
      if AHasVersion then
        ParamsObj.Add('version', Int64(AVersion));
      ParamsObj.Add('diagnostics', DiagsArr);

      NotificationJson := BuildNotificationJson('textDocument/publishDiagnostics', ParamsObj);
      FWriter.WriteFrame(NotificationJson);
    finally
      ParamsObj.Free();
    end;
  except
    DiagsArr.Free();
    raise;
  end;
end;

procedure TLspServer.RequestDiagnosticRefresh();
var
  ReqJson: string;
begin
  ReqJson := BuildRequestJson(MakeIntId(FNextServerReqId), 'workspace/diagnostic/refresh', nil);
  Inc(FNextServerReqId);
  FWriter.WriteFrame(ReqJson);
end;

end.
