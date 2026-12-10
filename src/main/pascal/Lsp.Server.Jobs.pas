{
  blaise-lsp - Cancellable analysis job queue (card H4).

  The dispatcher pins one revision after applying all preceding
  notifications, then drives analysis through TJobScheduler.Step.
  Open files sort ahead of background indexing, queued jobs for the
  same files coalesce, cancellation is polled between files,
  declarations and costly queries, and context/dependency revisions
  are revalidated before anything is published. A superseded job
  reports ContentModified and a cancelled job reports RequestCancelled
  exactly once, so neither ever publishes a stale result.
}
unit Lsp.Server.Jobs;

interface

uses
  SysUtils, Classes, Generics.Collections,
  Lsp.Types;

type
  { Job priority grows with declaration order: a foreground query runs
    before diagnostics, and background indexing runs last. }
  TJobKind = (
    jkForegroundQuery,
    jkDiagnostics,
    jkBackgroundIndex
  );

  { One Step outcome. joRequestCancelled maps to LSP_ERR_REQUEST_CANCELLED
    and joContentModified to LSP_ERR_CONTENT_MODIFIED. }
  TJobOutcome = (
    joNoWork,
    joContinue,
    joBlocked,
    joPublished,
    joRequestCancelled,
    joContentModified
  );

  TJobStatus = (
    jsQueued,
    jsRunning,
    jsFinished
  );

  TJobScheduler = class;

  { Work the scheduler cannot do itself: revision tracking, analysis
    and publication. The test suite fakes this; the coordinator adapts
    the real analysis host. AnalyseFile returns False only when the
    run was cancelled through ACancel or AProbe. }
  IJobWorker = interface
    function CurrentRevision: Int64;
    function IsFileOpen(AFileId: TFileId): Boolean;
    function ContextFingerprint(AFileId: TFileId): string;
    function AnalyseFile(AJobId: Int64; AFileId: TFileId;
      ACancel: TCancelToken; AProbe: TJobScheduler): Boolean;
    procedure PublishFile(AJobId: Int64; AFileId: TFileId);
  end;

  { Deterministic barrier for the parked-job acceptance: Arm blocks the
    named step point ('file:<id>'), Release lets it through. }
  TJobGate = class
  private
    FArmed: Boolean;
    FPoint: string;
  public
    constructor Create;
    procedure Arm(const APoint: string);
    procedure Release;
    function IsBlocked(const APoint: string): Boolean;
    property Armed: Boolean read FArmed;
  end;

  { One pinned unit of analysis work over an ordered file list. }
  TAnalysisJob = class
  public
    JobId: Int64;
    Kind: TJobKind;
    PinnedRevision: Int64;
    Files: TList<TFileId>;
    PinnedPrints: TDictionary<TFileId, string>;
    NextIndex: Int;
    PublishedCount: Int;
    StaleSkips: Int;
    Token: TCancelToken;
    Status: TJobStatus;
    CancelReported: Boolean;
    constructor Create(AJobId: Int64; AKind: TJobKind; APinnedRevision: Int64);
    destructor Destroy; override;
    function RemainingHasOpen(AWorker: IJobWorker): Boolean;
  end;

  { Owns queued jobs, drives one file-step per Step call, and guards
    every publication with revision checks. Create with the worker the
    coordinator wires to the analysis host. }
  TJobScheduler = class
  private
    FWorker: IJobWorker;
    FJobs: TList<TAnalysisJob>;
    FNextJobId: Int64;
    FPinnedRevision: Int64;
    FGate: TJobGate;
    FCurrentJob: TAnalysisJob;
    FCoalescedCount: Int;
    FCancelCheckCount: Int;
    FPublishedFileCount: Int;
    FCancelledJobCount: Int;
    FSupersededJobCount: Int;
    FStaleFileSkips: Int;
    function FindJob(AJobId: Int64): TAnalysisJob;
    function PickNext: TAnalysisJob;
    function PollCancel: Boolean;
    function FinishCancel(AJob: TAnalysisJob): TJobOutcome;
    function FinishStale(AJob: TAnalysisJob): TJobOutcome;
    procedure RemoveJob(AJob: TAnalysisJob);
    procedure OrderOpenFirst(AJob: TAnalysisJob);
  public
    constructor Create(AWorker: IJobWorker);
    destructor Destroy; override;

    { Records the snapshot point after preceding notifications. Later
      Enqueue calls pin this revision unless stated otherwise. }
    function PinAfterNotifications(ARevision: Int64): Int64;
    { Queues work pinned at the last pinned revision; merges with an
      unfinished same-kind job on overlapping files. }
    function Enqueue(AKind: TJobKind; const AFiles: array of TFileId): Int64;
    { Same, but pinned at an explicit revision (tests, barriers). }
    function EnqueuePinned(AKind: TJobKind; const AFiles: array of TFileId;
      APinnedRevision: Int64): Int64;
    function Cancel(AJobId: Int64): Boolean;
    procedure CancelAll;
    { Runs one file-step of the highest-priority unfinished job. }
    function Step: TJobOutcome;

    { Cancellation polls for declaration and query loops inside the
      worker. Each call counts one check against the current job. }
    function CheckBetweenDeclarations(const ADeclKey: string): Boolean;
    function CheckBetweenQueries(const AQueryName: string): Boolean;

    function PendingCount: Int;

    property Gate: TJobGate read FGate;
    property PinnedRevision: Int64 read FPinnedRevision;
    property CoalescedCount: Int read FCoalescedCount;
    property CancelCheckCount: Int read FCancelCheckCount;
    property PublishedFileCount: Int read FPublishedFileCount;
    property CancelledJobCount: Int read FCancelledJobCount;
    property SupersededJobCount: Int read FSupersededJobCount;
    property StaleFileSkips: Int read FStaleFileSkips;
  end;

