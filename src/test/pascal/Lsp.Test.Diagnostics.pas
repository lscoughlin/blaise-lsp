{
  blaise-lsp - Diagnostics provider (card F10) unit tests.

  Covers the F10 row of the provider plan against a marker-driven mock
  frontend on top of the real analysis host: a type error in an unsaved
  import changes its caller's diagnostic with a context-aware result id,
  identical content/context pulls report unchanged, a dependency edit
  refreshes, push mode sends versioned notifications plus an empty array
  after correction, and cascades from recovery nodes are suppressed. The
  g4u regression test below replays the breaking-import scenario through
  the real compiler frontend with no mocks.
  The H4 race fixtures (pinned snapshot isolation, cancellation,
  superseded revisions) ride along in every pull test.
}
unit Lsp.Test.Diagnostics;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections, StrUtils,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Server, Lsp.Analysis, Lsp.Facts,
  Lsp.Project, Lsp.Ide,
  Lsp.Ide.Diagnostics, Lsp.Protocol.Diagnostics;

const
  F10_LIBA_URI = 'file:///f10/liba.pas';
  F10_APPB_URI = 'file:///f10/appb.pas';
  F10_LIBC_URI = 'file:///f10/libc.pas';
  F10_SOLO_URI = 'file:///f10/solo.pas';
  F10_EMOJI_URI = 'file:///f10/emoji.pas';

  F10_LIBA_CLEAN =
    'unit LibA;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'function Add(A, B: Int): Int;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'function Add(A, B: Int): Int;'#10 +
    'begin'#10 +
    '  Result := A + B;'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  F10_LIBA_BAD =
    'unit LibA;'#10 +
    ''#10 +
    'interface { BAD-SIG }'#10 +
    ''#10 +
    'function Add(A, B: Int): Int;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'function Add(A, B: Int): Int;'#10 +
    'begin'#10 +
    '  Result := A + B;'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  F10_APPB =
    'unit AppB;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'uses LibA;'#10 +
    ''#10 +
    'function Total(X: Int): Int;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'function Total(X: Int): Int;'#10 +
    'begin'#10 +
    '  Result := Add(X, 1);'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  F10_LIBC =
    'unit LibC;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'const'#10 +
    '  Factor = 3;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'end.'#10;

  { Real-frontend cross-file pair (gap g4u): a unit caller of an imported
    routine. The URIs map nowhere on disk, so every byte the analyser sees
    must come from open buffers -- never from stale disk content. }
  G4U_LIB_URI = 'file:///gapfix/oldlib.pas';
  G4U_APP_URI = 'file:///gapfix/app.pas';

  G4U_LIB_CLEAN =
    'unit OldLib;'#10 +
    'interface'#10 +
    'function Twice(A: Int): Int;'#10 +
    'implementation'#10 +
    'function Twice(A: Int): Int;'#10 +
    'begin'#10 +
    '  Result := A + A;'#10 +
    'end;'#10 +
    'end.'#10;

  G4U_LIB_BROKEN =
    'unit OldLib;'#10 +
    'interface'#10 +
    'function Twice(A: String): String;'#10 +
    'implementation'#10 +
    'function Twice(A: String): String;'#10 +
    'begin'#10 +
    '  Result := A;'#10 +
    'end;'#10 +
    'end.'#10;

  G4U_APP =
    'unit App;'#10 +
    'interface'#10 +
    'uses OldLib;'#10 +
    'function Quad(A: Int): Int;'#10 +
    'implementation'#10 +
    'function Quad(A: Int): Int;'#10 +
    'begin'#10 +
    '  Result := Twice(Twice(A));'#10 +
    'end;'#10 +
    'end.'#10;

  F10_SOLO_BAD =
    'unit Solo;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'var SEMANTIC-BROKEN: Int;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'end.'#10;

  F10_SOLO_CLEAN =
    'unit Solo;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'var Fixed: Int;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'end.'#10;

  { The marker sits after a 4-byte emoji on its line: byte offset 7 but
    UTF-16 column 5 from the line start, exercising both encodings. }
  F10_EMOJI_TEXT =
    'unit Emoji;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'var'#10 +
    '  😀 SYNTAX-BROKEN: Int;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'end.'#10;

type
  { Marker-driven frontend over the real host. Markers keep the fixture
    deterministic without a compiler: BAD-SIG in LibA's source makes
    callers of LibA report a type mismatch, SYNTAX-BROKEN/SEMANTIC-BROKEN
    plant syntax/semantic diagnostics, MISSING-UNIT plants a loader
    diagnostic that must survive cascade suppression. }
  TMockDiagFrontend = class(TObject, IAnalysisFrontend)
  private
    FUnitSources: TDictionary<string, string>;
    FUnitFiles: TDictionary<string, TFileId>;
    FFingerprints: TDictionary<string, string>;
    FNextFingerprint: string;
    function UnitNameFromSource(const ASource, AFallback: string): string;
    procedure ScanUsesEdges(const ASource: string; ASyn: TFileSyntaxFacts);
  public
    constructor Create(const AInitialFingerprint: string);
    destructor Destroy; override;
    { Pins one unit's interface fingerprint; units without a pin use the
      ambient fingerprint. Mirrors per-unit fingerprints: an interface edit
      moves only the edited unit, dependents keep theirs. }
    procedure SetUnitFingerprint(const AUnitName, AFingerprint: string);
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
    property NextFingerprint: string read FNextFingerprint write FNextFingerprint;
  end;

  { Snapshot provider holding one pinned snapshot the test refreshes
    explicitly between dispatches. The adapter never owns this snapshot. }
  TPinnedSnapshotProvider = class(TObject, ISnapshotProvider)
  private
    FHost: TAnalysisHost;
    FSnap: TAnalysisSnapshot;
  public
    constructor Create(AHost: TAnalysisHost);
    destructor Destroy; override;
    procedure Refresh;
    function CurrentSnapshot: TAnalysisSnapshot;
  end;

  TTestLspDiagnostics = class(TTestCase)
  private
    function FrameMsg(const ABody: string): string;
    function JsonEscape(const S: string): string;
    function ParseBody(const ABody: string): TJSONData;
    function ReadFrames(const AData: string): TStringList;
    function F10Fixture(const AName: string): string;
    function OpenStandardHost(AFrontend: TMockDiagFrontend;
      const ALibASource: string): TAnalysisHost;
    function FindFrameById(AFrames: TStringList; AId: Int64): string;
    function PullStartChar(AProvider: ISnapshotProvider;
      const APositionEncodings: string): Int64;
    function CountRefreshes(const AData: string): Int;
  published
    procedure TestTypeErrorInImportChangesCallerDiagnostic;
    procedure TestUnchangedOnIdenticalContent;
    procedure TestPrivateBodyEditKeepsCallerStable;
    procedure TestUnrelatedEditKeepsCallerStable;
    procedure TestResultIdIsContextAware;
    procedure TestCascadeSuppression;
    procedure TestPinnedSnapshotSurvivesNewerRevision;
    procedure TestCancelledPullYieldsNil;
    procedure TestWorkspacePull;
    procedure TestVersionedPushAndEmptyAfterFix;
    procedure TestPushWithoutVersionSupport;
    procedure TestPushRepublishesCallerAfterDependencyEdit;
    procedure TestPullTranscript;
    procedure TestEncodingUtf16Utf8;
    procedure TestUnknownFilePullIsEmpty;
    procedure TestFixtureRoundTrip;
    procedure TestRefreshRequestedOnDependencyEdit;
    procedure TestDetectChangedReportsDirect;
    procedure TestRealFrontendUnitCallerSeesImportTypeError;
  end;

implementation

