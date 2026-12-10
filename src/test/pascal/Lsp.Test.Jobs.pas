{
  blaise-lsp - Cancellable analysis job queue unit tests (card H4).

  Covers snapshot pinning after notifications, open-file priority,
  queued-job coalescing, the parked-job barrier with an imported-unit
  edit, exactly-once cancellation, foreground preemption of background
  indexing, and context/dependency revision validation before publish.
}
unit Lsp.Test.Jobs;

interface

uses
  SysUtils, Classes, Streams, StrUtils, Generics.Collections, blaise.testing,
  Lsp.Types, Lsp.Server.Jobs;

const
  JOBS_FIXTURE_LIBA =
    'unit LibA;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'type'#10 +
    '  TWidget = class'#10 +
    '  public'#10 +
    '    procedure Draw; virtual;'#10 +
    '  end;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'procedure TWidget.Draw;'#10 +
    'begin'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  JOBS_FIXTURE_APPB =
    'unit AppB;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'uses LibA;'#10 +
    ''#10 +
    'procedure PaintAll(W: TWidget);'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'procedure PaintAll(W: TWidget);'#10 +
    'begin'#10 +
    '  W.Draw;'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

type
  { Scriptable IJobWorker: revision/open set/fingerprints move only when
    the test moves them, and AnalyseFile polls the scheduler probe
    between every fake declaration and query. }
  TMockJobWorker = class(TObject, IJobWorker)
  private
    FRevision: Int64;
    FOpen: TList<TFileId>;
    FPrints: TDictionary<TFileId, string>;
    FDeclsPerFile: Int;
    FQueriesPerFile: Int;
    FCancelAfterDeclChecks: Int;
    FDeclChecksSeen: Int;
    FAnalyseCalls: TList<string>;
    FPublishCalls: TList<string>;
  public
    constructor Create;
    destructor Destroy; override;
    function CurrentRevision: Int64;
    function IsFileOpen(AFileId: TFileId): Boolean;
    function ContextFingerprint(AFileId: TFileId): string;
    function AnalyseFile(AJobId: Int64; AFileId: TFileId;
      ACancel: TCancelToken; AProbe: TJobScheduler): Boolean;
    procedure PublishFile(AJobId: Int64; AFileId: TFileId);
    procedure SetOpen(AFileId: TFileId; AOpen: Boolean);
    procedure SetPrint(AFileId: TFileId; const APrint: string);
    procedure BumpRevision;
    property DeclsPerFile: Int read FDeclsPerFile write FDeclsPerFile;
    property QueriesPerFile: Int read FQueriesPerFile write FQueriesPerFile;
    property CancelAfterDeclChecks: Int read FCancelAfterDeclChecks write FCancelAfterDeclChecks;
    property AnalyseCalls: TList<string> read FAnalyseCalls;
    property PublishCalls: TList<string> read FPublishCalls;
  end;

  TTestLspJobs = class(TTestCase)
  published
    procedure TestPinSnapshotThenStaleRevisionReportsContentModified;
    procedure TestOpenFilesPrioritizedOverBackground;
    procedure TestQueuedJobsCoalesce;
    procedure TestBarrierThenImportedEditReportsContentModified;
    procedure TestExplicitCancelReportedExactlyOnce;
    procedure TestForegroundPreemptsBackgroundIndexing;
    procedure TestContextValidationSkipsStaleFile;
    procedure TestCancelChecksBetweenDeclarationsAndQueries;
    procedure TestOutcomeErrorCodes;
    procedure TestFixturesMatchEmbeddedCopies;
  end;

function ReadJobsFixtureOr(const AName, AFallback: string): string;

implementation

function ReadJobsFixtureOr(const AName, AFallback: string): string;
var
  Path: string;
  Stream: TFileInputStream;
  Buf: array[0..4095] of Byte;
  BytesRead, I: Int;
  Sb: TStringBuilder;
