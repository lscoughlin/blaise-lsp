{
  blaise-lsp - Rename provider (card F11).

  Direct snapshot queries and stdio transcripts. A unit DemoLib declares
  Greet (interface heading plus implementation body) and Total; the main
  and test roots call Greet with mixed-case spellings while an unrelated
  procedure shadows Greet as a local. The suite asserts the cross-file
  rename, a case-only rename, grammar validation, and every refusal:
  changed overload, collision, capture, missing coverage, ambiguous,
  generated, externally owned and unit-without-resource-operation edits.
  The resource files under src/test/resources/rename mirror the inline
  texts below.
}
unit Lsp.Test.Rename;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Server, Lsp.Project,
  Lsp.Facts, Lsp.Analysis, Lsp.Ide.Rename;

const
  REN_LIB_TEXT =
    'unit DemoLib;'#10 +
    'interface'#10 +
    'procedure Greet(Name: Int);'#10 +
    'var'#10 +
    '  Total: Int;'#10 +
    'implementation'#10 +
    'procedure Greet(Name: Int);'#10 +
    'begin'#10 +
    '  Total := Name;'#10 +
    'end;'#10 +
    'end.'#10;

  REN_APP_TEXT =
    'program AppMain;'#10 +
    'uses DemoLib;'#10 +
    'var'#10 +
    '  Count: Int;'#10 +
    'procedure Helper;'#10 +
    'var'#10 +
    '  Greet: Int;'#10 +
    'begin'#10 +
    '  Greet := 1;'#10 +
    'end;'#10 +
    'begin'#10 +
    '  Greet(1);'#10 +
    '  GREET(2);'#10 +
    '  greet(3);'#10 +
    '  Total := Total + 1;'#10 +
    'end.'#10;

  REN_TEST_TEXT =
    'program AppTest;'#10 +
    'uses DemoLib;'#10 +
    'begin'#10 +
    '  Greet(0);'#10 +
    '  Total := 0;'#10 +
    'end.'#10;

  REN_SHADOW_TEXT =
    'unit ShadowU;'#10 +
    'interface'#10 +
    'procedure Welcome;'#10 +
    'implementation'#10 +
    'procedure Welcome;'#10 +
    'begin'#10 +
    'end;'#10 +
    'end.'#10;

  REN_GEN_TEXT =
    'unit GenU;'#10 +
    'interface'#10 +
    'procedure Solo;'#10 +
    'implementation'#10 +
    'procedure Solo;'#10 +
    'begin'#10 +
    'end;'#10 +
    'end.'#10;

  REN_OVERLIB_TEXT =
    'unit OverLib;'#10 +
    'interface'#10 +
    'procedure Format(Value: Int); overload;'#10 +
    'procedure Format(Value: Int; Width: Int); overload;'#10 +
    'implementation'#10 +
    'end.'#10;

  REN_OVERAPP_TEXT =
    'program OverApp;'#10 +
    'uses OverLib;'#10 +
    'begin'#10 +
    '  Format(1);'#10 +
    '  Format(1, 2);'#10 +
    'end.'#10;

  REN_TRAP_UNRES_TEXT =
    'program TrapU;'#10 +
    'uses DemoLib;'#10 +
    'begin'#10 +
    '  Greet;'#10 +
    'end.'#10;

  REN_TRAP_AMBIG_TEXT =
    'program TrapA;'#10 +
    'uses DemoLib;'#10 +
    'begin'#10 +
    '  Greet;'#10 +
    'end.'#10;

  REN_TRAP_NEW_TEXT =
    'program TrapN;'#10 +
    'uses DemoLib;'#10 +
    'begin'#10 +
    '  Zebra := 1;'#10 +
    'end.'#10;

  REN_LIB_URI = 'file:///demolib.pas';
  REN_APP_URI = 'file:///appmain.pas';
  REN_TEST_URI = 'file:///apptest.pas';
  REN_SHADOW_URI = 'file:///shadow.pas';
  REN_GEN_URI = 'file:///gen.pas';
  REN_OVERLIB_URI = 'file:///overlib.pas';
  REN_OVERAPP_URI = 'file:///overapp.pas';
  REN_TRAP_UNRES_URI = 'file:///trap_unres.pas';
  REN_TRAP_AMBIG_URI = 'file:///trap_ambig.pas';
  REN_TRAP_NEW_URI = 'file:///trap_new.pas';

