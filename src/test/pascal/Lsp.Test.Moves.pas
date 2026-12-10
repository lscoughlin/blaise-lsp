{
  blaise-lsp - File moves provider (card F15).

  Direct snapshot queries and stdio transcripts. A unit OldLib used by a
  main and a test root maps an unambiguous move (oldlib.pas to newlib.pas)
  to its heading plus every bound uses reference. Refusals cover a
  conflicting unit mapping, a program move, an unknown file, an invalid
  new name, unchanged names, a stale revision, a generated unit and a
  client without resource-operation support. didRenameFiles refreshes host
  file IDs, paths and dependency revisions. The resource files under
  src/test/resources/moves mirror the inline texts below.
}
unit Lsp.Test.Moves;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Server, Lsp.Project,
  Lsp.Facts, Lsp.Analysis, Lsp.Ide.Occurrences, Lsp.Ide.Rename,
  Lsp.Ide.Moves;

const
  MOV_LIB_TEXT =
    'unit OldLib;'#10 +
    'interface'#10 +
    'procedure Hello(Name: Int);'#10 +
    'var'#10 +
    '  Count: Int;'#10 +
    'implementation'#10 +
    'procedure Hello(Name: Int);'#10 +
    'begin'#10 +
    '  Count := Name;'#10 +
    'end;'#10 +
    'end.'#10;

  MOV_APP_TEXT =
    'program AppMain;'#10 +
    'uses OldLib;'#10 +
    'var'#10 +
    '  Total: Int;'#10 +
    'begin'#10 +
    '  Hello(1);'#10 +
    '  HELLO(2);'#10 +
    'end.'#10;

  MOV_TEST_TEXT =
    'program AppTest;'#10 +
    'uses OldLib;'#10 +
    'begin'#10 +
    '  Hello(0);'#10 +
    'end.'#10;

  MOV_CONFLICT_TEXT =
    'unit NewLib;'#10 +
    'interface'#10 +
    'procedure Other;'#10 +
    'implementation'#10 +
    'procedure Other;'#10 +
    'begin'#10 +
    'end;'#10 +
    'end.'#10;

  MOV_PROG_TEXT =
    'program ProgMove;'#10 +
    'begin'#10 +
    'end.'#10;

  MOV_GEN_TEXT =
    'unit OldGen;'#10 +
    'interface'#10 +
    'procedure Solo;'#10 +
    'implementation'#10 +
    'procedure Solo;'#10 +
    'begin'#10 +
    'end;'#10 +
    'end.'#10;

  MOV_LIB_URI = 'file:///oldlib.pas';
  MOV_APP_URI = 'file:///appmain.pas';
  MOV_TEST_URI = 'file:///apptest.pas';
  MOV_CONFLICT_URI = 'file:///newlib.pas';
  MOV_PROG_URI = 'file:///progmove.pas';
  MOV_GEN_URI = 'file:///oldgen.pas';
  MOV_NEW_URI = 'file:///newlib.pas';
  MOV_NEW2_URI = 'file:///movedlib.pas';