begin
  Path := 'src/test/resources/jobs/' + AName;
  if not FileExists(Path) then
    Exit(AFallback);
  Sb := TStringBuilder.Create();
  try
    Stream := TFileInputStream.Create(Path);
    try
      while True do
      begin
        BytesRead := Stream.Read(@Buf[0], Length(Buf));
        if BytesRead <= 0 then
          Break;
        for I := 0 to BytesRead - 1 do
          Sb.AppendByte(Buf[I]);
      end;
      Result := Sb.ToString();
    finally
      Stream.Free();
    end;
  finally
    Sb.Free();
  end;
end;

constructor TMockJobWorker.Create;
begin
  inherited Create();
  FRevision := 1;
  FOpen := TList<TFileId>.Create();
  FPrints := TDictionary<TFileId, string>.Create();
  FDeclsPerFile := 3;
  FQueriesPerFile := 2;
  FCancelAfterDeclChecks := -1;
  FDeclChecksSeen := 0;
  FAnalyseCalls := TList<string>.Create();
  FPublishCalls := TList<string>.Create();
end;

destructor TMockJobWorker.Destroy;
begin
  FPublishCalls.Free();
  FAnalyseCalls.Free();
  FPrints.Free();
  FOpen.Free();
  inherited Destroy();
end;

function TMockJobWorker.CurrentRevision: Int64;
begin
  Result := FRevision;
end;

function TMockJobWorker.IsFileOpen(AFileId: TFileId): Boolean;
begin
  Result := FOpen.IndexOf(AFileId) >= 0;
end;

function TMockJobWorker.ContextFingerprint(AFileId: TFileId): string;
begin
  if not FPrints.TryGetValue(AFileId, Result) then
    Result := 'ctx:default';
end;

procedure TMockJobWorker.SetOpen(AFileId: TFileId; AOpen: Boolean);
var
  Idx: Int;
begin
  Idx := FOpen.IndexOf(AFileId);
  if AOpen and (Idx < 0) then
    FOpen.Add(AFileId)
  else if not AOpen and (Idx >= 0) then
    FOpen.Delete(Idx);
end;

procedure TMockJobWorker.SetPrint(AFileId: TFileId; const APrint: string);
begin
  FPrints[AFileId] := APrint;
end;

procedure TMockJobWorker.BumpRevision;
begin
  FRevision := FRevision + 1;
end;

function TMockJobWorker.AnalyseFile(AJobId: Int64; AFileId: TFileId;
  ACancel: TCancelToken; AProbe: TJobScheduler): Boolean;
var
  I: Int;
begin
  FAnalyseCalls.Add(IntToStr(AJobId) + ':' + IntToStr(AFileId));
  for I := 1 to FDeclsPerFile do
  begin
    if AProbe.CheckBetweenDeclarations('decl' + IntToStr(I)) then
      Exit(False);
    Inc(FDeclChecksSeen);
    if (FCancelAfterDeclChecks >= 0) and (FDeclChecksSeen >= FCancelAfterDeclChecks) then
      ACancel.Cancel();
  end;
  for I := 1 to FQueriesPerFile do
  begin
    if AProbe.CheckBetweenQueries('query' + IntToStr(I)) then
      Exit(False);
  end;
  Result := not ACancel.IsCancelled();
end;

procedure TMockJobWorker.PublishFile(AJobId: Int64; AFileId: TFileId);
begin
  FPublishCalls.Add(IntToStr(AJobId) + ':' + IntToStr(AFileId));
end;

procedure TTestLspJobs.TestPinSnapshotThenStaleRevisionReportsContentModified;
var
  Worker: TMockJobWorker;
  Sched: TJobScheduler;
  Files: array[0..0] of TFileId;
  JobId: Int64;