function LF(const S: string): string;
begin
  Result := ReplaceAll(S, #13#10, #10);
end;

function TryReadFile(const APath: string; out AText: string): Boolean;
var
  F: TFileInputStream;
  R: TStreamReader;
begin
  try
    F := TFileInputStream.Create(APath);
    try
      R := TStreamReader.Create(F, False);
      try
        AText := R.ReadAll();
      finally
        R.Free();
      end;
    finally
      F.Free();
    end;
    Result := True;
  except
    on E: Exception do
      Result := False;
  end;
end;

{ TMockDiagFrontend }

constructor TMockDiagFrontend.Create(const AInitialFingerprint: string);
begin
  inherited Create();
  FUnitSources := TDictionary<string, string>.Create();
  FUnitFiles := TDictionary<string, TFileId>.Create();
  FFingerprints := TDictionary<string, string>.Create();
  FNextFingerprint := AInitialFingerprint;
end;

destructor TMockDiagFrontend.Destroy;
begin
  FFingerprints.Free();
  FUnitFiles.Free();
  FUnitSources.Free();
  inherited Destroy();
end;

procedure TMockDiagFrontend.SetUnitFingerprint(const AUnitName,
  AFingerprint: string);
begin
  FFingerprints[AUnitName] := AFingerprint;
end;

function TMockDiagFrontend.UnitNameFromSource(const ASource,
  AFallback: string): string;
var
  I, Start: Int;
  C: string;
begin
  Result := AFallback;
  I := 0;
  while I < Length(ASource) do
  begin
    C := Copy(ASource, I, 1);
    if (C = ' ') or (C = #9) or (C = #10) or (C = #13) then
    begin
      I := I + 1;
      Continue;
    end;
    if UpperCase(Copy(ASource, I, 4)) <> 'UNIT' then
      Exit;
    I := I + 4;
    while I < Length(ASource) do
    begin
      C := Copy(ASource, I, 1);
      if (C <> ' ') and (C <> #9) and (C <> #10) and (C <> #13) then
        Break;
      I := I + 1;
    end;
    Start := I;
    while I < Length(ASource) do
    begin
      C := Copy(ASource, I, 1);
      if not (((C >= 'A') and (C <= 'Z')) or ((C >= 'a') and (C <= 'z')) or
        ((C >= '0') and (C <= '9')) or (C = '_') or (C = '.')) then
        Break;
      I := I + 1;
    end;
    if I > Start then
      Result := Copy(ASource, Start, I - Start);
    Exit;
  end;
end;

function IsIdentChar(const C: string): Boolean;
begin
  Result := ((C >= 'A') and (C <= 'Z')) or ((C >= 'a') and (C <= 'z')) or
    ((C >= '0') and (C <= '9')) or (C = '_') or (C = '.');
end;

procedure TMockDiagFrontend.ScanUsesEdges(const ASource: string;
  ASyn: TFileSyntaxFacts);
var
  I, J, Start: Int;
  Name: string;
  Edge: TUsesEdge;
  Before, After: Boolean;
begin
  I := 0;
  while I + 4 <= Length(ASource) do
  begin
    if LowerCase(Copy(ASource, I, 4)) = 'uses' then
    begin
      Before := (I = 0) or not IsIdentChar(Copy(ASource, I - 1, 1));
      After := (I + 4 >= Length(ASource)) or
        not IsIdentChar(Copy(ASource, I + 4, 1));
      if Before and After then
      begin
        J := I + 4;
        while J < Length(ASource) do
        begin
          while (J < Length(ASource)) and
            ((Copy(ASource, J, 1) = ' ') or (Copy(ASource, J, 1) = #9) or
             (Copy(ASource, J, 1) = #10) or (Copy(ASource, J, 1) = #13) or
             (Copy(ASource, J, 1) = ',')) do
            J := J + 1;
          if (J >= Length(ASource)) or (Copy(ASource, J, 1) = ';') then
            Exit;
          if not IsIdentChar(Copy(ASource, J, 1)) then
            Exit;
          Start := J;
          while (J < Length(ASource)) and IsIdentChar(Copy(ASource, J, 1)) do
            J := J + 1;
          Name := Copy(ASource, Start, J - Start);
          Edge.UnitName := Name;
          Edge.Span := MakeByteSpan(Start, J);
          Edge.IsInterfaceSection := True;
          ASyn.UsesEdges.Add(Edge);
        end;
        Exit;
      end;
    end;
    I := I + 1;
  end;
end;

function TMockDiagFrontend.ParseFileSyntax(AFileId: TFileId;
  const AFilePath, ASource: string; ATextRev: Int64; ADefines: TStringList;
  const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
var
  Syn: TFileSyntaxFacts;
  Diag: TLspDiagnostic;
  P: Int;
begin
  Syn := TFileSyntaxFacts.Create(AFileId, AFilePath, ATextRev);
  Syn.IsUnit := True;
  Syn.ModuleName := UnitNameFromSource(ASource,
    ChangeFileExt(ExtractFileName(AFilePath), ''));
  FUnitSources[Syn.ModuleName] := ASource;
  FUnitFiles[Syn.ModuleName] := AFileId;
  ScanUsesEdges(ASource, Syn);
  P := Pos('SYNTAX-BROKEN', ASource);
  if P >= 0 then
  begin
    Diag.FileId := AFileId;
    Diag.Message := 'expected terminator (F10 fixture)';
    Diag.Severity := 1;
    Diag.Span := MakeByteSpan(P, P + 13);
    Diag.Code := 'syntax-error';
    Diag.Source := 'blaise';
    Syn.Diagnostics.Add(Diag);
  end;
  Result := Syn;
end;

function TMockDiagFrontend.AnalyseFileSemantics(AFileId: TFileId;
  const AFilePath, ASource: string; AContext: TCompilationContext;
  const AOverlays: TDictionary<string, string>;
  ARev: Int64): TFileSemanticFacts;
var
  Sem: TFileSemanticFacts;
  CtxId: string;
  UName, LibASource, PinnedFp: string;
  Diag: TLspDiagnostic;
  Rel: TLspRelatedInfo;
  LibAId: TFileId;
  P, S: Int;
begin
  UName := UnitNameFromSource(ASource,
    ChangeFileExt(ExtractFileName(AFilePath), ''));
  FUnitSources[UName] := ASource;
  FUnitFiles[UName] := AFileId;
  if AContext <> nil then
    CtxId := AContext.ContextId
  else
    CtxId := 'default';
  Sem := TFileSemanticFacts.Create(AFileId, UName, CtxId, ARev);
  if not FFingerprints.TryGetValue(UName, PinnedFp) then
    PinnedFp := FNextFingerprint;
  Sem.InterfaceFingerprint := PinnedFp;
  P := Pos('SEMANTIC-BROKEN', ASource);
  if P >= 0 then
  begin
    Diag.FileId := AFileId;
    Diag.Message := 'undeclared identifier Foo (F10 fixture)';
    Diag.Severity := 1;
    Diag.Span := MakeByteSpan(P, P + 15);
    Diag.Code := 'unresolved-name';
    Diag.Source := 'blaise';
    SetLength(Diag.Related, 0);
    Sem.Diagnostics.Add(Diag);
  end;
  if Pos('MISSING-UNIT', ASource) >= 0 then
  begin
    Diag.FileId := AFileId;
    Diag.Message := 'Unit not found: Nope (F10 fixture)';
    Diag.Severity := 1;
    Diag.Span := MakeByteSpan(0, 0);
    Diag.Code := 'unit-not-found';
    Diag.Source := 'blaise';
    SetLength(Diag.Related, 0);
    Sem.Diagnostics.Add(Diag);
  end;
  if (UName <> 'LibA') and (Pos('LibA', ASource) >= 0) and
    FUnitSources.TryGetValue('LibA', LibASource) and
    (Pos('BAD-SIG', LibASource) >= 0) then
  begin
    Diag.FileId := AFileId;
    Diag.Message := 'cannot pass Str to LibA.Add(Int, Int) (F10 fixture)';
    Diag.Severity := 1;
    Diag.Span := MakeByteSpan(0, 0);
    Diag.Code := 'type-mismatch';
    Diag.Source := 'blaise';
    if FUnitFiles.TryGetValue('LibA', LibAId) then
    begin
      SetLength(Diag.Related, 1);
      S := Pos('BAD-SIG', LibASource);
      Rel.FileId := LibAId;
      Rel.Span := MakeByteSpan(S, S + 7);
      Rel.Message := 'LibA.Add declared here (F10 fixture)';
      Diag.Related[0] := Rel;
    end
    else
      SetLength(Diag.Related, 0);
    Sem.Diagnostics.Add(Diag);
  end;
  Result := Sem;
end;

{ TPinnedSnapshotProvider }

constructor TPinnedSnapshotProvider.Create(AHost: TAnalysisHost);
begin
  inherited Create();
  FHost := AHost;
  FSnap := nil;
end;

destructor TPinnedSnapshotProvider.Destroy;
begin
  if FSnap <> nil then
    FSnap.Free();
  inherited Destroy();
end;

procedure TPinnedSnapshotProvider.Refresh;
begin
  if FSnap <> nil then
    FSnap.Free();
  FSnap := FHost.CreateSnapshot();
end;

function TPinnedSnapshotProvider.CurrentSnapshot: TAnalysisSnapshot;
begin
  Result := FSnap;
end;

{ Helpers }

function TTestLspDiagnostics.FrameMsg(const ABody: string): string;
begin
  Result := 'Content-Length: ' + IntToStr(Length(ABody)) + #13#10#13#10 + ABody;
end;

function TTestLspDiagnostics.JsonEscape(const S: string): string;
var
  I: Int;
  C: string;
begin
  Result := '';
  I := 0;
  while I < Length(S) do
  begin
    C := Copy(S, I, 1);
    if C = '\' then
      Result := Result + '\\'
    else if C = '"' then
      Result := Result + '\"'
    else if C = #10 then
      Result := Result + '\n'
    else if C = #13 then
      Result := Result + '\r'
    else if C = #9 then
      Result := Result + '\t'
    else
      Result := Result + C;
    I := I + 1;
  end;
end;

function TTestLspDiagnostics.ParseBody(const ABody: string): TJSONData;
var
  Parser: TJSONParser;
begin
  Parser := TJSONParser.Create(ABody);
  try
    Result := Parser.Parse();
  finally
    Parser.Free();
  end;
end;

function TTestLspDiagnostics.ReadFrames(const AData: string): TStringList;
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

function TTestLspDiagnostics.F10Fixture(const AName: string): string;
var
  Env: string;
begin
  Env := GetEnvironmentVariable('LSP_TEST_RESOURCES');
  if (Env <> '') and TryReadFile(Env + '/' + AName, Result) then
    Exit;
  if TryReadFile('src/test/resources/F10/' + AName, Result) then
    Exit;
  if TryReadFile('../src/test/resources/F10/' + AName, Result) then
    Exit;
  Result := '';
end;

function TTestLspDiagnostics.OpenStandardHost(AFrontend: TMockDiagFrontend;
  const ALibASource: string): TAnalysisHost;
begin
  Result := TAnalysisHost.Create(AFrontend);
  Result.ApplyDocumentOpen(F10_LIBA_URI, 'blaise', 1, ALibASource);
  Result.ApplyDocumentOpen(F10_APPB_URI, 'blaise', 1, F10_APPB);
  Result.ApplyDocumentOpen(F10_LIBC_URI, 'blaise', 1, F10_LIBC);
end;

function TTestLspDiagnostics.FindFrameById(AFrames: TStringList;
  AId: Int64): string;
var
  I: Int;
  Msg: TJsonRpcMessage;
  Code: Int32;
  Err: string;
begin
  Result := '';
  for I := 0 to AFrames.Count - 1 do
  begin
    if not ParseJsonRpcMessage(AFrames[I], Msg, Code, Err) then
      Continue;
    try
      if ((Msg.Kind = jrkResponse) or (Msg.Kind = jrkErrorResponse)) and
        (Msg.Id.IntValue = AId) then
      begin
        Result := AFrames[I];
        Exit;
      end;
    finally
      if Msg.Params <> nil then
        Msg.Params.Free();
      if Msg.Result <> nil then
        Msg.Result.Free();
      if Msg.ErrorData <> nil then
        Msg.ErrorData.Free();
    end;
  end;
end;

{ A type error in an unsaved import changes its caller's diagnostic and
  moves the caller's context-aware result id. }
procedure TTestLspDiagnostics.TestTypeErrorInImportChangesCallerDiagnostic;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  CallerId: TFileId;
  ReportClean, ReportStale, ReportFresh: TDiagnosticsReport;
  CleanId: string;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
  Ids: TList<TFileId>;
  I: Int;
begin
  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := OpenStandardHost(Frontend, F10_LIBA_CLEAN);
  try
    Snap := Host.CreateSnapshot();
    try
      Ids := Snap.GetAllFileIds();
      try
        CallerId := 0;
        for I := 0 to Ids.Count - 1 do
          if Snap.GetFileUri(Ids[I]) = F10_APPB_URI then
            CallerId := Ids[I];
      finally
        Ids.Free();
      end;
      AssertTrue('AppB file id resolves', CallerId > 0);
      ReportClean := PullFileDiagnostics(Snap, CallerId, '');
      try
        AssertNotNull('clean pull yields a report', ReportClean);
        AssertFalse('clean pull is full', ReportClean.Unchanged);
        AssertTrue('clean caller id is stable', ReportClean.ResultId <> '');
      finally
        ReportClean.Free();
      end;
    finally
      Snap.Free();
    end;

    { Break the import's interface without saving anything else. }
    Frontend.SetUnitFingerprint('LibA', 'fp-2');
    Changes[0].HasRange := False;
    Changes[0].NewText := F10_LIBA_BAD;
    AssertTrue('LibA change applies',
      Host.ApplyDocumentChange(F10_LIBA_URI, 2, Changes, peUtf16, Err));
    AssertTrue('interface edit reanalyses dependents',
      Host.LastReanalysedCount >= 2);

    Snap := Host.CreateSnapshot();
    try
      Ids := Snap.GetAllFileIds();
      try
        CallerId := 0;
        for I := 0 to Ids.Count - 1 do
          if Snap.GetFileUri(Ids[I]) = F10_APPB_URI then
            CallerId := Ids[I];
      finally
        Ids.Free();
      end;
      AssertTrue('AppB file id resolves after edit', CallerId > 0);
      ReportStale := PullFileDiagnostics(Snap, CallerId, '');
      try
        CleanId := ReportStale.ResultId;
        AssertEquals('caller now reports one diagnostic', Int64(1),
          Int64(ReportStale.Items.Count));
        AssertEquals('caller diagnostic is the import type error',
          'cannot pass Str to LibA.Add(Int, Int) (F10 fixture)',
          ReportStale.Items[0].Message);
        AssertEquals('caller diagnostic code', 'type-mismatch',
          ReportStale.Items[0].Code);
        AssertEquals('caller diagnostic carries the import range', Int64(1),
          Int64(Length(ReportStale.Items[0].Related)));
      finally
        ReportStale.Free();
      end;
      { A caller holding the pre-edit id must refresh, not stay silent. }
      ReportFresh := PullFileDiagnostics(Snap, CallerId, 'stale-id');
      try
        AssertFalse('stale previous id yields a full report',
          ReportFresh.Unchanged);
        AssertEquals('fresh id matches the new report', CleanId,
          ReportFresh.ResultId);
      finally
        ReportFresh.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ Identical content and context pulls report unchanged. }
procedure TTestLspDiagnostics.TestUnchangedOnIdenticalContent;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppBId: TFileId;
  First, Second: TDiagnosticsReport;
  Ids: TList<TFileId>;
  I: Int;
begin
  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := OpenStandardHost(Frontend, F10_LIBA_BAD);
  try
    Snap := Host.CreateSnapshot();
    try
      Ids := Snap.GetAllFileIds();
      try
        AppBId := 0;
        for I := 0 to Ids.Count - 1 do
          if Snap.GetFileUri(Ids[I]) = F10_APPB_URI then
            AppBId := Ids[I];
        AssertTrue('AppB file id resolves', AppBId > 0);
        First := PullFileDiagnostics(Snap, AppBId, '');
        try
          AssertFalse('first pull is full', First.Unchanged);
          AssertNotNull('first pull has items', First.Items);
          Second := PullFileDiagnostics(Snap, AppBId, First.ResultId);
          try
            AssertTrue('identical pull is unchanged', Second.Unchanged);
            AssertNull('unchanged pull carries no items', Second.Items);
            AssertEquals('unchanged echoes the retained id', First.ResultId,
              Second.ResultId);
          finally
            Second.Free();
          end;
        finally
          First.Free();
        end;
      finally
        Ids.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ A private body edit (same interface fingerprint) keeps the caller stable. }
procedure TTestLspDiagnostics.TestPrivateBodyEditKeepsCallerStable;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppBId: TFileId;
  Before, After: TDiagnosticsReport;
  BeforeId: string;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
  Ids: TList<TFileId>;
  I: Int;
begin
  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := OpenStandardHost(Frontend, F10_LIBA_BAD);
  try
    Snap := Host.CreateSnapshot();
    try
      Ids := Snap.GetAllFileIds();
      try
        AppBId := 0;
        for I := 0 to Ids.Count - 1 do
          if Snap.GetFileUri(Ids[I]) = F10_APPB_URI then
            AppBId := Ids[I];
      finally
        Ids.Free();
      end;
      Before := PullFileDiagnostics(Snap, AppBId, '');
      try
        BeforeId := Before.ResultId;
      finally
        Before.Free();
      end;
    finally
      Snap.Free();
    end;

    Changes[0].HasRange := False;
    Changes[0].NewText := F10_LIBA_BAD + '{ private note }'#10;
    AssertTrue('private LibA change applies',
      Host.ApplyDocumentChange(F10_LIBA_URI, 2, Changes, peUtf16, Err));

    Snap := Host.CreateSnapshot();
    try
      After := PullFileDiagnostics(Snap, AppBId, BeforeId);
      try
        AssertTrue('private dependency edit keeps caller unchanged',
          After.Unchanged);
        AssertEquals('caller id survives a private edit', BeforeId,
          After.ResultId);
      finally
        After.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ An edit to an unrelated unit keeps the caller stable. }
procedure TTestLspDiagnostics.TestUnrelatedEditKeepsCallerStable;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppBId: TFileId;
  Before, After: TDiagnosticsReport;
  BeforeId: string;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
  Ids: TList<TFileId>;
  I: Int;
begin
  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := OpenStandardHost(Frontend, F10_LIBA_BAD);
  try
    Snap := Host.CreateSnapshot();
    try
      Ids := Snap.GetAllFileIds();
      try
        AppBId := 0;
        for I := 0 to Ids.Count - 1 do
          if Snap.GetFileUri(Ids[I]) = F10_APPB_URI then
            AppBId := Ids[I];
      finally
        Ids.Free();
      end;
      Before := PullFileDiagnostics(Snap, AppBId, '');
      try
        BeforeId := Before.ResultId;
        AssertEquals('caller sees the import error before the edit',
          Int64(1), Int64(Before.Items.Count));
      finally
        Before.Free();
      end;
    finally
      Snap.Free();
    end;

    Changes[0].HasRange := False;
    Changes[0].NewText := F10_LIBC + '{ unrelated note }'#10;
    AssertTrue('unrelated LibC change applies',
      Host.ApplyDocumentChange(F10_LIBC_URI, 2, Changes, peUtf16, Err));

    Snap := Host.CreateSnapshot();
    try
      After := PullFileDiagnostics(Snap, AppBId, BeforeId);
      try
        AssertTrue('unrelated edit keeps caller unchanged', After.Unchanged);
      finally
        After.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ The same file under a different compilation context gets a different id. }
procedure TTestLspDiagnostics.TestResultIdIsContextAware;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  GraphA, GraphB: TProjectGraph;
  CtxA, CtxB: TCompilationContext;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  IdA, IdB: string;
  Report: TDiagnosticsReport;
begin
  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := TAnalysisHost.Create(Frontend);
  try
    FileId := Host.ApplyDocumentOpen('file:///ctx/src/pkg/Same.pas',
      'blaise', 1, 'unit Same;'#10#10'implementation'#10#10'end.'#10);

    GraphA := TProjectGraph.Create();
    CtxA := TCompilationContext.Create();
    CtxA.ContextId := 'demo:main';
    CtxA.SourceDir := '/ctx/src';
    GraphA.Contexts.Add(CtxA);
    AssertTrue('graph A applies', Host.ApplyProjectGraph(GraphA));

    Snap := Host.CreateSnapshot();
    try
      Report := PullFileDiagnostics(Snap, FileId, '');
      try
        IdA := Report.ResultId;
      finally
        Report.Free();
      end;
    finally
      Snap.Free();
    end;

    GraphB := TProjectGraph.Create();
    CtxB := TCompilationContext.Create();
    CtxB.ContextId := 'demo:test';
    CtxB.SourceDir := '/ctx/src';
    GraphB.Contexts.Add(CtxB);
    AssertTrue('graph B applies', Host.ApplyProjectGraph(GraphB));

    Snap := Host.CreateSnapshot();
    try
      Report := PullFileDiagnostics(Snap, FileId, '');
      try
        IdB := Report.ResultId;
      finally
        Report.Free();
      end;
    finally
      Snap.Free();
    end;

    AssertTrue('context change moves the result id', IdA <> IdB);
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ Parse failures suppress semantic cascades but keep loader diagnostics. }
procedure TTestLspDiagnostics.TestCascadeSuppression;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  FileId: TFileId;
  Items: TList<TLspDiagnostic>;
  BadSource: string;
  HasSyntax, HasSemantic, HasLoader: Boolean;
  I: Int;
begin
  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := TAnalysisHost.Create(Frontend);
  try
    BadSource :=
      'unit Broken;'#10 +
      ''#10 +
      'interface SYNTAX-BROKEN'#10 +
      ''#10 +
      'var SEMANTIC-BROKEN: Int;'#10 +
      'var MISSING-UNIT: Int;'#10 +
      ''#10 +
      'implementation'#10 +
      ''#10 +
      'end.'#10;
    FileId := Host.ApplyDocumentOpen('file:///f10/broken.pas', 'blaise', 1,
      BadSource);
    Snap := Host.CreateSnapshot();
    try
      Items := CollectFileDiagnostics(Snap, FileId);
      try
        AssertNotNull('suppression yields a list', Items);
        HasSyntax := False;
        HasSemantic := False;
        HasLoader := False;
        for I := 0 to Items.Count - 1 do
        begin
          if Items[I].Code = 'syntax-error' then
            HasSyntax := True;
          if Items[I].Code = 'unresolved-name' then
            HasSemantic := True;
          if Items[I].Code = 'unit-not-found' then
            HasLoader := True;
        end;
        AssertTrue('syntax diagnostic survives', HasSyntax);
        AssertFalse('semantic cascade is suppressed', HasSemantic);
        AssertTrue('loader diagnostic survives', HasLoader);
      finally
        Items.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ A pinned snapshot keeps serving its revision after a newer one lands. }
procedure TTestLspDiagnostics.TestPinnedSnapshotSurvivesNewerRevision;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  SnapA, SnapB: TAnalysisSnapshot;
  AppBId: TFileId;
  CleanId: string;
  Pinned, Fresh: TDiagnosticsReport;
  Report: TDiagnosticsReport;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
  Ids: TList<TFileId>;
  I: Int;
begin
  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := OpenStandardHost(Frontend, F10_LIBA_CLEAN);
  try
    SnapA := Host.CreateSnapshot();
    Ids := SnapA.GetAllFileIds();
    try
      AppBId := 0;
      for I := 0 to Ids.Count - 1 do
        if SnapA.GetFileUri(Ids[I]) = F10_APPB_URI then
          AppBId := Ids[I];
    finally
      Ids.Free();
    end;
    Report := PullFileDiagnostics(SnapA, AppBId, '');
    try
      CleanId := Report.ResultId;
    finally
      Report.Free();
    end;

    Frontend.SetUnitFingerprint('LibA', 'fp-2');
    Changes[0].HasRange := False;
    Changes[0].NewText := F10_LIBA_BAD;
    AssertTrue('LibA change applies',
      Host.ApplyDocumentChange(F10_LIBA_URI, 2, Changes, peUtf16, Err));

    { The pinned reader still sees revision A: no stale publication. }
    Pinned := PullFileDiagnostics(SnapA, AppBId, CleanId);
    try
      AssertTrue('pinned snapshot reports unchanged', Pinned.Unchanged);
    finally
      Pinned.Free();
    end;

    SnapB := Host.CreateSnapshot();
    try
      Fresh := PullFileDiagnostics(SnapB, AppBId, CleanId);
      try
        AssertFalse('newer snapshot refreshes the report', Fresh.Unchanged);
        AssertEquals('newer snapshot shows the import error', Int64(1),
          Int64(Fresh.Items.Count));
      finally
        Fresh.Free();
      end;
    finally
      SnapB.Free();
    end;
    SnapA.Free();
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ A cancelled pull yields nil so the dispatcher can report cancellation. }
procedure TTestLspDiagnostics.TestCancelledPullYieldsNil;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppBId: TFileId;
  Cancel: TCancelToken;
  Report: TDiagnosticsReport;
  Items: TList<TLspDiagnostic>;
  Ids: TList<TFileId>;
begin
  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := OpenStandardHost(Frontend, F10_LIBA_CLEAN);
  try
    Snap := Host.CreateSnapshot();
    try
      Ids := Snap.GetAllFileIds();
      try
        AppBId := Ids[0];
      finally
        Ids.Free();
      end;
      Cancel := TCancelToken.Create();
      try
        Cancel.Cancel();
        Report := PullFileDiagnostics(Snap, AppBId, '', Cancel);
        AssertNull('cancelled pull yields nil', Report);
        Items := CollectFileDiagnostics(Snap, AppBId, Cancel);
        AssertNull('cancelled collect yields nil', Items);
      finally
        Cancel.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ Workspace pull covers every file and honours retained ids. }
procedure TTestLspDiagnostics.TestWorkspacePull;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  Provider: TPinnedSnapshotProvider;
  ProviderIntf: ISnapshotProvider;
  Handler: TDiagnosticsHandler;
  Server: TLspServer;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Params, Resp: TJSONData;
  Items: TJSONArray;
  I, K: Int;
  FullCount, UnchangedCount: Int;
  Entry: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  PrevJson: string;
begin
  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := OpenStandardHost(Frontend, F10_LIBA_BAD);
  Provider := TPinnedSnapshotProvider.Create(Host);
  ProviderIntf := Provider;
  try
    Provider.Refresh();
    InStream := TMemoryInputStream.Create('');
    OutStream := TMemoryOutputStream.Create();
    try
      Server := TLspServer.Create(InStream, OutStream, nil);
      try
        Handler := TDiagnosticsHandler.Create(Server, ProviderIntf);
        try
          Params := ParseBody('{"previousResultIds": []}');
          PrevJson := '{"previousResultIds": [';
          try
            AssertTrue('workspace pull handled',
              Handler.HandleRequest('workspace/diagnostic', Params, nil,
                Resp, ErrCode, ErrMsg));
            AssertNotNull('workspace result', Resp);
            try
              Items := TJSONArray(Resp.FindPath('items'));
              AssertNotNull('workspace items', Items);
              AssertEquals('workspace covers three files', Int64(3),
                Int64(Items.Count));
              FullCount := 0;
              for I := 0 to Items.Count - 1 do
              begin
                Entry := Items[I];
                if Entry.FindPath('kind').AsString = 'full' then
                  FullCount := FullCount + 1;
                if I > 0 then
                  PrevJson := PrevJson + ',';
                PrevJson := PrevJson + '{"uri":"' +
                  Entry.FindPath('uri').AsString + '","value":"' +
                  Entry.FindPath('resultId').AsString + '"}';
              end;
              AssertEquals('all entries full on first pull', Int64(3),
                Int64(FullCount));
            finally
              Resp.Free();
            end;
          finally
            Params.Free();
          end;
          PrevJson := PrevJson + ']}';
          Params := ParseBody(PrevJson);
          try
            AssertTrue('retained workspace pull handled',
              Handler.HandleRequest('workspace/diagnostic', Params, nil,
                Resp, ErrCode, ErrMsg));
            AssertNotNull('retained workspace result', Resp);
            try
              Items := TJSONArray(Resp.FindPath('items'));
              AssertNotNull('retained workspace items', Items);
              AssertEquals('retained pull covers three files', Int64(3),
                Int64(Items.Count));
              UnchangedCount := 0;
              for K := 0 to Items.Count - 1 do
                if Items[K].FindPath('kind').AsString = 'unchanged' then
                  UnchangedCount := UnchangedCount + 1;
              AssertEquals('all entries unchanged on retained pull', Int64(3),
                Int64(UnchangedCount));
            finally
              Resp.Free();
            end;
          finally
            Params.Free();
          end;
        finally
          Handler.Free();
        end;
      finally
        Server.Free();
      end;
    finally
      OutStream.Free();
      InStream.Free();
    end;
  finally
    ProviderIntf := nil;
    Provider.Free();
    Host.Free();
    Frontend.Free();
  end;
end;

{ Push fallback: without pull support the server publishes versioned
  notifications, and an empty array once the file is clean again. }
procedure TTestLspDiagnostics.TestVersionedPushAndEmptyAfterFix;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  Provider: TPinnedSnapshotProvider;
  ProviderIntf: ISnapshotProvider;
  Handler: TDiagnosticsHandler;
  HandlerIntf: ILspRequestHandler;
  Server: TLspServer;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Frames: TStringList;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
  Publishes: TList<TJSONData>;
  Msg: TJsonRpcMessage;
  Code: Int32;
  MsgErr: string;
  I: Int;
  Params: TJSONData;
  VersionNode, DiagsNode: TJSONData;
begin
  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := TAnalysisHost.Create(Frontend);
  Provider := TPinnedSnapshotProvider.Create(Host);
  ProviderIntf := Provider;
  try
    Host.ApplyDocumentOpen(F10_SOLO_URI, 'blaise', 1, F10_SOLO_BAD);
    Provider.Refresh();

    InStream := TMemoryInputStream.Create('');
    OutStream := TMemoryOutputStream.Create();
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := TDiagnosticsHandler.Create(Server, ProviderIntf);
      HandlerIntf := Handler;
      try
        Server.Handler := HandlerIntf;
        AssertTrue('initialize without pull support',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":1,"method":"initialize",' +
            '"params":{"rootUri":"file:///f10","capabilities":{' +
            '"textDocument":{"publishDiagnostics":{"versionSupport":true}}}}}'));
        AssertTrue('initialized',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"initialized","params":{}}'));
        AssertTrue('didOpen publishes versioned diagnostics',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
            '"textDocument":{"uri":"' + F10_SOLO_URI + '","languageId":' +
            '"blaise","version":1,"text":"' + JsonEscape(F10_SOLO_BAD) +
            '"}}}'));

        Frames := ReadFrames(OutStream.ToString());
        Publishes := TList<TJSONData>.Create();
        try
          for I := 0 to Frames.Count - 1 do
          begin
            if not ParseJsonRpcMessage(Frames[I], Msg, Code, MsgErr) then
              Continue;
            if (Msg.Kind = jrkNotification) and
              (Msg.Method = 'textDocument/publishDiagnostics') then
              Publishes.Add(Msg.Params)
            else if Msg.Params <> nil then
              Msg.Params.Free();
            if Msg.Result <> nil then
              Msg.Result.Free();
            if Msg.ErrorData <> nil then
              Msg.ErrorData.Free();
          end;
          AssertEquals('one publish after didOpen', Int64(1),
            Int64(Publishes.Count));
          Params := Publishes[0];
          AssertEquals('publish targets the open uri', F10_SOLO_URI,
            Params.FindPath('uri').AsString);
          VersionNode := Params.FindPath('version');
          AssertNotNull('version rides along where supported', VersionNode);
          AssertEquals('publish carries document version 1', Int64(1),
            VersionNode.AsInt64);
          DiagsNode := Params.FindPath('diagnostics');
          AssertNotNull('diagnostics present', DiagsNode);
          AssertEquals('one diagnostic before the fix', Int64(1),
            Int64(DiagsNode.Count));
          AssertEquals('diagnostic message',
            'undeclared identifier Foo (F10 fixture)',
            TJSONArray(DiagsNode)[0].FindPath('message').AsString);
        finally
          for I := 0 to Publishes.Count - 1 do
            Publishes[I].Free();
          Publishes.Free();
          Frames.Free();
        end;

        { Fix the file: the next publish carries an empty array. }
        Changes[0].HasRange := False;
        Changes[0].NewText := F10_SOLO_CLEAN;
        AssertTrue('solo fix applies to host',
          Host.ApplyDocumentChange(F10_SOLO_URI, 2, Changes, peUtf16, Err));
        Provider.Refresh();
        AssertTrue('didChange re-publishes',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didChange","params":{' +
            '"textDocument":{"uri":"' + F10_SOLO_URI + '","version":2},' +
            '"contentChanges":[{"text":"' + JsonEscape(F10_SOLO_CLEAN) +
            '"}]}}'));

        Frames := ReadFrames(OutStream.ToString());
        Publishes := TList<TJSONData>.Create();
        try
          for I := 0 to Frames.Count - 1 do
          begin
            if not ParseJsonRpcMessage(Frames[I], Msg, Code, MsgErr) then
              Continue;
            if (Msg.Kind = jrkNotification) and
              (Msg.Method = 'textDocument/publishDiagnostics') then
              Publishes.Add(Msg.Params)
            else if Msg.Params <> nil then
              Msg.Params.Free();
            if Msg.Result <> nil then
              Msg.Result.Free();
            if Msg.ErrorData <> nil then
              Msg.ErrorData.Free();
          end;
          AssertEquals('two publishes after the fix', Int64(2),
            Int64(Publishes.Count));
          Params := Publishes[1];
          AssertEquals('second publish targets the open uri', F10_SOLO_URI,
            Params.FindPath('uri').AsString);
          AssertEquals('second publish carries version 2', Int64(2),
            Params.FindPath('version').AsInt64);
          AssertEquals('diagnostics cleared after the fix', Int64(0),
            Int64(Params.FindPath('diagnostics').Count));
        finally
          for I := 0 to Publishes.Count - 1 do
            Publishes[I].Free();
          Publishes.Free();
          Frames.Free();
        end;

        { Closing clears the client's markers. }
        AssertTrue('didClose clears',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didClose","params":{' +
            '"textDocument":{"uri":"' + F10_SOLO_URI + '"}}}'));
        Frames := ReadFrames(OutStream.ToString());
        Publishes := TList<TJSONData>.Create();
        try
          for I := 0 to Frames.Count - 1 do
          begin
            if not ParseJsonRpcMessage(Frames[I], Msg, Code, MsgErr) then
              Continue;
            if (Msg.Kind = jrkNotification) and
              (Msg.Method = 'textDocument/publishDiagnostics') then
              Publishes.Add(Msg.Params)
            else if Msg.Params <> nil then
              Msg.Params.Free();
            if Msg.Result <> nil then
              Msg.Result.Free();
            if Msg.ErrorData <> nil then
              Msg.ErrorData.Free();
          end;
          AssertEquals('three publishes after close', Int64(3),
            Int64(Publishes.Count));
          AssertEquals('close publish is empty', Int64(0),
            Int64(Publishes[2].FindPath('diagnostics').Count));
        finally
          for I := 0 to Publishes.Count - 1 do
            Publishes[I].Free();
          Publishes.Free();
          Frames.Free();
        end;
      finally
        Server.Free();
      end;
    finally
      HandlerIntf := nil;
      Handler.Free();
      OutStream.Free();
      InStream.Free();
    end;
  finally
    ProviderIntf := nil;
    Provider.Free();
    Host.Free();
    Frontend.Free();
  end;
