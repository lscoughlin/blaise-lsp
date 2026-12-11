{
  blaise-lsp - Coordinator-owned IDE facade (Lsp.Ide).

  TIdeCompositeHandler multiplexes leaf feature handlers behind the
  server's single ILspRequestHandler slot: the first handler that claims
  a method wins, capabilities merge, and notifications fan out.

  TFrontendAdapter adapts the static TLspFrontend entry points to the
  IAnalysisFrontend contract the analysis host consumes: open-buffer
  overlays become a snapshot source provider, and a path-to-id map feeds
  TLspFrontend's file id resolver (unknown files resolve to 0; their
  declarations stay reachable by key).
}
unit Lsp.Ide;

interface

uses
  SysUtils, Classes, Generics.Collections, Json.Types,
  Lsp.Types, Lsp.Server, Lsp.Analysis, Lsp.Frontend, Lsp.Facts, Lsp.Project,
  Lsp.Text, Lsp.Config, Lsp.Workspace,
  Lsp.Ide.Outline, Lsp.Ide.Inspect, Lsp.Ide.Complete, Lsp.Ide.Navigate,
  Lsp.Ide.Occurrences, Lsp.Protocol.Diagnostics,
  Lsp.Ide.Symbols, Lsp.Ide.Hierarchy, Lsp.Ide.Regions, Lsp.Ide.Tokens,
  Lsp.Ide.Hints, Lsp.Ide.Rename, Lsp.Protocol.Actions, Lsp.Ide.Format,
  Lsp.Ide.Links, Lsp.Ide.Moves;

type
  { Notification hook for coordinator-owned server wiring (host sync,
    snapshot refresh). Invoked before fan-out so notification-time readers
    see fresh facts. }
  TServerNotification = reference to procedure(AFileId: TFileId; AServer: TObject);

  TIdeCompositeHandler = class(TObject, ILspRequestHandler)
  private
    FHandlers: TList<ILspRequestHandler>;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Add(const AHandler: ILspRequestHandler);
    { Coordinator hooks, assigned by TServerAssembly. }
    OnNotified: TServerNotification;
    OnClosed: TServerNotification;
    { Called after a workspace folder add/remove, once the server's folder
      list is updated. }
    OnFoldersChanged: TServerEvent;
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities;
      ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData;
      ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32;
      out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList;
      AServer: TObject);
  end;

  TFrontendAdapter = class(TObject, IAnalysisFrontend)
  private
    FPathIds: TDictionary<string, TFileId>;
  public
    constructor Create;
    destructor Destroy; override;
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
  end;

  { Revision-cached snapshot source for query handlers. Implements the
    completion fact source and the diagnostics snapshot provider. }
  THostLensProvider = class(TObject, ICompletionFacts, ISnapshotProvider)
  private
    FHost: TAnalysisHost;
    FSnap: TAnalysisSnapshot;
    FSnapRev: Int64;
  public
    constructor Create(AHost: TAnalysisHost);
    destructor Destroy; override;
    function CurrentSnapshot: TAnalysisSnapshot;
    procedure Invalidate;
    function GetSyntax(AFileId: TFileId): TFileSyntaxFacts;
    function GetOwnSemantics(AFileId: TFileId): TFileSemanticFacts;
    function GetAllSemantics: TList<TFileSemanticFacts>;
  end;

  { Owns the host, the frontend adapter, every leaf handler and the
    composite. AttachToServer hands the server one multiplexed handler;
    Wire* methods add providers as their cards merge. }
  TServerAssembly = class(TObject)
  private
    FAdapter: TFrontendAdapter;
    FHost: TAnalysisHost;
    FComposite: TIdeCompositeHandler;
    FProvider: THostLensProvider;
    FServer: TLspServer;
    FOutline: TOutlineHandler;
    FInspect: TInspectHandler;
    FComplete: TCompleteHandler;
    FNavigate: TNavigateHandler;
    FOccurrences: TOccurrencesHandler;
    FDiagnostics: TDiagnosticsHandler;
    FSymbols: TSymbolsHandler;
    FHierarchy: THierarchyHandler;
    FRegions: TRegionsHandler;
    FTokens: TTokensHandler;
    FHints: THintsHandler;
    FRename: TRenameHandler;
    FActions: TActionsHandler;
    FFormat: TFormatHandler;
    FLinks: TLinksHandler;
    FMoves: TMovesHandler;
    FLoader: TWorkspaceLoader;
    procedure SyncDocument(AFileId: TFileId; AServer: TObject);
    procedure CloseDocument(AFileId: TFileId; AServer: TObject);
    procedure RefreshSnapshots;
    procedure RenameFiles(const AOldUri, ANewUri: string);
    procedure LoaderFolders;
    procedure LoaderApplied;
    procedure RepublishDiagnostics;
  public
    constructor Create;
    destructor Destroy; override;
    procedure AttachToServer(AServer: TLspServer);
    procedure WireCompletion;
    procedure WireNavigate;
    procedure WireOccurrences;
    procedure WireDiagnostics;
    procedure WireSymbols;
    procedure WireHierarchy;
    procedure WireRegions;
    procedure WireTokens;
    procedure WireHints;
    procedure WireRename;
    procedure WireActions;
    procedure WireFormat;
    procedure WireLinks;
    procedure WireMoves;
    { Starts project-graph loading: wires the loader to the server's
      initialized, configuration, workspace-folder and project.xml events.
      Call after AttachToServer. }
    procedure WireWorkspace;
    { Stops the load worker (bounded wait). Call once Server.Run returned. }
    procedure Shutdown;
    property Host: TAnalysisHost read FHost;
    property Composite: TIdeCompositeHandler read FComposite;
    property Loader: TWorkspaceLoader read FLoader;
  end;

