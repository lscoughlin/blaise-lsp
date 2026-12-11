{
  blaise-lsp - Language Server for Blaise (Object Pascal)
  Server lifecycle state machine, protocol dispatcher, document sync, and diagnostics.
}
unit Lsp.Server;

interface

uses
  SysUtils, Classes, Streams, StrUtils, Generics.Collections,
  Json.Types, Json.Parser, Json.Writer,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Config;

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
    FSupportsWillRenameFiles: Boolean;
    FSupportsDidRenameFiles: Boolean;
    FSupportsDynamicFileWatchers: Boolean;
    FSupportsCompletionResolve: Boolean;
    FSupportsCodeActionResolve: Boolean;
    FSupportsConfigurationPull: Boolean;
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
    property SupportsWillRenameFiles: Boolean read FSupportsWillRenameFiles write FSupportsWillRenameFiles;
    property SupportsDidRenameFiles: Boolean read FSupportsDidRenameFiles write FSupportsDidRenameFiles;
    property SupportsDynamicFileWatchers: Boolean read FSupportsDynamicFileWatchers write FSupportsDynamicFileWatchers;
    property SupportsCompletionResolve: Boolean read FSupportsCompletionResolve write FSupportsCompletionResolve;
    property SupportsCodeActionResolve: Boolean read FSupportsCodeActionResolve write FSupportsCodeActionResolve;
    property SupportsConfigurationPull: Boolean read FSupportsConfigurationPull write FSupportsConfigurationPull;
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

  TRenameFilesNotification = reference to procedure(const AOldUri, ANewUri: string);

  { Called when the client's configuration differs from the last one applied.
    ASettings is owned by the server and is valid only for the call: copy what
    is needed (for example with ApplyToWorkspaceConfig) before returning. }
  TConfigChangeNotification = reference to procedure(ASettings: TConfigSettings);

  { Parameterless server event (initialized, configuration answered, a
    project.xml reported changed, about to process a message). All fire on the
    dispatcher thread. }
  TServerEvent = reference to procedure;

  { What to do with the response to a server-to-client request. }
  TResponseKind = (rkIgnore, rkConfiguration);

  TLspServer = class
  private
    FDocuments: TDocumentStore;
    FOnRenameFiles: TRenameFilesNotification;
    FOnConfigurationChanged: TConfigChangeNotification;
    FOnInitialized: TServerEvent;
    FOnConfigurationAnswered: TServerEvent;
    FOnManifestChanged: TServerEvent;
    FOnBeforeMessage: TServerEvent;
    FPendingResponses: TDictionary<string, TResponseKind>;
    FPendingLock: TCriticalSection;
    FClientInitialized: Boolean;
    FConfigInFlight: Boolean;
    FConfigDirty: Boolean;
    FConfigFolders: TStringList;
    FLastSettings: TConfigSettings;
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
    procedure HandleInitialized(AParams: TJSONData);
    function HandleShutdown(const AId: TJsonRpcId): string;
    procedure HandleExit;
    procedure HandleCancelRequest(AParams: TJSONData);
    procedure HandleDidOpen(AParams: TJSONData);
    procedure HandleDidChange(AParams: TJSONData);
    procedure HandleDidSave(AParams: TJSONData);
    procedure HandleDidClose(AParams: TJSONData);
    procedure HandleWorkspaceFolders(AParams: TJSONData);
    procedure HandleDidChangeConfiguration(AParams: TJSONData);
    procedure HandleDidChangeWatchedFiles(AParams: TJSONData);
    procedure HandleDidRenameFiles(AParams: TJSONData);

    procedure RegisterActiveRequest(const AIdKey: string; AToken: TCancelToken);
    procedure UnregisterActiveRequest(const AIdKey: string);

    function SendServerRequest(const AMethod: string; AParams: TJSONData; AKind: TResponseKind): Boolean;
    procedure SendLogMessage(AType: Int64; const AText: string);
    procedure RequestConfiguration;
    procedure ApplyNewSettings(ASettings: TConfigSettings);
    procedure HandleClientResponse(const AMsg: TJsonRpcMessage);
  public
    constructor Create(AInStream: TInputStream; AOutStream: TOutputStream; AHandler: ILspRequestHandler = nil);
    destructor Destroy; override;

    function ProcessSingleMessage(const ABody: string): Boolean;
    function Run: Int32;

    procedure PublishDiagnostics(const AUri: string; AVersion: Int64; AHasVersion: Boolean; const ADiags: array of TLspDiagnostic);
    procedure RequestDiagnosticRefresh;
    { Sends a window/logMessage of type Warning. Thread-safe (writer lock only). }
    procedure LogWarning(const AText: string);

    property Documents: TDocumentStore read FDocuments;
    property ClientCaps: TClientCapabilities read FClientCaps;
    property State: TServerState read FState;
    property ExitCode: Int32 read FExitCode;
    property WorkspaceFolders: TStringList read FWorkspaceFolders;
    property RootUri: string read FRootUri;
    property Handler: ILspRequestHandler read FHandler write FHandler;
    property OnRenameFiles: TRenameFilesNotification read FOnRenameFiles write FOnRenameFiles;
    property OnConfigurationChanged: TConfigChangeNotification read FOnConfigurationChanged write FOnConfigurationChanged;
    { After the client's initialized notification, before the first configuration request. }
    property OnInitialized: TServerEvent read FOnInitialized write FOnInitialized;
    { After a workspace/configuration response was handled, whether it was
      accepted, unchanged, malformed or an error. Fires after OnConfigurationChanged. }
    property OnConfigurationAnswered: TServerEvent read FOnConfigurationAnswered write FOnConfigurationAnswered;
    { A workspace/didChangeWatchedFiles notification named a project.xml file. }
    property OnManifestChanged: TServerEvent read FOnManifestChanged write FOnManifestChanged;
    { At the start of every ProcessSingleMessage, before the message is parsed. }
    property OnBeforeMessage: TServerEvent read FOnBeforeMessage write FOnBeforeMessage;
    property Writer: TLspFrameWriter read FWriter;
  end;

implementation

function BuildRangeJson(const ARange: TLspRange): TJSONObject;
var
  StartObj, EndObj: TJSONObject;
begin
  Result := TJSONObject.Create();
  StartObj := TJSONObject.Create();
  StartObj.Add('line', Int64(ARange.StartPos.Line));
  StartObj.Add('character', Int64(ARange.StartPos.Character));
  Result.Add('start', StartObj);

  EndObj := TJSONObject.Create();
  EndObj.Add('line', Int64(ARange.EndPos.Line));
  EndObj.Add('character', Int64(ARange.EndPos.Character));
  Result.Add('end', EndObj);
end;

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
  FSupportsWillRenameFiles := False;
  FSupportsDidRenameFiles := False;
  FSupportsDynamicFileWatchers := False;
  FSupportsCompletionResolve := False;
  FSupportsCodeActionResolve := False;
  FSupportsConfigurationPull := False;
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
  CapsObj, Node, ArrNode, Item: TJSONData;
  I: Int;
begin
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
  FSupportsWillRenameFiles := False;
  FSupportsDidRenameFiles := False;
  FSupportsDynamicFileWatchers := False;
  FSupportsCompletionResolve := False;
  FSupportsCodeActionResolve := False;
  FSupportsConfigurationPull := False;
  FSemanticTokenTypes.Clear();
  FSemanticTokenModifiers.Clear();

  if AParams = nil then
    Exit;

  CapsObj := AParams.FindPath('capabilities');
  if (CapsObj = nil) or (CapsObj.JSONType <> jtObject) then
    Exit;

  { general.positionEncodings: negotiate utf-8 if client advertises it, else default utf-16 }
  ArrNode := CapsObj.FindPath('general.positionEncodings');
  if (ArrNode <> nil) and (ArrNode.JSONType = jtArray) then
  begin
    for I := 0 to TJSONArray(ArrNode).Count - 1 do
    begin
      Item := TJSONArray(ArrNode).Items[I];
      if (Item <> nil) and (Item.JSONType = jtString) and (Item.AsString = 'utf-8') then
      begin
        FPositionEncoding := peUtf8;
        Break;
      end;
    end;
  end;

  { textDocument capabilities }
  Node := CapsObj.FindPath('textDocument.diagnostic');
  if (Node <> nil) and (Node.JSONType = jtObject) then
    FSupportsPullDiagnostics := True;

  Node := CapsObj.FindPath('textDocument.publishDiagnostics.versionSupport');
  if (Node <> nil) and (Node.JSONType = jtBoolean) then
    FSupportsPublishDiagnosticsVersion := Node.AsBoolean;

  Node := CapsObj.FindPath('textDocument.completion.completionItem.snippetSupport');
  if (Node <> nil) and (Node.JSONType = jtBoolean) then
    FSupportsSnippets := Node.AsBoolean;

  Node := CapsObj.FindPath('textDocument.completion.completionItem.resolveSupport');
  if (Node <> nil) and (Node.JSONType = jtObject) then
    FSupportsCompletionResolve := True;

  ArrNode := CapsObj.FindPath('textDocument.hover.contentFormat');
  if (ArrNode <> nil) and (ArrNode.JSONType = jtArray) then
  begin
    for I := 0 to TJSONArray(ArrNode).Count - 1 do
    begin
      Item := TJSONArray(ArrNode).Items[I];
      if (Item <> nil) and (Item.JSONType = jtString) and (Item.AsString = 'markdown') then
      begin
        FSupportsMarkdownHover := True;
        Break;
      end;
    end;
  end;

  Node := CapsObj.FindPath('textDocument.documentSymbol.hierarchicalDocumentSymbolSupport');
  if (Node <> nil) and (Node.JSONType = jtBoolean) then
    FSupportsHierarchicalDocumentSymbols := Node.AsBoolean;

  Node := CapsObj.FindPath('textDocument.definition.linkSupport');
  if (Node <> nil) and (Node.JSONType = jtBoolean) then
    FSupportsLocationLink := Node.AsBoolean;

  Node := CapsObj.FindPath('textDocument.codeAction.resolveSupport');
  if (Node <> nil) and (Node.JSONType = jtObject) then
    FSupportsCodeActionResolve := True;

  ArrNode := CapsObj.FindPath('textDocument.semanticTokens.tokenTypes');
  if (ArrNode <> nil) and (ArrNode.JSONType = jtArray) then
  begin
    for I := 0 to TJSONArray(ArrNode).Count - 1 do
    begin
      Item := TJSONArray(ArrNode).Items[I];
      if (Item <> nil) and (Item.JSONType = jtString) then
        FSemanticTokenTypes.Add(Item.AsString);
    end;
  end;

  ArrNode := CapsObj.FindPath('textDocument.semanticTokens.tokenModifiers');
  if (ArrNode <> nil) and (ArrNode.JSONType = jtArray) then
  begin
    for I := 0 to TJSONArray(ArrNode).Count - 1 do
    begin
      Item := TJSONArray(ArrNode).Items[I];
      if (Item <> nil) and (Item.JSONType = jtString) then
        FSemanticTokenModifiers.Add(Item.AsString);
    end;
  end;

  { window capabilities }
  Node := CapsObj.FindPath('window.workDoneProgress');
  if (Node <> nil) and (Node.JSONType = jtBoolean) then
    FSupportsWorkDoneProgress := Node.AsBoolean;

  { workspace capabilities }
  Node := CapsObj.FindPath('workspace.diagnostics');
  if (Node <> nil) and (Node.JSONType = jtObject) then
    FSupportsWorkspaceDiagnostics := True;

  Node := CapsObj.FindPath('workspace.workspaceEdit.documentChanges');
  if (Node <> nil) and (Node.JSONType = jtBoolean) then
    FSupportsVersionedDocumentChanges := Node.AsBoolean;

  ArrNode := CapsObj.FindPath('workspace.workspaceEdit.resourceOperations');
  if (ArrNode <> nil) and (ArrNode.JSONType = jtArray) and (TJSONArray(ArrNode).Count > 0) then
    FSupportsResourceOperations := True;

  { LSP 3.17 file-operation client flags: whether the client accepts the
    willRename request and sends didRename notifications. }
  Node := CapsObj.FindPath('workspace.fileOperations.willRename');
  if (Node <> nil) and (Node.JSONType = jtBoolean) then
    FSupportsWillRenameFiles := Node.AsBoolean;

  Node := CapsObj.FindPath('workspace.fileOperations.didRename');
  if (Node <> nil) and (Node.JSONType = jtBoolean) then
    FSupportsDidRenameFiles := Node.AsBoolean;

  Node := CapsObj.FindPath('workspace.didChangeWatchedFiles.dynamicRegistration');
  if (Node <> nil) and (Node.JSONType = jtBoolean) then
    FSupportsDynamicFileWatchers := Node.AsBoolean;

  Node := CapsObj.FindPath('workspace.configuration');
  if (Node <> nil) and (Node.JSONType = jtBoolean) then
    FSupportsConfigurationPull := Node.AsBoolean;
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
  FPendingResponses := TDictionary<string, TResponseKind>.Create();
  FPendingLock := TCriticalSection.Create();
  FClientInitialized := False;
  FConfigInFlight := False;
  FConfigDirty := False;
  FConfigFolders := TStringList.Create();
  FLastSettings := nil;
end;

destructor TLspServer.Destroy;
begin
  if FLastSettings <> nil then
    FLastSettings.Free();
  FConfigFolders.Free();
  FPendingLock.Free();
  FPendingResponses.Free();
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
    FActiveRequests.SetItem(AIdKey, AToken);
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
  RootUriNode, RootPathNode, FoldersNode, Item, UriNode: TJSONData;
  FolderUri: string;
  I: Int;
  RespObj, CapsObj, ServerInfoObj, TextDocSyncObj, WorkspaceObj, WsFoldersObj: TJSONObject;
begin
  if FState <> ssUninitialized then
    Exit(BuildErrorJson(AId, LSP_ERR_INVALID_REQUEST, 'Server already initialized'));

  if (AParams <> nil) and (AParams.JSONType = jtObject) then
  begin
    FClientCaps.ParseFromInitialize(TJSONObject(AParams));

    RootUriNode := AParams.FindPath('rootUri');
    if (RootUriNode <> nil) and (RootUriNode.JSONType = jtString) then
      FRootUri := RootUriNode.AsString;

    if FRootUri = '' then
    begin
      RootPathNode := AParams.FindPath('rootPath');
      if (RootPathNode <> nil) and (RootPathNode.JSONType = jtString) and (RootPathNode.AsString <> '') then
        FRootUri := FilePathToUri(RootPathNode.AsString);
    end;

    FoldersNode := AParams.FindPath('workspaceFolders');
    if (FoldersNode <> nil) and (FoldersNode.JSONType = jtArray) then
    begin
      for I := 0 to TJSONArray(FoldersNode).Count - 1 do
      begin
        Item := TJSONArray(FoldersNode).Items[I];
        if (Item <> nil) and (Item.JSONType = jtObject) then
        begin
          UriNode := Item.FindPath('uri');
          if (UriNode <> nil) and (UriNode.JSONType = jtString) then
          begin
            FolderUri := UriNode.AsString;
            if (FolderUri <> '') and (FWorkspaceFolders.IndexOf(FolderUri) < 0) then
              FWorkspaceFolders.Add(FolderUri);
          end;
        end;
      end;
    end;
  end;

  FState := ssInitialized;

  RespObj := TJSONObject.Create();
  try
    CapsObj := TJSONObject.Create();

    { positionEncoding }
    if FClientCaps.PositionEncoding = peUtf8 then
      CapsObj.Add('positionEncoding', 'utf-8')
    else
      CapsObj.Add('positionEncoding', 'utf-16');

    { textDocumentSync: incremental (2) + openClose + save }
    TextDocSyncObj := TJSONObject.Create();
    TextDocSyncObj.Add('openClose', True);
    TextDocSyncObj.Add('change', Int64(2)); { 2 = Incremental }
    TextDocSyncObj.Add('save', True);
    CapsObj.Add('textDocumentSync', TextDocSyncObj);

    { workspace folders capability }
    WsFoldersObj := TJSONObject.Create();
    WsFoldersObj.Add('supported', True);
    WsFoldersObj.Add('changeNotifications', True);
    WorkspaceObj := TJSONObject.Create();
    WorkspaceObj.Add('workspaceFolders', WsFoldersObj);
    CapsObj.Add('workspace', WorkspaceObj);

    if FHandler <> nil then
      FHandler.PopulateServerCapabilities(FClientCaps, CapsObj);

    RespObj.Add('capabilities', CapsObj);

    ServerInfoObj := TJSONObject.Create();
    ServerInfoObj.Add('name', 'blaise-lsp');
    ServerInfoObj.Add('version', '0.1.0-SNAPSHOT');
    RespObj.Add('serverInfo', ServerInfoObj);

    Result := BuildResponseJson(AId, RespObj);
  finally
    RespObj.Free();
  end;
end;

procedure TLspServer.HandleInitialized(AParams: TJSONData);
begin
  if FState = ssUninitialized then
    FState := ssInitialized;
  FClientInitialized := True;
  if Assigned(FOnInitialized) then
    FOnInitialized();
  RequestConfiguration();
end;

function TLspServer.HandleShutdown(const AId: TJsonRpcId): string;
begin
  if (FState = ssShutdown) or (FState = ssExited) then
    Exit(BuildErrorJson(AId, LSP_ERR_INVALID_REQUEST, 'Server already shut down'));

  FState := ssShutdown;
  Result := BuildResponseJson(AId, nil); { JSON null }
end;

procedure TLspServer.HandleExit;
begin
  if FState = ssShutdown then
    FExitCode := 0
  else
    FExitCode := 1;

  FState := ssExited;
end;

procedure TLspServer.HandleCancelRequest(AParams: TJSONData);
var
  IdNode: TJSONData;
  CancelId: TJsonRpcId;
  IdKey: string;
  Token: TCancelToken;
begin
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;

  IdNode := AParams.FindPath('id');
  if IdNode = nil then
    Exit;

  if IdNode.JSONType = jtNumber then
    CancelId := MakeIntId(IdNode.AsInt64)
  else if IdNode.JSONType = jtString then
    CancelId := MakeStringId(IdNode.AsString)
  else
    Exit;

  IdKey := JsonRpcIdKey(CancelId);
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

procedure TLspServer.HandleDidOpen(AParams: TJSONData);
var
  TextDoc, UriNode, LangNode, VersionNode, TextNode: TJSONData;
  Uri, LangId, Text: string;
  Version: Int64;
  FileId: TFileId;
begin
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;

  TextDoc := AParams.FindPath('textDocument');
  if (TextDoc = nil) or (TextDoc.JSONType <> jtObject) then
    Exit;

  Uri := '';
  LangId := '';
  Version := 0;
  Text := '';

  UriNode := TextDoc.FindPath('uri');
  LangNode := TextDoc.FindPath('languageId');
  VersionNode := TextDoc.FindPath('version');
  TextNode := TextDoc.FindPath('text');

  if (UriNode <> nil) and (UriNode.JSONType = jtString) then
    Uri := UriNode.AsString;
  if (LangNode <> nil) and (LangNode.JSONType = jtString) then
    LangId := LangNode.AsString;
  if (VersionNode <> nil) and (VersionNode.JSONType = jtNumber) then
    Version := VersionNode.AsInt64;
  if (TextNode <> nil) and (TextNode.JSONType = jtString) then
    Text := TextNode.AsString;

  if Uri <> '' then
  begin
    FileId := FDocuments.DidOpen(Uri, LangId, Version, Text);
    if (FHandler <> nil) and (FileId > 0) then
      FHandler.OnDocumentChanged(FileId, Self);
  end;
end;

procedure TLspServer.HandleDidChange(AParams: TJSONData);
var
  TextDoc, ContentChanges: TJSONData;
  UriNode, VersionNode, Item, RangeNode, StartNode, EndNode, NewTextNode, LineNode, CharNode: TJSONData;
  Uri, Err: string;
  Version: Int64;
  Edits: array of TTextContentChange;
  I, Count: Int;
  FileId: TFileId;
begin
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;

  TextDoc := AParams.FindPath('textDocument');
  ContentChanges := AParams.FindPath('contentChanges');

  if (TextDoc = nil) or (TextDoc.JSONType <> jtObject) then
    Exit;
  if (ContentChanges = nil) or (ContentChanges.JSONType <> jtArray) then
    Exit;

  Uri := '';
  Version := 0;

  UriNode := TextDoc.FindPath('uri');
  VersionNode := TextDoc.FindPath('version');

  if (UriNode <> nil) and (UriNode.JSONType = jtString) then
    Uri := UriNode.AsString;
  if (VersionNode <> nil) and (VersionNode.JSONType = jtNumber) then
    Version := VersionNode.AsInt64;

  if Uri = '' then
    Exit;

  Count := TJSONArray(ContentChanges).Count;
  SetLength(Edits, Count);
  for I := 0 to Count - 1 do
  begin
    Edits[I].HasRange := False;
    Edits[I].Range.StartPos.Line := 0;
    Edits[I].Range.StartPos.Character := 0;
    Edits[I].Range.EndPos.Line := 0;
    Edits[I].Range.EndPos.Character := 0;
    Edits[I].NewText := '';

    Item := TJSONArray(ContentChanges).Items[I];
    if (Item <> nil) and (Item.JSONType = jtObject) then
    begin
      RangeNode := Item.FindPath('range');
      NewTextNode := Item.FindPath('text');

      if (NewTextNode <> nil) and (NewTextNode.JSONType = jtString) then
        Edits[I].NewText := NewTextNode.AsString;

      if (RangeNode <> nil) and (RangeNode.JSONType = jtObject) then
      begin
        Edits[I].HasRange := True;
        StartNode := RangeNode.FindPath('start');
        EndNode := RangeNode.FindPath('end');

        if (StartNode <> nil) and (StartNode.JSONType = jtObject) then
        begin
          LineNode := StartNode.FindPath('line');
          CharNode := StartNode.FindPath('character');
          if (LineNode <> nil) and (LineNode.JSONType = jtNumber) then
            Edits[I].Range.StartPos.Line := Int(LineNode.AsInt64)
          else
            Edits[I].Range.StartPos.Line := -1;
          if (CharNode <> nil) and (CharNode.JSONType = jtNumber) then
            Edits[I].Range.StartPos.Character := Int(CharNode.AsInt64)
          else
            Edits[I].Range.StartPos.Character := -1;
        end
        else
        begin
          Edits[I].Range.StartPos.Line := -1;
          Edits[I].Range.StartPos.Character := -1;
        end;

        if (EndNode <> nil) and (EndNode.JSONType = jtObject) then
        begin
          LineNode := EndNode.FindPath('line');
          CharNode := EndNode.FindPath('character');
          if (LineNode <> nil) and (LineNode.JSONType = jtNumber) then
            Edits[I].Range.EndPos.Line := Int(LineNode.AsInt64)
          else
            Edits[I].Range.EndPos.Line := -1;
          if (CharNode <> nil) and (CharNode.JSONType = jtNumber) then
            Edits[I].Range.EndPos.Character := Int(CharNode.AsInt64)
          else
            Edits[I].Range.EndPos.Character := -1;
        end
        else
        begin
          Edits[I].Range.EndPos.Line := -1;
          Edits[I].Range.EndPos.Character := -1;
        end;
      end;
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

procedure TLspServer.HandleDidSave(AParams: TJSONData);
var
  TextDoc, UriNode, TextNode: TJSONData;
  Uri, Text: string;
  HasText: Boolean;
begin
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;

  TextDoc := AParams.FindPath('textDocument');
  if (TextDoc = nil) or (TextDoc.JSONType <> jtObject) then
    Exit;

  Uri := '';
  UriNode := TextDoc.FindPath('uri');
  if (UriNode <> nil) and (UriNode.JSONType = jtString) then
    Uri := UriNode.AsString;

  TextNode := AParams.FindPath('text');
  HasText := (TextNode <> nil) and (TextNode.JSONType = jtString);
  if HasText then
    Text := TextNode.AsString
  else
    Text := '';

  if Uri <> '' then
    FDocuments.DidSave(Uri, HasText, Text);
end;

procedure TLspServer.HandleDidClose(AParams: TJSONData);
var
  TextDoc, UriNode: TJSONData;
  Uri: string;
  FileId: TFileId;
begin
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;

  TextDoc := AParams.FindPath('textDocument');
  if (TextDoc = nil) or (TextDoc.JSONType <> jtObject) then
    Exit;

  Uri := '';
  UriNode := TextDoc.FindPath('uri');
  if (UriNode <> nil) and (UriNode.JSONType = jtString) then
    Uri := UriNode.AsString;

  if Uri <> '' then
  begin
    FileId := FDocuments.FindByUri(Uri);
    if FDocuments.DidClose(Uri) and (FHandler <> nil) and (FileId > 0) then
      FHandler.OnDocumentClosed(FileId, Self);
  end;
end;

procedure TLspServer.HandleWorkspaceFolders(AParams: TJSONData);
var
  EventNode, AddedNode, RemovedNode, Item, UriNode: TJSONData;
  FolderUri: string;
  I, Idx: Int;
  AddedList, RemovedList: TStringList;
begin
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;

  EventNode := AParams.FindPath('event');
  if (EventNode = nil) or (EventNode.JSONType <> jtObject) then
    Exit;

  AddedList := TStringList.Create();
  RemovedList := TStringList.Create();
  try
    AddedNode := EventNode.FindPath('added');
    if (AddedNode <> nil) and (AddedNode.JSONType = jtArray) then
    begin
      for I := 0 to TJSONArray(AddedNode).Count - 1 do
      begin
        Item := TJSONArray(AddedNode).Items[I];
        if (Item <> nil) and (Item.JSONType = jtObject) then
        begin
          UriNode := Item.FindPath('uri');
          if (UriNode <> nil) and (UriNode.JSONType = jtString) then
          begin
            FolderUri := UriNode.AsString;
            if FolderUri <> '' then
            begin
              AddedList.Add(FolderUri);
              if FWorkspaceFolders.IndexOf(FolderUri) < 0 then
                FWorkspaceFolders.Add(FolderUri);
            end;
          end;
        end;
      end;
    end;

    RemovedNode := EventNode.FindPath('removed');
    if (RemovedNode <> nil) and (RemovedNode.JSONType = jtArray) then
    begin
      for I := 0 to TJSONArray(RemovedNode).Count - 1 do
      begin
        Item := TJSONArray(RemovedNode).Items[I];
        if (Item <> nil) and (Item.JSONType = jtObject) then
        begin
          UriNode := Item.FindPath('uri');
          if (UriNode <> nil) and (UriNode.JSONType = jtString) then
          begin
            FolderUri := UriNode.AsString;
            if FolderUri <> '' then
            begin
              RemovedList.Add(FolderUri);
              Idx := FWorkspaceFolders.IndexOf(FolderUri);
              if Idx >= 0 then
                FWorkspaceFolders.Delete(Idx);
            end;
          end;
        end;
      end;
    end;

    if FHandler <> nil then
      FHandler.OnWorkspaceChanged(AddedList, RemovedList, Self);
    RequestConfiguration();
  finally
    AddedList.Free();
    RemovedList.Free();
  end;
end;

procedure TLspServer.HandleDidChangeConfiguration(AParams: TJSONData);
var
  SettingsNode: TJSONData;
  Parsed: TConfigSettings;
  Reason: string;
begin
  if not FClientInitialized then
    Exit;

  { Pull clients: the payload only means "ask again" (S-D1). }
  if FClientCaps.SupportsConfigurationPull then
  begin
    RequestConfiguration();
    Exit;
  end;

  SettingsNode := nil;
  if (AParams <> nil) and (AParams.JSONType = jtObject) then
    SettingsNode := AParams.FindPath('settings');
  Parsed := nil;
  if ParsePushedSettings(SettingsNode, Parsed, Reason) then
    ApplyNewSettings(Parsed)
  else
    SendLogMessage(2, 'Ignoring workspace/didChangeConfiguration settings: ' + Reason);
end;

{ Sends a server-to-client request and registers how to route its response. }
function TLspServer.SendServerRequest(const AMethod: string; AParams: TJSONData; AKind: TResponseKind): Boolean;
var
  Id: TJsonRpcId;
  ReqJson: string;
begin
  FPendingLock.Enter();
  try
    Id := MakeIntId(FNextServerReqId);
    Inc(FNextServerReqId);
    FPendingResponses.SetItem(JsonRpcIdKey(Id), AKind);
  finally
    FPendingLock.Leave();
  end;
  ReqJson := BuildRequestJson(Id, AMethod, AParams);
  FWriter.WriteFrame(ReqJson);
  Result := True;
end;

procedure TLspServer.LogWarning(const AText: string);
begin
  SendLogMessage(2, AText);
end;

procedure TLspServer.SendLogMessage(AType: Int64; const AText: string);
var
  ParamsObj: TJSONObject;
begin
  ParamsObj := TJSONObject.Create();
  try
    ParamsObj.Add('type', AType);
    ParamsObj.Add('message', AText);
    FWriter.WriteFrame(BuildNotificationJson('window/logMessage', ParamsObj));
  finally
    ParamsObj.Free();
  end;
end;

{ Asks the client for its configuration (S-D1). Never two in flight: a request
  made while one is pending sets the dirty flag and is sent when the response
  arrives. The folder list is captured here for parsing that response. }
procedure TLspServer.RequestConfiguration;
var
  ParamsObj: TJSONObject;
  Items: TJSONArray;
  I: Int;
begin
  if (not FClientInitialized) or (not FClientCaps.SupportsConfigurationPull) then
    Exit;
  if (FState <> ssInitialized) then
    Exit;
  if FConfigInFlight then
  begin
    FConfigDirty := True;
    Exit;
  end;

  FConfigFolders.Clear();
  for I := 0 to FWorkspaceFolders.Count - 1 do
    FConfigFolders.Add(FWorkspaceFolders.Get(I));
  FConfigInFlight := True;
  FConfigDirty := False;

  ParamsObj := TJSONObject.Create();
  try
    Items := BuildConfigurationRequestItems(FConfigFolders);
    ParamsObj.Add('items', Items);
    SendServerRequest('workspace/configuration', ParamsObj, rkConfiguration);
  finally
    ParamsObj.Free();
  end;
end;

{ Takes ownership of ASettings. Invokes the hook when they differ from the
  last applied settings, otherwise discards them. }
procedure TLspServer.ApplyNewSettings(ASettings: TConfigSettings);
begin
  if (FLastSettings <> nil) and FLastSettings.SameAs(ASettings) then
  begin
    ASettings.Free();
    Exit;
  end;
  if FLastSettings <> nil then
    FLastSettings.Free();
  FLastSettings := ASettings;
  if Assigned(FOnConfigurationChanged) then
    FOnConfigurationChanged(FLastSettings);
end;

{ Routes a client response (id plus result or error, no method). A response
  whose id is not pending is dropped silently. }
procedure TLspServer.HandleClientResponse(const AMsg: TJsonRpcMessage);
var
  Kind: TResponseKind;
  Found: Boolean;
  Settings: TConfigSettings;
  Reason: string;
begin
  Kind := rkIgnore;
  FPendingLock.Enter();
  try
    Found := FPendingResponses.TryGetValue(JsonRpcIdKey(AMsg.Id), Kind);
    if Found then
      FPendingResponses.Remove(JsonRpcIdKey(AMsg.Id));
  finally
    FPendingLock.Leave();
  end;
  if (not Found) or (Kind = rkIgnore) then
    Exit;

  if Kind = rkConfiguration then
  begin
    FConfigInFlight := False;
    if AMsg.Kind = jrkErrorResponse then
      SendLogMessage(2, 'workspace/configuration failed: ' + AMsg.ErrorMessage)
    else
    begin
      Settings := nil;
      if ParseConfigurationResponse(AMsg.Result, FConfigFolders, Settings, Reason) then
        ApplyNewSettings(Settings)
      else
        SendLogMessage(2, 'Ignoring workspace/configuration response: ' + Reason);
    end;
    if Assigned(FOnConfigurationAnswered) then
      FOnConfigurationAnswered();
    if FConfigDirty then
      RequestConfiguration();
  end;
end;

procedure TLspServer.HandleDidChangeWatchedFiles(AParams: TJSONData);
var
  ChangesNode, Item, UriNode, TypeNode: TJSONData;
  I: Int;
  ChangeUri, FilePath: string;
  ChangeType: Int64;
  ManifestSeen: Boolean;
begin
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;

  ManifestSeen := False;
  ChangesNode := AParams.FindPath('changes');
  if (ChangesNode = nil) or (ChangesNode.JSONType <> jtArray) then
    Exit;

  for I := 0 to TJSONArray(ChangesNode).Count - 1 do
  begin
    Item := TJSONArray(ChangesNode).Items[I];
    if (Item <> nil) and (Item.JSONType = jtObject) then
    begin
      UriNode := Item.FindPath('uri');
      TypeNode := Item.FindPath('type');
      if (UriNode <> nil) and (UriNode.JSONType = jtString) and
         (TypeNode <> nil) and (TypeNode.JSONType = jtNumber) then
      begin
        ChangeUri := UriNode.AsString;
        ChangeType := TypeNode.AsInt64;
        if UriToFilePath(ChangeUri, FilePath) then
        begin
          if (ChangeType = 1) or (ChangeType = 2) then
            FDocuments.OnDiskChanged(FilePath)
          else if ChangeType = 3 then
            FDocuments.OnDiskDeleted(FilePath);
        end;
        if (not ManifestSeen) and
           ((ChangeUri = 'project.xml') or EndsText('/project.xml', ChangeUri)) then
          ManifestSeen := True;
      end;
    end;
  end;

  if ManifestSeen and Assigned(FOnManifestChanged) then
    FOnManifestChanged();
end;

{ Mirrors a client file rename in the open-buffer store, then hands each
  pair to the coordinator hook for host refresh. Malformed pairs are
  skipped; unknown files never touch the store. }
procedure TLspServer.HandleDidRenameFiles(AParams: TJSONData);
var
  FilesNode, Item, OldNode, NewNode: TJSONData;
  I: Int;
  OldUri, NewUri: string;
  OldId: TFileId;
  OldDoc: TDocumentRecord;
  OldText, OldLang: string;
  OldVersion: Int64;
begin
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;
  FilesNode := AParams.FindPath('files');
  if (FilesNode = nil) or (FilesNode.JSONType <> jtArray) then
    Exit;
  for I := 0 to TJSONArray(FilesNode).Count - 1 do
  begin
    Item := TJSONArray(FilesNode).Items[I];
    if (Item = nil) or (Item.JSONType <> jtObject) then
      Continue;
    OldNode := Item.FindPath('oldUri');
    NewNode := Item.FindPath('newUri');
    if (OldNode = nil) or (OldNode.JSONType <> jtString) or
      (NewNode = nil) or (NewNode.JSONType <> jtString) then
      Continue;
    OldUri := OldNode.AsString;
    NewUri := NewNode.AsString;
    if (OldUri = '') or (NewUri = '') or (OldUri = NewUri) then
      Continue;
    { Mirror in the server store: carry the buffer onto the new URI.
      Snapshot the buffer first: DidClose may clear or reload the old
      record (renamed-away files are not on disk). }
    OldId := FDocuments.FindByUri(OldUri);
    if OldId > 0 then
    begin
      OldDoc := FDocuments.GetDocument(OldId);
      if OldDoc <> nil then
      begin
        OldText := OldDoc.Text;
        OldLang := OldDoc.LanguageId;
        OldVersion := OldDoc.Version;
        FDocuments.DidClose(OldUri);
        FDocuments.DidOpen(NewUri, OldLang, OldVersion, OldText);
      end;
    end;
    if Assigned(FOnRenameFiles) then
      FOnRenameFiles(OldUri, NewUri);
  end;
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
  Handled: Boolean;
begin
  if FState = ssExited then
    Exit(False);

  if Assigned(FOnBeforeMessage) then
    FOnBeforeMessage();

  Result := True;
  if not ParseJsonRpcMessage(ABody, Msg, ErrCode, ErrMsg) then
  begin
    RespBody := BuildErrorJson(MakeNullId(), ErrCode, ErrMsg);
    FWriter.WriteFrame(RespBody);
    Exit(True);
  end;

  try
    if Msg.Kind = jrkRequest then
    begin
      Method := Msg.Method;
      IdKey := JsonRpcIdKey(Msg.Id);

      { Lifecycle enforcement for requests }
      if (FState = ssUninitialized) and (Method <> 'initialize') then
      begin
        RespBody := BuildErrorJson(Msg.Id, LSP_ERR_SERVER_NOT_INITIALIZED, 'Server not initialized');
        FWriter.WriteFrame(RespBody);
        Exit(True);
      end;

      if FState = ssShutdown then
      begin
        RespBody := BuildErrorJson(Msg.Id, LSP_ERR_INVALID_REQUEST, 'Server is shut down');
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
        else if FHandler <> nil then
        begin
          HandlerResult := nil;
          HandlerErrCode := LSP_ERR_METHOD_NOT_FOUND;
          HandlerErrMsg := 'Method not found: ' + Method;
          Handled := FHandler.HandleRequest(Method, Msg.Params, CancelToken, HandlerResult, HandlerErrCode, HandlerErrMsg);
          try
            if CancelToken.IsCancelled() then
              RespBody := BuildErrorJson(Msg.Id, LSP_ERR_REQUEST_CANCELLED, 'Request cancelled')
            else if Handled then
              RespBody := BuildResponseJson(Msg.Id, HandlerResult)
            else
              RespBody := BuildErrorJson(Msg.Id, HandlerErrCode, HandlerErrMsg);
            FWriter.WriteFrame(RespBody);
          finally
            if HandlerResult <> nil then
              HandlerResult.Free();
          end;
        end
        else
        begin
          RespBody := BuildErrorJson(Msg.Id, LSP_ERR_METHOD_NOT_FOUND, 'Method not found: ' + Method);
          FWriter.WriteFrame(RespBody);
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

      if Method = 'exit' then
      begin
        HandleExit();
        Result := False;
      end
      else if Method = '$/cancelRequest' then
      begin
        HandleCancelRequest(Msg.Params);
      end
      else if (FState = ssUninitialized) or (FState = ssShutdown) then
      begin
        { LSP 3.17: ignore notifications before initialize or after shutdown }
      end
      else if Method = 'initialized' then
        HandleInitialized(Msg.Params)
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
      else if Method = 'workspace/didChangeConfiguration' then
        HandleDidChangeConfiguration(Msg.Params)
      else if Method = 'workspace/didChangeWatchedFiles' then
        HandleDidChangeWatchedFiles(Msg.Params)
      else if Method = 'workspace/didRenameFiles' then
        HandleDidRenameFiles(Msg.Params);
      { Unknown notifications are ignored per JSON-RPC 2.0 / LSP 3.17 }
    end
    else if (Msg.Kind = jrkResponse) or (Msg.Kind = jrkErrorResponse) then
      HandleClientResponse(Msg);
  finally
    if Msg.Params <> nil then
      Msg.Params.Free();
    if Msg.Result <> nil then
      Msg.Result.Free();
    if Msg.ErrorData <> nil then
      Msg.ErrorData.Free();
  end;
end;

function TLspServer.Run: Int32;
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
  Doc, FallbackDoc, RelDoc: TDocumentRecord;
  FileId: TFileId;
  Index, ActiveIndex: TLineIndex;
  ParamsObj, DiagObj, RelObj, LocObj: TJSONObject;
  DiagsArr, RelatedArr: TJSONArray;
  I, J: Int;
  Range, RelRange: TLspRange;
  SeverityVal: Int32;
  SourceStr, CodeStr, RelUri, NotificationJson: string;
begin
  Index := nil;
  FileId := FDocuments.FindByUri(AUri);
  if FileId > 0 then
  begin
    Doc := FDocuments.GetDocument(FileId);
    if Doc <> nil then
      Index := Doc.LineIndex;
  end;

  ParamsObj := TJSONObject.Create();
  try
    ParamsObj.Add('uri', AUri);
    if AHasVersion then
      ParamsObj.Add('version', AVersion);

    DiagsArr := TJSONArray.Create();
    ParamsObj.Add('diagnostics', DiagsArr);

    if Length(ADiags) > 0 then
    begin
      for I := 0 to Length(ADiags) - 1 do
      begin
        DiagObj := TJSONObject.Create();

        ActiveIndex := Index;
        if (ActiveIndex = nil) and (ADiags[I].FileId > 0) then
        begin
          FallbackDoc := FDocuments.GetDocument(ADiags[I].FileId);
          if FallbackDoc <> nil then
            ActiveIndex := FallbackDoc.LineIndex;
        end;

        if ActiveIndex <> nil then
          Range := ActiveIndex.ByteSpanToRange(ADiags[I].Span, FClientCaps.PositionEncoding)
        else
        begin
          Range.StartPos.Line := 0;
          Range.StartPos.Character := 0;
          Range.EndPos.Line := 0;
          Range.EndPos.Character := 0;
        end;

        DiagObj.Add('range', BuildRangeJson(Range));

        SeverityVal := ADiags[I].Severity;
        if SeverityVal <= 0 then
          SeverityVal := LSP_DIAG_ERROR;
        DiagObj.Add('severity', Int64(SeverityVal));

        CodeStr := ADiags[I].Code;
        if CodeStr <> '' then
          DiagObj.Add('code', CodeStr);

        SourceStr := ADiags[I].Source;
        if SourceStr = '' then
          SourceStr := 'blaise';
        DiagObj.Add('source', SourceStr);
        DiagObj.Add('message', ADiags[I].Message);

        if Length(ADiags[I].Related) > 0 then
        begin
          RelatedArr := TJSONArray.Create();
          DiagObj.Add('relatedInformation', RelatedArr);
          for J := 0 to Length(ADiags[I].Related) - 1 do
          begin
            RelObj := TJSONObject.Create();
            RelUri := AUri;
            RelRange.StartPos.Line := 0;
            RelRange.StartPos.Character := 0;
            RelRange.EndPos.Line := 0;
            RelRange.EndPos.Character := 0;

            RelDoc := nil;
            if ADiags[I].Related[J].FileId > 0 then
              RelDoc := FDocuments.GetDocument(ADiags[I].Related[J].FileId);

            if RelDoc <> nil then
            begin
              RelUri := RelDoc.Uri;
              if RelDoc.LineIndex <> nil then
                RelRange := RelDoc.LineIndex.ByteSpanToRange(ADiags[I].Related[J].Span, FClientCaps.PositionEncoding);
            end
            else if ActiveIndex <> nil then
            begin
              RelRange := ActiveIndex.ByteSpanToRange(ADiags[I].Related[J].Span, FClientCaps.PositionEncoding);
            end;

            LocObj := TJSONObject.Create();
            LocObj.Add('uri', RelUri);
            LocObj.Add('range', BuildRangeJson(RelRange));
            RelObj.Add('location', LocObj);
            RelObj.Add('message', ADiags[I].Related[J].Message);
            RelatedArr.Add(RelObj);
          end;
        end;

        DiagsArr.Add(DiagObj);
      end;
    end;

    NotificationJson := BuildNotificationJson('textDocument/publishDiagnostics', ParamsObj);
    FWriter.WriteFrame(NotificationJson);
  finally
    ParamsObj.Free();
  end;
end;

procedure TLspServer.RequestDiagnosticRefresh;
begin
  SendServerRequest('workspace/diagnostic/refresh', nil, rkIgnore);
end;

end.