end;

{ A client without version support gets versionless notifications. }
procedure TTestLspDiagnostics.TestPushWithoutVersionSupport;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  Provider: TPinnedSnapshotProvider;
  ProviderIntf: ISnapshotProvider;
  Handler: TDiagnosticsHandler;
  HandlerIntf: ILspRequestHandler;
  Server: TLspServer;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  Code: Int32;
  MsgErr: string;
  I: Int;
  Params: TJSONData;
begin
  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := TAnalysisHost.Create(Frontend);
  Provider := TPinnedSnapshotProvider.Create(Host);
  ProviderIntf := Provider;
  try
    Host.ApplyDocumentOpen(F10_SOLO_URI, 'blaise', 1, F10_SOLO_BAD);
    Provider.Refresh();

    InStream := TMemoryInputStream.Create('');
    OutStream := TMemoryOutputStream.Create();
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := TDiagnosticsHandler.Create(Server, ProviderIntf);
      HandlerIntf := Handler;
      try
        Server.Handler := HandlerIntf;
        AssertTrue('initialize without version support',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":1,"method":"initialize",' +
            '"params":{"rootUri":"file:///f10","capabilities":{}}}'));
        AssertTrue('initialized',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"initialized","params":{}}'));
        AssertTrue('didOpen publishes',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
            '"textDocument":{"uri":"' + F10_SOLO_URI + '","languageId":' +
            '"blaise","version":1,"text":"' + JsonEscape(F10_SOLO_BAD) +
            '"}}}'));

        Frames := ReadFrames(OutStream.ToString());
        try
          Params := nil;
          for I := 0 to Frames.Count - 1 do
          begin
            if not ParseJsonRpcMessage(Frames[I], Msg, Code, MsgErr) then
              Continue;
            if (Msg.Kind = jrkNotification) and
              (Msg.Method = 'textDocument/publishDiagnostics') then
            begin
              Params := Msg.Params;
              if Msg.Result <> nil then
                Msg.Result.Free();
              if Msg.ErrorData <> nil then
                Msg.ErrorData.Free();
              Break;
            end;
            if Msg.Params <> nil then
              Msg.Params.Free();
            if Msg.Result <> nil then
              Msg.Result.Free();
            if Msg.ErrorData <> nil then
              Msg.ErrorData.Free();
          end;
          AssertNotNull('publish arrives', Params);
          try
            AssertFalse('no version without version support',
              Params.FindPath('version') <> nil);
            AssertEquals('one diagnostic', Int64(1),
              Int64(Params.FindPath('diagnostics').Count));
          finally
            Params.Free();
          end;
        finally
          Frames.Free();
        end;
      finally
        Server.Handler := nil;
        HandlerIntf := nil;
        Handler.Free();
      end;
    finally
      Server.Free();
      OutStream.Free();
      InStream.Free();
    end;
  finally
    ProviderIntf := nil;
    Provider.Free();
    Host.Free();
    Frontend.Free();
  end;