{ Maps an outcome to the JSON-RPC error code the dispatcher reports:
  RequestCancelled (-32800), ContentModified (-32801), else 0. }
function JobOutcomeErrorCode(AOutcome: TJobOutcome): Int32;

implementation

function JobOutcomeErrorCode(AOutcome: TJobOutcome): Int32;
begin
  case AOutcome of
    joRequestCancelled: Result := LSP_ERR_REQUEST_CANCELLED;
    joContentModified: Result := LSP_ERR_CONTENT_MODIFIED;
  else
    Result := 0;
  end;
end;

{ TJobGate }

constructor TJobGate.Create;
begin
  inherited Create();
  FArmed := False;
  FPoint := '';
end;

procedure TJobGate.Arm(const APoint: string);
begin
  FArmed := True;
  FPoint := APoint;
end;

procedure TJobGate.Release;
begin
  FArmed := False;
  FPoint := '';
end;

function TJobGate.IsBlocked(const APoint: string): Boolean;
begin
  Result := FArmed and (FPoint = APoint);
end;

{ TAnalysisJob }

constructor TAnalysisJob.Create(AJobId: Int64; AKind: TJobKind; APinnedRevision: Int64);
begin
  inherited Create();
  JobId := AJobId;
  Kind := AKind;
  PinnedRevision := APinnedRevision;
  Files := TList<TFileId>.Create();
  PinnedPrints := TDictionary<TFileId, string>.Create();
  NextIndex := 0;
  PublishedCount := 0;
  StaleSkips := 0;
  Token := TCancelToken.Create();
  Status := jsQueued;
  CancelReported := False;
end;

destructor TAnalysisJob.Destroy;
begin
  Token.Free();
  PinnedPrints.Free();
  Files.Free();
  inherited Destroy();
end;

function TAnalysisJob.RemainingHasOpen(AWorker: IJobWorker): Boolean;
var
  I: Int;
begin
  Result := False;
  if AWorker = nil then
    Exit;
  for I := NextIndex to Files.Count - 1 do
  begin
    if AWorker.IsFileOpen(Files[I]) then
      Exit(True);
  end;
end;

{ TJobScheduler }

constructor TJobScheduler.Create(AWorker: IJobWorker);
begin
  inherited Create();
  FWorker := AWorker;
  FJobs := TList<TAnalysisJob>.Create();
  FNextJobId := 1;
  FPinnedRevision := 0;
  FGate := TJobGate.Create();
  FCurrentJob := nil;
  FCoalescedCount := 0;
  FCancelCheckCount := 0;
  FPublishedFileCount := 0;
  FCancelledJobCount := 0;
  FSupersededJobCount := 0;
  FStaleFileSkips := 0;
end;

destructor TJobScheduler.Destroy;
var
  I: Int;
begin
  for I := 0 to FJobs.Count - 1 do
    FJobs[I].Free();
  FJobs.Free();
  FGate.Free();
  inherited Destroy();
end;

function TJobScheduler.PinAfterNotifications(ARevision: Int64): Int64;
begin
  FPinnedRevision := ARevision;
  Result := FPinnedRevision;
end;

procedure TJobScheduler.OrderOpenFirst(AJob: TAnalysisJob);
var
  Open, Closed: TList<TFileId>;
  I: Int;
begin
  Open := TList<TFileId>.Create();
  Closed := TList<TFileId>.Create();
  try
    for I := 0 to AJob.Files.Count - 1 do
    begin
      if (FWorker <> nil) and FWorker.IsFileOpen(AJob.Files[I]) then
        Open.Add(AJob.Files[I])
      else
        Closed.Add(AJob.Files[I]);
    end;
    AJob.Files.Clear();
    for I := 0 to Open.Count - 1 do
      AJob.Files.Add(Open[I]);
    for I := 0 to Closed.Count - 1 do
      AJob.Files.Add(Closed[I]);
  finally
    Closed.Free();
    Open.Free();
  end;
