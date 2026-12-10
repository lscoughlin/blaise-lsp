{
  blaise-lsp - Tests for syntax-driven formatting (card F13).

  Direct in-memory queries run against a pinned snapshot built with the
  real syntax frontend, so inactive-source trivia is genuine. Transcript
  tests drive a real TLspServer through initialize, didOpen, formatting,
  range and on-type requests for a utf-8 client and a reduced-capability
  (utf-16, default options) client.
}
unit Lsp.Test.Format;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections, StrUtils,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Server, Lsp.Analysis, Lsp.Facts,
  Lsp.Project, Lsp.Frontend, Lsp.Format, Lsp.Ide.Format;

type
  { Test frontend: real syntax facts from the compiler lexer and parser,
    empty semantic facts so formatting tests never depend on resolution. }
  TFormatTestFrontend = class(TObject, IAnalysisFrontend)
  public
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
  end;

  TTestLspFormat = class(TTestCase)
  private
    function OpenHost(const AUri, ASource: string; out AHost: TAnalysisHost;
      out AFrontend: TFormatTestFrontend): TFileId;
    function FormatSnapshot(AHost: TAnalysisHost; AFileId: TFileId;
      const ASource: string): TList<TByteTextEdit>;
    function TryReadFixture(const AName: string; out AText: string): Boolean;
    function EditsFromJson(AResult: TJSONData; AIndex: TLineIndex;
      AEnc: TPositionEncoding): TList<TByteTextEdit>;
    function JsonEscape(const S: string): string;
    function ParseBody(const ABody: string): TJSONData;
    function ReadFrames(const AData: string): TStringList;
    function FindResponse(AFrames: TStringList; AId: Int64;
      out AResult: TJSONData): Boolean;
    procedure SyncHost(AHost: TAnalysisHost; AHandler: TFormatHandler;
      AServer: TLspServer; const AUri: string;
      var ASnap: TAnalysisSnapshot);
    procedure AssertNoLoneLF(const AText: string; const AWhat: string);
    procedure AssertEditsApply(const ASource: string;
      AEdits: TList<TByteTextEdit>; const AExpected: string);
  published
    procedure TestDocumentFormatExact;
    procedure TestTabsHonored;
    procedure TestCRLFPreserved;
    procedure TestTextBlockProtected;
    procedure TestSingleLineTextBlockReindents;
    procedure TestDirectiveIndentKept;
    procedure TestAsmProtected;
    procedure TestInactiveRegionProtected;
    procedure TestVerifyPreservedNegative;
    procedure TestIdempotentSecondFormatZeroEdits;
    procedure TestRangeNarrowEditClipped;
    procedure TestRangeRefusalInsideTextBlock;
    procedure TestRangeAlreadyFormattedNoEdits;
    procedure TestRangeEmptyRefused;
    procedure TestOnTypeSemicolon;
    procedure TestOnTypeNewline;
    procedure TestOnTypeWrongTrigger;
    procedure TestUnknownFileYieldsEmpty;
    procedure TestFixtureMessyExact;
    procedure TestRunnableZeroEdits;
    procedure TestOptionsFromJson;
    procedure TestTranscriptSupportedClient;
    procedure TestTranscriptReducedClient;
    procedure TestTranscriptEncodingNegotiation;
  end;

implementation