end;

{ Push clients hold no pull state: after a dependency interface edit the
  push fallback must republish the caller (gap b), not just the edited
  file. Drives three didOpens and one breaking didChange through server
  messages and asserts the caller publish carries the import type error. }
procedure TTestLspDiagnostics.TestPushRepublishesCallerAfterDependencyEdit;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  Provider: TPinnedSnapshotProvider;
  ProviderIntf: ISnapshotProvider;
  Handler: TDiagnosticsHandler;
  HandlerIntf: ILspRequestHandler;
  Server: TLspServer;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Frames: TStringList;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
  Msg: TJsonRpcMessage;
  Code: Int32;
  MsgErr: string;
  I, J: Int;
  Publishes: TList<TJSONData>;
  Params: TJSONData;
  Uri: string;
  CallerSeen, CallerDiagSeen, LibSeen: Boolean;
begin
  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := OpenStandardHost(Frontend, F10_LIBA_CLEAN);
  Provider := TPinnedSnapshotProvider.Create(Host);
  ProviderIntf := Provider;
  try
    Provider.Refresh();

    InStream := TMemoryInputStream.Create('');
    OutStream := TMemoryOutputStream.Create();
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := TDiagnosticsHandler.Create(Server, ProviderIntf);
      HandlerIntf := Handler;
      try
        Server.Handler := HandlerIntf;
        AssertTrue('initialize without pull support',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":1,"method":"initialize",' +
            '"params":{"rootUri":"file:///f10","capabilities":{' +
            '"textDocument":{"publishDiagnostics":{"versionSupport":true}}}}}'));
        AssertTrue('initialized',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"initialized","params":{}}'));
        AssertTrue('didOpen LibA',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
            '"textDocument":{"uri":"' + F10_LIBA_URI + '","languageId":' +
            '"blaise","version":1,"text":"' + JsonEscape(F10_LIBA_CLEAN) +
            '"}}}'));
        AssertTrue('didOpen AppB',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
            '"textDocument":{"uri":"' + F10_APPB_URI + '","languageId":' +
            '"blaise","version":1,"text":"' + JsonEscape(F10_APPB) +
            '"}}}'));
        AssertTrue('didOpen LibC',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
            '"textDocument":{"uri":"' + F10_LIBC_URI + '","languageId":' +
            '"blaise","version":1,"text":"' + JsonEscape(F10_LIBC) +
            '"}}}'));

        Frames := ReadFrames(OutStream.ToString());
        try
          I := 0;
          for J := 0 to Frames.Count - 1 do
          begin
            if not ParseJsonRpcMessage(Frames[J], Msg, Code, MsgErr) then
              Continue;
            if (Msg.Kind = jrkNotification) and
              (Msg.Method = 'textDocument/publishDiagnostics') then
              I := I + 1;
            if Msg.Params <> nil then
              Msg.Params.Free();
            if Msg.Result <> nil then
              Msg.Result.Free();
            if Msg.ErrorData <> nil then
              Msg.ErrorData.Free();
          end;
          AssertEquals('three publishes after opens', Int64(3), Int64(I));
        finally
          Frames.Free();
        end;

        { Break the import interface the way a lib edit does. }
        Frontend.SetUnitFingerprint('LibA', 'fp-2');
        Changes[0].HasRange := False;
        Changes[0].NewText := F10_LIBA_BAD;
        AssertTrue('LibA change applies to host',
          Host.ApplyDocumentChange(F10_LIBA_URI, 2, Changes, peUtf16, Err));
        AssertTrue('interface edit reanalyses dependents',
          Host.LastReanalysedCount >= 2);
        Provider.Refresh();
        AssertTrue('didChange re-publishes',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didChange","params":{' +
            '"textDocument":{"uri":"' + F10_LIBA_URI + '","version":2},' +
            '"contentChanges":[{"text":"' + JsonEscape(F10_LIBA_BAD) +
            '"}]}}'));

        Frames := ReadFrames(OutStream.ToString());
        Publishes := TList<TJSONData>.Create();
        try
          for I := 0 to Frames.Count - 1 do
          begin
            if not ParseJsonRpcMessage(Frames[I], Msg, Code, MsgErr) then
              Continue;
            if (Msg.Kind = jrkNotification) and
              (Msg.Method = 'textDocument/publishDiagnostics') then
              Publishes.Add(Msg.Params)
            else if Msg.Params <> nil then
              Msg.Params.Free();
            if Msg.Result <> nil then
              Msg.Result.Free();
            if Msg.ErrorData <> nil then
              Msg.ErrorData.Free();
          end;
          { Three files published on open; the breaking edit republishes
            the library and its caller while the unrelated unit stays
            silent. }
          AssertEquals('opens plus library and caller republishes', Int64(5),
            Int64(Publishes.Count));
          CallerSeen := False;
          CallerDiagSeen := False;
          LibSeen := False;
          for I := 0 to Publishes.Count - 1 do
          begin
            Params := Publishes[I];
            Uri := Params.FindPath('uri').AsString;
            if Uri = F10_APPB_URI then
            begin
              CallerSeen := True;
              if Int64(Params.FindPath('diagnostics').Count) = Int64(1) then
              begin
                CallerDiagSeen :=
                  TJSONArray(Params.FindPath('diagnostics'))[0].FindPath(
                    'message').AsString =
                  'cannot pass Str to LibA.Add(Int, Int) (F10 fixture)';
              end;
            end
            else if Uri = F10_LIBA_URI then
              LibSeen := True;
          end;
          AssertTrue('caller republished', CallerSeen);
          AssertTrue('library republished', LibSeen);
          AssertTrue('caller republish carries the import type error',
            CallerDiagSeen);
        finally
          for I := 0 to Publishes.Count - 1 do
            Publishes[I].Free();
          Publishes.Free();
          Frames.Free();
        end;
      finally
        Server.Handler := nil;
        HandlerIntf := nil;
        Handler.Free();
      end;
    finally
      Server.Free();
      OutStream.Free();
      InStream.Free();
    end;
  finally
    ProviderIntf := nil;
    Provider.Free();
    Host.Free();
    Frontend.Free();
  end;