type
  { Scripted frontend deriving fixed fact shapes from the open buffer text.
    Spans are computed from the same texts the tests query, so every offset
    is exact. Interface and implementation headings of one routine share a
    link pair; overloads share a spelling with distinct keys; the shadowing
    local owns its own key. Real name resolution stays the compiler
    frontend's job. }
  TRenameScriptFrontend = class(TObject, IAnalysisFrontend)
  public
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
  end;

  TTestLspRename = class(TTestCase)
  private
    function OpenStandardHost(out Host: TAnalysisHost; out LibId, AppId, TestId,
      ShadowId, GenId, OverLibId, OverAppId: TFileId): TRenameScriptFrontend;
    function OpenHostWithTrap(const ATrapUri, ATrapText: string; out Host: TAnalysisHost;
      out LibId, AppId, TestId, TrapId: TFileId): TRenameScriptFrontend;
    function RenOffset(const AText, ASub: string; ANth: Int): Int;
    function HasEdit(AList: TList<TRenameEdit>; AFileId: TFileId; AStart: Int): Boolean;
    function CountFileEdits(AList: TList<TRenameEdit>; AFileId: TFileId): Int;
    function EditTextAt(AList: TList<TRenameEdit>; AFileId: TFileId; AStart: Int): string;
    function EditsDisjoint(AList: TList<TRenameEdit>): Boolean;
    function JsonEscape(const S: string): string;
    function FrameMsg(const ABody: string): string;
    function ReadAllFrames(const AData: string): TStringList;
    function CollectEditUris(AResult: TJSONData): TStringList;
    function CountAllEdits(AResult: TJSONData): Int;
    function AllEditsSay(AResult: TJSONData; const ANewText: string): Boolean;
    function DocChangeVersion(AResult: TJSONData; const AUri: string): Int64;
    procedure LineCharOfOffset(const AText: string; AOffset: Int; out ALine, AChar: Int);
    function BuildPrepareParams(const AUri: string; ALine, AChar: Int): TJSONObject;
    function BuildRenameParams(const AUri: string; ALine, AChar: Int;
      const ANewName: string): TJSONObject;
  published
    procedure TestRenameAcrossInterfaceBodyMixedCase;
    procedure TestCaseOnlyRename;
    procedure TestPrepareReturnsRangeAndPlaceholder;
    procedure TestPrepareNullOnNothingRenameable;
    procedure TestInvalidIdentifierRefused;
    procedure TestKeywordRefused;
    procedure TestOverloadChangeRefused;
    procedure TestCollisionRefused;
    procedure TestCaptureRefused;
    procedure TestMissingCoverageRefused;
    procedure TestAmbiguousRefused;
    procedure TestGeneratedRefused;
    procedure TestUnitRenameNeedsResourceOp;
    procedure TestUnitRenameWithResourceOp;
    procedure TestHandlerRenameDirect;
    procedure TestTranscriptSupportedClient;
    procedure TestTranscriptReducedClient;
  end;

implementation

{ 0-based manual scan: Nth 1-based occurrence of N in H, or -1. Avoids any
  reliance on Pos return conventions. }
function ScanFind(const H, N: string; ANth: Int): Int;
var
  I, J, Seen: Int;
  Match: Boolean;
begin
  Result := -1;
  if (Length(N) = 0) or (ANth <= 0) then
    Exit;
  Seen := 0;
  I := 0;
  while I + Length(N) <= Length(H) do
  begin
    Match := True;
    for J := 0 to Length(N) - 1 do
    begin
      if Copy(H, I + J, 1) <> Copy(N, J, 1) then
      begin
        Match := False;
        Break;
      end;
    end;
    if Match then
    begin
      Seen := Seen + 1;
      if Seen = ANth then
        Exit(I);
      I := I + Length(N);
    end
    else
      I := I + 1;
  end;
end;

function ScanContains(const H, N: string): Boolean;
begin
  Result := ScanFind(H, N, 1) >= 0;
end;

function EndsWithStr(const P, Suffix: string): Boolean;
begin
  if Length(P) < Length(Suffix) then
    Exit(False);
  Result := Copy(P, Length(P) - Length(Suffix), Length(Suffix)) = Suffix;
end;

function MakeRenSpan(const AText, ASub: string; ANth: Int): TByteSpan;
var
  P: Int;
begin
  P := ScanFind(AText, ASub, ANth);
  Result := MakeByteSpan(P, P + Length(ASub));
end;

procedure AddRenDecl(AFacts: TFileSemanticFacts; const AKey, AName: string;
  AKind: TSemanticDeclKind; const ASpan: TByteSpan; AIntf: Boolean;
  const AIntfKey, AImplKey: string; AArtifact: Boolean = False);
var
  D: TSemanticDecl;
begin
  D.DeclKey := AKey;
  D.FileId := AFacts.FileId;
  D.UnitName := AFacts.UnitName;
  D.OwnerName := '';
  D.Name := AName;
  D.Signature := '';
  D.TypeName := '';
  D.DocComment := '';
  D.GenericOriginUnit := '';
  D.GenericOriginKey := '';
  D.Kind := AKind;
  D.Visibility := svPublic;
  D.IsInterfaceSection := AIntf;
  D.IsStatic := False;
  D.IsVirtual := False;
  D.IsOverride := False;
  D.IsExternal := False;
  D.IsFromArtifactOnly := AArtifact;
  D.Span := ASpan;
  D.NameSpan := ASpan;
  D.Line := 1;
  D.Col := 1;
  D.ImplDeclKey := AImplKey;
  D.IntfDeclKey := AIntfKey;
  AFacts.Decls.Add(D);
end;

procedure AddRenRef(AFacts: TFileSemanticFacts; const AName, ATarget: string;
  AKind: TSemanticRefKind; const ASpan: TByteSpan);
var
  R: TSemanticRef;
begin
  R.FileId := AFacts.FileId;
  R.UnitName := AFacts.UnitName;
  R.Name := AName;
  R.TargetDeclKey := ATarget;
  R.TargetUnit := '';
  R.TargetQualified := '';
  R.ExprTypeName := '';
  R.ChosenOverloadKey := '';
  R.Kind := AKind;
  R.Span := ASpan;
  R.Line := 1;
  R.Col := 1;
  R.IsVirtualCall := False;
  AFacts.Refs.Add(R);
end;

{ TRenameScriptFrontend }

function TRenameScriptFrontend.ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
  ATextRev: Int64; ADefines: TStringList;
  const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
begin
  Result := TFileSyntaxFacts.Create(AFileId, AFilePath, ATextRev);
  Result.ModuleName := 'RenameProbe';
end;

function TRenameScriptFrontend.AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
  AContext: TCompilationContext;
  const AOverlays: TDictionary<string, string>;
  ARev: Int64): TFileSemanticFacts;
var
  CtxId: string;