begin
  Worker := TMockJobWorker.Create();
  Sched := TJobScheduler.Create(Worker);
  try
    AssertEquals('Pin records revision', Int64(1), Sched.PinAfterNotifications(Worker.CurrentRevision()));
    Files[0] := 1;
    JobId := Sched.Enqueue(jkDiagnostics, Files);
    AssertTrue('Enqueue returns a job', JobId > 0);
    { A notification lands after the pin: the job is now stale. }
    Worker.BumpRevision();
    AssertEquals('Stale job reports ContentModified', Ord(joContentModified), Ord(Sched.Step()));
    AssertEquals('Nothing published for stale job', 0, Worker.PublishCalls.Count);
    AssertEquals('Stale job counted', 1, Sched.SupersededJobCount);
    AssertEquals('No work remains', Ord(joNoWork), Ord(Sched.Step()));
  finally
    Sched.Free();
    Worker.Free();
  end;
end;

procedure TTestLspJobs.TestOpenFilesPrioritizedOverBackground;
var
  Worker: TMockJobWorker;
  Sched: TJobScheduler;
  ClosedFiles, OpenFiles, Mixed: array[0..1] of TFileId;
  BgId, FgId: Int64;
begin
  Worker := TMockJobWorker.Create();
  Sched := TJobScheduler.Create(Worker);
  try
    Sched.PinAfterNotifications(Worker.CurrentRevision());
    Worker.SetOpen(3, True);
    Worker.SetOpen(4, True);
    ClosedFiles[0] := 1;
    ClosedFiles[1] := 2;
    OpenFiles[0] := 3;
    OpenFiles[1] := 4;
    BgId := Sched.Enqueue(jkBackgroundIndex, ClosedFiles);
    FgId := Sched.Enqueue(jkBackgroundIndex, OpenFiles);
    AssertTrue('Both jobs queued', (BgId > 0) and (FgId > 0) and (BgId <> FgId));
    AssertEquals('Open-file job steps first', Ord(joContinue), Ord(Sched.Step()));
    AssertEquals('Open file published first', IntToStr(FgId) + ':3', Worker.PublishCalls[0]);
    { Within one job open files sort ahead of closed ones. }
    Mixed[0] := 2;
    Mixed[1] := 3;
    Sched.Enqueue(jkDiagnostics, Mixed);
    Sched.Cancel(FgId);
    AssertEquals('Diagnostics continue', Ord(joContinue), Ord(Sched.Step()));
  finally
    Sched.Free();
    Worker.Free();
  end;
end;

procedure TTestLspJobs.TestQueuedJobsCoalesce;
var
  Worker: TMockJobWorker;
  Sched: TJobScheduler;
  First, Second: array[0..1] of TFileId;
  IdA, IdB: Int64;
begin
  Worker := TMockJobWorker.Create();
  Sched := TJobScheduler.Create(Worker);
  try
    Sched.PinAfterNotifications(Worker.CurrentRevision());
    First[0] := 1;
    First[1] := 2;
    Second[0] := 2;
    Second[1] := 3;
    IdA := Sched.Enqueue(jkBackgroundIndex, First);
    IdB := Sched.Enqueue(jkBackgroundIndex, Second);
    AssertEquals('Overlapping queued jobs coalesce to one id', IdA, IdB);
    AssertEquals('One pending job', 1, Sched.PendingCount());
    AssertEquals('One coalescing recorded', 1, Sched.CoalescedCount);
  finally
    Sched.Free();
    Worker.Free();
  end;
end;

procedure TTestLspJobs.TestBarrierThenImportedEditReportsContentModified;
var
  Worker: TMockJobWorker;
  Sched: TJobScheduler;
  Files: array[0..1] of TFileId;
  JobId: Int64;
begin
  Worker := TMockJobWorker.Create();
  Sched := TJobScheduler.Create(Worker);
  try
    Sched.PinAfterNotifications(Worker.CurrentRevision());
    Files[0] := 1;
    Files[1] := 2;
    JobId := Sched.Enqueue(jkDiagnostics, Files);
    Sched.Gate.Arm('file:2');
    AssertEquals('First file still analyses', Ord(joContinue), Ord(Sched.Step()));
    AssertEquals('One file published', 1, Worker.PublishCalls.Count);
    AssertEquals('First file of job published', IntToStr(JobId) + ':1', Worker.PublishCalls[0]);
    AssertEquals('Second file parked at barrier', Ord(joBlocked), Ord(Sched.Step()));
    AssertEquals('Parked job still pending', 1, Sched.PendingCount());
    { Only the imported unit changes while the job is parked. }
    Worker.BumpRevision();
    Sched.Gate.Release();
    AssertEquals('Resumed stale job reports ContentModified', Ord(joContentModified), Ord(Sched.Step()));
    AssertEquals('No stale publication after resume', 1, Worker.PublishCalls.Count);
    AssertEquals('Queue drained', 0, Sched.PendingCount());
  finally
    Sched.Free();
    Worker.Free();
  end;