end;

{ Full framed session with a pull-capable client: capability advertisement,
  pull, unchanged, workspace pull and an invalid-params rejection. }
procedure TTestLspDiagnostics.TestPullTranscript;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  Provider: TPinnedSnapshotProvider;
  ProviderIntf: ISnapshotProvider;
  Handler: TDiagnosticsHandler;
  HandlerIntf: ILspRequestHandler;
  Server: TLspServer;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  InputData: string;
  Frames: TStringList;
  Body, PrevId: string;
  Msg: TJsonRpcMessage;
  Code: Int32;
  MsgErr: string;
  Node: TJSONData;
  ExitCode: Int32;
begin
  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := OpenStandardHost(Frontend, F10_LIBA_BAD);
  Provider := TPinnedSnapshotProvider.Create(Host);
  ProviderIntf := Provider;
  try
    Provider.Refresh();

    InputData :=
      FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{' +
        '"rootUri":"file:///f10","capabilities":{"textDocument":{' +
        '"diagnostic":{},"publishDiagnostics":{"versionSupport":true}},' +
        '"workspace":{"diagnostics":true}}}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
        '"textDocument":{"uri":"' + F10_LIBA_URI + '","languageId":' +
        '"blaise","version":1,"text":"' + JsonEscape(F10_LIBA_BAD) +
        '"}}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
        '"textDocument":{"uri":"' + F10_APPB_URI + '","languageId":' +
        '"blaise","version":1,"text":"' + JsonEscape(F10_APPB) + '"}}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
        '"textDocument":{"uri":"' + F10_LIBC_URI + '","languageId":' +
        '"blaise","version":1,"text":"' + JsonEscape(F10_LIBC) + '"}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":2,"method":' +
        '"textDocument/diagnostic","params":{"textDocument":{"uri":"' +
        F10_APPB_URI + '"}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":3,"method":"shutdown",' +
        '"params":null}') +
      FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

    InStream := TMemoryInputStream.Create(InputData);
    OutStream := TMemoryOutputStream.Create();
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := TDiagnosticsHandler.Create(Server, ProviderIntf);
      HandlerIntf := Handler;
      try
        Server.Handler := HandlerIntf;
        ExitCode := Server.Run();
        AssertEquals('clean shutdown exit code', Int64(0), Int64(ExitCode));

        Frames := ReadFrames(OutStream.ToString());
        try
          AssertEquals('init + refresh + pull + shutdown', Int64(4),
            Int64(Frames.Count));
          AssertEquals('fresh files trigger one refresh', Int64(1),
            Int64(CountRefreshes(OutStream.ToString())));

          Body := FindFrameById(Frames, 1);
          AssertTrue('initialize response present', Body <> '');
          Node := ParseBody(Body);
          try
            AssertNotNull('diagnosticProvider advertised',
              Node.FindPath('result.capabilities.diagnosticProvider'));
            AssertTrue('workspace pull advertised',
              Node.FindPath('result.capabilities.diagnosticProvider.' +
                'workspaceDiagnostics').AsBoolean);
          finally
            Node.Free();
          end;

          Body := FindFrameById(Frames, 2);
          AssertTrue('pull response present', Body <> '');
          Node := ParseBody(Body);
          try
            AssertEquals('pull is a full report', 'full',
              Node.FindPath('result.kind').AsString);
            AssertEquals('pull carries the import error', Int64(1),
              Int64(Node.FindPath('result.items').Count));
            PrevId := Node.FindPath('result.resultId').AsString;
            AssertTrue('pull result id is stable', PrevId <> '');
          finally
            Node.Free();
          end;
        finally
          Frames.Free();
        end;
      finally
        Server.Handler := nil;
        HandlerIntf := nil;
        Handler.Free();
      end;
    finally
      Server.Free();
      OutStream.Free();
      InStream.Free();
    end;

    { Second session reuses the retained id: unchanged, then workspace. }
    InputData :=
      FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{' +
        '"rootUri":"file:///f10","capabilities":{"textDocument":{' +
        '"diagnostic":{}}}}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
        '"textDocument":{"uri":"' + F10_LIBA_URI + '","languageId":' +
        '"blaise","version":1,"text":"' + JsonEscape(F10_LIBA_BAD) +
        '"}}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
        '"textDocument":{"uri":"' + F10_APPB_URI + '","languageId":' +
        '"blaise","version":1,"text":"' + JsonEscape(F10_APPB) + '"}}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
        '"textDocument":{"uri":"' + F10_LIBC_URI + '","languageId":' +
        '"blaise","version":1,"text":"' + JsonEscape(F10_LIBC) + '"}}}') +
      FrameMsg('{"jsonrpc":"2.0","id":2,"method":' +
        '"textDocument/diagnostic","params":{"textDocument":{"uri":"' +
        F10_APPB_URI + '"},"previousResultId":"' + PrevId + '"}}') +
      FrameMsg('{"jsonrpc":"2.0","id":3,"method":"workspace/diagnostic",' +
        '"params":{"previousResultIds":[]}}') +
      FrameMsg('{"jsonrpc":"2.0","id":4,"method":' +
        '"textDocument/diagnostic","params":{}}') +
      FrameMsg('{"jsonrpc":"2.0","id":5,"method":"shutdown",' +
        '"params":null}') +
      FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

    InStream := TMemoryInputStream.Create(InputData);
    OutStream := TMemoryOutputStream.Create();
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := TDiagnosticsHandler.Create(Server, ProviderIntf);
      HandlerIntf := Handler;
      try
        Server.Handler := HandlerIntf;
        ExitCode := Server.Run();
        AssertEquals('second session exit code', Int64(0), Int64(ExitCode));

        Frames := ReadFrames(OutStream.ToString());
        try
          AssertEquals('init + refresh + pull + workspace + error + shutdown',
            Int64(6), Int64(Frames.Count));
          AssertEquals('fresh server triggers one refresh', Int64(1),
            Int64(CountRefreshes(OutStream.ToString())));

          Body := FindFrameById(Frames, 2);
          Node := ParseBody(Body);
          try
            AssertEquals('retained pull is unchanged', 'unchanged',
              Node.FindPath('result.kind').AsString);
            AssertEquals('retained id echoes', PrevId,
              Node.FindPath('result.resultId').AsString);
          finally
            Node.Free();
          end;

          Body := FindFrameById(Frames, 3);
          Node := ParseBody(Body);
          try
            AssertEquals('workspace covers three files', Int64(3),
              Int64(Node.FindPath('result.items').Count));
          finally
            Node.Free();
          end;

          Body := FindFrameById(Frames, 4);
          AssertTrue('invalid pull answered', Body <> '');
          AssertTrue('invalid pull parses',
            ParseJsonRpcMessage(Body, Msg, Code, MsgErr));
          try
            AssertEquals('missing uri is an error response',
              Int64(Ord(jrkErrorResponse)), Int64(Ord(Msg.Kind)));
            AssertEquals('missing uri is invalid params',
              Int64(LSP_ERR_INVALID_PARAMS), Int64(Msg.ErrorCode));
          finally
            if Msg.Params <> nil then
              Msg.Params.Free();
            if Msg.Result <> nil then
              Msg.Result.Free();
            if Msg.ErrorData <> nil then
              Msg.ErrorData.Free();
          end;
        finally
          Frames.Free();
        end;
      finally
        Server.Handler := nil;
        HandlerIntf := nil;
        Handler.Free();
      end;
    finally
      Server.Free();
      OutStream.Free();
      InStream.Free();
    end;
  finally
    ProviderIntf := nil;
    Provider.Free();
    Host.Free();
    Frontend.Free();
  end;