type
  { Scripted frontend deriving fixed fact shapes from the open buffer text.
    Spans are computed from the same texts the tests query, so every offset
    is exact. Interface and implementation headings of one routine share a
    link pair; uses references carry the unit key. Real name resolution
    stays the compiler frontend's job. }
  TMovesScriptFrontend = class(TObject, IAnalysisFrontend)
  public
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
  end;

  TTestLspMoves = class(TTestCase)
  private
    function OpenStandardHost(out Host: TAnalysisHost; out LibId, AppId,
      TestId, ProgId, GenId: TFileId): TMovesScriptFrontend;
    function MovOffset(const AText, ASub: string; ANth: Int): Int;
    function HasMoveEdit(AList: TList<TRenameEdit>; AFileId: TFileId; AStart: Int): Boolean;
    function CountMoveFileEdits(AList: TList<TRenameEdit>; AFileId: TFileId): Int;
    function MoveEditsDisjoint(AList: TList<TRenameEdit>): Boolean;
    function JsonEscape(const S: string): string;
    function FrameMsg(const ABody: string): string;
    function ReadAllFrames(const AData: string): TStringList;
    function CollectMoveUris(AResult: TJSONData): TStringList;
    function CountAllMoveEdits(AResult: TJSONData): Int;
    function AllMovesSay(AResult: TJSONData; const ANewText: string): Boolean;
    function MoveDocVersion(AResult: TJSONData; const AUri: string): Int64;
    function BuildMoveParams(const AOldUri, ANewUri: string): TJSONObject;
  published
    procedure TestUnitNameForFilePath;
    procedure TestWillRenameUnitMove;
    procedure TestMoveNonUnitRefused;
    procedure TestMoveUnknownRefused;
    procedure TestMoveBadNameRefused;
    procedure TestMoveSameNameNoEdits;
    procedure TestMoveConflictRefused;
    procedure TestMoveGeneratedRefused;
    procedure TestMoveStaleRevisionRefused;
    procedure TestMoveNeedsResourceOp;
    procedure TestDidRenameRefreshesHost;
    procedure TestDidRenameUnknownRefused;
    procedure TestHandlerWillRenameDirect;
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

function MakeMovSpan(const AText, ASub: string; ANth: Int): TByteSpan;
var
  P: Int;
begin
  P := ScanFind(AText, ASub, ANth);
  Result := MakeByteSpan(P, P + Length(ASub));
end;

procedure AddMovDecl(AFacts: TFileSemanticFacts; const AKey, AName: string;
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

procedure AddMovRef(AFacts: TFileSemanticFacts; const AName, ATarget: string;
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

{ TMovesScriptFrontend }

function TMovesScriptFrontend.ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
  ATextRev: Int64; ADefines: TStringList;
  const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
begin
  Result := TFileSyntaxFacts.Create(AFileId, AFilePath, ATextRev);
  Result.ModuleName := 'MovesProbe';
end;

function TMovesScriptFrontend.AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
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
  if EndsWithStr(AFilePath, 'oldlib.pas') or EndsWithStr(AFilePath, 'movedlib.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'OldLib', CtxId, ARev);
    Result.InterfaceFingerprint := 'mov-lib-1';
    AddMovDecl(Result, 'OldLib', 'OldLib', sdkUnit,
      MakeMovSpan(ASource, 'OldLib', 1), True, '', '', False);
    AddMovDecl(Result, 'OldLib.Hello', 'Hello', sdkProcedure,
      MakeMovSpan(ASource, 'Hello', 1), True, '', 'OldLib.Hello.impl', False);
    AddMovDecl(Result, 'OldLib.Count', 'Count', sdkGlobalVar,
      MakeMovSpan(ASource, 'Count', 1), True, '', '', False);
    AddMovDecl(Result, 'OldLib.Hello.impl', 'Hello', sdkProcedure,
      MakeMovSpan(ASource, 'Hello', 2), False, 'OldLib.Hello', '', False);
  end
  else if EndsWithStr(AFilePath, 'appmain.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'AppMain', CtxId, ARev);
    Result.InterfaceFingerprint := 'mov-app-1';
    AddMovDecl(Result, 'AppMain', 'AppMain', sdkProgram,
      MakeMovSpan(ASource, 'AppMain', 1), True, '', '', False);
    AddMovRef(Result, 'OldLib', 'OldLib', srkUnitRef,
      MakeMovSpan(ASource, 'OldLib', 1));
    AddMovRef(Result, 'Hello', 'OldLib.Hello', srkCall,
      MakeMovSpan(ASource, 'Hello', 1));
    AddMovRef(Result, 'HELLO', 'OldLib.Hello', srkCall,
      MakeMovSpan(ASource, 'HELLO', 1));
  end
  else if EndsWithStr(AFilePath, 'apptest.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'AppTest', CtxId, ARev);
    Result.InterfaceFingerprint := 'mov-test-1';
    AddMovDecl(Result, 'AppTest', 'AppTest', sdkProgram,
      MakeMovSpan(ASource, 'AppTest', 1), True, '', '', False);
    AddMovRef(Result, 'OldLib', 'OldLib', srkUnitRef,
      MakeMovSpan(ASource, 'OldLib', 1));
    AddMovRef(Result, 'Hello', 'OldLib.Hello', srkCall,
      MakeMovSpan(ASource, 'Hello', 1));
  end
  else if EndsWithStr(AFilePath, 'newlib.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'NewLib', CtxId, ARev);
    Result.InterfaceFingerprint := 'mov-conflict-1';
    AddMovDecl(Result, 'NewLib', 'NewLib', sdkUnit,
      MakeMovSpan(ASource, 'NewLib', 1), True, '', '', False);
    AddMovDecl(Result, 'NewLib.Other', 'Other', sdkProcedure,
      MakeMovSpan(ASource, 'Other', 1), True, '', 'NewLib.Other.impl', False);
    AddMovDecl(Result, 'NewLib.Other.impl', 'Other', sdkProcedure,
      MakeMovSpan(ASource, 'Other', 2), False, 'NewLib.Other', '', False);
  end
  else if EndsWithStr(AFilePath, 'progmove.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'ProgMove', CtxId, ARev);
    Result.InterfaceFingerprint := 'mov-prog-1';
    AddMovDecl(Result, 'ProgMove', 'ProgMove', sdkProgram,
      MakeMovSpan(ASource, 'ProgMove', 1), True, '', '', False);
  end
  else if EndsWithStr(AFilePath, 'oldgen.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'OldGen', CtxId, ARev);
    Result.InterfaceFingerprint := 'mov-gen-1';
    Result.IsFromArtifactOnly := True;
    AddMovDecl(Result, 'OldGen', 'OldGen', sdkUnit,
      MakeMovSpan(ASource, 'OldGen', 1), True, '', '', True);
    AddMovDecl(Result, 'OldGen.Solo', 'Solo', sdkProcedure,
      MakeMovSpan(ASource, 'Solo', 1), True, '', 'OldGen.Solo.impl', True);
    AddMovDecl(Result, 'OldGen.Solo.impl', 'Solo', sdkProcedure,
      MakeMovSpan(ASource, 'Solo', 2), False, 'OldGen.Solo', '', True);
  end
  else
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'Unknown', CtxId, ARev);
    Result.InterfaceFingerprint := 'mov-unknown-1';
  end;
  Result.ComputeInterfaceFingerprint();
end;

{ TTestLspMoves helpers }

function TTestLspMoves.OpenStandardHost(out Host: TAnalysisHost; out LibId, AppId,
  TestId, ProgId, GenId: TFileId): TMovesScriptFrontend;
begin
  Result := TMovesScriptFrontend.Create();
  Host := TAnalysisHost.Create(Result);
  LibId := Host.ApplyDocumentOpen(MOV_LIB_URI, 'blaise', 1, MOV_LIB_TEXT);
  AppId := Host.ApplyDocumentOpen(MOV_APP_URI, 'blaise', 2, MOV_APP_TEXT);
  TestId := Host.ApplyDocumentOpen(MOV_TEST_URI, 'blaise', 3, MOV_TEST_TEXT);
  ProgId := Host.ApplyDocumentOpen(MOV_PROG_URI, 'blaise', 4, MOV_PROG_TEXT);
  GenId := Host.ApplyDocumentOpen(MOV_GEN_URI, 'blaise', 5, MOV_GEN_TEXT);
end;

function TTestLspMoves.MovOffset(const AText, ASub: string; ANth: Int): Int;
begin
  Result := ScanFind(AText, ASub, ANth);
end;

function TTestLspMoves.HasMoveEdit(AList: TList<TRenameEdit>; AFileId: TFileId; AStart: Int): Boolean;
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

function TTestLspMoves.CountMoveFileEdits(AList: TList<TRenameEdit>; AFileId: TFileId): Int;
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

function TTestLspMoves.MoveEditsDisjoint(AList: TList<TRenameEdit>): Boolean;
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

function TTestLspMoves.JsonEscape(const S: string): string;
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

function TTestLspMoves.FrameMsg(const ABody: string): string;
begin
  Result := 'Content-Length: ' + IntToStr(Length(ABody)) + #13#10#13#10 + ABody;
end;

function TTestLspMoves.ReadAllFrames(const AData: string): TStringList;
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

{ Counts edits across both WorkspaceEdit shapes (documentChanges and
  changes), so one assertion covers the negotiated variants. }
procedure AccumulateMoveEdits(ANode: TJSONData; AOut: TStringList; const APrefix: string);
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

function TTestLspMoves.CollectMoveUris(AResult: TJSONData): TStringList;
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
        AccumulateMoveEdits(EditsArr, Result, TextDocObj.FindPath('uri').AsString);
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
      AccumulateMoveEdits(EditsArr, Result, Uri);
    end;
  end;
end;

function TTestLspMoves.CountAllMoveEdits(AResult: TJSONData): Int;
var
  Lines: TStringList;
begin
  Lines := CollectMoveUris(AResult);
  try
    Result := Lines.Count;
  finally
    Lines.Free();
  end;
end;

function TTestLspMoves.AllMovesSay(AResult: TJSONData; const ANewText: string): Boolean;
var
  Lines: TStringList;
  I, P: Int;
begin
  Result := False;
  Lines := CollectMoveUris(AResult);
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

function TTestLspMoves.MoveDocVersion(AResult: TJSONData; const AUri: string): Int64;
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

function TTestLspMoves.BuildMoveParams(const AOldUri, ANewUri: string): TJSONObject;
var
  FilesArr: TJSONArray;
  FileObj: TJSONObject;
begin
  Result := TJSONObject.Create();
  FilesArr := TJSONArray.Create();
  Result.Add('files', FilesArr);
  FileObj := TJSONObject.Create();
  FileObj.Add('oldUri', AOldUri);
  FileObj.Add('newUri', ANewUri);
  FilesArr.Add(FileObj);
end;

{ Published tests }

procedure TTestLspMoves.TestUnitNameForFilePath;
begin
  { The unit name follows the new file name exactly; Blaise compares
    unit names case-insensitively, so no case is invented here. }
  AssertEquals('Base minus extension', 'newlib',
    UnitNameForFilePath('/proj/newlib.pas'));
  AssertEquals('Backslash separator', 'newlib',
    UnitNameForFilePath('C:\proj\newlib.pas'));
  AssertEquals('Case preserved', 'OldLib',
    UnitNameForFilePath('/proj/OldLib.pas'));
  AssertEquals('Missing extension refused', '',
    UnitNameForFilePath('/proj/newlib'));
  AssertEquals('Wrong extension refused', '',
    UnitNameForFilePath('/proj/newlib.txt'));
  AssertEquals('Empty path refused', '', UnitNameForFilePath(''));
end;

procedure TTestLspMoves.TestWillRenameUnitMove;
var
  Frontend: TMovesScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ProgId, GenId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TMovesError;
  I: Int;
  SawNewName: Boolean;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ProgId, GenId);
  try
    Snap := Host.CreateSnapshot();
    try
      { oldlib.pas to newlib.pas renames the unit heading plus every
        bound uses reference; routine calls are untouched. }
      Edits := ComputeMoveEdits(Snap, MOV_LIB_URI, MOV_NEW_URI, True,
        Snap.Revision, Err, nil);
      try
        AssertEquals('Move is mapped', Int64(Ord(meNone)), Int64(Ord(Err)));
        AssertEquals('Heading plus two uses', Int64(3), Int64(Edits.Count));
        AssertTrue('Edits are disjoint', MoveEditsDisjoint(Edits));
        AssertTrue('Unit heading renamed',
          HasMoveEdit(Edits, LibId, MovOffset(MOV_LIB_TEXT, 'OldLib', 1)));
        AssertTrue('Main uses renamed',
          HasMoveEdit(Edits, AppId, MovOffset(MOV_APP_TEXT, 'OldLib', 1)));
        AssertTrue('Test uses renamed',
          HasMoveEdit(Edits, TestId, MovOffset(MOV_TEST_TEXT, 'OldLib', 1)));
        AssertEquals('Program file untouched', Int64(0),
          Int64(CountMoveFileEdits(Edits, ProgId)));
        SawNewName := True;
        for I := 0 to Edits.Count - 1 do
        begin
          if Edits[I].NewText <> 'newlib' then
            SawNewName := False;
          AssertTrue('Edit range is non-empty',
            Edits[I].Span.EndOffset > Edits[I].Span.StartOffset);
        end;
        AssertTrue('Every edit says newlib', SawNewName);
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

procedure TTestLspMoves.TestMoveNonUnitRefused;
var
  Frontend: TMovesScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ProgId, GenId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TMovesError;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ProgId, GenId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Programs have no unit heading to rewrite: no unsafe edit. }
      Edits := ComputeMoveEdits(Snap, MOV_PROG_URI, MOV_NEW2_URI, True,
        Snap.Revision, Err, nil);
      try
        AssertEquals('Program move refused', Int64(Ord(meNotUnit)),
          Int64(Ord(Err)));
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

procedure TTestLspMoves.TestMoveUnknownRefused;
var
  Frontend: TMovesScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ProgId, GenId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TMovesError;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ProgId, GenId);
  try
    Snap := Host.CreateSnapshot();
    try
      Edits := ComputeMoveEdits(Snap, 'file:///nope.pas', MOV_NEW2_URI, True,
        Snap.Revision, Err, nil);
      try
        AssertEquals('Unknown file refused', Int64(Ord(meNoTarget)),
          Int64(Ord(Err)));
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

procedure TTestLspMoves.TestMoveBadNameRefused;
var
  Frontend: TMovesScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ProgId, GenId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TMovesError;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ProgId, GenId);
  try
    Snap := Host.CreateSnapshot();
    try
      { A new file base that is not a Blaise identifier refuses. }
      Edits := ComputeMoveEdits(Snap, MOV_LIB_URI, 'file:///123.pas', True,
        Snap.Revision, Err, nil);
      try
        AssertEquals('Digit start refused', Int64(Ord(meBadName)),
          Int64(Ord(Err)));
        AssertEquals('No edits on refusal', Int64(0), Int64(Edits.Count));
      finally
        Edits.Free();
      end;
      { A non-Pascal target has no unit mapping either. }
      Edits := ComputeMoveEdits(Snap, MOV_LIB_URI, 'file:///notes.txt', True,
        Snap.Revision, Err, nil);
      try
        AssertEquals('Non-Pascal refused', Int64(Ord(meBadName)),
          Int64(Ord(Err)));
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

procedure TTestLspMoves.TestMoveSameNameNoEdits;
var
  Frontend: TMovesScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ProgId, GenId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TMovesError;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ProgId, GenId);
  try
    Snap := Host.CreateSnapshot();
    try
      { A case-only file rename leaves the unit name unchanged: no edit. }
      Edits := ComputeMoveEdits(Snap, MOV_LIB_URI, 'file:///OLdLib.pas', True,
        Snap.Revision, Err, nil);
      try
        AssertEquals('Same name reported', Int64(Ord(meSameName)),
          Int64(Ord(Err)));
        AssertEquals('No edits for same name', Int64(0), Int64(Edits.Count));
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

procedure TTestLspMoves.TestMoveConflictRefused;
var
  Frontend: TMovesScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ProgId, GenId, ConflictId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TMovesError;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ProgId, GenId);
  try
    ConflictId := Host.ApplyDocumentOpen(MOV_CONFLICT_URI, 'blaise', 6,
      MOV_CONFLICT_TEXT);
    AssertTrue('Conflict file opened', ConflictId > 0);
    Snap := Host.CreateSnapshot();
    try
      { Another analysed file already owns NewLib: no unsafe edit. }
      Edits := ComputeMoveEdits(Snap, MOV_LIB_URI, MOV_NEW_URI, True,
        Snap.Revision, Err, nil);
      try
        AssertEquals('Conflict refused', Int64(Ord(meConflict)),
          Int64(Ord(Err)));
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

procedure TTestLspMoves.TestMoveGeneratedRefused;
var
  Frontend: TMovesScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ProgId, GenId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TMovesError;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ProgId, GenId);
  try
    Snap := Host.CreateSnapshot();
    try
      { An artifact-only unit has no authored heading to rewrite. }
      Edits := ComputeMoveEdits(Snap, MOV_GEN_URI, MOV_NEW2_URI, True,
        Snap.Revision, Err, nil);
      try
        AssertEquals('Generated refused', Int64(Ord(meGenerated)),
          Int64(Ord(Err)));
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

procedure TTestLspMoves.TestMoveStaleRevisionRefused;
var
  Frontend: TMovesScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ProgId, GenId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TMovesError;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ProgId, GenId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Input pinned to a revision the snapshot has moved past refuses. }
      Edits := ComputeMoveEdits(Snap, MOV_LIB_URI, MOV_NEW_URI, True,
        Snap.Revision + 1, Err, nil);
      try
        AssertEquals('Stale refused', Int64(Ord(meStale)),
          Int64(Ord(Err)));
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