begin
  if AContext <> nil then
    CtxId := AContext.ContextId
  else
    CtxId := 'default';
  if EndsWithStr(AFilePath, 'demolib.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'DemoLib', CtxId, ARev);
    Result.InterfaceFingerprint := 'ren-lib-1';
    AddRenDecl(Result, 'DemoLib', 'DemoLib', sdkUnit,
      MakeRenSpan(ASource, 'DemoLib', 1), True, '', '', False);
    AddRenDecl(Result, 'DemoLib.Greet', 'Greet', sdkProcedure,
      MakeRenSpan(ASource, 'Greet', 1), True, '', 'DemoLib.Greet.impl', False);
    AddRenDecl(Result, 'DemoLib.Total', 'Total', sdkGlobalVar,
      MakeRenSpan(ASource, 'Total', 1), True, '', '', False);
    AddRenDecl(Result, 'DemoLib.Greet.impl', 'Greet', sdkProcedure,
      MakeRenSpan(ASource, 'Greet', 2), False, 'DemoLib.Greet', '', False);
    AddRenRef(Result, 'Total', 'DemoLib.Total', srkWrite,
      MakeRenSpan(ASource, 'Total', 2));
  end
  else if EndsWithStr(AFilePath, 'appmain.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'AppMain', CtxId, ARev);
    Result.InterfaceFingerprint := 'ren-app-1';
    AddRenDecl(Result, 'AppMain', 'AppMain', sdkProgram,
      MakeRenSpan(ASource, 'AppMain', 1), True, '', '', False);
    AddRenDecl(Result, 'AppMain.Count', 'Count', sdkGlobalVar,
      MakeRenSpan(ASource, 'Count', 1), True, '', '', False);
    AddRenDecl(Result, 'AppMain.Helper', 'Helper', sdkProcedure,
      MakeRenSpan(ASource, 'Helper', 1), True, '', '', False);
    AddRenDecl(Result, 'AppMain.Helper.Greet', 'Greet', sdkLocalVar,
      MakeRenSpan(ASource, 'Greet', 1), False, '', '', False);
    AddRenRef(Result, 'DemoLib', 'DemoLib', srkUnitRef,
      MakeRenSpan(ASource, 'DemoLib', 1));
    AddRenRef(Result, 'Greet', 'AppMain.Helper.Greet', srkWrite,
      MakeRenSpan(ASource, 'Greet', 2));
    AddRenRef(Result, 'Greet', 'DemoLib.Greet', srkCall,
      MakeRenSpan(ASource, 'Greet', 3));
    AddRenRef(Result, 'GREET', 'DemoLib.Greet', srkCall,
      MakeRenSpan(ASource, 'GREET', 1));
    AddRenRef(Result, 'greet', 'DemoLib.Greet', srkCall,
      MakeRenSpan(ASource, 'greet', 1));
    AddRenRef(Result, 'Total', 'DemoLib.Total', srkWrite,
      MakeRenSpan(ASource, 'Total', 1));
    AddRenRef(Result, 'Total', 'DemoLib.Total', srkRead,
      MakeRenSpan(ASource, 'Total', 2));
  end
  else if EndsWithStr(AFilePath, 'apptest.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'AppTest', CtxId, ARev);
    Result.InterfaceFingerprint := 'ren-test-1';
    AddRenDecl(Result, 'AppTest', 'AppTest', sdkProgram,
      MakeRenSpan(ASource, 'AppTest', 1), True, '', '', False);
    AddRenRef(Result, 'DemoLib', 'DemoLib', srkUnitRef,
      MakeRenSpan(ASource, 'DemoLib', 1));
    AddRenRef(Result, 'Greet', 'DemoLib.Greet', srkCall,
      MakeRenSpan(ASource, 'Greet', 1));
    AddRenRef(Result, 'Total', 'DemoLib.Total', srkWrite,
      MakeRenSpan(ASource, 'Total', 1));
  end
  else if EndsWithStr(AFilePath, 'shadow.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'ShadowU', CtxId, ARev);
    Result.InterfaceFingerprint := 'ren-shadow-1';
    AddRenDecl(Result, 'ShadowU', 'ShadowU', sdkUnit,
      MakeRenSpan(ASource, 'ShadowU', 1), True, '', '', False);
    AddRenDecl(Result, 'ShadowU.Welcome', 'Welcome', sdkProcedure,
      MakeRenSpan(ASource, 'Welcome', 1), True, '', 'ShadowU.Welcome.impl', False);
    AddRenDecl(Result, 'ShadowU.Welcome.impl', 'Welcome', sdkProcedure,
      MakeRenSpan(ASource, 'Welcome', 2), False, 'ShadowU.Welcome', '', False);
  end
  else if EndsWithStr(AFilePath, 'gen.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'GenU', CtxId, ARev);
    Result.InterfaceFingerprint := 'ren-gen-1';
    Result.IsFromArtifactOnly := True;
    AddRenDecl(Result, 'GenU', 'GenU', sdkUnit,
      MakeRenSpan(ASource, 'GenU', 1), True, '', '', True);
    AddRenDecl(Result, 'GenU.Solo', 'Solo', sdkProcedure,
      MakeRenSpan(ASource, 'Solo', 1), True, '', 'GenU.Solo.impl', True);
    AddRenDecl(Result, 'GenU.Solo.impl', 'Solo', sdkProcedure,
      MakeRenSpan(ASource, 'Solo', 2), False, 'GenU.Solo', '', True);
  end
  else if EndsWithStr(AFilePath, 'overlib.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'OverLib', CtxId, ARev);
    Result.InterfaceFingerprint := 'ren-overlib-1';
    AddRenDecl(Result, 'OverLib', 'OverLib', sdkUnit,
      MakeRenSpan(ASource, 'OverLib', 1), True, '', '', False);
    AddRenDecl(Result, 'OverLib.Format$1', 'Format', sdkProcedure,
      MakeRenSpan(ASource, 'Format', 1), True, '', '', False);
    AddRenDecl(Result, 'OverLib.Format$2', 'Format', sdkProcedure,
      MakeRenSpan(ASource, 'Format', 2), True, '', '', False);
  end
  else if EndsWithStr(AFilePath, 'overapp.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'OverApp', CtxId, ARev);
    Result.InterfaceFingerprint := 'ren-overapp-1';
    AddRenDecl(Result, 'OverApp', 'OverApp', sdkProgram,
      MakeRenSpan(ASource, 'OverApp', 1), True, '', '', False);
    AddRenRef(Result, 'OverLib', 'OverLib', srkUnitRef,
      MakeRenSpan(ASource, 'OverLib', 1));
    AddRenRef(Result, 'Format', 'OverLib.Format$1', srkCall,
      MakeRenSpan(ASource, 'Format', 1));
    AddRenRef(Result, 'Format', 'OverLib.Format$2', srkCall,
      MakeRenSpan(ASource, 'Format', 2));
  end
  else if EndsWithStr(AFilePath, 'trap_unres.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'TrapU', CtxId, ARev);
    Result.InterfaceFingerprint := 'ren-trap-u-1';
    AddRenRef(Result, 'DemoLib', 'DemoLib', srkUnitRef,
      MakeRenSpan(ASource, 'DemoLib', 1));
    AddRenRef(Result, 'Greet', '', srkUnresolved,
      MakeRenSpan(ASource, 'Greet', 1));
  end
  else if EndsWithStr(AFilePath, 'trap_ambig.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'TrapA', CtxId, ARev);
    Result.InterfaceFingerprint := 'ren-trap-a-1';
    AddRenRef(Result, 'DemoLib', 'DemoLib', srkUnitRef,
      MakeRenSpan(ASource, 'DemoLib', 1));
    AddRenRef(Result, 'Greet', 'DemoLib.Greet', srkAmbiguous,
      MakeRenSpan(ASource, 'Greet', 1));
  end
  else if EndsWithStr(AFilePath, 'trap_new.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'TrapN', CtxId, ARev);
    Result.InterfaceFingerprint := 'ren-trap-n-1';
    AddRenRef(Result, 'DemoLib', 'DemoLib', srkUnitRef,
      MakeRenSpan(ASource, 'DemoLib', 1));
    AddRenRef(Result, 'Zebra', '', srkUnresolved,
      MakeRenSpan(ASource, 'Zebra', 1));
  end
  else
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'Unknown', CtxId, ARev);
    Result.InterfaceFingerprint := 'ren-unknown-1';
  end;
  Result.ComputeInterfaceFingerprint();
end;

{ TTestLspRename helpers }

function TTestLspRename.OpenStandardHost(out Host: TAnalysisHost; out LibId, AppId, TestId,
  ShadowId, GenId, OverLibId, OverAppId: TFileId): TRenameScriptFrontend;
begin
  Result := TRenameScriptFrontend.Create();
  Host := TAnalysisHost.Create(Result);
  LibId := Host.ApplyDocumentOpen(REN_LIB_URI, 'blaise', 1, REN_LIB_TEXT);
  AppId := Host.ApplyDocumentOpen(REN_APP_URI, 'blaise', 1, REN_APP_TEXT);
  TestId := Host.ApplyDocumentOpen(REN_TEST_URI, 'blaise', 1, REN_TEST_TEXT);
  ShadowId := Host.ApplyDocumentOpen(REN_SHADOW_URI, 'blaise', 1, REN_SHADOW_TEXT);
  GenId := Host.ApplyDocumentOpen(REN_GEN_URI, 'blaise', 1, REN_GEN_TEXT);
  OverLibId := Host.ApplyDocumentOpen(REN_OVERLIB_URI, 'blaise', 1, REN_OVERLIB_TEXT);
  OverAppId := Host.ApplyDocumentOpen(REN_OVERAPP_URI, 'blaise', 1, REN_OVERAPP_TEXT);
end;

function TTestLspRename.OpenHostWithTrap(const ATrapUri, ATrapText: string; out Host: TAnalysisHost;
  out LibId, AppId, TestId, TrapId: TFileId): TRenameScriptFrontend;
var
  ShadowId, GenId, OverLibId, OverAppId: TFileId;
begin
  Result := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId);
  TrapId := Host.ApplyDocumentOpen(ATrapUri, 'blaise', 1, ATrapText);
end;

function TTestLspRename.RenOffset(const AText, ASub: string; ANth: Int): Int;
begin
  Result := ScanFind(AText, ASub, ANth);
end;

function TTestLspRename.HasEdit(AList: TList<TRenameEdit>; AFileId: TFileId; AStart: Int): Boolean;
var
  I: Int;
begin
  Result := False;
  for I := 0 to AList.Count - 1 do
  begin
    if (AList[I].FileId = AFileId) and (AList[I].Span.StartOffset = AStart) then
      Exit(True);
  end;
end;

function TTestLspRename.CountFileEdits(AList: TList<TRenameEdit>; AFileId: TFileId): Int;
var
  I: Int;
begin
  Result := 0;
  for I := 0 to AList.Count - 1 do
  begin
    if AList[I].FileId = AFileId then
      Inc(Result);
  end;
end;

function TTestLspRename.EditTextAt(AList: TList<TRenameEdit>; AFileId: TFileId; AStart: Int): string;
var
  I: Int;
begin
  Result := '';
  for I := 0 to AList.Count - 1 do
  begin
    if (AList[I].FileId = AFileId) and (AList[I].Span.StartOffset = AStart) then
      Exit(AList[I].NewText);
  end;
end;

function TTestLspRename.EditsDisjoint(AList: TList<TRenameEdit>): Boolean;
var
  I: Int;
begin
  Result := True;
  for I := 1 to AList.Count - 1 do
  begin
    if (AList[I].FileId = AList[I - 1].FileId) and
      (AList[I].Span.StartOffset < AList[I - 1].Span.EndOffset) then
      Exit(False);
  end;
end;

function TTestLspRename.JsonEscape(const S: string): string;
var
  I: Int;
  Ch: string;
begin
  Result := '';
  for I := 0 to Length(S) - 1 do
  begin
    Ch := Copy(S, I, 1);
    if Ch = '\' then
      Result := Result + '\\'
    else if Ch = '"' then
      Result := Result + '\"'
    else if Ch = #10 then
      Result := Result + '\n'
    else if Ch = #13 then
      Result := Result + '\r'
    else if Ch = #9 then
      Result := Result + '\t'
    else
      Result := Result + Ch;
  end;
end;

function TTestLspRename.FrameMsg(const ABody: string): string;
begin
  Result := 'Content-Length: ' + IntToStr(Length(ABody)) + #13#10#13#10 + ABody;
end;

function TTestLspRename.ReadAllFrames(const AData: string): TStringList;
var
  Rest, LenStr, Body: string;
  I, Len: Int;
begin
  Result := TStringList.Create();
  Rest := AData;
  while Length(Rest) > 0 do
  begin
    if Copy(Rest, 0, 16) <> 'Content-Length: ' then
      Break;
    I := 16;
    LenStr := '';
    while (I < Length(Rest)) and (Copy(Rest, I, 1) <> #13) do
    begin
      LenStr := LenStr + Copy(Rest, I, 1);
      I := I + 1;
    end;
    Len := StrToIntDef(LenStr, -1);
    if Len < 0 then
      Break;
    I := I + 4;
    Body := Copy(Rest, I, Len);
    Result.Add(Body);
    Rest := Copy(Rest, I + Len, Length(Rest) - I - Len);
  end;
end;

procedure TTestLspRename.LineCharOfOffset(const AText: string; AOffset: Int; out ALine, AChar: Int);
var
  I: Int;
begin
  ALine := 0;
  AChar := AOffset;
  for I := 0 to AOffset - 1 do
  begin
    if Copy(AText, I, 1) = #10 then
    begin
      ALine := ALine + 1;
      AChar := AOffset - I - 1;
    end;
  end;
end;

function TTestLspRename.BuildPrepareParams(const AUri: string; ALine, AChar: Int): TJSONObject;
var
  TextDoc, PosObj: TJSONObject;
begin
  Result := TJSONObject.Create();
  TextDoc := TJSONObject.Create();
  TextDoc.Add('uri', AUri);
  Result.Add('textDocument', TextDoc);
  PosObj := TJSONObject.Create();
  PosObj.Add('line', Int64(ALine));
  PosObj.Add('character', Int64(AChar));
  Result.Add('position', PosObj);
end;

function TTestLspRename.BuildRenameParams(const AUri: string; ALine, AChar: Int;
  const ANewName: string): TJSONObject;
begin
  Result := BuildPrepareParams(AUri, ALine, AChar);
  Result.Add('newName', ANewName);
end;

{ Counts edits across both WorkspaceEdit shapes (documentChanges and
  changes), so one assertion covers the negotiated variants. }
procedure AccumulateEdits(ANode: TJSONData; AOut: TStringList; const APrefix: string);
var
  I: Int;
  Item, UriNode, RangeNode, TextNode: TJSONData;
  StartNode, LineNode, CharNode: TJSONData;
  UriText, NewText: string;
begin
  if (ANode = nil) or (ANode.JSONType <> jtArray) then
    Exit;
  for I := 0 to TJSONArray(ANode).Count - 1 do
  begin
    Item := TJSONArray(ANode).Items[I];
    if (Item = nil) or (Item.JSONType <> jtObject) then
      Continue;
    if APrefix = '' then
    begin
      UriNode := Item.FindPath('uri');
      if UriNode = nil then
        Continue;
      UriText := UriNode.AsString;
    end
    else
      UriText := APrefix;
    RangeNode := Item.FindPath('range');
    TextNode := Item.FindPath('newText');
    if (RangeNode = nil) or (TextNode = nil) then
      Continue;
    StartNode := RangeNode.FindPath('start');
    if StartNode = nil then
      Continue;
    LineNode := StartNode.FindPath('line');
    CharNode := StartNode.FindPath('character');
    if (LineNode = nil) or (CharNode = nil) then
      Continue;
    if TextNode.JSONType = jtString then
      NewText := TextNode.AsString
    else
      NewText := '';
    AOut.Add(UriText + '#' + IntToStr(LineNode.AsInt64) + ':' +
      IntToStr(CharNode.AsInt64) + '=' + NewText);
  end;
end;

function TTestLspRename.CollectEditUris(AResult: TJSONData): TStringList;
var
  DocChanges, ChangesObj, EditsArr, DocObj, TextDocObj: TJSONData;
  I: Int;
  Uri: string;
begin
  Result := TStringList.Create();
  if (AResult = nil) or (AResult.JSONType <> jtObject) then
    Exit;
  DocChanges := AResult.FindPath('documentChanges');
  if (DocChanges <> nil) and (DocChanges.JSONType = jtArray) then
  begin
    for I := 0 to TJSONArray(DocChanges).Count - 1 do
    begin
      DocObj := TJSONArray(DocChanges).Items[I];
      if (DocObj = nil) or (DocObj.JSONType <> jtObject) then
        Continue;
      TextDocObj := DocObj.FindPath('textDocument');
      if (TextDocObj = nil) or (TextDocObj.JSONType <> jtObject) then
        Continue;
      EditsArr := DocObj.FindPath('edits');
      if TextDocObj.FindPath('uri') <> nil then
        AccumulateEdits(EditsArr, Result, TextDocObj.FindPath('uri').AsString);
    end;
    Exit;
  end;
  ChangesObj := AResult.FindPath('changes');
  if (ChangesObj <> nil) and (ChangesObj.JSONType = jtObject) then
  begin
    for I := 0 to TJSONObject(ChangesObj).Count - 1 do
    begin
      Uri := TJSONObject(ChangesObj).Names[I];
      EditsArr := TJSONObject(ChangesObj).ItemsByIndex[I];
      AccumulateEdits(EditsArr, Result, Uri);
    end;
  end;
end;

function TTestLspRename.CountAllEdits(AResult: TJSONData): Int;
var
  Lines: TStringList;
begin
  Lines := CollectEditUris(AResult);
  try
    Result := Lines.Count;
  finally
    Lines.Free();
  end;
end;

function TTestLspRename.AllEditsSay(AResult: TJSONData; const ANewText: string): Boolean;
var
  Lines: TStringList;
  I, P: Int;
begin
  Result := False;
  Lines := CollectEditUris(AResult);
  try
    if Lines.Count = 0 then
      Exit;
    for I := 0 to Lines.Count - 1 do
    begin
      P := 0;
      while (P < Length(Lines[I])) and (Copy(Lines[I], P, 1) <> '=') do
        P := P + 1;
      if Copy(Lines[I], P + 1, Length(Lines[I]) - P) <> ANewText then
        Exit(False);
    end;
    Result := True;
  finally
    Lines.Free();
  end;
end;

function TTestLspRename.DocChangeVersion(AResult: TJSONData; const AUri: string): Int64;
var
  DocChanges, DocObj, TextDocObj, UriNode, VerNode: TJSONData;
  I: Int;
begin
  Result := -1;
  if (AResult = nil) or (AResult.JSONType <> jtObject) then
    Exit;
  DocChanges := AResult.FindPath('documentChanges');
  if (DocChanges = nil) or (DocChanges.JSONType <> jtArray) then
    Exit;
  for I := 0 to TJSONArray(DocChanges).Count - 1 do
  begin
    DocObj := TJSONArray(DocChanges).Items[I];
    if (DocObj = nil) or (DocObj.JSONType <> jtObject) then
      Continue;
    TextDocObj := DocObj.FindPath('textDocument');
    if (TextDocObj = nil) or (TextDocObj.JSONType <> jtObject) then
      Continue;
    UriNode := TextDocObj.FindPath('uri');
    VerNode := TextDocObj.FindPath('version');
    if (UriNode <> nil) and (VerNode <> nil) and (UriNode.AsString = AUri) then
      Exit(VerNode.AsInt64);
  end;
end;

{ Published tests }

procedure TTestLspRename.TestRenameAcrossInterfaceBodyMixedCase;
var
  Frontend: TRenameScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TRenameError;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { From the lower-case call: interface heading, body heading and all
        three mixed-case call sites rename; the shadowing local never
        appears. }
      Edits := ComputeRenameEdits(Snap, AppId, RenOffset(REN_APP_TEXT, 'greet', 1),
        'Salute', True, Err, nil);
      try
        AssertEquals('Rename error is none', Int64(Ord(reNone)), Int64(Ord(Err)));
        AssertEquals('Six disjoint edits', Int64(6), Int64(Edits.Count));
        AssertTrue('Edits are disjoint', EditsDisjoint(Edits));
        AssertTrue('Interface heading renamed',
          HasEdit(Edits, LibId, RenOffset(REN_LIB_TEXT, 'Greet', 1)));
        AssertTrue('Body heading renamed',
          HasEdit(Edits, LibId, RenOffset(REN_LIB_TEXT, 'Greet', 2)));
        AssertTrue('Lower-case call renamed',
          HasEdit(Edits, AppId, RenOffset(REN_APP_TEXT, 'Greet', 3)));
        AssertTrue('Upper-case call renamed',
          HasEdit(Edits, AppId, RenOffset(REN_APP_TEXT, 'GREET', 1)));
        AssertTrue('Capitalized call renamed',
          HasEdit(Edits, AppId, RenOffset(REN_APP_TEXT, 'greet', 1)));
        AssertTrue('Test-root call renamed',
          HasEdit(Edits, TestId, RenOffset(REN_TEST_TEXT, 'Greet', 1)));
        AssertTrue('Shadowing local declaration preserved',
          not HasEdit(Edits, AppId, RenOffset(REN_APP_TEXT, 'Greet', 1)));
        AssertTrue('Shadowing local use preserved',
          not HasEdit(Edits, AppId, RenOffset(REN_APP_TEXT, 'Greet', 2)));
        AssertEquals('Two library edits', Int64(2), Int64(CountFileEdits(Edits, LibId)));
        AssertEquals('Three main-root edits', Int64(3), Int64(CountFileEdits(Edits, AppId)));
        AssertEquals('One test-root edit', Int64(1), Int64(CountFileEdits(Edits, TestId)));
        AssertTrue('New spelling carried', EditTextAt(Edits, AppId,
          RenOffset(REN_APP_TEXT, 'GREET', 1)) = 'Salute');
      finally
        Edits.Free();
      end;
      { From the interface heading itself: the same six edits. }
      Edits := ComputeRenameEdits(Snap, LibId, RenOffset(REN_LIB_TEXT, 'Greet', 1),
        'Salute', True, Err, nil);
      try
        AssertEquals('No error from heading', Int64(Ord(reNone)), Int64(Ord(Err)));
        AssertEquals('Same six edits', Int64(6), Int64(Edits.Count));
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

procedure TTestLspRename.TestCaseOnlyRename;
var
  Frontend: TRenameScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TRenameError;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Edits := ComputeRenameEdits(Snap, AppId, RenOffset(REN_APP_TEXT, 'Total', 1),
        'TOTAL', True, Err, nil);
      try
        AssertEquals('Case-only rename proceeds', Int64(Ord(reNone)), Int64(Ord(Err)));
        AssertEquals('Declaration plus four uses', Int64(5), Int64(Edits.Count));
        AssertTrue('Edits are disjoint', EditsDisjoint(Edits));
        AssertTrue('Declaration renamed',
          HasEdit(Edits, LibId, RenOffset(REN_LIB_TEXT, 'Total', 1)));
        AssertTrue('Body write renamed',
          HasEdit(Edits, LibId, RenOffset(REN_LIB_TEXT, 'Total', 2)));
        AssertTrue('Upper-case spelling carried', EditTextAt(Edits, LibId,
          RenOffset(REN_LIB_TEXT, 'Total', 1)) = 'TOTAL');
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

procedure TTestLspRename.TestPrepareReturnsRangeAndPlaceholder;
var
  Frontend: TRenameScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId: TFileId;
  Snap: TAnalysisSnapshot;
  Target: TRenameTarget;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId);
  try
    Snap := Host.CreateSnapshot();
    try
      AssertTrue('Call resolves',
        TryResolveRenameTarget(Snap, AppId, RenOffset(REN_APP_TEXT, 'GREET', 1), Target));
      AssertTrue('Cursor was on a reference', Target.AtRef);
      AssertTrue('Authored spelling kept', Target.Decl.Name = 'Greet');
      AssertEquals('Range starts at the call',
        Int64(RenOffset(REN_APP_TEXT, 'GREET', 1)), Int64(Target.Span.StartOffset));
      AssertEquals('Range covers the whole name',
        Int64(RenOffset(REN_APP_TEXT, 'GREET', 1) + Length('GREET')),
        Int64(Target.Span.EndOffset));
      AssertTrue('Heading resolves',
        TryResolveRenameTarget(Snap, LibId, RenOffset(REN_LIB_TEXT, 'Greet', 2), Target));
      AssertTrue('Cursor was on a declaration', not Target.AtRef);
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspRename.TestPrepareNullOnNothingRenameable;
var
  Frontend: TRenameScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId: TFileId;
  Snap: TAnalysisSnapshot;
  Target: TRenameTarget;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId);
  try
    Snap := Host.CreateSnapshot();
    try
      AssertTrue('Whitespace resolves to nothing',
        not TryResolveRenameTarget(Snap, AppId, 0, Target));
      AssertTrue('Unknown file resolves to nothing',
        not TryResolveRenameTarget(Snap, 9999, 0, Target));
      AssertTrue('Nil snapshot resolves to nothing',
        not TryResolveRenameTarget(nil, AppId, 0, Target));
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspRename.TestInvalidIdentifierRefused;
var
  Frontend: TRenameScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TRenameError;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId);
  try
    Snap := Host.CreateSnapshot();
    try
      AssertTrue('Empty is invalid', not IsValidRenameIdentifier(''));
      AssertTrue('Leading digit is invalid', not IsValidRenameIdentifier('1Greet'));
      AssertTrue('Space is invalid', not IsValidRenameIdentifier('Bad Name'));
      AssertTrue('Keyword is invalid', not IsValidRenameIdentifier('begin'));
      AssertTrue('Upper-case keyword is invalid', not IsValidRenameIdentifier('END'));
      AssertTrue('Plain name is valid', IsValidRenameIdentifier('Salute'));
      AssertTrue('Underscore start is valid', IsValidRenameIdentifier('_Salute2'));
      Edits := ComputeRenameEdits(Snap, AppId, RenOffset(REN_APP_TEXT, 'Greet', 3),
        '123Greet', True, Err, nil);
      try
        AssertEquals('Digit start refused', Int64(Ord(reBadIdentifier)), Int64(Ord(Err)));
        AssertEquals('No edits on refusal', Int64(0), Int64(Edits.Count));
      finally
        Edits.Free();
      end;
      Edits := ComputeRenameEdits(Snap, AppId, RenOffset(REN_APP_TEXT, 'Greet', 3),
        '', True, Err, nil);
      try
        AssertEquals('Empty refused', Int64(Ord(reBadIdentifier)), Int64(Ord(Err)));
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

procedure TTestLspRename.TestKeywordRefused;
var
  Frontend: TRenameScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TRenameError;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId);
  try
    Snap := Host.CreateSnapshot();
    try
      AssertTrue('begin is a keyword', IsRenameKeyword('begin'));
      AssertTrue('PROGRAM matches any case', IsRenameKeyword('PROGRAM'));
      AssertTrue('Salute is not a keyword', not IsRenameKeyword('Salute'));
      Edits := ComputeRenameEdits(Snap, AppId, RenOffset(REN_APP_TEXT, 'Greet', 3),
        'begin', True, Err, nil);
      try
        AssertEquals('Keyword refused', Int64(Ord(reKeyword)), Int64(Ord(Err)));
        AssertEquals('No edits on refusal', Int64(0), Int64(Edits.Count));
        AssertEquals('Keyword maps to invalid params',
          Int64(LSP_ERR_INVALID_PARAMS), Int64(RenameErrorToCode(Err)));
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

procedure TTestLspRename.TestOverloadChangeRefused;
var
  Frontend: TRenameScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TRenameError;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Edits := ComputeRenameEdits(Snap, OverAppId, RenOffset(REN_OVERAPP_TEXT, 'Format', 1),
        'Print', True, Err, nil);
      try
        AssertEquals('Overloaded rename refused', Int64(Ord(reOverloadChanged)), Int64(Ord(Err)));
        AssertEquals('No edits on refusal', Int64(0), Int64(Edits.Count));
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

procedure TTestLspRename.TestCollisionRefused;
var
  Frontend: TRenameScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TRenameError;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Welcome is already declared in ShadowU; renaming Greet into it
        would merge two scopes. }
      Edits := ComputeRenameEdits(Snap, AppId, RenOffset(REN_APP_TEXT, 'Greet', 3),
        'Welcome', True, Err, nil);
      try
        AssertEquals('Collision refused', Int64(Ord(reCollision)), Int64(Ord(Err)));
        AssertEquals('No edits on refusal', Int64(0), Int64(Edits.Count));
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

procedure TTestLspRename.TestCaptureRefused;
var
  Frontend: TRenameScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, TrapId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TRenameError;
begin
  Frontend := OpenHostWithTrap(REN_TRAP_NEW_URI, REN_TRAP_NEW_TEXT,
    Host, LibId, AppId, TestId, TrapId);
  try
    Snap := Host.CreateSnapshot();
    try
      { An unbound Zebra use sits in the trap file: renaming Greet into
        Zebra could capture it, and the rebind cannot be proven. }
      Edits := ComputeRenameEdits(Snap, AppId, RenOffset(REN_APP_TEXT, 'Greet', 3),
        'Zebra', True, Err, nil);
      try
        AssertEquals('Capture refused', Int64(Ord(reCapture)), Int64(Ord(Err)));
        AssertEquals('No edits on refusal', Int64(0), Int64(Edits.Count));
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

procedure TTestLspRename.TestMissingCoverageRefused;
var
  Frontend: TRenameScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, TrapId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TRenameError;
begin
  Frontend := OpenHostWithTrap(REN_TRAP_UNRES_URI, REN_TRAP_UNRES_TEXT,
    Host, LibId, AppId, TestId, TrapId);
  try
    Snap := Host.CreateSnapshot();
    try
      { An unbound Greet use sits in the trap file: coverage is incomplete. }
      Edits := ComputeRenameEdits(Snap, AppId, RenOffset(REN_APP_TEXT, 'Greet', 3),
        'Salute', True, Err, nil);
      try
        AssertEquals('Missing coverage refused', Int64(Ord(reMissingCoverage)), Int64(Ord(Err)));
        AssertEquals('No edits on refusal', Int64(0), Int64(Edits.Count));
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

procedure TTestLspRename.TestAmbiguousRefused;
var
  Frontend: TRenameScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, TrapId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TRenameError;
begin
  Frontend := OpenHostWithTrap(REN_TRAP_AMBIG_URI, REN_TRAP_AMBIG_TEXT,
    Host, LibId, AppId, TestId, TrapId);
  try
    Snap := Host.CreateSnapshot();
    try
      { An ambiguous Greet use sits in the trap file: the old spelling
        cannot be rebound safely. }
      Edits := ComputeRenameEdits(Snap, AppId, RenOffset(REN_APP_TEXT, 'Greet', 3),
        'Salute', True, Err, nil);
      try
        AssertEquals('Ambiguity refused', Int64(Ord(reAmbiguous)), Int64(Ord(Err)));
        AssertEquals('No edits on refusal', Int64(0), Int64(Edits.Count));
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

procedure TTestLspRename.TestGeneratedRefused;
var
  Frontend: TRenameScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TRenameError;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Solo lives in an artifact-only file with no authored source. }
      Edits := ComputeRenameEdits(Snap, GenId, RenOffset(REN_GEN_TEXT, 'Solo', 1),
        'Alone', True, Err, nil);
      try
        AssertEquals('Generated refused', Int64(Ord(reGenerated)), Int64(Ord(Err)));
        AssertEquals('No edits on refusal', Int64(0), Int64(Edits.Count));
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

procedure TTestLspRename.TestUnitRenameNeedsResourceOp;
var
  Frontend: TRenameScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TRenameError;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Renaming the DemoLib unit entails a physical file move, so a
        client without resource-operation support is refused. }
      Edits := ComputeRenameEdits(Snap, AppId, RenOffset(REN_APP_TEXT, 'DemoLib', 1),
        'NewLib', False, Err, nil);
      try
        AssertEquals('Resource op required', Int64(Ord(reNeedsResourceOp)), Int64(Ord(Err)));
        AssertEquals('No edits on refusal', Int64(0), Int64(Edits.Count));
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

procedure TTestLspRename.TestUnitRenameWithResourceOp;
var
  Frontend: TRenameScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TRenameError;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { With resource-operation support the text edits proceed: the unit
        heading plus every uses reference. The physical move itself stays
        the F15 owner's job. }
      Edits := ComputeRenameEdits(Snap, AppId, RenOffset(REN_APP_TEXT, 'DemoLib', 1),
        'NewLib', True, Err, nil);
      try
        AssertEquals('Unit rename proceeds', Int64(Ord(reNone)), Int64(Ord(Err)));
        AssertEquals('Heading plus two uses', Int64(3), Int64(Edits.Count));
        AssertTrue('Edits are disjoint', EditsDisjoint(Edits));
        AssertTrue('Unit heading renamed',
          HasEdit(Edits, LibId, RenOffset(REN_LIB_TEXT, 'DemoLib', 1)));
        AssertTrue('Main uses renamed',
          HasEdit(Edits, AppId, RenOffset(REN_APP_TEXT, 'DemoLib', 1)));
        AssertTrue('Test uses renamed',
          HasEdit(Edits, TestId, RenOffset(REN_TEST_TEXT, 'DemoLib', 1)));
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

procedure TTestLspRename.TestHandlerRenameDirect;
var
  Frontend: TRenameScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId: TFileId;
  Snap: TAnalysisSnapshot;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TRenameHandler;
  HandlerIntf: ILspRequestHandler;
  Doc: TDocumentRecord;
  LspPos: TLspPosition;
  Params: TJSONObject;
  CapsObj: TJSONObject;
  ClientCaps: TClientCapabilities;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  PrepObj, RangeObj, StartObj: TJSONData;
  LineNum, CharNum: Int;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId);
  try
    Snap := Host.CreateSnapshot();
    try
      InStream := TMemoryInputStream.Create('');
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TRenameHandler.Create(Server);
          HandlerIntf := Handler;
          Server.Handler := HandlerIntf;
          Handler.Snapshot := Snap;
          Server.Documents.DidOpen(REN_LIB_URI, 'blaise', 1, REN_LIB_TEXT);
          Server.Documents.DidOpen(REN_APP_URI, 'blaise', 2, REN_APP_TEXT);
          Server.Documents.DidOpen(REN_TEST_URI, 'blaise', 3, REN_TEST_TEXT);

          CapsObj := TJSONObject.Create();
          try
            ClientCaps := TClientCapabilities.Create();
            try
              Handler.PopulateServerCapabilities(ClientCaps, CapsObj);
              PrepObj := CapsObj.FindPath('renameProvider');
              AssertTrue('renameProvider advertised', PrepObj <> nil);
              AssertTrue('prepareProvider advertised',
                (PrepObj.FindPath('prepareProvider') <> nil) and
                PrepObj.FindPath('prepareProvider').AsBoolean);
            finally
              ClientCaps.Free();
            end;
          finally
            CapsObj.Free();
          end;

          { prepareRename at the upper-case call site. }
          Doc := Server.Documents.GetDocument(Server.Documents.FindByUri(REN_APP_URI));
          LspPos := Doc.LineIndex.OffsetToPosition(RenOffset(REN_APP_TEXT, 'GREET', 1), peUtf16);
          Params := BuildPrepareParams(REN_APP_URI, LspPos.Line, LspPos.Character);
          try
            AssertTrue('prepare handled',
              Handler.HandleRequest('textDocument/prepareRename', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertTrue('Prepare carries a result', Res <> nil);
              AssertTrue('Placeholder is the authored spelling',
                (Res.FindPath('placeholder') <> nil) and
                (Res.FindPath('placeholder').AsString = 'Greet'));
              RangeObj := Res.FindPath('range');
              AssertTrue('Range present', RangeObj <> nil);
              StartObj := RangeObj.FindPath('start');
              AssertTrue('Start present', StartObj <> nil);
              LineCharOfOffset(REN_APP_TEXT, RenOffset(REN_APP_TEXT, 'GREET', 1), LineNum, CharNum);
              AssertEquals('Start line matches', Int64(LineNum), StartObj.FindPath('line').AsInt64);
              AssertEquals('Start char matches', Int64(CharNum), StartObj.FindPath('character').AsInt64);
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          { prepareRename on whitespace answers null without an error. }
          Params := BuildPrepareParams(REN_APP_URI, 0, 0);
          try
            AssertTrue('prepare handled',
              Handler.HandleRequest('textDocument/prepareRename', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertTrue('Whitespace prepares to null', Res = nil);
            finally
              if Res <> nil then
                Res.Free();
            end;
          finally
            Params.Free();
          end;

          { rename with a versioned client: documentChanges carry versions. }
          Server.ClientCaps.SupportsVersionedDocumentChanges := True;
          Params := BuildRenameParams(REN_APP_URI, LspPos.Line, LspPos.Character, 'Salute');
          try
            AssertTrue('rename handled',
              Handler.HandleRequest('textDocument/rename', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertTrue('Rename carries a result', Res <> nil);
              AssertTrue('Six edits', CountAllEdits(Res) = 6);
              AssertTrue('Every edit says Salute', AllEditsSay(Res, 'Salute'));
              AssertEquals('Library version attached', Int64(1),
                DocChangeVersion(Res, REN_LIB_URI));
              AssertEquals('Main version attached', Int64(2),
                DocChangeVersion(Res, REN_APP_URI));
              AssertEquals('Test version attached', Int64(3),
                DocChangeVersion(Res, REN_TEST_URI));
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          { rename with a plain client: a changes map with no versions. }
          Server.ClientCaps.SupportsVersionedDocumentChanges := False;
          Params := BuildRenameParams(REN_APP_URI, LspPos.Line, LspPos.Character, 'Salute');
          try
            AssertTrue('rename handled',
              Handler.HandleRequest('textDocument/rename', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertTrue('Six edits in changes map', CountAllEdits(Res) = 6);
              AssertTrue('No documentChanges key',
                (Res.FindPath('documentChanges') = nil) and
                (Res.FindPath('changes') <> nil));
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          { rename into a collision is refused with a failed-request code.
            Refusals take the unhandled path so the dispatcher emits the
            error (a claimed request would drop the handler error). }
          Server.ClientCaps.SupportsVersionedDocumentChanges := True;
          Params := BuildRenameParams(REN_APP_URI, LspPos.Line, LspPos.Character, 'Welcome');
          try
            AssertTrue('rename refused',
              not Handler.HandleRequest('textDocument/rename', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('Collision code', Int64(LSP_ERR_REQUEST_FAILED), Int64(ErrCode));
              AssertTrue('No result on refusal', Res = nil);
            finally
              if Res <> nil then
                Res.Free();
            end;
          finally
            Params.Free();
          end;

          { A rename reaching a file the server never opened is refused:
            drop the test document and rename again. }
          Server.Documents.DidClose(REN_TEST_URI);
          Params := BuildRenameParams(REN_APP_URI, LspPos.Line, LspPos.Character, 'Salute');
          try
            AssertTrue('rename refused',
              not Handler.HandleRequest('textDocument/rename', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('External code', Int64(LSP_ERR_REQUEST_FAILED), Int64(ErrCode));
              AssertTrue('No result on refusal', Res = nil);
            finally
              if Res <> nil then
                Res.Free();
            end;
          finally
            Params.Free();
          end;

          { Unknown methods are not claimed. }
          Params := TJSONObject.Create();
          try
            AssertTrue('Unknown method declined',
              not Handler.HandleRequest('textDocument/hover', Params, nil, Res, ErrCode, ErrMsg));
            if Res <> nil then
              Res.Free();
          finally
            Params.Free();
          end;
        finally
          Server.Free();
        end;
      finally
        OutStream.Free();
        InStream.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspRename.TestTranscriptSupportedClient;
var
  Frontend: TRenameScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId: TFileId;
  Snap: TAnalysisSnapshot;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TRenameHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  FoundInit, FoundPrep, FoundRename, FoundUnit: Boolean;
  LineNum, CharNum, UseLine, UseChar: Int;
  PrepNode, CapsNode: TJSONData;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Fully capable client: utf-8, versioned documentChanges and rename
        resource operations. }
      LineCharOfOffset(REN_APP_TEXT, RenOffset(REN_APP_TEXT, 'GREET', 1), LineNum, CharNum);
      LineCharOfOffset(REN_APP_TEXT, RenOffset(REN_APP_TEXT, 'DemoLib', 1), UseLine, UseChar);
      InputData :=
        FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"general":{"positionEncodings":["utf-8"]},"workspace":{"workspaceEdit":{"documentChanges":true,"resourceOperations":["rename"]}}}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + REN_LIB_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(REN_LIB_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + REN_APP_URI + '","languageId":"blaise","version":2,"text":"' + JsonEscape(REN_APP_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + REN_TEST_URI + '","languageId":"blaise","version":3,"text":"' + JsonEscape(REN_TEST_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/prepareRename","params":{"textDocument":{"uri":"' + REN_APP_URI + '"},"position":{"line":' + IntToStr(LineNum) + ',"character":' + IntToStr(CharNum) + '}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":3,"method":"textDocument/rename","params":{"textDocument":{"uri":"' + REN_APP_URI + '"},"position":{"line":' + IntToStr(LineNum) + ',"character":' + IntToStr(CharNum) + '},"newName":"Salute"}}') +
        FrameMsg('{"jsonrpc":"2.0","id":4,"method":"textDocument/rename","params":{"textDocument":{"uri":"' + REN_APP_URI + '"},"position":{"line":' + IntToStr(UseLine) + ',"character":' + IntToStr(UseChar) + '},"newName":"NewLib"}}') +
        FrameMsg('{"jsonrpc":"2.0","id":5,"method":"shutdown","params":null}') +
        FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

      InStream := TMemoryInputStream.Create(InputData);
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TRenameHandler.Create(Server);
          HandlerIntf := Handler;
          Server.Handler := HandlerIntf;
          Handler.Snapshot := Snap;
          ExitCode := Server.Run();
          AssertEquals('Clean exit after shutdown', Int64(0), Int64(ExitCode));
        finally
          Server.Free();
        end;
        Frames := ReadAllFrames(OutStream.ToString());
        try
          FoundInit := False;
          FoundPrep := False;
          FoundRename := False;
          FoundUnit := False;
          for I := 0 to Frames.Count - 1 do
          begin
            if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
              Continue;
            try
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(1)) then
              begin
                AssertTrue('Initialize carries a result', Msg.Result <> nil);
                CapsNode := Msg.Result.FindPath('capabilities');
                AssertTrue('Capabilities present', CapsNode <> nil);
                PrepNode := CapsNode.FindPath('renameProvider');
                AssertTrue('renameProvider advertised', PrepNode <> nil);
                AssertTrue('prepareProvider advertised',
                  (PrepNode.FindPath('prepareProvider') <> nil) and
                  PrepNode.FindPath('prepareProvider').AsBoolean);
                AssertTrue('utf-8 encoding negotiated',
                  (CapsNode.FindPath('positionEncoding') <> nil) and
                  (CapsNode.FindPath('positionEncoding').AsString = 'utf-8'));
                Msg.Result.Free();
                Msg.Result := nil;
                FoundInit := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
              begin
                AssertTrue('Prepare carries a result', Msg.Result <> nil);
                AssertTrue('Placeholder is the authored spelling',
                  (Msg.Result.FindPath('placeholder') <> nil) and
                  (Msg.Result.FindPath('placeholder').AsString = 'Greet'));
                AssertTrue('Range present', Msg.Result.FindPath('range') <> nil);
                Msg.Result.Free();
                Msg.Result := nil;
                FoundPrep := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(3)) then
              begin
                AssertTrue('Rename carries a result', Msg.Result <> nil);
                AssertEquals('Six versioned edits', Int64(6), Int64(CountAllEdits(Msg.Result)));
                AssertTrue('Every edit says Salute', AllEditsSay(Msg.Result, 'Salute'));
                AssertEquals('Library version attached', Int64(1),
                  DocChangeVersion(Msg.Result, REN_LIB_URI));
                AssertEquals('Main version attached', Int64(2),
                  DocChangeVersion(Msg.Result, REN_APP_URI));
                AssertEquals('Test version attached', Int64(3),
                  DocChangeVersion(Msg.Result, REN_TEST_URI));
                Msg.Result.Free();
                Msg.Result := nil;
                FoundRename := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(4)) then
              begin
                AssertTrue('Unit rename carries a result', Msg.Result <> nil);
                AssertEquals('Heading plus two uses', Int64(3), Int64(CountAllEdits(Msg.Result)));
                AssertTrue('Every edit says NewLib', AllEditsSay(Msg.Result, 'NewLib'));
                Msg.Result.Free();
                Msg.Result := nil;
                FoundUnit := True;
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
          AssertTrue('Initialize response observed', FoundInit);
          AssertTrue('Prepare response observed', FoundPrep);
          AssertTrue('Rename response observed', FoundRename);
          AssertTrue('Unit rename response observed', FoundUnit);
        finally
          Frames.Free();
        end;
      finally
        OutStream.Free();
        InStream.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspRename.TestTranscriptReducedClient;
var
  Frontend: TRenameScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId: TFileId;
  Snap: TAnalysisSnapshot;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TRenameHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  FoundRename, FoundUnitErr: Boolean;
  LineNum, CharNum, UseLine, UseChar: Int;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ShadowId, GenId, OverLibId, OverAppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Minimal client: no position encoding, no documentChanges and no
        resource operations. }
      LineCharOfOffset(REN_APP_TEXT, RenOffset(REN_APP_TEXT, 'greet', 1), LineNum, CharNum);
      LineCharOfOffset(REN_APP_TEXT, RenOffset(REN_APP_TEXT, 'DemoLib', 1), UseLine, UseChar);
      InputData :=
        FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + REN_LIB_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(REN_LIB_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + REN_APP_URI + '","languageId":"blaise","version":2,"text":"' + JsonEscape(REN_APP_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + REN_TEST_URI + '","languageId":"blaise","version":3,"text":"' + JsonEscape(REN_TEST_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/rename","params":{"textDocument":{"uri":"' + REN_APP_URI + '"},"position":{"line":' + IntToStr(LineNum) + ',"character":' + IntToStr(CharNum) + '},"newName":"Salute"}}') +
        FrameMsg('{"jsonrpc":"2.0","id":3,"method":"textDocument/rename","params":{"textDocument":{"uri":"' + REN_APP_URI + '"},"position":{"line":' + IntToStr(UseLine) + ',"character":' + IntToStr(UseChar) + '},"newName":"NewLib"}}') +
        FrameMsg('{"jsonrpc":"2.0","id":4,"method":"shutdown","params":null}') +
        FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

      InStream := TMemoryInputStream.Create(InputData);
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TRenameHandler.Create(Server);
          HandlerIntf := Handler;
          Server.Handler := HandlerIntf;
          Handler.Snapshot := Snap;
          ExitCode := Server.Run();
          AssertEquals('Clean exit after shutdown', Int64(0), Int64(ExitCode));
        finally
          Server.Free();
        end;
        Frames := ReadAllFrames(OutStream.ToString());
        try
          FoundRename := False;
          FoundUnitErr := False;
          for I := 0 to Frames.Count - 1 do
          begin
            if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
              Continue;
            try
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
              begin
                AssertTrue('Rename carries a result', Msg.Result <> nil);
                AssertTrue('No documentChanges key',
                  Msg.Result.FindPath('documentChanges') = nil);
                AssertTrue('Plain changes map present',
                  Msg.Result.FindPath('changes') <> nil);
                AssertEquals('Six plain edits', Int64(6), Int64(CountAllEdits(Msg.Result)));
                AssertTrue('Every edit says Salute', AllEditsSay(Msg.Result, 'Salute'));
                Msg.Result.Free();
                Msg.Result := nil;
                FoundRename := True;
              end;
              if (Msg.Kind = jrkErrorResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(3)) then
              begin
                AssertEquals('Unit rename refused without resource ops',
                  Int64(LSP_ERR_REQUEST_FAILED), Int64(Msg.ErrorCode));
                FoundUnitErr := True;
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
          AssertTrue('Rename response observed', FoundRename);
          AssertTrue('Unit rename error observed', FoundUnitErr);
        finally
          Frames.Free();
        end;
      finally
        OutStream.Free();
        InStream.Free();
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
  RegisterTest(TTestLspRename);

end.