end;

function TTestLspDiagnostics.PullStartChar(AProvider: ISnapshotProvider;
  const APositionEncodings: string): Int64;
var
  Handler: TDiagnosticsHandler;
  HandlerIntf: ILspRequestHandler;
  Server: TLspServer;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Frames: TStringList;
  Body: string;
  Node: TJSONData;
  ItemCount: Int64;
begin
  Result := -1;
  InStream := TMemoryInputStream.Create('');
  OutStream := TMemoryOutputStream.Create();
  Server := TLspServer.Create(InStream, OutStream, nil);
  try
    Handler := TDiagnosticsHandler.Create(Server, AProvider);
    HandlerIntf := Handler;
    try
      Server.Handler := HandlerIntf;
      if not Server.ProcessSingleMessage(
        '{"jsonrpc":"2.0","id":1,"method":"initialize",' +
        '"params":{"rootUri":"file:///f10","capabilities":{' +
        '"general":{"positionEncodings":[' + APositionEncodings + ']}}}}') then
        Exit;
      if not Server.ProcessSingleMessage(
        '{"jsonrpc":"2.0","method":"initialized","params":{}}') then
        Exit;
      if not Server.ProcessSingleMessage(
        '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
        '"textDocument":{"uri":"' + F10_EMOJI_URI + '","languageId":' +
        '"blaise","version":1,"text":"' + JsonEscape(F10_EMOJI_TEXT) +
        '"}}}') then
        Exit;
      if not Server.ProcessSingleMessage(
        '{"jsonrpc":"2.0","id":2,"method":"textDocument/diagnostic",' +
        '"params":{"textDocument":{"uri":"' + F10_EMOJI_URI + '"}}}') then
        Exit;
      Frames := ReadFrames(OutStream.ToString());
      try
        Body := FindFrameById(Frames, 2);
        if Body = '' then
          Exit;
        Node := ParseBody(Body);
        try
          ItemCount := Node.FindPath('result.items').Count;
          if ItemCount <> 1 then
            Exit;
          Result := TJSONArray(Node.FindPath('result.items'))[0]
            .FindPath('range.start.line').AsInt64 * 1000 +
            TJSONArray(Node.FindPath('result.items'))[0]
            .FindPath('range.start.character').AsInt64;
        finally
          Node.Free();
        end;
      finally
        Frames.Free();
      end;
    finally
      Server.Handler := nil;
      HandlerIntf := nil;
      Handler.Free();
    end;
  finally
    Server.Free();
    OutStream.Free();
    InStream.Free();
  end;