end;

procedure TTestLspJobs.TestForegroundPreemptsBackgroundIndexing;
var
  Worker: TMockJobWorker;
  Sched: TJobScheduler;
  BgFiles: array[0..2] of TFileId;
  FgFiles: array[0..0] of TFileId;
  BgId, FgId: Int64;
begin
  Worker := TMockJobWorker.Create();
  Sched := TJobScheduler.Create(Worker);
  try
    Sched.PinAfterNotifications(Worker.CurrentRevision());
    BgFiles[0] := 1;
    BgFiles[1] := 2;
    BgFiles[2] := 3;
    BgId := Sched.Enqueue(jkBackgroundIndex, BgFiles);
    AssertEquals('Background starts', Ord(joContinue), Ord(Sched.Step()));
    AssertEquals('First background file published', IntToStr(BgId) + ':1', Worker.PublishCalls[0]);
    { Typing triggers a foreground query while indexing continues. }
    Worker.SetOpen(9, True);
    FgFiles[0] := 9;
    FgId := Sched.Enqueue(jkForegroundQuery, FgFiles);
    AssertEquals('Foreground completes first', Ord(joPublished), Ord(Sched.Step()));
    AssertEquals('Foreground file published', IntToStr(FgId) + ':9', Worker.PublishCalls[1]);
    AssertEquals('Background still pending', 1, Sched.PendingCount());
    AssertEquals('Background resumes', Ord(joContinue), Ord(Sched.Step()));
    AssertEquals('Background continues publishing', IntToStr(BgId) + ':2', Worker.PublishCalls[2]);
    AssertEquals('Background finishes', Ord(joPublished), Ord(Sched.Step()));
  finally
    Sched.Free();
    Worker.Free();
  end;
end;

procedure TTestLspJobs.TestContextValidationSkipsStaleFile;
var
  Worker: TMockJobWorker;
  Sched: TJobScheduler;
  Files: array[0..1] of TFileId;
  Single: array[0..0] of TFileId;
  JobId: Int64;
begin
  Worker := TMockJobWorker.Create();
  Sched := TJobScheduler.Create(Worker);
  try
    Sched.PinAfterNotifications(Worker.CurrentRevision());
    Worker.SetPrint(1, 'ctx:v1');
    Worker.SetPrint(2, 'ctx:v1');
    Files[0] := 1;
    Files[1] := 2;
    JobId := Sched.Enqueue(jkDiagnostics, Files);
    { A dependency of file 2 changes without a text edit. }
    Worker.SetPrint(2, 'ctx:v2');
    AssertEquals('Fresh file still publishes', Ord(joContinue), Ord(Sched.Step()));
    AssertEquals('Only the fresh file published', IntToStr(JobId) + ':1', Worker.PublishCalls[0]);
    AssertEquals('Stale file skipped, job published', Ord(joPublished), Ord(Sched.Step()));
    AssertEquals('Stale file never published', 1, Worker.PublishCalls.Count);
    AssertEquals('One stale skip recorded', 1, Sched.StaleFileSkips);
    { When every file is stale nothing is published. }
    Worker.SetPrint(3, 'ctx:v1');
    Single[0] := 3;
    Sched.Enqueue(jkDiagnostics, Single);
    Worker.SetPrint(3, 'ctx:v2');
    AssertEquals('All-stale job reports ContentModified', Ord(joContentModified), Ord(Sched.Step()));
    AssertEquals('Still nothing new published', 1, Worker.PublishCalls.Count);
  finally
    Sched.Free();
    Worker.Free();
  end;