end;

function TJobScheduler.FindJob(AJobId: Int64): TAnalysisJob;
var
  I: Int;
begin
  Result := nil;
  for I := 0 to FJobs.Count - 1 do
  begin
    if FJobs[I].JobId = AJobId then
      Exit(FJobs[I]);
  end;
end;

{ Queued same-kind jobs on overlapping files merge instead of piling up:
  same pin merges the file lists, an older queued job gives way to the
  newer pin, and a newer queued job absorbs the request. }
function TJobScheduler.EnqueuePinned(AKind: TJobKind; const AFiles: array of TFileId;
  APinnedRevision: Int64): Int64;
var
  I, J, K: Int;
  Job: TAnalysisJob;
  Overlaps: Boolean;
begin
  Result := 0;
  if (FWorker = nil) or (Length(AFiles) = 0) then
    Exit;

  for I := 0 to FJobs.Count - 1 do
  begin
    Job := FJobs[I];
    if (Job.Status = jsFinished) or (Job.Kind <> AKind) then
      Continue;
    Overlaps := False;
    for J := Job.NextIndex to Job.Files.Count - 1 do
    begin
      for K := 0 to Length(AFiles) - 1 do
      begin
        if Job.Files[J] = AFiles[K] then
        begin
          Overlaps := True;
          Break;
        end;
      end;
      if Overlaps then
        Break;
    end;
    if not Overlaps then
      Continue;

    if Job.PinnedRevision = APinnedRevision then
    begin
      for K := 0 to Length(AFiles) - 1 do
      begin
        if Job.Files.IndexOf(AFiles[K]) < 0 then
        begin
          Job.Files.Add(AFiles[K]);
          Job.PinnedPrints[AFiles[K]] := FWorker.ContextFingerprint(AFiles[K]);
        end;
      end;
      OrderOpenFirst(Job);
      Inc(FCoalescedCount);
      Exit(Job.JobId);
    end
    else if Job.PinnedRevision < APinnedRevision then
    begin
      RemoveJob(Job);
      Inc(FSupersededJobCount);
      Break;
    end
    else
    begin
      Inc(FCoalescedCount);
      Exit(Job.JobId);
    end;
  end;

  Job := TAnalysisJob.Create(FNextJobId, AKind, APinnedRevision);
  Inc(FNextJobId);
  for K := 0 to Length(AFiles) - 1 do
  begin
    if Job.Files.IndexOf(AFiles[K]) < 0 then
    begin
      Job.Files.Add(AFiles[K]);
      Job.PinnedPrints[AFiles[K]] := FWorker.ContextFingerprint(AFiles[K]);
    end;
  end;
  OrderOpenFirst(Job);
  FJobs.Add(Job);
  Result := Job.JobId;
end;

function TJobScheduler.Enqueue(AKind: TJobKind; const AFiles: array of TFileId): Int64;
begin
  Result := EnqueuePinned(AKind, AFiles, FPinnedRevision);
end;

function TJobScheduler.Cancel(AJobId: Int64): Boolean;
var
  Job: TAnalysisJob;
begin
  Job := FindJob(AJobId);
  Result := (Job <> nil) and (Job.Status <> jsFinished);
  if Result then
    Job.Token.Cancel();
end;

procedure TJobScheduler.CancelAll;
var
  I: Int;
begin
  for I := 0 to FJobs.Count - 1 do
  begin
    if FJobs[I].Status <> jsFinished then
      FJobs[I].Token.Cancel();
  end;
end;

{ Foreground queries first, then diagnostics, then background indexing;
  within a kind, jobs still holding open files first, then FIFO. }
function TJobScheduler.PickNext: TAnalysisJob;
var
  I: Int;
  Job: TAnalysisJob;
  JobOpen, BestOpen: Boolean;
begin
  Result := nil;
  BestOpen := False;
  for I := 0 to FJobs.Count - 1 do
  begin
    Job := FJobs[I];
    if Job.Status = jsFinished then
      Continue;
    if Result = nil then
    begin
      Result := Job;
      BestOpen := Job.RemainingHasOpen(FWorker);
      Continue;
    end;
    if Ord(Job.Kind) < Ord(Result.Kind) then
    begin
      Result := Job;
      BestOpen := Job.RemainingHasOpen(FWorker);
    end
    else if Ord(Job.Kind) = Ord(Result.Kind) then
    begin
      JobOpen := Job.RemainingHasOpen(FWorker);
      if JobOpen and not BestOpen then
      begin
        Result := Job;
        BestOpen := True;
      end;
    end;
  end;
end;

function TJobScheduler.PollCancel: Boolean;
begin
  Inc(FCancelCheckCount);
  Result := (FCurrentJob <> nil) and FCurrentJob.Token.IsCancelled();