end;

{ The same byte span encodes differently under UTF-8 and UTF-16 clients. }
procedure TTestLspDiagnostics.TestEncodingUtf16Utf8;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  Provider: TPinnedSnapshotProvider;
  ProviderIntf: ISnapshotProvider;
  Utf16Pos, Utf8Pos: Int64;
begin
  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := TAnalysisHost.Create(Frontend);
  Provider := TPinnedSnapshotProvider.Create(Host);
  ProviderIntf := Provider;
  try
    Host.ApplyDocumentOpen(F10_EMOJI_URI, 'blaise', 1, F10_EMOJI_TEXT);
    Provider.Refresh();
    Utf16Pos := PullStartChar(ProviderIntf, '');
    Utf8Pos := PullStartChar(ProviderIntf, '"utf-8"');
    AssertEquals('utf-16 line 5 column 5', Int64(5005), Utf16Pos);
    AssertEquals('utf-8 line 5 column 7', Int64(5007), Utf8Pos);
  finally
    ProviderIntf := nil;
    Provider.Free();
    Host.Free();
    Frontend.Free();
  end;
end;

{ Pulling an unknown file yields an empty full report, never an error. }
procedure TTestLspDiagnostics.TestUnknownFilePullIsEmpty;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  Provider: TPinnedSnapshotProvider;
  ProviderIntf: ISnapshotProvider;
  Handler: TDiagnosticsHandler;
  Server: TLspServer;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Params, Resp: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  FirstId: string;
begin
  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := OpenStandardHost(Frontend, F10_LIBA_CLEAN);
  Provider := TPinnedSnapshotProvider.Create(Host);
  ProviderIntf := Provider;
  try
    Provider.Refresh();
    InStream := TMemoryInputStream.Create('');
    OutStream := TMemoryOutputStream.Create();
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := TDiagnosticsHandler.Create(Server, ProviderIntf);
      try
        Params := ParseBody('{"textDocument":{"uri":"file:///f10/nope.pas"}}');
        try
          AssertTrue('unknown pull handled',
            Handler.HandleRequest('textDocument/diagnostic', Params, nil,
              Resp, ErrCode, ErrMsg));
          AssertNotNull('unknown pull result', Resp);
          try
            AssertEquals('unknown pull is full', 'full',
              Resp.FindPath('kind').AsString);
            AssertEquals('unknown pull is empty', Int64(0),
              Int64(Resp.FindPath('items').Count));
            FirstId := Resp.FindPath('resultId').AsString;
            AssertTrue('unknown pull id is stable', FirstId <> '');
          finally
            Resp.Free();
          end;
        finally
          Params.Free();
        end;
        Params := ParseBody('{"textDocument":{"uri":"file:///f10/nope.pas"},' +
          '"previousResultId":"' + FirstId + '"}');
        try
          AssertTrue('retained unknown pull handled',
            Handler.HandleRequest('textDocument/diagnostic', Params, nil,
              Resp, ErrCode, ErrMsg));
          try
            AssertEquals('retained unknown pull is unchanged', 'unchanged',
              Resp.FindPath('kind').AsString);
          finally
            Resp.Free();
          end;
        finally
          Params.Free();
        end;
      finally
        Handler.Free();
      end;
    finally
      Server.Free();
      OutStream.Free();
      InStream.Free();
    end;
  finally
    ProviderIntf := nil;
    Provider.Free();
    Host.Free();
    Frontend.Free();
  end;
end;

{ The checked-in fixtures open cleanly and the caller starts diagnostic-free. }
procedure TTestLspDiagnostics.TestFixtureRoundTrip;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  LibA, AppB: string;
  Snap: TAnalysisSnapshot;
  AppBId: TFileId;
  Report: TDiagnosticsReport;
  Ids: TList<TFileId>;
  I: Int;
begin
  LibA := LF(F10Fixture('liba.pas'));
  AppB := LF(F10Fixture('appb.pas'));
  AssertTrue('liba fixture reads', LibA <> '');
  AssertTrue('appb fixture reads', AppB <> '');
  AssertTrue('liba fixture declares LibA', Pos('unit LibA;', LibA) >= 0);
  AssertTrue('appb fixture uses LibA', Pos('uses LibA;', AppB) >= 0);

  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := TAnalysisHost.Create(Frontend);
  try
    Host.ApplyDocumentOpen(F10_LIBA_URI, 'blaise', 1, LibA);
    Host.ApplyDocumentOpen(F10_APPB_URI, 'blaise', 1, AppB);
    Snap := Host.CreateSnapshot();
    try
      Ids := Snap.GetAllFileIds();
      try
        AppBId := 0;
        for I := 0 to Ids.Count - 1 do
          if Snap.GetFileUri(Ids[I]) = F10_APPB_URI then
            AppBId := Ids[I];
      finally
        Ids.Free();
      end;
      AssertTrue('fixture AppB resolves', AppBId > 0);
      Report := PullFileDiagnostics(Snap, AppBId, '');
      try
        AssertFalse('fixture pull is full', Report.Unchanged);
        AssertEquals('clean fixtures report no diagnostics', Int64(0),
          Int64(Report.Items.Count));
      finally
        Report.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

function TTestLspDiagnostics.CountRefreshes(const AData: string): Int;
var
  Frames: TStringList;
  I: Int;
  Msg: TJsonRpcMessage;
  Code: Int32;
  Err: string;
begin
  Result := 0;
  Frames := ReadFrames(AData);
  try
    for I := 0 to Frames.Count - 1 do
    begin
      if not ParseJsonRpcMessage(Frames[I], Msg, Code, Err) then
        Continue;
      try
        if (Msg.Kind = jrkRequest) and
          (Msg.Method = 'workspace/diagnostic/refresh') then
          Result := Result + 1;
      finally
        if Msg.Params <> nil then
          Msg.Params.Free();
        if Msg.Result <> nil then
          Msg.Result.Free();
        if Msg.ErrorData <> nil then
          Msg.ErrorData.Free();
      end;
    end;
  finally
    Frames.Free();
  end;
end;

{ A dependency edit that moves a caller's report triggers a refresh request;
  content-neutral edits stay silent. }
procedure TTestLspDiagnostics.TestRefreshRequestedOnDependencyEdit;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  Provider: TPinnedSnapshotProvider;
  ProviderIntf: ISnapshotProvider;
  Handler: TDiagnosticsHandler;
  HandlerIntf: ILspRequestHandler;
  Server: TLspServer;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
  Base, AfterDep, AfterPrivate, AfterUnrelated: Int;