implementation

constructor TIdeCompositeHandler.Create;
begin
  inherited Create();
  FHandlers := TList<ILspRequestHandler>.Create();
end;

destructor TIdeCompositeHandler.Destroy;
begin
  FHandlers.Free();
  inherited Destroy();
end;

procedure TIdeCompositeHandler.Add(const AHandler: ILspRequestHandler);
begin
  if AHandler <> nil then
    FHandlers.Add(AHandler);
end;

procedure TIdeCompositeHandler.PopulateServerCapabilities(
  const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
var
  I: Int;
begin
  for I := 0 to FHandlers.Count - 1 do
    FHandlers[I].PopulateServerCapabilities(AClientCaps, ACapsObj);
end;

function TIdeCompositeHandler.HandleRequest(const AMethod: string;
  AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData;
  out AErrCode: Int32; out AErrMsg: string): Boolean;
var
  I: Int;
  SavedCode: Int32;
  SavedMsg: string;
  HasRefusal: Boolean;
begin
  Result := False;
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  { A leaf that refuses a request (rename collision, no target, bad
    identifier) reports False with its own error code and message. Later
    leaves reset the out-params to the method-not-found default on entry,
    which used to clobber the refusal. Keep the first refusal and restore
    the default before asking the next leaf, so a later leaf can still
    answer True while the refusal survives when none does. }
  SavedCode := 0;
  SavedMsg := '';
  HasRefusal := False;
  for I := 0 to FHandlers.Count - 1 do
  begin
    if FHandlers[I].HandleRequest(AMethod, AParams, ACancel, AResult,
      AErrCode, AErrMsg) then
      Exit(True);
    if not HasRefusal and (AErrCode <> LSP_ERR_METHOD_NOT_FOUND) then
    begin
      SavedCode := AErrCode;
      SavedMsg := AErrMsg;
      HasRefusal := True;
    end;
    AErrCode := LSP_ERR_METHOD_NOT_FOUND;
    AErrMsg := 'Method not found: ' + AMethod;
  end;
  if HasRefusal then
  begin
    AErrCode := SavedCode;
    AErrMsg := SavedMsg;
  end;
end;

procedure TIdeCompositeHandler.OnDocumentChanged(AFileId: TFileId;
  AServer: TObject);
var
  I: Int;
begin
  { Host sync runs before fan-out so leaves that read during notification
    (diagnostic push) see the new text, not the previous snapshot. }
  if Assigned(OnNotified) then
    OnNotified(AFileId, AServer);
  for I := 0 to FHandlers.Count - 1 do
    FHandlers[I].OnDocumentChanged(AFileId, AServer);
end;

procedure TIdeCompositeHandler.OnDocumentClosed(AFileId: TFileId;
  AServer: TObject);
var
  I: Int;
begin
  for I := 0 to FHandlers.Count - 1 do
    FHandlers[I].OnDocumentClosed(AFileId, AServer);
  if Assigned(OnClosed) then
    OnClosed(AFileId, AServer);
end;

procedure TIdeCompositeHandler.OnWorkspaceChanged(const AAdded,
  ARemoved: TStringList; AServer: TObject);
var
  I: Int;
begin
  for I := 0 to FHandlers.Count - 1 do
    FHandlers[I].OnWorkspaceChanged(AAdded, ARemoved, AServer);
  if Assigned(OnFoldersChanged) then
    OnFoldersChanged();
end;

constructor TFrontendAdapter.Create;
begin
  inherited Create();
  FPathIds := TDictionary<string, TFileId>.Create();
end;

destructor TFrontendAdapter.Destroy;
begin
  FPathIds.Free();
  inherited Destroy();
end;

function TFrontendAdapter.ParseFileSyntax(AFileId: TFileId;
  const AFilePath, ASource: string; ATextRev: Int64; ADefines: TStringList;
  const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
var
  Provider: TSnapshotSourceProvider;
begin
  Provider := TSnapshotSourceProvider.Create();
  try
    if AOverlays <> nil then
      Provider.SetOverlay(AFilePath, ASource);
    Result := TLspFrontend.ParseFileSyntax(AFileId, AFilePath, ASource,
      ATextRev, ADefines, Provider);
  finally
    Provider.Free();
  end;
end;

function TFrontendAdapter.AnalyseFileSemantics(AFileId: TFileId;
  const AFilePath, ASource: string; AContext: TCompilationContext;
  const AOverlays: TDictionary<string, string>;
  ARev: Int64): TFileSemanticFacts;
var
  Provider: TSnapshotSourceProvider;
  OverlayKeys: TList<string>;
  OKey: string;
  Resolver: TFileIdResolver;
begin
  FPathIds[UpperCase(AFilePath)] := AFileId;
  Provider := TSnapshotSourceProvider.Create();
  try
    if AOverlays <> nil then
    begin
      OverlayKeys := AOverlays.Keys();
      try
        for OKey in OverlayKeys do
          Provider.SetOverlay(OKey, AOverlays[OKey]);
      finally
        OverlayKeys.Free();
      end;
    end;
    Provider.SetOverlay(AFilePath, ASource);
    Resolver := function(const APath: string): TFileId
    begin
      if not FPathIds.TryGetValue(UpperCase(APath), Result) then
        Result := 0;
    end;
    Result := TLspFrontend.AnalyseFileSemantics(AFileId, AFilePath, ASource,
      AContext, Provider, ARev, Resolver);
  finally
    Provider.Free();
  end;
end;

{ Revision-cached snapshot source for query handlers. The cached snapshot
  is refreshed when the host revision moves; handlers borrowing facts must
  not free them. }
constructor THostLensProvider.Create(AHost: TAnalysisHost);
begin
  inherited Create();
  FHost := AHost;
  FSnap := nil;
  FSnapRev := 0;
end;

destructor THostLensProvider.Destroy;
begin
  if FSnap <> nil then
    FSnap.Free();
  inherited Destroy();
end;

function THostLensProvider.CurrentSnapshot: TAnalysisSnapshot;
begin
  if FHost = nil then
    Exit(nil);
  if (FSnap = nil) or (FSnapRev <> FHost.Revision) then
  begin
    if FSnap <> nil then
      FSnap.Free();
    FSnap := FHost.CreateSnapshot();
    if FSnap <> nil then
      FSnapRev := FSnap.Revision
    else
      FSnapRev := FHost.Revision;
  end;
  Result := FSnap;
end;

procedure THostLensProvider.Invalidate;
begin
  if FSnap <> nil then
  begin
    FSnap.Free();
    FSnap := nil;
  end;
end;

function THostLensProvider.GetSyntax(AFileId: TFileId): TFileSyntaxFacts;
var
  Snap: TAnalysisSnapshot;
begin
  Snap := CurrentSnapshot();
  if Snap <> nil then
    Result := Snap.GetSyntax(AFileId, nil)
  else
    Result := nil;
end;

function THostLensProvider.GetOwnSemantics(AFileId: TFileId): TFileSemanticFacts;
var
  Snap: TAnalysisSnapshot;
begin
  Snap := CurrentSnapshot();
  if Snap <> nil then
    Result := Snap.GetSemantics(AFileId, nil)
  else
    Result := nil;
end;

function THostLensProvider.GetAllSemantics: TList<TFileSemanticFacts>;
var
  Snap: TAnalysisSnapshot;
begin
  Snap := CurrentSnapshot();
  if Snap <> nil then
    Result := Snap.GetAllSemantics()
  else
    Result := TList<TFileSemanticFacts>.Create();
end;

{ Owns the host, the frontend adapter, every leaf handler and the
  composite. AttachToServer hands the server one multiplexed handler and
  keeps host documents and occurrence snapshots in step with server
  notifications. Project-graph loading stays a follow-up: without a graph
  the host analyses in standalone (default-context) mode. }
constructor TServerAssembly.Create;
begin
  inherited Create();
  FAdapter := TFrontendAdapter.Create();
  FHost := TAnalysisHost.Create(FAdapter);
  FComposite := TIdeCompositeHandler.Create();
  FProvider := THostLensProvider.Create(FHost);
  FServer := nil;
  FOutline := nil;
  FInspect := nil;
  FComplete := nil;
  FNavigate := nil;
  FOccurrences := nil;
  FDiagnostics := nil;
  FSymbols := nil;
  FHierarchy := nil;
  FRegions := nil;
  FTokens := nil;
  FHints := nil;
  FRename := nil;
  FActions := nil;
  FFormat := nil;
  FLinks := nil;
  FMoves := nil;
  FLoader := nil;
end;

destructor TServerAssembly.Destroy;
begin
  Shutdown();
  if FLoader <> nil then
    FLoader.Free();
  FNavigate.Free();
  FComplete.Free();
  FOccurrences.Free();
  FInspect.Free();
  FOutline.Free();
  FDiagnostics.Free();
  FSymbols.Free();
  FHierarchy.Free();
  FRegions.Free();
  FTokens.Free();
  FHints.Free();
  FRename.Free();
  FActions.Free();
  FFormat.Free();
  FLinks.Free();
  FMoves.Free();
  FComposite.Free();
  FProvider.Free();
  FHost.Free();
  FAdapter.Free();
  inherited Destroy();
end;

procedure TServerAssembly.SyncDocument(AFileId: TFileId; AServer: TObject);
var
  Srv: TLspServer;
  Doc: TDocumentRecord;
begin
  if not (AServer is TLspServer) then
    Exit;
  Srv := TLspServer(AServer);
  Doc := Srv.Documents.GetDocument(AFileId);
  if Doc = nil then
    Exit;
  FHost.SyncServerDocument(Doc.Uri, Doc.LanguageId, Doc.Version, Doc.Text);
  RefreshSnapshots();
end;

{ Rebinds every pinned-snapshot leaf after the host changed. Hints and
  actions resolve through the provider on each request and links reads the
  host directly, so only the Snapshot-property leaves rebind here. }
procedure TServerAssembly.RefreshSnapshots;
begin
  FProvider.Invalidate();
  { Pinned-snapshot leaves rebind to the refreshed snapshot; the host
    revision only moves when analysis actually re-ran. }
  if FOccurrences <> nil then
    FOccurrences.Snapshot := FProvider.CurrentSnapshot();
  if FSymbols <> nil then
    FSymbols.Snapshot := FProvider.CurrentSnapshot();
  if FHierarchy <> nil then
    FHierarchy.Snapshot := FProvider.CurrentSnapshot();
  if FRegions <> nil then
    FRegions.Snapshot := FProvider.CurrentSnapshot();
  if FTokens <> nil then
    FTokens.Snapshot := FProvider.CurrentSnapshot();
  if FRename <> nil then
    FRename.Snapshot := FProvider.CurrentSnapshot();
  if FFormat <> nil then
    FFormat.Snapshot := FProvider.CurrentSnapshot();
  if FMoves <> nil then
    FMoves.Snapshot := FProvider.CurrentSnapshot();
end;

{ Server didRename fan-out: the server already mirrored the buffer onto the
  new URI, so refresh the host (close plus open re-analyses and refreshes
  dependents) and rebind snapshots. Unknown files are refused by the host
  path and leave the snapshot untouched. }
procedure TServerAssembly.RenameFiles(const AOldUri, ANewUri: string);
var
  Doc: TDocumentRecord;
  NewId: TFileId;
begin
  if FServer = nil then
    Exit;
  Doc := FServer.Documents.GetDocument(FServer.Documents.FindByUri(ANewUri));
  if Doc = nil then
    Exit;
  if ApplyDidRenameFiles(FHost, AOldUri, ANewUri, Doc.LanguageId,
    Doc.Version, NewId) then
    RefreshSnapshots();
end;

procedure TServerAssembly.CloseDocument(AFileId: TFileId; AServer: TObject);
var
  Srv: TLspServer;
  Doc: TDocumentRecord;
begin
  if not (AServer is TLspServer) then
    Exit;
  Srv := TLspServer(AServer);
  Doc := Srv.Documents.GetDocument(AFileId);
  if (Doc <> nil) and (Doc.Uri <> '') then
    FHost.ApplyDocumentClose(Doc.Uri);
  FProvider.Invalidate();
end;

procedure TServerAssembly.AttachToServer(AServer: TLspServer);
begin
  { Leaves hold a weak server reference for open-buffer text and client
    capabilities, so they are bound here where the server exists. Wire*
    methods run after attach and reuse FServer. }
  FServer := AServer;
  if FOutline = nil then
    FOutline := TOutlineHandler.Create(FServer);
  if FInspect = nil then
    FInspect := TInspectHandler.Create(FServer);
  FComposite.Add(FOutline);
  FComposite.Add(FInspect);
  if FComplete <> nil then
    FComposite.Add(FComplete);
  if FNavigate <> nil then
    FComposite.Add(FNavigate);
  if FOccurrences <> nil then
    FComposite.Add(FOccurrences);
  if FDiagnostics <> nil then
    FComposite.Add(FDiagnostics);
  if FSymbols <> nil then
    FComposite.Add(FSymbols);
  if FHierarchy <> nil then
    FComposite.Add(FHierarchy);
  if FRegions <> nil then
    FComposite.Add(FRegions);
  if FTokens <> nil then
    FComposite.Add(FTokens);
  if FHints <> nil then
    FComposite.Add(FHints);
  if FRename <> nil then
    FComposite.Add(FRename);
  if FActions <> nil then
    FComposite.Add(FActions);
  if FFormat <> nil then
    FComposite.Add(FFormat);
  if FLinks <> nil then
    FComposite.Add(FLinks);
  if FMoves <> nil then
    FComposite.Add(FMoves);
  AServer.OnRenameFiles := procedure(const AOldUri, ANewUri: string)
  begin
    RenameFiles(AOldUri, ANewUri);
  end;
  FInspect.SnapshotProvider := function: TAnalysisSnapshot
  begin
    Result := FProvider.CurrentSnapshot();
  end;
  FComposite.OnNotified := procedure(AFileId: TFileId; AServerObj: TObject)
  begin
    SyncDocument(AFileId, AServerObj);
  end;
  FComposite.OnClosed := procedure(AFileId: TFileId; AServerObj: TObject)
  begin
    CloseDocument(AFileId, AServerObj);
  end;
  AServer.Handler := FComposite;
end;

procedure TServerAssembly.WireCompletion;
begin
  if FComplete = nil then
  begin
    FComplete := TCompleteHandler.Create(FServer, FProvider);
    FComposite.Add(FComplete);
  end;
end;

procedure TServerAssembly.WireNavigate;
begin
  if FNavigate = nil then
  begin
    FNavigate := TNavigateHandler.Create(FServer, FHost);
    FComposite.Add(FNavigate);
  end;
end;

procedure TServerAssembly.WireOccurrences;
begin
  if FOccurrences = nil then
  begin
    FOccurrences := TOccurrencesHandler.Create(FServer);
    FOccurrences.Snapshot := FProvider.CurrentSnapshot();
    FComposite.Add(FOccurrences);
  end;
end;

procedure TServerAssembly.WireDiagnostics;
begin
  if FDiagnostics = nil then
  begin
    FDiagnostics := TDiagnosticsHandler.Create(FServer, FProvider);
    FComposite.Add(FDiagnostics);
  end;
end;

procedure TServerAssembly.WireSymbols;
begin
  if FSymbols = nil then
  begin
    FSymbols := TSymbolsHandler.Create(FServer);
    FSymbols.Snapshot := FProvider.CurrentSnapshot();
    FComposite.Add(FSymbols);
  end;
end;

procedure TServerAssembly.WireHierarchy;
begin
  if FHierarchy = nil then
  begin
    FHierarchy := THierarchyHandler.Create(FServer);
    FHierarchy.Snapshot := FProvider.CurrentSnapshot();
    FComposite.Add(FHierarchy);
  end;
end;

procedure TServerAssembly.WireRegions;
begin
  if FRegions = nil then
  begin
    FRegions := TRegionsHandler.Create(FServer);
    FRegions.Snapshot := FProvider.CurrentSnapshot();
    FComposite.Add(FRegions);
  end;
end;

procedure TServerAssembly.WireTokens;
begin
  if FTokens = nil then
  begin
    FTokens := TTokensHandler.Create(FServer);
    FTokens.Snapshot := FProvider.CurrentSnapshot();
    FComposite.Add(FTokens);
  end;
end;

procedure TServerAssembly.WireHints;
begin
  if FHints = nil then
  begin
    FHints := THintsHandler.Create(FServer);
    FHints.SnapshotProvider := function: TAnalysisSnapshot
    begin
      Result := FProvider.CurrentSnapshot();
    end;
    FComposite.Add(FHints);
  end;
end;

procedure TServerAssembly.WireRename;
begin
  if FRename = nil then
  begin
    FRename := TRenameHandler.Create(FServer);
    FRename.Snapshot := FProvider.CurrentSnapshot();
    FComposite.Add(FRename);
  end;
end;

procedure TServerAssembly.WireActions;
begin
  if FActions = nil then
  begin
    FActions := TActionsHandler.Create(FServer,
      function: TAnalysisSnapshot
      begin
        Result := FProvider.CurrentSnapshot();
      end);
    FComposite.Add(FActions);
  end;
end;

procedure TServerAssembly.WireFormat;
begin
  if FFormat = nil then
  begin
    FFormat := TFormatHandler.Create(FServer);
    FFormat.Snapshot := FProvider.CurrentSnapshot();
    FComposite.Add(FFormat);
  end;
end;

procedure TServerAssembly.WireLinks;
begin
  if FLinks = nil then
  begin
    FLinks := TLinksHandler.Create(FServer, FHost);
    FComposite.Add(FLinks);
  end;
end;

procedure TServerAssembly.WireMoves;
begin
  if FMoves = nil then
  begin
    FMoves := TMovesHandler.Create(FServer);
    FMoves.Host := FHost;
    FMoves.Snapshot := FProvider.CurrentSnapshot();
    FComposite.Add(FMoves);
  end;
end;

{ The folders the loader resolves: the client's workspace folders, or its
  root when it sent none. }
procedure TServerAssembly.LoaderFolders;
var
  Uris: TStringList;
begin
  Uris := TStringList.Create();
  try
    Uris.AddStrings(FServer.WorkspaceFolders);
    if (Uris.Count = 0) and (FServer.RootUri <> '') then
      Uris.Add(FServer.RootUri);
    FLoader.SetFolderUris(Uris);
  finally
    Uris.Free();
  end;
end;

{ A push client never pulls: after the graph changed, publish the reports that
  moved. Any open file id serves, the handler compares every open file. }
procedure TServerAssembly.RepublishDiagnostics;
var
  Snap: TAnalysisSnapshot;
  Ids: TList<TFileId>;
  Id: TFileId;
  Doc: TDocumentRecord;
begin
  if (FDiagnostics = nil) or FServer.ClientCaps.SupportsPullDiagnostics then
    Exit;
  Snap := FProvider.CurrentSnapshot();
  if Snap = nil then
    Exit;
  Ids := Snap.GetAllFileIds();
  try
    for Id in Ids do
    begin
      Doc := FServer.Documents.GetDocument(Id);
      if (Doc <> nil) and Doc.IsOpen then
      begin
        FDiagnostics.OnDocumentChanged(Id, FServer);
        Break;
      end;
    end;
  finally
    Ids.Free();
  end;
end;

procedure TServerAssembly.LoaderApplied;
begin
  RefreshSnapshots();
  RepublishDiagnostics();
end;

procedure TServerAssembly.WireWorkspace;
begin
  if (FServer = nil) or (FLoader <> nil) then
    Exit;
  FLoader := TWorkspaceLoader.Create(FHost);
  { Worker thread: both writes go through the server's locked frame writer. }
  FLoader.OnLog := procedure(const AMessage: string)
  begin
    FServer.LogWarning(AMessage);
  end;
  FLoader.OnRefresh := procedure
  begin
    if FServer.ClientCaps.SupportsPullDiagnostics then
      FServer.RequestDiagnosticRefresh();
  end;
  FLoader.OnApplied := procedure
  begin
    LoaderApplied();
  end;

  { Dispatcher thread from here on. }
  FServer.OnBeforeMessage := procedure
  begin
    FLoader.DrainResult();
  end;
  FServer.OnInitialized := procedure
  begin
    LoaderFolders();
    FLoader.Reload(FServer.ClientCaps.SupportsConfigurationPull);
  end;
  FServer.OnConfigurationChanged := procedure(ASettings: TConfigSettings)
  begin
    { ASettings belongs to the server: copied here, never kept. }
    FLoader.ApplySettings(ASettings);
    LoaderFolders();
    FLoader.Reload(False);
  end;
  FServer.OnConfigurationAnswered := procedure
  begin
    FLoader.ConfigAnswered();
  end;
  FServer.OnManifestChanged := procedure
  begin
    LoaderFolders();
    FLoader.Reload(False);
  end;
  FComposite.OnFoldersChanged := procedure
  begin
    LoaderFolders();
    FLoader.Reload(FServer.ClientCaps.SupportsConfigurationPull);
  end;
end;

procedure TServerAssembly.Shutdown;
begin
  if FLoader = nil then
    Exit;
  if not FLoader.Stop(DefaultStopJoinMs) then
  begin
    { The resolver did not return: leave the loader to the process exit. }
    AbandonLoader(FLoader);
    FLoader := nil;
  end;
end;

end.