end;

function TJobScheduler.CheckBetweenDeclarations(const ADeclKey: string): Boolean;
begin
  Result := PollCancel();
end;

function TJobScheduler.CheckBetweenQueries(const AQueryName: string): Boolean;
begin
  Result := PollCancel();
end;

procedure TJobScheduler.RemoveJob(AJob: TAnalysisJob);
var
  Idx: Int;
begin
  Idx := FJobs.IndexOf(AJob);
  if Idx >= 0 then
    FJobs.Delete(Idx);
  AJob.Free();
  if FCurrentJob = AJob then
    FCurrentJob := nil;
end;

function TJobScheduler.FinishCancel(AJob: TAnalysisJob): TJobOutcome;
begin
  AJob.CancelReported := True;
  RemoveJob(AJob);
  Inc(FCancelledJobCount);
  Result := joRequestCancelled;
end;

function TJobScheduler.FinishStale(AJob: TAnalysisJob): TJobOutcome;
begin
  RemoveJob(AJob);
  Inc(FSupersededJobCount);
  Result := joContentModified;
end;

function TJobScheduler.PendingCount: Int;
var
  I, N: Int;
begin
  N := 0;
  for I := 0 to FJobs.Count - 1 do
  begin
    if FJobs[I].Status <> jsFinished then
      Inc(N);
  end;
  Result := N;
end;

{ One file-step: cancellation and revision polls bracket analysis and
  publication, so an edit or cancel landing mid-job is observed before
  any result for the new state leaves the queue. }
function TJobScheduler.Step: TJobOutcome;
var
  Job: TAnalysisJob;
  FileId: TFileId;
  WantPrint, NowPrint: string;
  StepPoint: string;
begin
  Result := joNoWork;
  if FWorker = nil then
    Exit;

  Job := PickNext();
  if Job = nil then
    Exit;

  if Job.Status = jsQueued then
    Job.Status := jsRunning;
  FCurrentJob := Job;
  try
    if PollCancel() then
      Exit(FinishCancel(Job));

    if FWorker.CurrentRevision() <> Job.PinnedRevision then
      Exit(FinishStale(Job));

    if Job.NextIndex >= Job.Files.Count then
    begin
      if Job.PublishedCount > 0 then
      begin
        RemoveJob(Job);
        Exit(joPublished);
      end;
      Exit(FinishStale(Job));
    end;

    FileId := Job.Files[Job.NextIndex];
    StepPoint := 'file:' + IntToStr(FileId);
    if FGate.IsBlocked(StepPoint) then
      Exit(joBlocked);

    if not Job.PinnedPrints.TryGetValue(FileId, WantPrint) then
      WantPrint := '';
    NowPrint := FWorker.ContextFingerprint(FileId);
    if NowPrint <> WantPrint then
    begin
      Job.NextIndex := Job.NextIndex + 1;
      Job.StaleSkips := Job.StaleSkips + 1;
      Inc(FStaleFileSkips);
      if Job.NextIndex >= Job.Files.Count then
      begin
        if Job.PublishedCount > 0 then
        begin
          RemoveJob(Job);
          Exit(joPublished);
        end;
        Exit(FinishStale(Job));
      end;
      Exit(joContinue);
    end;

    if not FWorker.AnalyseFile(Job.JobId, FileId, Job.Token, Self) then
    begin
      if Job.Token.IsCancelled() then
        Exit(FinishCancel(Job));
      Job.NextIndex := Job.NextIndex + 1;
      Job.StaleSkips := Job.StaleSkips + 1;
      Inc(FStaleFileSkips);
      if Job.NextIndex >= Job.Files.Count then
      begin
        if Job.PublishedCount > 0 then
        begin
          RemoveJob(Job);
          Exit(joPublished);
        end;
        Exit(FinishStale(Job));
      end;
      Exit(joContinue);
    end;

    if PollCancel() then
      Exit(FinishCancel(Job));

    if FWorker.CurrentRevision() <> Job.PinnedRevision then
      Exit(FinishStale(Job));

    if FWorker.ContextFingerprint(FileId) <> WantPrint then
    begin
      Job.NextIndex := Job.NextIndex + 1;
      Job.StaleSkips := Job.StaleSkips + 1;
      Inc(FStaleFileSkips);
      Exit(joContinue);
    end;

    FWorker.PublishFile(Job.JobId, FileId);
    Job.PublishedCount := Job.PublishedCount + 1;
    Inc(FPublishedFileCount);
    Job.NextIndex := Job.NextIndex + 1;

    if Job.NextIndex >= Job.Files.Count then
    begin
      RemoveJob(Job);
      Exit(joPublished);
    end;
    Result := joContinue;
  finally
    if FCurrentJob = Job then
      FCurrentJob := nil;
  end;
end;

end.