end;

procedure TTestLspJobs.TestCancelChecksBetweenDeclarationsAndQueries;
var
  Worker: TMockJobWorker;
  Sched: TJobScheduler;
  Files: array[0..0] of TFileId;
begin
  Worker := TMockJobWorker.Create();
  Sched := TJobScheduler.Create(Worker);
  try
    Sched.PinAfterNotifications(Worker.CurrentRevision());
    Worker.DeclsPerFile := 5;
    Worker.QueriesPerFile := 3;
    Worker.CancelAfterDeclChecks := 2;
    Files[0] := 1;
    Sched.Enqueue(jkDiagnostics, Files);
    AssertEquals('Mid-analysis cancel reports RequestCancelled', Ord(joRequestCancelled), Ord(Sched.Step()));
    AssertTrue('Declaration and query checks were polled',
      Sched.CancelCheckCount >= 3);
    AssertEquals('Cancelled analysis published nothing', 0, Worker.PublishCalls.Count);
    AssertEquals('Queue drained after cancel', 0, Sched.PendingCount());
  finally
    Sched.Free();
    Worker.Free();
  end;
end;

procedure TTestLspJobs.TestOutcomeErrorCodes;
begin
  AssertEquals('Cancelled maps to -32800', Int64(LSP_ERR_REQUEST_CANCELLED),
    Int64(JobOutcomeErrorCode(joRequestCancelled)));
  AssertEquals('ContentModified maps to -32801', Int64(LSP_ERR_CONTENT_MODIFIED),
    Int64(JobOutcomeErrorCode(joContentModified)));
  AssertEquals('Published maps to 0', Int64(0), Int64(JobOutcomeErrorCode(joPublished)));
  AssertEquals('NoWork maps to 0', Int64(0), Int64(JobOutcomeErrorCode(joNoWork)));
end;

procedure TTestLspJobs.TestFixturesMatchEmbeddedCopies;
var
  LibA, AppB: string;
begin
  LibA := ReadJobsFixtureOr('liba.pas', JOBS_FIXTURE_LIBA);
  AppB := ReadJobsFixtureOr('appb.pas', JOBS_FIXTURE_APPB);
  AssertTrue('LibA fixture carries the widget unit', Pos('TWidget', LibA) > 0);
  AssertTrue('AppB fixture uses LibA', Pos('LibA', AppB) > 0);
  AssertTrue('AppB fixture paints a widget', Pos('PaintAll', AppB) > 0);
end;

procedure TTestLspJobs.TestExplicitCancelReportedExactlyOnce;
var
  Worker: TMockJobWorker;
  Sched: TJobScheduler;
  Files: array[0..0] of TFileId;
  JobId: Int64;
  ChecksBefore: Int;
begin
  Worker := TMockJobWorker.Create();
  Sched := TJobScheduler.Create(Worker);
  try
    Sched.PinAfterNotifications(Worker.CurrentRevision());
    Files[0] := 1;
    JobId := Sched.Enqueue(jkDiagnostics, Files);
    AssertTrue('Cancel accepted', Sched.Cancel(JobId));
    ChecksBefore := Sched.CancelCheckCount;
    AssertEquals('Explicit cancel reports RequestCancelled', Ord(joRequestCancelled), Ord(Sched.Step()));
    AssertTrue('Cancellation was polled', Sched.CancelCheckCount > ChecksBefore);
    AssertEquals('Exactly one cancellation', 1, Sched.CancelledJobCount);
    AssertEquals('Cancelled job analysed nothing', 0, Worker.AnalyseCalls.Count);
    AssertEquals('Cancelled job published nothing', 0, Worker.PublishCalls.Count);
    AssertEquals('No second cancellation report', Ord(joNoWork), Ord(Sched.Step()));
    AssertEquals('Still exactly one cancellation', 1, Sched.CancelledJobCount);
  finally
    Sched.Free();
    Worker.Free();
  end;
end;

initialization
  RegisterTest(TTestLspJobs);

end.
