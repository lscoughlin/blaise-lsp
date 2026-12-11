{
  blaise-lsp - Project-graph loading and reloading (card SV4).

  TWorkspaceLoader runs TProjectLoader.LoadWorkspace (which spawns
  `pasbuild resolve`) on one worker thread, so the dispatcher keeps answering
  requests while a resolve runs.

  Threading, in one place:

    dispatcher thread   SetFolderUris, ApplySettings, Reload, ConfigAnswered,
                        DrainResult, Stop. These are the only callers of the
                        TAnalysisHost and the only code that ever applies a
                        graph, so snapshots, the analysis caches and the leaf
                        handlers stay single-threaded.
    worker thread       WorkerLoop only. It reads an immutable load request
                        (a private folder list and a TWorkspaceConfig that the
                        dispatcher never mutates after handing it over), runs
                        LoadWorkspace, and posts the result into a one-slot
                        mailbox (DeliverResult). It then calls the two sinks,
                        which must be thread-safe: a window/logMessage Warning
                        and a diagnostics refresh (both write through the
                        server's locked frame writer).

  Every field shared by the two threads is guarded by FLock. Results are
  stamped with the generation of the request that produced them; a result
  older than the newest request is discarded and freed, so a burst of
  triggers costs one load per generation actually started and the last
  request always wins. The dispatcher drains the mailbox at the start of the
  next message it processes (the server's OnBeforeMessage hook); the refresh
  the worker sends wakes the client, whose diagnostic pull arrives as that
  message.

  First load: with a pull client the load triggered by `initialized` is held
  until the first configuration answer arrives (ConfigAnswered), or until
  ConfigWaitMs has passed, so the first resolve already carries the replied
  profiles. A configuration that differs from the last one replaces the held
  request.

  Failure: LoadWorkspace reports it through a stale graph. If a graph is
  applied already, the dispatcher applies a stale clone of it (its contexts
  are labelled IsStale, the revision moves once); otherwise nothing changes
  and standalone analysis carries on. The resolver's message goes out as a
  window/logMessage Warning either way.
}
unit Lsp.Workspace;

interface

uses
  SysUtils, Classes, Generics.Collections,
  Lsp.Text, Lsp.Project, Lsp.Config, Lsp.Analysis;

const
  DefaultConfigWaitMs = 3000;
  DefaultStopJoinMs = 2000;

type
  TWorkspaceNotice = reference to procedure;
  TWorkspaceLogSink = reference to procedure(const AMessage: string);

  { One unit of work for the worker. Immutable after Reload hands it over. }
  TLoadRequest = class
  public
    Generation: Int64;
    Config: TWorkspaceConfig;
    Folders: TStringList;
    constructor Create;
    destructor Destroy; override;
  end;

  TWorkspaceLoader = class;

  TWorkspaceLoadThread = class(TThread)
  private
    [Unretained] FOwner: TWorkspaceLoader;
  protected
    procedure Execute; override;
  public
    constructor Create(AOwner: TWorkspaceLoader);
  end;

  TWorkspaceLoader = class
  private
    FHost: TAnalysisHost;
    FLock: TCriticalSection;
    FWake: TEvent;
    FWorkerDone: TEvent;
    FSleeper: TEvent;
    FThread: TWorkspaceLoadThread;
    FStopRequested: Boolean;
    FStopped: Boolean;
    FGeneration: Int64;
    FPending: TLoadRequest;
    FHold: Boolean;
    FConfigWaitMs: Int;
    FBusy: Boolean;
    FCompleted: Int;
    FLoadCount: Int;
    FHadContexts: Boolean;
    FHasResult: Boolean;
    FResultGraph: TProjectGraph;
    FResultFailed: Boolean;
    FResultError: string;
    FConfig: TWorkspaceConfig;
    FFolders: TStringList;
    FCurrentGraph: TProjectGraph;
    FOnLog: TWorkspaceLogSink;
    FOnRefresh: TWorkspaceNotice;
    FOnApplied: TWorkspaceNotice;

    procedure EnsureThread;
    procedure RunLoad(AReq: TLoadRequest);
    function GetGeneration: Int64;
    function GetLoadCount: Int;
    function GetCompleted: Int;
  public
    constructor Create(AHost: TAnalysisHost);
    destructor Destroy; override;

    { Dispatcher thread. }
    procedure SetFolderUris(const AUris: TStringList);
    { Copies what it needs out of ASettings (the server owns them and frees
      them after the hook). Builds a fresh TWorkspaceConfig so profiles of
      removed folders do not linger. }
    procedure ApplySettings(ASettings: TConfigSettings);
    { Queues a load of the current folders and settings. Replaces any request
      that has not started. AHoldForConfig delays the start until
      ConfigAnswered or ConfigWaitMs. }
    procedure Reload(AHoldForConfig: Boolean);
    { The first (or next) workspace/configuration answer was handled. }
    procedure ConfigAnswered;
    { Applies a posted result to the host. True when the host changed. }
    function DrainResult: Boolean;
    { Asks the worker to stop and waits up to AJoinMs for it. False when it is
      still busy (a resolver that does not return); the caller must then keep
      the loader alive (AbandonLoader). Safe to call twice. }
    function Stop(AJoinMs: Int): Boolean;

    { Worker thread. }
    procedure WorkerLoop;
    { Posts a result for a request of generation AGeneration. A result older
      than the newest request is freed and False is returned. Takes ownership
      of AGraph either way. }
    function DeliverResult(AGeneration: Int64; AGraph: TProjectGraph;
      AFailed: Boolean; const AError: string): Boolean;

    { True once no request is queued, held or running. }
    function IsIdle: Boolean;
    { Waits (bounded, polling) until IsIdle and at least ACompleted loads have
      finished. The sinks have been called by then. }
    function WaitCompleted(ACompleted, ATimeoutMs: Int): Boolean;

    property Generation: Int64 read GetGeneration;
    { Number of LoadWorkspace calls started. }
    property LoadCount: Int read GetLoadCount;
    { Number of loads finished (result posted or discarded). }
    property Completed: Int read GetCompleted;
    property ConfigWaitMs: Int read FConfigWaitMs write FConfigWaitMs;
    property CurrentGraph: TProjectGraph read FCurrentGraph;
    { The settings the next Reload hands to the worker. Dispatcher thread; a
      configuration object is never changed after a Reload took it, so only
      set fields before the first Reload (ApplySettings replaces it). }
    property Config: TWorkspaceConfig read FConfig;
    { Called on the worker thread; must be thread-safe. }
    property OnLog: TWorkspaceLogSink read FOnLog write FOnLog;
    property OnRefresh: TWorkspaceNotice read FOnRefresh write FOnRefresh;
    { Called on the dispatcher thread after a graph was applied. }
    property OnApplied: TWorkspaceNotice read FOnApplied write FOnApplied;
  end;

{ Keeps a loader whose worker did not stop alive until the process exits. }
procedure AbandonLoader(ALoader: TWorkspaceLoader);

implementation

var
  GAbandoned: TList<TWorkspaceLoader>;

procedure AbandonLoader(ALoader: TWorkspaceLoader);
begin
  if GAbandoned = nil then
    GAbandoned := TList<TWorkspaceLoader>.Create();
  GAbandoned.Add(ALoader);
end;

{ TLoadRequest }

constructor TLoadRequest.Create;
begin
  inherited Create();
  Generation := 0;
  Config := nil;
  Folders := TStringList.Create();
end;

destructor TLoadRequest.Destroy;
begin
  Folders.Free();
  inherited Destroy();
end;

{ TWorkspaceLoadThread }

constructor TWorkspaceLoadThread.Create(AOwner: TWorkspaceLoader);
begin
  inherited Create(True);
  FOwner := AOwner;
end;

procedure TWorkspaceLoadThread.Execute;
begin
  FOwner.WorkerLoop();
end;

{ TWorkspaceLoader }

constructor TWorkspaceLoader.Create(AHost: TAnalysisHost);
begin
  inherited Create();
  FHost := AHost;
  FLock := TCriticalSection.Create();
  FWake := TEvent.Create(False, False);
  FWorkerDone := TEvent.Create(True, False);
  FSleeper := TEvent.Create(True, False);
  FThread := nil;
  FStopRequested := False;
  FStopped := False;
  FGeneration := 0;
  FPending := nil;
  FHold := False;
  FConfigWaitMs := DefaultConfigWaitMs;
  FBusy := False;
  FCompleted := 0;
  FLoadCount := 0;
  FHadContexts := False;
  FHasResult := False;
  FResultGraph := nil;
  FConfig := TWorkspaceConfig.Create();
  FFolders := TStringList.Create();
  FCurrentGraph := nil;
end;

destructor TWorkspaceLoader.Destroy;
begin
  if not FStopped then
    Stop(DefaultStopJoinMs);
  if FResultGraph <> nil then
    FResultGraph.Free();
  FFolders.Free();
  FSleeper.Free();
  FWorkerDone.Free();
  FWake.Free();
  FLock.Free();
  inherited Destroy();
end;

function TWorkspaceLoader.GetGeneration: Int64;
begin
  FLock.Enter();
  try
    Result := FGeneration;
  finally
    FLock.Leave();
  end;
end;

function TWorkspaceLoader.GetLoadCount: Int;
begin
  FLock.Enter();
  try
    Result := FLoadCount;
  finally
    FLock.Leave();
  end;
end;

function TWorkspaceLoader.GetCompleted: Int;
begin
  FLock.Enter();
  try
    Result := FCompleted;
  finally
    FLock.Leave();
  end;
end;

procedure TWorkspaceLoader.SetFolderUris(const AUris: TStringList);
var
  I: Int;
  Path: string;
begin
  FFolders.Clear();
  if AUris = nil then
    Exit;
  for I := 0 to AUris.Count - 1 do
  begin
    if UriToFilePath(AUris.Get(I), Path) and (Path <> '') then
      FFolders.Add(Path);
  end;
end;

procedure TWorkspaceLoader.ApplySettings(ASettings: TConfigSettings);
var
  Fresh: TWorkspaceConfig;
begin
  Fresh := TWorkspaceConfig.Create();
  ApplyToWorkspaceConfig(ASettings, Fresh);
  FConfig := Fresh;
end;

procedure TWorkspaceLoader.EnsureThread;
begin
  FLock.Enter();
  try
    if FStopRequested or (FThread <> nil) then
      Exit;
  finally
    FLock.Leave();
  end;
  FThread := TWorkspaceLoadThread.Create(Self);
  FThread.Start();
end;

procedure TWorkspaceLoader.Reload(AHoldForConfig: Boolean);
var
  Req: TLoadRequest;
begin
  Req := TLoadRequest.Create();
  Req.Config := FConfig;
  Req.Folders.AddStrings(FFolders);
  FLock.Enter();
  try
    if FStopRequested then
      Exit;
    Inc(FGeneration);
    Req.Generation := FGeneration;
    FPending := Req;
    FHold := AHoldForConfig;
  finally
    FLock.Leave();
  end;
  EnsureThread();
  FWake.SetEvent();
end;

procedure TWorkspaceLoader.ConfigAnswered;
var
  Changed: Boolean;
begin
  FLock.Enter();
  try
    Changed := FHold;
    FHold := False;
  finally
    FLock.Leave();
  end;
  if Changed then
    FWake.SetEvent();
end;

procedure TWorkspaceLoader.WorkerLoop;
var
  Req: TLoadRequest;
  Mode: Int;
  HoldGen: Int64;
  Quit: Boolean;
begin
  Quit := False;
  while not Quit do
  begin
    Req := nil;
    Mode := 0;
    HoldGen := 0;
    FLock.Enter();
    try
      if FStopRequested then
        Quit := True
      else if FPending = nil then
        Mode := 0
      else if FHold then
      begin
        Mode := 1;
        HoldGen := FPending.Generation;
      end
      else
      begin
        Req := FPending;
        FPending := nil;
        FBusy := True;
        Inc(FLoadCount);
        Mode := 2;
      end;
    finally
      FLock.Leave();
    end;
    if Quit then
      Break;
    if Mode = 0 then
      FWake.WaitFor(INFINITE)
    else if Mode = 1 then
    begin
      if FWake.WaitFor(UInt32(FConfigWaitMs)) = wrTimeout then
      begin
        { No answer in time: load with the settings we have. }
        FLock.Enter();
        try
          if FHold and (FPending <> nil) and (FPending.Generation = HoldGen) then
            FHold := False;
        finally
          FLock.Leave();
        end;
      end;
    end
    else
    begin
      RunLoad(Req);
      Req := nil;
    end;
  end;
  FWorkerDone.SetEvent();
end;

procedure TWorkspaceLoader.RunLoad(AReq: TLoadRequest);
var
  Graph: TProjectGraph;
  Failed: Boolean;
  ErrText: string;
  Posted, HadBefore, HasNow, Stopping: Boolean;
begin
  Graph := nil;
  ErrText := '';
  try
    Graph := TProjectLoader.LoadWorkspace(AReq.Folders, AReq.Config, nil);
  except
    on E: Exception do
    begin
      ErrText := 'Project load failed: ' + E.Message;
      Graph := nil;
    end;
  end;

  Failed := (Graph = nil) or Graph.Stale;
  if (Graph <> nil) and Graph.Stale then
    ErrText := Graph.LastError;
  HasNow := (Graph <> nil) and (not Failed) and (Graph.Contexts.Count > 0);

  FLock.Enter();
  try
    Stopping := FStopRequested;
    HadBefore := FHadContexts;
  finally
    FLock.Leave();
  end;

  Posted := False;
  if (not Stopping) and (Graph <> nil) then
  begin
    { Ownership passes to the mailbox: do not touch Graph afterwards. }
    Posted := DeliverResult(AReq.Generation, Graph, Failed, ErrText);
    Graph := nil;
  end
  else if (not Stopping) and Failed then
  begin
    { LoadWorkspace raised: nothing to post, but the user must hear of it. }
    Posted := (AReq.Generation = GetGeneration());
  end;
  if Graph <> nil then
    Graph.Free();

  if Posted and (not Stopping) then
  begin
    if Failed then
    begin
      if Assigned(FOnLog) then
        FOnLog(ErrText);
    end
    else
    begin
      FLock.Enter();
      try
        FHadContexts := HasNow;
      finally
        FLock.Leave();
      end;
      if (HasNow or HadBefore) and Assigned(FOnRefresh) then
        FOnRefresh();
    end;
  end;

  FLock.Enter();
  try
    FBusy := False;
    Inc(FCompleted);
  finally
    FLock.Leave();
  end;
end;

function TWorkspaceLoader.DeliverResult(AGeneration: Int64; AGraph: TProjectGraph;
  AFailed: Boolean; const AError: string): Boolean;
begin
  FLock.Enter();
  try
    if AGeneration = FGeneration then
    begin
      if FResultGraph <> nil then
        FResultGraph.Free();
      FResultGraph := AGraph;
      FResultFailed := AFailed;
      FResultError := AError;
      FHasResult := True;
      Result := True;
    end
    else
      Result := False;
  finally
    FLock.Leave();
  end;
  if not Result then
    AGraph.Free();
end;

function TWorkspaceLoader.DrainResult: Boolean;
var
  Graph, Applied: TProjectGraph;
  Failed, Take: Boolean;
  ErrText: string;
begin
  Result := False;
  Graph := nil;
  Failed := False;
  ErrText := '';
  FLock.Enter();
  try
    Take := FHasResult;
    if Take then
    begin
      Graph := FResultGraph;
      Failed := FResultFailed;
      ErrText := FResultError;
      FResultGraph := nil;
      FHasResult := False;
    end;
  finally
    FLock.Leave();
  end;
  if not Take then
    Exit;

  if Failed then
  begin
    { Keep the previous graph, labelled stale. With none there is nothing to
      label and standalone analysis already runs. }
    if Graph <> nil then
      Graph.Free();
    if FCurrentGraph = nil then
      Exit;
    Applied := FCurrentGraph.CloneAsStale(ErrText);
    FHost.ApplyProjectGraph(Applied);
    FCurrentGraph := Applied;
    Result := True;
    Exit;
  end;

  if Graph = nil then
    Exit;
  if (FCurrentGraph = nil) and (Graph.Contexts.Count = 0) then
  begin
    Graph.Free();
    Exit;
  end;
  if FCurrentGraph <> nil then
    Graph.Revision := FCurrentGraph.Revision + 1;
  FHost.ApplyProjectGraph(Graph);
  FCurrentGraph := Graph;
  FHost.ReanalyseOpenDocuments();
  if Assigned(FOnApplied) then
    FOnApplied();
  Result := True;
end;

function TWorkspaceLoader.Stop(AJoinMs: Int): Boolean;
var
  Started: Boolean;
begin
  FLock.Enter();
  try
    FStopRequested := True;
    Started := FThread <> nil;
  finally
    FLock.Leave();
  end;
  Result := True;
  if Started then
  begin
    FWake.SetEvent();
    if FWorkerDone.WaitFor(UInt32(AJoinMs)) = wrSignaled then
      FThread := nil
    else
      Result := False;
  end;
  if Result then
    FStopped := True;
end;

function TWorkspaceLoader.IsIdle: Boolean;
begin
  FLock.Enter();
  try
    Result := (FPending = nil) and (not FBusy);
  finally
    FLock.Leave();
  end;
end;

function TWorkspaceLoader.WaitCompleted(ACompleted, ATimeoutMs: Int): Boolean;
var
  Polls: Int;
begin
  Polls := ATimeoutMs div 10;
  Result := False;
  while Polls >= 0 do
  begin
    if IsIdle() and (GetCompleted() >= ACompleted) then
    begin
      Result := True;
      Exit;
    end;
    FSleeper.WaitFor(10);
    Dec(Polls);
  end;
end;

end.