function LF(const S: string): string;
begin
  Result := ReplaceAll(S, #13#10, #10);
end;

function TFormatTestFrontend.ParseFileSyntax(AFileId: TFileId;
  const AFilePath, ASource: string; ATextRev: Int64; ADefines: TStringList;
  const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
var
  Provider: TSnapshotSourceProvider;
  Keys: TList<string>;
  K: string;
begin
  Provider := TSnapshotSourceProvider.Create();
  try
    if AOverlays <> nil then
    begin
      Keys := AOverlays.Keys();
      try
        for K in Keys do
          Provider.SetOverlay(K, AOverlays[K]);
      finally
        Keys.Free();
      end;
    end;
    Result := TLspFrontend.ParseFileSyntax(AFileId, AFilePath, ASource,
      ATextRev, ADefines, Provider);
  finally
    Provider.Free();
  end;
end;

function TFormatTestFrontend.AnalyseFileSemantics(AFileId: TFileId;
  const AFilePath, ASource: string; AContext: TCompilationContext;
  const AOverlays: TDictionary<string, string>;
  ARev: Int64): TFileSemanticFacts;
var
  CtxId: string;
begin
  if AContext <> nil then
    CtxId := AContext.ContextId
  else
    CtxId := 'format-test';
  Result := TFileSemanticFacts.Create(AFileId,
    UpperCase(ChangeFileExt(ExtractFileName(AFilePath), '')), CtxId, ARev);
end;

function TTestLspFormat.OpenHost(const AUri, ASource: string;
  out AHost: TAnalysisHost;
  out AFrontend: TFormatTestFrontend): TFileId;
begin
  AFrontend := TFormatTestFrontend.Create();
  AHost := TAnalysisHost.Create(AFrontend);
  Result := AHost.ApplyDocumentOpen(AUri, 'blaise', 1, ASource);
end;

function TTestLspFormat.FormatSnapshot(AHost: TAnalysisHost; AFileId: TFileId;
  const ASource: string): TList<TByteTextEdit>;
var
  Snap: TAnalysisSnapshot;
  Opts: TFormatOptions;
begin
  Opts := DefaultFormatOptions();
  Snap := AHost.CreateSnapshot();
  try
    Result := FormatDocumentInSnapshot(Snap, AFileId, Opts);
  finally
    Snap.Free();
  end;
end;

function TryReadPath(const APath: string; out AText: string): Boolean;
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
    AText := '';
    Result := False;
  end;
end;

function TTestLspFormat.TryReadFixture(const AName: string;
  out AText: string): Boolean;
var
  ExeDir: string;
begin
  Result := False;
  AText := '';
  if TryReadPath('src/test/resources/format/' + AName, AText) then
    Exit(True);
  if TryReadPath('../src/test/resources/format/' + AName, AText) then
    Exit(True);
  if TryReadPath('test-resources/format/' + AName, AText) then
    Exit(True);
  { pasbuild runs the runner from the target directory, so no CWD-relative
    path resolves there: fall back to the executable location, which is
    <root>/target/TestRunner in every checkout layout. }
  ExeDir := ExtractFilePath(ParamStr(0));
  if (ExeDir <> '') and
    TryReadPath(ExeDir + '../src/test/resources/format/' + AName,
      AText) then
    Exit(True);
end;

function TTestLspFormat.JsonEscape(const S: string): string;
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

function TTestLspFormat.ParseBody(const ABody: string): TJSONData;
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

function TTestLspFormat.ReadFrames(const AData: string): TStringList;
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

function TTestLspFormat.FindResponse(AFrames: TStringList; AId: Int64;
  out AResult: TJSONData): Boolean;
var
  I: Int;
  Msg: TJsonRpcMessage;
  Code: Int32;
  MsgErr: string;
begin
  Result := False;
  AResult := nil;
  for I := 0 to AFrames.Count - 1 do
  begin
    if not ParseJsonRpcMessage(AFrames[I], Msg, Code, MsgErr) then
      Continue;
    if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(AId)) then
    begin
      AResult := Msg.Result;
      if Msg.Params <> nil then
        Msg.Params.Free();
      if Msg.ErrorData <> nil then
        Msg.ErrorData.Free();
      Exit(True);
    end;
    if Msg.Params <> nil then
      Msg.Params.Free();
    if Msg.Result <> nil then
      Msg.Result.Free();
    if Msg.ErrorData <> nil then
      Msg.ErrorData.Free();
  end;
end;

procedure TTestLspFormat.SyncHost(AHost: TAnalysisHost; AHandler: TFormatHandler;
  AServer: TLspServer; const AUri: string; var ASnap: TAnalysisSnapshot);
var
  FileId: TFileId;
  Doc: TDocumentRecord;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
begin
  FileId := AServer.Documents.FindByUri(AUri);
  AssertTrue('server holds the open document', FileId > 0);
  Doc := AServer.Documents.GetDocument(FileId);
  AssertNotNull('server document record', Doc);
  { Drive the host with the same full-text change the server applied:
    a saved open document keeps its buffer text, so SyncServerDocument
    would leave the host on the stale revision. }
  Changes[0].HasRange := False;
  Changes[0].NewText := Doc.Text;
  if not AHost.ApplyDocumentChange(AUri, Doc.Version, Changes, peUtf8, Err) then
    AHost.ApplyDocumentOpen(AUri, 'blaise', Doc.Version, Doc.Text);
  if ASnap <> nil then
    ASnap.Free();
  ASnap := AHost.CreateSnapshot();
  AHandler.Snapshot := ASnap;
end;

procedure TTestLspFormat.AssertEditsApply(const ASource: string;
  AEdits: TList<TByteTextEdit>; const AExpected: string);
begin
  AssertNotNull('edits list', AEdits);
  AssertEquals('applying edits yields the expected text', AExpected,
    ApplyByteEdits(ASource, AEdits));
end;

const
  FMT_MESSY_URI = 'file:///format/messy.pas';
  FMT_RUN_URI = 'file:///format/runnable.pas';
  FMT_UNI_URI = 'file:///format/unicode.pas';

function MessySource: string;
begin
  Result :=
    'program Messy;'#10 +
    'uses'#10 +
    '  SysUtils, Classes;'#10 +
    'var'#10 +
    '  X: Int;   '#10 +
    '        Y: string;'#10 +
    'procedure Foo;'#10 +
    'begin'#10 +
    '        Writeln(''hi'');'#10 +
    '  if X > 0 then'#10 +
    'begin'#10 +
    'Y := ''a'' + ''b'';'#10 +
    '   end;'#10 +
    '     end;'#10 +
    'begin'#10 +
    'Foo();'#10 +
    'end.'#10;
end;

function MessyExpected: string;
begin
  Result :=
    'program Messy;'#10 +
    'uses'#10 +
    '  SysUtils, Classes;'#10 +
    'var'#10 +
    '  X: Int;'#10 +
    '  Y: string;'#10 +
    'procedure Foo;'#10 +
    'begin'#10 +
    '  Writeln(''hi'');'#10 +
    '  if X > 0 then'#10 +
    '  begin'#10 +
    '    Y := ''a'' + ''b'';'#10 +
    '  end;'#10 +
    'end;'#10 +
    'begin'#10 +
    '  Foo();'#10 +
    'end.'#10;
end;

function ToCRLF(const S: string): string;
var
  I: Int;
begin
  Result := '';
  for I := 0 to Length(S) - 1 do
  begin
    if OrdAt(S, I) = 10 then
      Result := Result + #13#10
    else
      Result := Result + Copy(S, I, 1);
  end;
end;

procedure TTestLspFormat.AssertNoLoneLF(const AText: string;
  const AWhat: string);
var
  I: Int;
begin
  for I := 0 to Length(AText) - 1 do
  begin
    if OrdAt(AText, I) = 10 then
      AssertTrue(AWhat + ' has no lone LF',
        (I > 0) and (OrdAt(AText, I - 1) = 13));
  end;
end;

procedure TTestLspFormat.TestDocumentFormatExact;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Edits: TList<TByteTextEdit>;
begin
  FileId := OpenHost(FMT_MESSY_URI, MessySource(), Host, Frontend);
  try
    Edits := FormatSnapshot(Host, FileId, MessySource());
    try
      AssertEquals('messy formats to one minimal edit', Int64(1),
        Int64(Edits.Count));
      AssertEditsApply(MessySource(), Edits, MessyExpected());
      AssertTrue('token stream preserved',
        VerifyFormatPreserved(MessySource(), MessyExpected()));
    finally
      Edits.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspFormat.TestTabsHonored;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Opts: TFormatOptions;
  Edits: TList<TByteTextEdit>;
  Applied: string;
begin
  FileId := OpenHost(FMT_MESSY_URI, MessySource(), Host, Frontend);
  try
    Opts := DefaultFormatOptions();
    Opts.TabSize := 4;
    Opts.InsertSpaces := False;
    Snap := Host.CreateSnapshot();
    try
      Edits := FormatDocumentInSnapshot(Snap, FileId, Opts);
      try
        AssertTrue('tab formatting produces edits', Edits.Count > 0);
        Applied := ApplyByteEdits(MessySource(), Edits);
        AssertTrue('level one uses a tab',
          Pos(#9'Writeln', Applied) >= 0);
        AssertTrue('level two uses two tabs',
          Pos(#9#9'Y :=', Applied) >= 0);
        AssertTrue('no leading spaces remain',
          Pos(#10' ', Applied) < 0);
        AssertTrue('token stream preserved',
          VerifyFormatPreserved(MessySource(), Applied));
        AssertTrue('tab output is a fixpoint',
          FormatDocument(Applied, Opts) = Applied);
      finally
        Edits.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspFormat.TestCRLFPreserved;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Opts: TFormatOptions;
  Edits: TList<TByteTextEdit>;
  Src, Applied, Expected: string;
begin
  Src := ToCRLF(MessySource());
  Expected := ToCRLF(MessyExpected());
  FileId := OpenHost(FMT_MESSY_URI, Src, Host, Frontend);
  try
    Opts := DefaultFormatOptions();
    Snap := Host.CreateSnapshot();
    try
      Edits := FormatDocumentInSnapshot(Snap, FileId, Opts);
      try
        Applied := ApplyByteEdits(Src, Edits);
        AssertEquals('crlf formats to the expected bytes', Expected, Applied);
        AssertNoLoneLF(Applied, 'crlf output');
        AssertTrue('token stream preserved',
          VerifyFormatPreserved(Src, Expected));
      finally
        Edits.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

function TextBlockSource: string;
begin
  Result :=
    'program T;'#10 +
    'const'#10 +
    'S = ' + #39#39#39#10 +
    '    keep  me'#10 +
    '      keep'#10 +
    #39#39#39';'#10 +
    'begin'#10 +
    'X := 1;'#10 +
    'end.'#10;
end;

function TextBlockExpected: string;
begin
  Result :=
    'program T;'#10 +
    'const'#10 +
    'S = ' + #39#39#39#10 +
    '    keep  me'#10 +
    '      keep'#10 +
    #39#39#39';'#10 +
    'begin'#10 +
    '  X := 1;'#10 +
    'end.'#10;
end;

procedure TTestLspFormat.TestTextBlockProtected;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Edits: TList<TByteTextEdit>;
  Src, Expected: string;
begin
  Src := TextBlockSource();
  Expected := TextBlockExpected();
  FileId := OpenHost(FMT_RUN_URI, Src, Host, Frontend);
  try
    Edits := FormatSnapshot(Host, FileId, Src);
    try
      AssertEditsApply(Src, Edits, Expected);
      AssertTrue('text block value identical',
        Pos('    keep  me'#10'      keep'#10, ApplyByteEdits(Src, Edits)) >= 0);
      AssertTrue('token stream preserved',
        VerifyFormatPreserved(Src, Expected));
    finally
      Edits.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspFormat.TestSingleLineTextBlockReindents;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Edits: TList<TByteTextEdit>;
  Src, Expected: string;
begin
  Src :=
    'program T;'#10 +
    'begin'#10 +
    'X := ' + #39#39#39 + 'abc' + #39#39#39 + ';'#10 +
    'end.'#10;
  Expected :=
    'program T;'#10 +
    'begin'#10 +
    '  X := ' + #39#39#39 + 'abc' + #39#39#39 + ';'#10 +
    'end.'#10;
  FileId := OpenHost(FMT_RUN_URI, Src, Host, Frontend);
  try
    Edits := FormatSnapshot(Host, FileId, Src);
    try
      AssertEditsApply(Src, Edits, Expected);
      AssertTrue('token stream preserved',
        VerifyFormatPreserved(Src, Expected));
    finally
      Edits.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspFormat.TestDirectiveIndentKept;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Edits: TList<TByteTextEdit>;
  Src, Expected: string;
begin
  Src :=
    'program P;'#10 +
    '  {$IFDEF UNIX}'#10 +
    'uses'#10 +
    'Unix;'#10 +
    '    {$ENDIF}'#10 +
    'begin'#10 +
    'X := 1;'#10 +
    'end.'#10;
  Expected :=
    'program P;'#10 +
    '  {$IFDEF UNIX}'#10 +
    'uses'#10 +
    '  Unix;'#10 +
    '    {$ENDIF}'#10 +
    'begin'#10 +
    '  X := 1;'#10 +
    'end.'#10;
  FileId := OpenHost(FMT_RUN_URI, Src, Host, Frontend);
  try
    Edits := FormatSnapshot(Host, FileId, Src);
    try
      AssertEditsApply(Src, Edits, Expected);
      AssertTrue('directive spelling intact',
        Pos('{$IFDEF UNIX}', ApplyByteEdits(Src, Edits)) >= 0);
      AssertTrue('token stream preserved',
        VerifyFormatPreserved(Src, Expected));
    finally
      Edits.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspFormat.TestAsmProtected;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Edits: TList<TByteTextEdit>;
  Src, Expected: string;
begin
  Src :=
    'program P;'#10 +
    'procedure Q;'#10 +
    'begin'#10 +
    '  asm'#10 +
    'mov eax, 1'#10 +
    '  mov ebx, 2'#10 +
    'end;'#10 +
    'X := 1;'#10 +
    'end;'#10 +
    'begin'#10 +
    'end.'#10;
  Expected :=
    'program P;'#10 +
    'procedure Q;'#10 +
    'begin'#10 +
    '  asm'#10 +
    'mov eax, 1'#10 +
    '  mov ebx, 2'#10 +
    '  end;'#10 +
    '  X := 1;'#10 +
    'end;'#10 +
    'begin'#10 +
    'end.'#10;
  FileId := OpenHost(FMT_RUN_URI, Src, Host, Frontend);
  try
    Edits := FormatSnapshot(Host, FileId, Src);
    try
      AssertEditsApply(Src, Edits, Expected);
      AssertTrue('asm body byte-identical',
        Pos('mov eax, 1'#10'  mov ebx, 2'#10,
          ApplyByteEdits(Src, Edits)) >= 0);
      AssertTrue('token stream preserved',
        VerifyFormatPreserved(Src, Expected));
    finally
      Edits.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspFormat.TestInactiveRegionProtected;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Edits, Second: TList<TByteTextEdit>;
  Src, Applied, InactiveBytes, Err: string;
  Changes: array[0..0] of TTextContentChange;
  Snap: TAnalysisSnapshot;
  Opts: TFormatOptions;
begin
  Src :=
    'program P;'#10 +
    'uses'#10 +
    '  SysUtils;'#10 +
    '{$IFDEF NEVER_DEFINED_XYZ}'#10 +
    'var'#10 +
    '      OddOne: Int;'#10 +
    '{$ENDIF}'#10 +
    'begin'#10 +
    'X := 1;'#10 +
    'end.'#10;
  InactiveBytes := 'var'#10'      OddOne: Int;'#10;
  FileId := OpenHost(FMT_RUN_URI, Src, Host, Frontend);
  try
    Edits := FormatSnapshot(Host, FileId, Src);
    try
      Applied := ApplyByteEdits(Src, Edits);
      AssertTrue('inactive bytes survive byte-for-byte',
        Pos(InactiveBytes, Applied) >= 0);
      AssertTrue('live code still indents',
        Pos('  X := 1;', Applied) >= 0);
      AssertTrue('token stream preserved',
        VerifyFormatPreserved(Src, Applied));
    finally
      Edits.Free();
    end;
    { A second format with the same inactive spans yields zero edits. }
    Changes[0].HasRange := False;
    Changes[0].NewText := Applied;
    AssertTrue('host takes the formatted text',
      Host.ApplyDocumentChange(FMT_RUN_URI, 2, Changes, peUtf8, Err));
    Opts := DefaultFormatOptions();
    Snap := Host.CreateSnapshot();
    try
      Second := FormatDocumentInSnapshot(Snap, FileId, Opts);
      try
        AssertEquals('inactive format is a fixpoint', Int64(0),
          Int64(Second.Count));
      finally
        Second.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspFormat.TestVerifyPreservedNegative;
begin
  AssertTrue('renamed program fails verification',
    not VerifyFormatPreserved('program A;'#10'begin'#10'end.'#10,
      'program B;'#10'begin'#10'end.'#10));
  AssertTrue('changed literal fails verification',
    not VerifyFormatPreserved('X := 1;', 'X := 2;'));
  AssertTrue('identical text passes verification',
    VerifyFormatPreserved('X := 1;', 'X := 1;'));
end;

procedure TTestLspFormat.TestIdempotentSecondFormatZeroEdits;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Edits, Second: TList<TByteTextEdit>;
  Src, Applied, Err: string;
  Changes: array[0..0] of TTextContentChange;
  Snap: TAnalysisSnapshot;
  Opts: TFormatOptions;
begin
  Src := MessySource();
  FileId := OpenHost(FMT_MESSY_URI, Src, Host, Frontend);
  try
    Edits := FormatSnapshot(Host, FileId, Src);
    try
      AssertTrue('first format produces edits', Edits.Count > 0);
      Applied := ApplyByteEdits(Src, Edits);
    finally
      Edits.Free();
    end;
    { A second format of the applied result must produce zero edits,
      both as text and as an edit list. }
    AssertTrue('formatted text is a fixpoint',
      FormatDocument(Applied, DefaultFormatOptions()) = Applied);
    Opts := DefaultFormatOptions();
    Changes[0].HasRange := False;
    Changes[0].NewText := Applied;
    AssertTrue('host takes the formatted text',
      Host.ApplyDocumentChange(FMT_MESSY_URI, 2, Changes, peUtf8, Err));
    Snap := Host.CreateSnapshot();
    try
      Second := FormatDocumentInSnapshot(Snap, FileId, Opts);
      try
        AssertEquals('second format yields zero edits', Int64(0),
          Int64(Second.Count));
      finally
        Second.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

function LineStartOf(const AText: string; ALine: Int): Int;
var
  Idx: TLineIndex;
  Li: TLineInfo;
begin
  Idx := TLineIndex.Create(AText);
  try
    if Idx.GetLine(ALine, Li) then
      Result := Li.StartOffset
    else
      Result := Length(AText);
  finally
    Idx.Free();
  end;
end;

function LineEndOf(const AText: string; ALine: Int): Int;
var
  Idx: TLineIndex;
  Li: TLineInfo;
begin
  Idx := TLineIndex.Create(AText);
  try
    if Idx.GetLine(ALine, Li) then
      Result := Li.ContentEndOffset + Li.LineEndLen
    else
      Result := Length(AText);
  finally
    Idx.Free();
  end;
end;

function LineContentOf(const AText: string; ALine: Int): string;
var
  Idx: TLineIndex;
  Li: TLineInfo;
begin
  Idx := TLineIndex.Create(AText);
  try
    if Idx.GetLine(ALine, Li) then
      Result := Copy(AText, Li.StartOffset,
        (Li.ContentEndOffset + Li.LineEndLen) - Li.StartOffset)
    else
      Result := '';
  finally
    Idx.Free();
  end;
end;

procedure TTestLspFormat.TestRangeNarrowEditClipped;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Opts: TFormatOptions;
  Edits: TList<TByteTextEdit>;
  Src, Applied, Full: string;
  W0, W1, I: Int;
  Span: TByteSpan;
  WinStart, WinEnd: Int;
begin
  Src := MessySource();
  FileId := OpenHost(FMT_MESSY_URI, Src, Host, Frontend);
  try
    Opts := DefaultFormatOptions();
    Snap := Host.CreateSnapshot();
    try
      W0 := 10;
      W1 := 13;
      WinStart := LineStartOf(Src, W0);
      WinEnd := LineEndOf(Src, W1 - 1);
      Span := MakeByteSpan(WinStart + 1, WinEnd - 1);
      Edits := FormatRangeInSnapshot(Snap, FileId, Span, Opts);
      try
        AssertTrue('range format produces edits', Edits.Count > 0);
        for I := 0 to Edits.Count - 1 do
        begin
          AssertTrue('edit stays inside the window',
            (Edits[I].Span.StartOffset >= WinStart) and
            (Edits[I].Span.EndOffset <= WinEnd));
        end;
        Applied := ApplyByteEdits(Src, Edits);
        Full := FormatDocument(Src, Opts);
        for I := 0 to 16 do
        begin
          if (I >= W0) and (I < W1) then
            AssertEquals('window line matches full format', LineContentOf(Full, I),
              LineContentOf(Applied, I))
          else
            AssertEquals('outer line untouched', LineContentOf(Src, I),
              LineContentOf(Applied, I));
        end;
        AssertTrue('range result preserves tokens',
          VerifyFormatPreserved(Src, Applied));
      finally
        Edits.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspFormat.TestRangeRefusalInsideTextBlock;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Opts: TFormatOptions;
  Edits: TList<TByteTextEdit>;
  Src: string;
  P: Int;
  Span: TByteSpan;
begin
  Src := TextBlockSource();
  FileId := OpenHost(FMT_RUN_URI, Src, Host, Frontend);
  try
    Opts := DefaultFormatOptions();
    Snap := Host.CreateSnapshot();
    try
      P := Pos('keep  me', Src);
      AssertTrue('probe anchor found', P >= 0);
      Span := MakeByteSpan(P + 1, P + 6);
      Edits := FormatRangeInSnapshot(Snap, FileId, Span, Opts);
      try
        AssertEquals('range inside a text block is refused', Int64(0),
          Int64(Edits.Count));
      finally
        Edits.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspFormat.TestRangeAlreadyFormattedNoEdits;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Opts: TFormatOptions;
  Edits: TList<TByteTextEdit>;
  Src: string;
  Span: TByteSpan;
begin
  Src := MessyExpected();
  FileId := OpenHost(FMT_MESSY_URI, Src, Host, Frontend);
  try
    Opts := DefaultFormatOptions();
    Snap := Host.CreateSnapshot();
    try
      Span := MakeByteSpan(LineStartOf(Src, 0), LineEndOf(Src, 2));
      Edits := FormatRangeInSnapshot(Snap, FileId, Span, Opts);
      try
        AssertEquals('formatted range yields zero edits', Int64(0),
          Int64(Edits.Count));
      finally
        Edits.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspFormat.TestRangeEmptyRefused;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Opts: TFormatOptions;
  Edits: TList<TByteTextEdit>;
  Src: string;
begin
  Src := MessySource();
  FileId := OpenHost(FMT_MESSY_URI, Src, Host, Frontend);
  try
    Opts := DefaultFormatOptions();
    Snap := Host.CreateSnapshot();
    try
      Edits := FormatRangeInSnapshot(Snap, FileId, MakeByteSpan(5, 5), Opts);
      try
        AssertEquals('empty range is refused', Int64(0), Int64(Edits.Count));
      finally
        Edits.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspFormat.TestOnTypeSemicolon;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Opts: TFormatOptions;
  Edits: TList<TByteTextEdit>;
  Src: string;
  Off: Int;
begin
  Src :=
    'program T;'#10 +
    'begin'#10 +
    '      X := 1;'#10 +
    'end.'#10;
  { Offset just after the statement semicolon: line 2 is six spaces
    deep and must return to level one (two spaces). }
  Off := Pos('1;', Src) + 2;
  FileId := OpenHost(FMT_RUN_URI, Src, Host, Frontend);
  try
    Opts := DefaultFormatOptions();
    Snap := Host.CreateSnapshot();
    try
      Edits := FormatOnTypeInSnapshot(Snap, FileId, Off, ';', Opts);
      try
        AssertEquals('one reindent edit', Int64(1), Int64(Edits.Count));
        AssertEquals('edit starts at line start', Int64(17),
          Int64(Edits[0].Span.StartOffset));
        AssertEquals('edit covers six spaces', Int64(23),
          Int64(Edits[0].Span.EndOffset));
        AssertEquals('edit inserts one level', '  ', Edits[0].NewText);
        AssertTrue('on-type result preserves tokens',
          VerifyFormatPreserved(Src, ApplyByteEdits(Src, Edits)));
      finally
        Edits.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspFormat.TestOnTypeNewline;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Opts: TFormatOptions;
  Edits: TList<TByteTextEdit>;
  Src: string;
begin
  Src := 'program T;'#10 + 'begin'#10;
  FileId := OpenHost(FMT_RUN_URI, Src, Host, Frontend);
  try
    Opts := DefaultFormatOptions();
    Snap := Host.CreateSnapshot();
    try
      Edits := FormatOnTypeInSnapshot(Snap, FileId, Length(Src), #10, Opts);
      try
        AssertEquals('newline inserts one level', Int64(1), Int64(Edits.Count));
        AssertEquals('insert at cursor', Int64(Length(Src)),
          Int64(Edits[0].Span.StartOffset));
        AssertEquals('insert is empty span', Int64(Length(Src)),
          Int64(Edits[0].Span.EndOffset));
        AssertEquals('inserted indent', '  ', Edits[0].NewText);
      finally
        Edits.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspFormat.TestOnTypeWrongTrigger;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Opts: TFormatOptions;
  Edits: TList<TByteTextEdit>;
  Src: string;
  Off: Int;
begin
  Src :=
    'program T;'#10 +
    'begin'#10 +
    '      X := 1;'#10 +
    'end.'#10;
  Off := Pos('1;', Src) + 2;
  FileId := OpenHost(FMT_RUN_URI, Src, Host, Frontend);
  try
    Opts := DefaultFormatOptions();
    Snap := Host.CreateSnapshot();
    try
      Edits := FormatOnTypeInSnapshot(Snap, FileId, Off, 'x', Opts);
      try
        AssertEquals('unsupported trigger refused', Int64(0),
          Int64(Edits.Count));
      finally
        Edits.Free();
      end;
      Edits := FormatOnTypeInSnapshot(Snap, FileId, 3, ';', Opts);
      try
        AssertEquals('offset without the trigger refused', Int64(0),
          Int64(Edits.Count));
      finally
        Edits.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspFormat.TestFixtureMessyExact;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Edits: TList<TByteTextEdit>;
  Src: string;
begin
  AssertTrue('messy fixture loads', TryReadFixture('messy.pas', Src));
  Src := LF(Src);
  FileId := OpenHost(FMT_MESSY_URI, Src, Host, Frontend);
  try
    Edits := FormatSnapshot(Host, FileId, Src);
    try
      AssertEditsApply(Src, Edits, MessyExpected());
      AssertTrue('token stream preserved',
        VerifyFormatPreserved(Src, MessyExpected()));
    finally
      Edits.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspFormat.TestRunnableZeroEdits;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Opts: TFormatOptions;
  Edits: TList<TByteTextEdit>;
  Src: string;
begin
  AssertTrue('runnable fixture loads', TryReadFixture('runnable.pas', Src));
  Src := LF(Src);
  FileId := OpenHost(FMT_RUN_URI, Src, Host, Frontend);
  try
    Opts := DefaultFormatOptions();
    Snap := Host.CreateSnapshot();
    try
      Edits := FormatDocumentInSnapshot(Snap, FileId, Opts);
      try
        AssertEquals('canonical sample yields zero edits', Int64(0),
          Int64(Edits.Count));
      finally
        Edits.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspFormat.TestOptionsFromJson;
var
  Opts: TFormatOptions;
  Node: TJSONData;
begin
  Opts := FormatOptionsFromJson(nil);
  AssertEquals('default tab size', Int64(2), Int64(Opts.TabSize));
  AssertTrue('default spaces', Opts.InsertSpaces);

  Node := ParseBody('{"tabSize":4,"insertSpaces":false,' +
    '"trimTrailingWhitespace":false,"insertFinalNewline":false,' +
    '"trimFinalNewlines":false}');
  try
    Opts := FormatOptionsFromJson(Node);
    AssertEquals('tab size parsed', Int64(4), Int64(Opts.TabSize));
    AssertTrue('spaces parsed', not Opts.InsertSpaces);
    AssertTrue('trim parsed', not Opts.TrimTrailingWhitespace);
    AssertTrue('final newline parsed', not Opts.InsertFinalNewline);
    AssertTrue('final newlines parsed', not Opts.TrimFinalNewlines);
  finally
    Node.Free();
  end;

  Node := ParseBody('{"tabSize":"wide","insertSpaces":7}');
  try
    Opts := FormatOptionsFromJson(Node);
    AssertEquals('mistyped tab size keeps default', Int64(2),
      Int64(Opts.TabSize));
    AssertTrue('mistyped spaces keeps default', Opts.InsertSpaces);
  finally
    Node.Free();
  end;
end;

procedure TTestLspFormat.TestUnknownFileYieldsEmpty;
var
  Host: TAnalysisHost;
  Frontend: TFormatTestFrontend;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Opts: TFormatOptions;
  Edits: TList<TByteTextEdit>;
begin
  FileId := OpenHost(FMT_MESSY_URI, MessySource(), Host, Frontend);
  try
    Opts := DefaultFormatOptions();
    Snap := Host.CreateSnapshot();
    try
      Edits := FormatDocumentInSnapshot(Snap, FileId + 9999, Opts);
      try
        AssertEquals('unknown document is empty', Int64(0),
          Int64(Edits.Count));
      finally
        Edits.Free();
      end;
      Edits := FormatRangeInSnapshot(Snap, FileId + 9999,
        MakeByteSpan(0, 5), Opts);
      try
        AssertEquals('unknown range is empty', Int64(0),
          Int64(Edits.Count));
      finally
        Edits.Free();
      end;
      Edits := FormatOnTypeInSnapshot(Snap, FileId + 9999, 3, ';', Opts);
      try
        AssertEquals('unknown on-type is empty', Int64(0),
          Int64(Edits.Count));
      finally
        Edits.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

function TTestLspFormat.EditsFromJson(AResult: TJSONData; AIndex: TLineIndex;
  AEnc: TPositionEncoding): TList<TByteTextEdit>;
var
  I: Int;
  Item, RangeNode, StartNode, EndNode, Node: TJSONData;
  R: TLspRange;
  Span: TByteSpan;
  Edit: TByteTextEdit;
begin
  Result := TList<TByteTextEdit>.Create();
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  for I := 0 to TJSONArray(AResult).Count - 1 do
  begin
    Item := TJSONArray(AResult)[I];
    R := MakeLspRange(MakeLspPosition(0, 0), MakeLspPosition(0, 0));
    RangeNode := Item.FindPath('range');
    if (RangeNode <> nil) and (RangeNode.JSONType = jtObject) then
    begin
      StartNode := RangeNode.FindPath('start');
      if (StartNode <> nil) and (StartNode.JSONType = jtObject) then
      begin
        Node := StartNode.FindPath('line');
        if (Node <> nil) and (Node.JSONType = jtNumber) then
          R.StartPos.Line := Int(Node.AsInt64);
        Node := StartNode.FindPath('character');
        if (Node <> nil) and (Node.JSONType = jtNumber) then
          R.StartPos.Character := Int(Node.AsInt64);
      end;
      EndNode := RangeNode.FindPath('end');
      if (EndNode <> nil) and (EndNode.JSONType = jtObject) then
      begin
        Node := EndNode.FindPath('line');
        if (Node <> nil) and (Node.JSONType = jtNumber) then
          R.EndPos.Line := Int(Node.AsInt64);
        Node := EndNode.FindPath('character');
        if (Node <> nil) and (Node.JSONType = jtNumber) then
          R.EndPos.Character := Int(Node.AsInt64);
      end;
    end;
    if not AIndex.RangeToByteSpan(R, AEnc, Span) then
      Continue;
    Edit.FileId := 0;
    Edit.Span := Span;
    Node := Item.FindPath('newText');
    if (Node <> nil) and (Node.JSONType = jtString) then
      Edit.NewText := Node.AsString
    else
      Edit.NewText := '';
    Result.Add(Edit);
  end;
end;

procedure TTestLspFormat.TestTranscriptSupportedClient;
var
  Frontend: TFormatTestFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  Server: TLspServer;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Handler: TFormatHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  ResJson: TJSONData;
  Item: TJSONData;
  Edits: TList<TByteTextEdit>;
  Opts: TFormatOptions;
  Src, Oracle, Applied, Escaped: string;
  FileId: TFileId;
  Doc: TDocumentRecord;
  Ok: Boolean;
begin
  Src := MessySource();
  Frontend := TFormatTestFrontend.Create();
  Host := TAnalysisHost.Create(Frontend);
  Snap := nil;
  InStream := TMemoryInputStream.Create('');
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := TFormatHandler.Create(Server);
      HandlerIntf := Handler;
      try
        Server.Handler := HandlerIntf;
        AssertTrue('initialize utf-8',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":1,"method":"initialize",' +
            '"params":{"rootUri":"file:///format","capabilities":{' +
            '"general":{"positionEncodings":["utf-8"]}}}}'));
        AssertTrue('server negotiated utf-8',
          Server.ClientCaps.PositionEncoding = peUtf8);
        AssertTrue('initialized',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"initialized","params":{}}'));
        Escaped := JsonEscape(Src);
        AssertTrue('didOpen messy',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
            '"textDocument":{"uri":"' + FMT_MESSY_URI + '","languageId":' +
            '"blaise","version":1,"text":"' + Escaped + '"}}}'));
        SyncHost(Host, Handler, Server, FMT_MESSY_URI, Snap);

        Frames := ReadFrames(OutStream.ToString());
        try
          Ok := FindResponse(Frames, 1, ResJson);
          AssertTrue('initialize answered', Ok);
          try
            AssertTrue('formatting advertised',
              ResJson.FindPath('capabilities.documentFormattingProvider')
                .AsBoolean);
            AssertTrue('range formatting advertised',
              ResJson.FindPath(
                'capabilities.documentRangeFormattingProvider').AsBoolean);
            AssertEquals('on-type trigger',
              ';', ResJson.FindPath(
                'capabilities.documentOnTypeFormattingProvider.' +
                'firstTriggerCharacter').AsString);
          finally
            ResJson.Free();
          end;
        finally
          Frames.Free();
        end;

        AssertTrue('formatting with tabs',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":2,"method":"textDocument/formatting",' +
            '"params":{"textDocument":{"uri":"' + FMT_MESSY_URI + '"},' +
            '"options":{"tabSize":4,"insertSpaces":false}}}'));
        Frames := ReadFrames(OutStream.ToString());
        try
          AssertTrue('formatting answered', FindResponse(Frames, 2, ResJson));
          try
            AssertTrue('one edit', TJSONArray(ResJson).Count = 1);
            Item := TJSONArray(ResJson)[0];
            AssertEquals('edit starts at line 2', Int64(2),
              Item.FindPath('range.start.line').AsInt64);
            AssertEquals('edit starts at character 0', Int64(0),
              Item.FindPath('range.start.character').AsInt64);
            AssertTrue('tab indentation honored',
              Pos(#9, Item.FindPath('newText').AsString) >= 0);
            FileId := Server.Documents.FindByUri(FMT_MESSY_URI);
            Doc := Server.Documents.GetDocument(FileId);
            Edits := EditsFromJson(ResJson, Doc.LineIndex, peUtf8);
            try
              Applied := ApplyByteEdits(Src, Edits);
              Opts := DefaultFormatOptions();
              Opts.TabSize := 4;
              Opts.InsertSpaces := False;
              Oracle := FormatDocument(Src, Opts);
              AssertEquals('wire edits match the engine oracle', Oracle,
                Applied);
            finally
              Edits.Free();
            end;
          finally
            ResJson.Free();
          end;
        finally
          Frames.Free();
        end;

        { On-type after a semicolon reindents with the client options.
          Line 15 of the messy document is `Foo;` at column zero. }
        AssertTrue('on-type semicolon',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":3,' +
            '"method":"textDocument/onTypeFormatting","params":{' +
            '"textDocument":{"uri":"' + FMT_MESSY_URI + '"},' +
            '"position":{"line":15,"character":6},"ch":";",' +
            '"options":{"tabSize":4,"insertSpaces":false}}}'));
        Frames := ReadFrames(OutStream.ToString());
        try
          AssertTrue('on-type answered', FindResponse(Frames, 3, ResJson));
          try
            AssertEquals('one on-type edit', Int64(1),
              Int64(TJSONArray(ResJson).Count));
            Item := TJSONArray(ResJson)[0];
            AssertEquals('on-type inserts a tab', #9,
              Item.FindPath('newText').AsString);
            AssertEquals('on-type edit is an insert at line 15', Int64(15),
              Item.FindPath('range.start.line').AsInt64);
            AssertEquals('on-type insert is empty', Int64(0),
              Item.FindPath('range.start.character').AsInt64);
            AssertEquals('on-type insert end matches', Int64(0),
              Item.FindPath('range.end.character').AsInt64);
          finally
            ResJson.Free();
          end;
        finally
          Frames.Free();
        end;

        { The client applies the edits: a second format is empty. }
        Escaped := JsonEscape(Oracle);
        AssertTrue('didChange to formatted',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didChange","params":{' +
            '"textDocument":{"uri":"' + FMT_MESSY_URI + '","version":2},' +
            '"contentChanges":[{"text":"' + Escaped + '"}]}}'));
        SyncHost(Host, Handler, Server, FMT_MESSY_URI, Snap);
        AssertTrue('second formatting',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":4,"method":"textDocument/formatting",' +
            '"params":{"textDocument":{"uri":"' + FMT_MESSY_URI + '"},' +
            '"options":{"tabSize":4,"insertSpaces":false}}}'));
        Frames := ReadFrames(OutStream.ToString());
        try
          AssertTrue('second format answered',
            FindResponse(Frames, 4, ResJson));
          try
            AssertEquals('second format is empty', Int64(0),
              Int64(TJSONArray(ResJson).Count));
          finally
            ResJson.Free();
          end;
        finally
          Frames.Free();
        end;

        AssertTrue('shutdown',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":9,"method":"shutdown","params":{}}'));
        Server.ProcessSingleMessage(
          '{"jsonrpc":"2.0","method":"exit","params":{}}');
      finally
        HandlerIntf := nil;
        Handler.Free();
      end;
    finally
      Server.Free();
    end;
  finally
    OutStream.Free();
    InStream.Free();
    if Snap <> nil then
      Snap.Free();
    Host.Free();
    Frontend.Free();
  end;
end;

function UnicodeSource: string;
begin
  Result :=
    'program Uni;'#10 +
    'begin'#10 +
    '        // héllo wörld'#10 +
    '  X := 1;'#10 +
    'end.'#10;
end;

procedure TTestLspFormat.TestTranscriptReducedClient;
var
  Frontend: TFormatTestFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  Server: TLspServer;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Handler: TFormatHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  ResJson: TJSONData;
  Item: TJSONData;
  RangeText: string;
  Src, Escaped: string;
begin
  Src := UnicodeSource();
  Frontend := TFormatTestFrontend.Create();
  Host := TAnalysisHost.Create(Frontend);
  Snap := nil;
  InStream := TMemoryInputStream.Create('');
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := TFormatHandler.Create(Server);
      HandlerIntf := Handler;
      try
        Server.Handler := HandlerIntf;
        { Reduced client: no position encodings (utf-16 default) and no
          formatting options (engine defaults apply). }
        AssertTrue('initialize reduced',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":1,"method":"initialize",' +
            '"params":{"rootUri":"file:///format","capabilities":{}}}'));
        AssertTrue('server defaults to utf-16',
          Server.ClientCaps.PositionEncoding = peUtf16);
        AssertTrue('initialized',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"initialized","params":{}}'));
        Escaped := JsonEscape(Src);
        AssertTrue('didOpen unicode',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
            '"textDocument":{"uri":"' + FMT_UNI_URI + '","languageId":' +
            '"blaise","version":1,"text":"' + Escaped + '"}}}'));
        SyncHost(Host, Handler, Server, FMT_UNI_URI, Snap);

        AssertTrue('formatting defaults',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":2,"method":"textDocument/formatting",' +
            '"params":{"textDocument":{"uri":"' + FMT_UNI_URI + '"}}}'));
        Frames := ReadFrames(OutStream.ToString());
        try
          AssertTrue('formatting answered', FindResponse(Frames, 2, ResJson));
          try
            AssertEquals('one edit', Int64(1),
              Int64(TJSONArray(ResJson).Count));
            Item := TJSONArray(ResJson)[0];
            AssertEquals('edit on the comment line', Int64(2),
              Item.FindPath('range.start.line').AsInt64);
            AssertEquals('edit ends on the next line', Int64(3),
              Item.FindPath('range.end.line').AsInt64);
            AssertEquals('spaces by default', '  // héllo wörld'#10,
              Item.FindPath('newText').AsString);
            RangeText := Item.FindPath('newText').AsString;
          finally
            ResJson.Free();
          end;
        finally
          Frames.Free();
        end;

        { The same byte span addressed in utf-16 units: line 2 holds
          24 bytes but 22 utf-16 units. }
        AssertTrue('range formatting utf-16',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":3,"method":"textDocument/rangeFormatting",' +
            '"params":{"textDocument":{"uri":"' + FMT_UNI_URI + '"},' +
            '"range":{"start":{"line":2,"character":0},' +
            '"end":{"line":2,"character":22}},"options":{}}}'));
        Frames := ReadFrames(OutStream.ToString());
        try
          AssertTrue('range answered', FindResponse(Frames, 3, ResJson));
          try
            AssertEquals('one range edit', Int64(1),
              Int64(TJSONArray(ResJson).Count));
            AssertEquals('same new text as document format', RangeText,
              TJSONArray(ResJson)[0].FindPath('newText').AsString);
          finally
            ResJson.Free();
          end;
        finally
          Frames.Free();
        end;

        { The indented `X := 1;` line needs no work: empty array. }
        AssertTrue('on-type on indented line',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":4,' +
            '"method":"textDocument/onTypeFormatting","params":{' +
            '"textDocument":{"uri":"' + FMT_UNI_URI + '"},' +
            '"position":{"line":3,"character":8},"ch":";"}}'));
        Frames := ReadFrames(OutStream.ToString());
        try
          AssertTrue('on-type answered', FindResponse(Frames, 4, ResJson));
          try
            AssertEquals('no on-type edits', Int64(0),
              Int64(TJSONArray(ResJson).Count));
          finally
            ResJson.Free();
          end;
        finally
          Frames.Free();
        end;

        AssertTrue('shutdown',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":9,"method":"shutdown","params":{}}'));
        Server.ProcessSingleMessage(
          '{"jsonrpc":"2.0","method":"exit","params":{}}');
      finally
        HandlerIntf := nil;
        Handler.Free();
      end;
    finally
      Server.Free();
    end;
  finally
    OutStream.Free();
    InStream.Free();
    if Snap <> nil then
      Snap.Free();
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspFormat.TestTranscriptEncodingNegotiation;
var
  Frontend: TFormatTestFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  Server: TLspServer;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Handler: TFormatHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  ResJson: TJSONData;
  Src, Escaped: string;
begin
  { Supported client: utf-8 positions. The same byte span as the
    reduced client takes character 24 here instead of 22, and the
    negotiated encoding flows into the request conversion. }
  Src := UnicodeSource();
  Frontend := TFormatTestFrontend.Create();
  Host := TAnalysisHost.Create(Frontend);
  Snap := nil;
  InStream := TMemoryInputStream.Create('');
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := TFormatHandler.Create(Server);
      HandlerIntf := Handler;
      try
        Server.Handler := HandlerIntf;
        AssertTrue('initialize utf-8',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":1,"method":"initialize",' +
            '"params":{"rootUri":"file:///format","capabilities":{' +
            '"general":{"positionEncodings":["utf-8"]}}}}'));
        AssertTrue('server negotiated utf-8',
          Server.ClientCaps.PositionEncoding = peUtf8);
        AssertTrue('initialized',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"initialized","params":{}}'));
        Escaped := JsonEscape(Src);
        AssertTrue('didOpen unicode',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{' +
            '"textDocument":{"uri":"' + FMT_UNI_URI + '","languageId":' +
            '"blaise","version":1,"text":"' + Escaped + '"}}}'));
        SyncHost(Host, Handler, Server, FMT_UNI_URI, Snap);

        AssertTrue('range formatting utf-8',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":2,"method":"textDocument/rangeFormatting",' +
            '"params":{"textDocument":{"uri":"' + FMT_UNI_URI + '"},' +
            '"range":{"start":{"line":2,"character":0},' +
            '"end":{"line":2,"character":24}}}}'));
        Frames := ReadFrames(OutStream.ToString());
        try
          AssertTrue('range answered', FindResponse(Frames, 2, ResJson));
          try
            AssertEquals('one range edit', Int64(1),
              Int64(TJSONArray(ResJson).Count));
            AssertEquals('byte-span new text matches utf-16',
              '  // héllo wörld'#10,
              TJSONArray(ResJson)[0].FindPath('newText').AsString);
          finally
            ResJson.Free();
          end;
        finally
          Frames.Free();
        end;

        AssertTrue('shutdown',
          Server.ProcessSingleMessage(
            '{"jsonrpc":"2.0","id":9,"method":"shutdown","params":{}}'));
        Server.ProcessSingleMessage(
          '{"jsonrpc":"2.0","method":"exit","params":{}}');
      finally
        HandlerIntf := nil;
        Handler.Free();
      end;
    finally
      Server.Free();
    end;
  finally
    OutStream.Free();
    InStream.Free();
    if Snap <> nil then
      Snap.Free();
    Host.Free();
    Frontend.Free();
  end;
end;

initialization
  RegisterTest(TTestLspFormat);

end.