procedure TTestLspMoves.TestMoveNeedsResourceOp;
var
  Frontend: TMovesScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ProgId, GenId: TFileId;
  Snap: TAnalysisSnapshot;
  Edits: TList<TRenameEdit>;
  Err: TMovesError;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ProgId, GenId);
  try
    Snap := Host.CreateSnapshot();
    try
      { A unit move entails a physical file move, so a client without
        resource-operation support is refused with an error. }
      Edits := ComputeMoveEdits(Snap, MOV_LIB_URI, MOV_NEW_URI, False,
        Snap.Revision, Err, nil);
      try
        AssertEquals('Resource op required',
          Int64(Ord(meNeedsResourceOp)), Int64(Ord(Err)));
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

procedure TTestLspMoves.TestDidRenameRefreshesHost;
var
  Frontend: TMovesScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ProgId, GenId, NewId: TFileId;
  RevBefore, RevAfter: Int64;
  Snap: TAnalysisSnapshot;
  FileIds: TList<TFileId>;
  I: Int;
  SawOld, SawNew: Boolean;
  Text: string;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ProgId, GenId);
  try
    RevBefore := Host.Revision;
    AssertTrue('Move applied',
      ApplyDidRenameFiles(Host, MOV_LIB_URI, MOV_NEW2_URI, 'blaise', 6, NewId));
    AssertTrue('New file ID assigned', NewId > 0);
    AssertTrue('New ID differs from old', NewId <> LibId);
    RevAfter := Host.Revision;
    AssertTrue('Revision advanced', RevAfter > RevBefore);
    Snap := Host.CreateSnapshot();
    try
      SawOld := False;
      SawNew := False;
      FileIds := Snap.GetAllFileIds();
      try
        for I := 0 to FileIds.Count - 1 do
        begin
          { Closed records linger in the store cache (the rename
            external-file precedent relies on it); what matters is that
            the old URI is no longer open while the new one is. }
          if (Snap.GetFileUri(FileIds[I]) = MOV_LIB_URI) and
            Snap.IsFileOpen(FileIds[I]) then
            SawOld := True;
          if (Snap.GetFileUri(FileIds[I]) = MOV_NEW2_URI) and
            Snap.IsFileOpen(FileIds[I]) then
            SawNew := True;
        end;
      finally
        FileIds.Free();
      end;
      AssertTrue('Old URI no longer open', not SawOld);
      AssertTrue('New URI present', SawNew);
      AssertTrue('New text preserved',
        Snap.GetFileText(NewId, Text) and (Text = MOV_LIB_TEXT));
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspMoves.TestDidRenameUnknownRefused;
var
  Frontend: TMovesScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ProgId, GenId, NewId: TFileId;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ProgId, GenId);
  try
    NewId := 0;
    AssertTrue('Unknown old URI refused',
      not ApplyDidRenameFiles(Host, 'file:///nope.pas', MOV_NEW2_URI,
        'blaise', 6, NewId));
    AssertEquals('No file ID assigned', Int64(0), Int64(NewId));
    AssertTrue('Same-URI move refused',
      not ApplyDidRenameFiles(Host, MOV_LIB_URI, MOV_LIB_URI, 'blaise', 6,
        NewId));
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspMoves.TestHandlerWillRenameDirect;
var
  Frontend: TMovesScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ProgId, GenId: TFileId;
  Snap: TAnalysisSnapshot;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TMovesHandler;
  HandlerIntf: ILspRequestHandler;
  Params: TJSONObject;
  CapsObj: TJSONObject;
  FileOpsNode: TJSONData;
  ClientCaps: TClientCapabilities;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ProgId, GenId);
  try
    Snap := Host.CreateSnapshot();
    try
      InStream := TMemoryInputStream.Create('');
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TMovesHandler.Create(Server);
          HandlerIntf := Handler;
          Server.Handler := HandlerIntf;
          Handler.Snapshot := Snap;
          Server.Documents.DidOpen(MOV_LIB_URI, 'blaise', 1, MOV_LIB_TEXT);
          Server.Documents.DidOpen(MOV_APP_URI, 'blaise', 2, MOV_APP_TEXT);
          Server.Documents.DidOpen(MOV_TEST_URI, 'blaise', 3, MOV_TEST_TEXT);

          CapsObj := TJSONObject.Create();
          try
            ClientCaps := TClientCapabilities.Create();
            try
              Handler.PopulateServerCapabilities(ClientCaps, CapsObj);
              FileOpsNode := CapsObj.FindPath('workspace.fileOperations');
              AssertTrue('fileOperations advertised', FileOpsNode <> nil);
              AssertTrue('willRename advertised',
                FileOpsNode.FindPath('willRename') <> nil);
              AssertTrue('didRename advertised',
                FileOpsNode.FindPath('didRename') <> nil);
              AssertTrue('Pas glob present',
                ScanContains(FileOpsNode.FormatJSON(), '**/*.pas'));
            finally
              ClientCaps.Free();
            end;
          finally
            CapsObj.Free();
          end;

          { Versioned client with resource operations: documentChanges. }
          Server.ClientCaps.SupportsVersionedDocumentChanges := True;
          Server.ClientCaps.SupportsResourceOperations := True;
          Params := BuildMoveParams(MOV_LIB_URI, MOV_NEW_URI);
          try
            AssertTrue('willRename handled',
              Handler.HandleRequest('workspace/willRenameFiles', Params, nil,
                Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertTrue('Move carries a result', Res <> nil);
              AssertEquals('Three edits', Int64(3), Int64(CountAllMoveEdits(Res)));
              AssertTrue('Every edit says newlib', AllMovesSay(Res, 'newlib'));
              AssertEquals('Library version attached', Int64(1),
                MoveDocVersion(Res, MOV_LIB_URI));
              AssertEquals('Main version attached', Int64(2),
                MoveDocVersion(Res, MOV_APP_URI));
              AssertEquals('Test version attached', Int64(3),
                MoveDocVersion(Res, MOV_TEST_URI));
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          { Plain client with resource operations: changes map. }
          Server.ClientCaps.SupportsVersionedDocumentChanges := False;
          Params := BuildMoveParams(MOV_LIB_URI, MOV_NEW_URI);
          try
            AssertTrue('willRename handled',
              Handler.HandleRequest('workspace/willRenameFiles', Params, nil,
                Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertTrue('Three edits in changes map',
                CountAllMoveEdits(Res) = 3);
              AssertTrue('No documentChanges key',
                (Res.FindPath('documentChanges') = nil) and
                (Res.FindPath('changes') <> nil));
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          { Client without resource operations: unit move is an error. }
          Server.ClientCaps.SupportsResourceOperations := False;
          Server.ClientCaps.SupportsVersionedDocumentChanges := True;
          Params := BuildMoveParams(MOV_LIB_URI, MOV_NEW_URI);
          try
            AssertTrue('willRename refused',
              not Handler.HandleRequest('workspace/willRenameFiles', Params,
                nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('Resource-op code',
                Int64(LSP_ERR_REQUEST_FAILED), Int64(ErrCode));
              AssertTrue('No result on refusal', Res = nil);
            finally
              if Res <> nil then
                Res.Free();
            end;
          finally
            Params.Free();
          end;
          Server.ClientCaps.SupportsResourceOperations := True;

          { Conflicting mapping: claimed null result, never a partial edit. }
          Host.ApplyDocumentOpen(MOV_CONFLICT_URI, 'blaise', 6,
            MOV_CONFLICT_TEXT);
          Snap.Free();
          Snap := Host.CreateSnapshot();
          Handler.Snapshot := Snap;
          Server.Documents.DidOpen(MOV_CONFLICT_URI, 'blaise', 6,
            MOV_CONFLICT_TEXT);
          Params := BuildMoveParams(MOV_LIB_URI, MOV_NEW_URI);
          try
            AssertTrue('conflict handled',
              Handler.HandleRequest('workspace/willRenameFiles', Params, nil,
                Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertTrue('Null edit on conflict', Res = nil);
            finally
              if Res <> nil then
                Res.Free();
            end;
          finally
            Params.Free();
          end;

          { Malformed input is invalid params. }
          Params := TJSONObject.Create();
          try
            AssertTrue('malformed refused',
              not Handler.HandleRequest('workspace/willRenameFiles', Params,
                nil, Res, ErrCode, ErrMsg));
            AssertEquals('Invalid params code',
              Int64(LSP_ERR_INVALID_PARAMS), Int64(ErrCode));
            if Res <> nil then
              Res.Free();
          finally
            Params.Free();
          end;

          { Unknown methods are not claimed. }
          Params := TJSONObject.Create();
          try
            AssertTrue('Unknown method declined',
              not Handler.HandleRequest('workspace/didRenameFiles', Params,
                nil, Res, ErrCode, ErrMsg));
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

procedure TTestLspMoves.TestTranscriptSupportedClient;
var
  Frontend: TMovesScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ProgId, GenId: TFileId;
  Snap: TAnalysisSnapshot;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TMovesHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  FoundInit, FoundMove: Boolean;
  CapsNode, FileOpsNode: TJSONData;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ProgId, GenId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Fully capable client: utf-8, versioned documentChanges and rename
        resource operations. }
      InputData :=
        FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"general":{"positionEncodings":["utf-8"]},"workspace":{"workspaceEdit":{"documentChanges":true,"resourceOperations":["rename"]}}}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + MOV_LIB_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(MOV_LIB_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + MOV_APP_URI + '","languageId":"blaise","version":2,"text":"' + JsonEscape(MOV_APP_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + MOV_TEST_URI + '","languageId":"blaise","version":3,"text":"' + JsonEscape(MOV_TEST_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":2,"method":"workspace/willRenameFiles","params":{"files":[{"oldUri":"' + MOV_LIB_URI + '","newUri":"' + MOV_NEW_URI + '"}]}}') +
        FrameMsg('{"jsonrpc":"2.0","id":3,"method":"shutdown","params":null}') +
        FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

      InStream := TMemoryInputStream.Create(InputData);
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TMovesHandler.Create(Server);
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
          FoundMove := False;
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
                FileOpsNode := CapsNode.FindPath('workspace.fileOperations');
                AssertTrue('fileOperations advertised', FileOpsNode <> nil);
                AssertTrue('willRename filter advertised',
                  FileOpsNode.FindPath('willRename.filters') <> nil);
                AssertTrue('didRename filter advertised',
                  FileOpsNode.FindPath('didRename.filters') <> nil);
                AssertTrue('utf-8 encoding negotiated',
                  (CapsNode.FindPath('positionEncoding') <> nil) and
                  (CapsNode.FindPath('positionEncoding').AsString = 'utf-8'));
                Msg.Result.Free();
                Msg.Result := nil;
                FoundInit := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
              begin
                AssertTrue('Move carries a result', Msg.Result <> nil);
                AssertEquals('Three versioned edits', Int64(3),
                  Int64(CountAllMoveEdits(Msg.Result)));
                AssertTrue('Every edit says newlib',
                  AllMovesSay(Msg.Result, 'newlib'));
                AssertEquals('Library version attached', Int64(1),
                  MoveDocVersion(Msg.Result, MOV_LIB_URI));
                Msg.Result.Free();
                Msg.Result := nil;
                FoundMove := True;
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
          AssertTrue('willRename response observed', FoundMove);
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

procedure TTestLspMoves.TestTranscriptReducedClient;
var
  Frontend: TMovesScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId, TestId, ProgId, GenId: TFileId;
  Snap: TAnalysisSnapshot;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TMovesHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  FoundMoveErr, FoundUnknownNull: Boolean;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId, TestId, ProgId, GenId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Minimal client: no position encoding, no documentChanges and no
        resource operations. A unit move is refused; an unknown file maps
        to a null edit rather than an unsafe one. }
      InputData :=
        FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + MOV_LIB_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(MOV_LIB_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + MOV_APP_URI + '","languageId":"blaise","version":2,"text":"' + JsonEscape(MOV_APP_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + MOV_TEST_URI + '","languageId":"blaise","version":3,"text":"' + JsonEscape(MOV_TEST_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":2,"method":"workspace/willRenameFiles","params":{"files":[{"oldUri":"' + MOV_LIB_URI + '","newUri":"' + MOV_NEW_URI + '"}]}}') +
        FrameMsg('{"jsonrpc":"2.0","id":3,"method":"workspace/willRenameFiles","params":{"files":[{"oldUri":"file:///nope.pas","newUri":"' + MOV_NEW2_URI + '"}]}}') +
        FrameMsg('{"jsonrpc":"2.0","id":4,"method":"shutdown","params":null}') +
        FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

      InStream := TMemoryInputStream.Create(InputData);
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TMovesHandler.Create(Server);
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
          FoundMoveErr := False;
          FoundUnknownNull := False;
          for I := 0 to Frames.Count - 1 do
          begin
            if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
              Continue;
            try
              if (Msg.Kind = jrkErrorResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
              begin
                AssertEquals('Unit move refused without resource ops',
                  Int64(LSP_ERR_REQUEST_FAILED), Int64(Msg.ErrorCode));
                FoundMoveErr := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(3)) then
              begin
                { A JSON null result parses to a jtNull node, not a nil:
                  both shapes mean "no edits". }
                AssertTrue('Unknown file maps to null',
                  (Msg.Result = nil) or (Msg.Result.JSONType = jtNull));
                if Msg.Result <> nil then
                  Msg.Result.Free();
                Msg.Result := nil;
                FoundUnknownNull := True;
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
          AssertTrue('Move error observed', FoundMoveErr);
          AssertTrue('Null edit observed', FoundUnknownNull);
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
  RegisterTest(TTestLspMoves);

end.