begin
  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := OpenStandardHost(Frontend, F10_LIBA_CLEAN);
  Provider := TPinnedSnapshotProvider.Create(Host);
  ProviderIntf := Provider;
  try
    Provider.Refresh();
    InStream := TMemoryInputStream.Create('');
    OutStream := TMemoryOutputStream.Create();
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := TDiagnosticsHandler.Create(Server, ProviderIntf);
      HandlerIntf := Handler;
      try
        Server.Handler := HandlerIntf;
        AssertTrue('initialize with pull support',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":1,"method":"initialize",' +
            '"params":{"rootUri":"file:///f10","capabilities":{' +
            '"textDocument":{"diagnostic":{}}}}}'));
        AssertTrue('initialized',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"initialized","params":{}}'));
        AssertTrue('didOpen LibA',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
            '"textDocument":{"uri":"' + F10_LIBA_URI + '","languageId":' +
            '"blaise","version":1,"text":"' + JsonEscape(F10_LIBA_CLEAN) +
            '"}}}'));
        AssertTrue('didOpen AppB',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
            '"textDocument":{"uri":"' + F10_APPB_URI + '","languageId":' +
            '"blaise","version":1,"text":"' + JsonEscape(F10_APPB) +
            '"}}}'));
        AssertTrue('didOpen LibC',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
            '"textDocument":{"uri":"' + F10_LIBC_URI + '","languageId":' +
            '"blaise","version":1,"text":"' + JsonEscape(F10_LIBC) +
            '"}}}'));
        { Prime the retained ids with a workspace pull. }
        AssertTrue('workspace pull primes',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":2,"method":"workspace/diagnostic",' +
            '"params":{"previousResultIds":[]}}'));
        Base := CountRefreshes(OutStream.ToString());

        { Break the import's interface: the caller's report moves. }
        Frontend.SetUnitFingerprint('LibA', 'fp-2');
        Changes[0].HasRange := False;
        Changes[0].NewText := F10_LIBA_BAD;
        AssertTrue('LibA change applies',
          Host.ApplyDocumentChange(F10_LIBA_URI, 2, Changes, peUtf16, Err));
        Provider.Refresh();
        AssertTrue('didChange LibA notifies',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didChange","params":{' +
            '"textDocument":{"uri":"' + F10_LIBA_URI + '","version":2},' +
            '"contentChanges":[{"text":"' + JsonEscape(F10_LIBA_BAD) +
            '"}]}}'));
        AfterDep := CountRefreshes(OutStream.ToString());
        AssertEquals('dependency edit requests one refresh', Int64(Base) + 1,
          AfterDep);

        { A private body edit changes nothing observable: silence. }
        Changes[0].HasRange := False;
        Changes[0].NewText := F10_LIBA_BAD + '{ private note }'#10;
        AssertTrue('private change applies',
          Host.ApplyDocumentChange(F10_LIBA_URI, 3, Changes, peUtf16, Err));
        Provider.Refresh();
        AssertTrue('didChange private notifies',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didChange","params":{' +
            '"textDocument":{"uri":"' + F10_LIBA_URI + '","version":3},' +
            '"contentChanges":[{"text":"' +
            JsonEscape(F10_LIBA_BAD + '{ private note }'#10) + '"}]}}'));
        AfterPrivate := CountRefreshes(
          OutStream.ToString());
        AssertEquals('private edit requests no refresh', AfterDep,
          AfterPrivate);

        { An unrelated unit edit changes nothing observable: silence. }
        Changes[0].HasRange := False;
        Changes[0].NewText := F10_LIBC + '{ unrelated note }'#10;
        AssertTrue('unrelated change applies',
          Host.ApplyDocumentChange(F10_LIBC_URI, 2, Changes, peUtf16, Err));
        Provider.Refresh();
        AssertTrue('didChange unrelated notifies',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didChange","params":{' +
            '"textDocument":{"uri":"' + F10_LIBC_URI + '","version":2},' +
            '"contentChanges":[{"text":"' +
            JsonEscape(F10_LIBC + '{ unrelated note }'#10) + '"}]}}'));
        AfterUnrelated := CountRefreshes(
          OutStream.ToString());
        AssertEquals('unrelated edit requests no refresh', AfterPrivate,
          AfterUnrelated);
      finally
        Server.Handler := nil;
        HandlerIntf := nil;
        Handler.Free();
      end;
    finally
      Server.Free();
      OutStream.Free();
      InStream.Free();
    end;
  finally
    ProviderIntf := nil;
    Provider.Free();
    Host.Free();
    Frontend.Free();
  end;
end;

{ DetectChangedReports flips exactly when content or context moves. }
procedure TTestLspDiagnostics.TestDetectChangedReportsDirect;
var
  Frontend: TMockDiagFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  Retained: TDictionary<TFileId, string>;
  Cancel: TCancelToken;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
begin
  Frontend := TMockDiagFrontend.Create('fp-1');
  Host := OpenStandardHost(Frontend, F10_LIBA_BAD);
  Retained := TDictionary<TFileId, string>.Create();
  try
    Snap := Host.CreateSnapshot();
    try
      AssertTrue('first scan reports changes', DetectChangedReports(Snap,
        Retained, nil));
      AssertFalse('identical scan is silent', DetectChangedReports(Snap,
        Retained, nil));
    finally
      Snap.Free();
    end;

    Changes[0].HasRange := False;
    Changes[0].NewText := F10_LIBC + '{ unrelated note }'#10;
    AssertTrue('unrelated change applies',
      Host.ApplyDocumentChange(F10_LIBC_URI, 2, Changes, peUtf16, Err));
    Snap := Host.CreateSnapshot();
    try
      AssertFalse('unrelated edit is silent', DetectChangedReports(Snap,
        Retained, nil));
    finally
      Snap.Free();
    end;

    Frontend.SetUnitFingerprint('LibA', 'fp-2');
    Changes[0].HasRange := False;
    Changes[0].NewText := F10_LIBA_BAD + '{ interface note }'#10;
    AssertTrue('interface change applies',
      Host.ApplyDocumentChange(F10_LIBA_URI, 2, Changes, peUtf16, Err));
    Snap := Host.CreateSnapshot();
    try
      AssertTrue('interface edit flips dependents', DetectChangedReports(
        Snap, Retained, nil));
    finally
      Snap.Free();
    end;

    Cancel := TCancelToken.Create();
    try
      Cancel.Cancel();
      Snap := Host.CreateSnapshot();
      try
        AssertFalse('cancelled scan is silent', DetectChangedReports(Snap,
          Retained, Cancel));
      finally
        Snap.Free();
      end;
    finally
      Cancel.Free();
    end;
    AssertFalse('nil snapshot is silent', DetectChangedReports(nil,
      Retained, nil));
  finally
    Retained.Free();
    Host.Free();
    Frontend.Free();
  end;
end;

{ Real-frontend cross-file regression test (gap g4u): the caller is a unit,
  not a program, and no mocks stand in for the compiler. Breaking the
  imported routine's signature in the library buffer must surface a type
  diagnostic on the unit caller after the breaking edit, and reverting the
  library must clear it with the baseline result id restored. The fixture
  URIs map nowhere on disk, so the analyser can only see the broken
  interface when the host hands dependent re-analysis every open buffer,
  not just the edited file. }
procedure TTestLspDiagnostics.TestRealFrontendUnitCallerSeesImportTypeError;
var
  Frontend: TFrontendAdapter;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  LibId, AppId: TFileId;
  Report: TDiagnosticsReport;
  CleanId, BrokenId: string;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
begin
  Frontend := TFrontendAdapter.Create();
  Host := TAnalysisHost.Create(Frontend);
  try
    LibId := Host.ApplyDocumentOpen(G4U_LIB_URI, 'blaise', 1, G4U_LIB_CLEAN);
    AppId := Host.ApplyDocumentOpen(G4U_APP_URI, 'blaise', 1, G4U_APP);
    AssertTrue('library opened', LibId > 0);
    AssertTrue('caller opened', AppId > 0);

    Snap := Host.CreateSnapshot();
    try
      Report := PullFileDiagnostics(Snap, AppId, '');
      try
        AssertNotNull('clean caller pull yields a report', Report);
        AssertFalse('clean caller pull is full', Report.Unchanged);
        AssertEquals('caller has no diagnostics before the break', Int64(0),
          Int64(Report.Items.Count));
        CleanId := Report.ResultId;
        AssertTrue('clean caller id is stable', CleanId <> '');
      finally
        Report.Free();
      end;
      Report := PullFileDiagnostics(Snap, LibId, '');
      try
        AssertEquals('library itself is clean', Int64(0),
          Int64(Report.Items.Count));
      finally
        Report.Free();
      end;
    finally
      Snap.Free();
    end;

    { Break the import signature in the buffer only. }
    Changes[0].HasRange := False;
    Changes[0].NewText := G4U_LIB_BROKEN;
    AssertTrue('library change applies',
      Host.ApplyDocumentChange(G4U_LIB_URI, 2, Changes, peUtf16, Err));
    AssertTrue('interface edit re-analyses library plus caller',
      Host.LastReanalysedCount >= 2);

    Snap := Host.CreateSnapshot();
    try
      Report := PullFileDiagnostics(Snap, AppId, CleanId);
      try
        AssertNotNull('broken caller pull yields a report', Report);
        AssertFalse('breaking edit moves the caller report',
          Report.Unchanged);
        BrokenId := Report.ResultId;
        AssertTrue('broken caller id differs', BrokenId <> CleanId);
        AssertEquals('caller gains exactly the import type error', Int64(1),
          Int64(Report.Items.Count));
        AssertEquals('import type error is an error', Int64(1),
          Int64(Report.Items[0].Severity));
        AssertTrue('import type error names the imported routine',
          Pos('Twice', Report.Items[0].Message) > 0);
        AssertTrue('import type error carries a range',
          Report.Items[0].Span.EndOffset > Report.Items[0].Span.StartOffset);
      finally
        Report.Free();
      end;
      Report := PullFileDiagnostics(Snap, LibId, '');
      try
        AssertEquals('self-consistent library stays clean', Int64(0),
          Int64(Report.Items.Count));
      finally
        Report.Free();
      end;
    finally
      Snap.Free();
    end;

    { Revert the library: the caller goes clean with its baseline id. }
    Changes[0].HasRange := False;
    Changes[0].NewText := G4U_LIB_CLEAN;
    AssertTrue('revert applies',
      Host.ApplyDocumentChange(G4U_LIB_URI, 3, Changes, peUtf16, Err));
    Snap := Host.CreateSnapshot();
    try
      Report := PullFileDiagnostics(Snap, AppId, BrokenId);
      try
        AssertNotNull('reverted caller pull yields a report', Report);
        AssertFalse('revert moves the caller report', Report.Unchanged);
        AssertEquals('caller is clean after revert', Int64(0),
          Int64(Report.Items.Count));
        AssertEquals('revert restores the baseline id', CleanId,
          Report.ResultId);
      finally
        Report.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

initialization
  RegisterTest(TTestLspDiagnostics);

end.
