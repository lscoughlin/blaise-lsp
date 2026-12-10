{
  blaise-lsp - Syntax-only folding and selection ranges (card F7) unit tests.

  Direct snapshot queries plus stdio transcripts. A full unit exercises
  section, declaration, block, comment and inactive folds; a truncated
  CRLF buffer with an emoji comment exercises safe recovery and
  Unicode-aware offsets. The resource files under
  src/test/resources/regions mirror the inline texts below.
}
unit Lsp.Test.Regions;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Server, Lsp.Project,
  Lsp.Facts, Lsp.Analysis, Lsp.Frontend, Lsp.Ide.Regions;

const
  REGIONS_UNIT_TEXT =
    'unit Regions;'#10 +
    'interface'#10 +
    'uses'#10 +
    '  SysUtils,'#10 +
    '  Classes;'#10 +
    'type'#10 +
    '  TShape = class'#10 +
    '  private'#10 +
    '    FSize: Int;'#10 +
    '  public'#10 +
    '    constructor Create(ASize: Int);'#10 +
    '    procedure Draw; virtual;'#10 +
    '    property Size: Int read FSize;'#10 +
    '  end;'#10 +
    'const'#10 +
    '  DefaultSize = 4;'#10 +
    'var'#10 +
    '  ShapeCount: Int;'#10 +
    '{ Block comment'#10 +
    '  spanning two lines. }'#10 +
    '// Line one'#10 +
    '// Line two'#10 +
    'procedure PaintShape(S: TShape);'#10 +
    'implementation'#10 +
    'uses Math;'#10 +
    'procedure PaintShape(S: TShape);'#10 +
    'var'#10 +
    '  I: Int;'#10 +
    'begin'#10 +
    '  for I := 0 to S.Size - 1 do'#10 +
    '  begin'#10 +
    '    if I > 0 then'#10 +
    '    begin'#10 +
    '      S.Draw();'#10 +
    '    end;'#10 +
    '  end;'#10 +
    '  try'#10 +
    '    S.Draw();'#10 +
    '  except'#10 +
    '    on E: Exception do'#10 +
    '      WriteLn(''fail'');'#10 +
    '  end;'#10 +
    '  case S.Size of'#10 +
    '    0: WriteLn(''empty'');'#10 +
    '  else'#10 +
    '    WriteLn(''big'');'#10 +
    '  end;'#10 +
    '  repeat'#10 +
    '    I := I - 1;'#10 +
    '  until I <= 0;'#10 +
    'end;'#10 +
    'constructor TShape.Create(ASize: Int);'#10 +
    'begin'#10 +
    '  FSize := ASize;'#10 +
    'end;'#10 +
    'procedure TShape.Draw;'#10 +
    'begin'#10 +
    'end;'#10 +
    'initialization'#10 +
    '  ShapeCount := 0;'#10 +
    'end.';

  { Truncated CRLF buffer: the implementation body never closes, so the
    open begin and the trailing sections contribute spans but no folds.
    Line 3 carries a 4-byte emoji (2 UTF-16 units) inside a comment run. }
  REGIONS_BROKEN_TEXT =
    'unit Broken;'#13#10 +
    'interface'#13#10 +
    'uses SysUtils;'#13#10 +
    '// smile '#$F0#$9F#$98#$80' here'#13#10 +
    '// second line'#13#10 +
    'procedure Half;'#13#10 +
    'implementation'#13#10 +
    'procedure Half;'#13#10 +
    'begin'#13#10 +
    '  // tail';

  REGIONS_INACTIVE_TEXT =
    'unit Inactive;'#10 +
    'interface'#10 +
    '{$IFDEF NEVER}'#10 +
    'type'#10 +
    '  THidden = class'#10 +
    '    procedure Gone;'#10 +
    '  end;'#10 +
    '{$ENDIF}'#10 +
    'type'#10 +
    '  TSeen = class'#10 +
    '    procedure Here;'#10 +
    '  end;'#10 +
    'implementation'#10 +
    'end.';

  REGIONS_UNIT_URI = 'file:///regions.pas';
  REGIONS_BROKEN_URI = 'file:///broken.pas';
  REGIONS_INACTIVE_URI = 'file:///inactive.pas';

type
  { Script frontend delegating syntax to the real Blaise lexer/parser and
    returning empty semantics: regions are syntax-only, so no name
    resolution is needed and none is reimplemented here. }
  TRegionsScriptFrontend = class(TObject, IAnalysisFrontend)
  public
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
  end;

  TTestLspRegions = class(TTestCase)
  private
    function OpenHost(out Host: TAnalysisHost; out UnitId, BrokenId, InactiveId: TFileId): TRegionsScriptFrontend;
    function RegOffset(const AText, ASub: string; ANth: Int): Int;
    function FindFold(AList: TList<TRegionFold>; AStart, AEnd: Int): Int;
    function HasFold(AList: TList<TRegionFold>; AStart, AEnd: Int; AKind: TFoldKind): Boolean;
    function CountKind(AList: TList<TRegionFold>; AKind: TFoldKind): Int;
    function HasSpan(AList: TList<TByteSpan>; AStart, AEnd: Int): Boolean;
    function JsonEscape(const S: string): string;
    function FrameMsg(const ABody: string): string;
    function ReadAllFrames(const AData: string): TStringList;
    procedure LineCharOfOffset(const AText: string; AOffset: Int; out ALine, AChar: Int);
    function BuildFoldParams(const AUri: string): TJSONObject;
    function BuildSelectionParams(const AUri: string; const ALines, AChars: array of Int): TJSONObject;
    function CollectFolds(AResult: TJSONData): TStringList;
    function HasFoldJson(AResult: TJSONData; AStart, AEnd: Int; const AKind: string): Boolean;
    function SelectionDepth(AResult: TJSONData; AIndex: Int): Int;
    function InnermostRange(AResult: TJSONData; AIndex: Int; out AStartLine, AStartChar, AEndLine, AEndChar: Int): Boolean;
  published
    procedure TestFoldsUnitStructure;
    procedure TestFoldsBlocksAndComments;
    procedure TestFoldsInactiveBranch;
    procedure TestFoldsIncompleteSafe;
    procedure TestSelectionGrowth;
    procedure TestSelectionCommentEmoji;
    procedure TestHandlerDirect;
    procedure TestTranscriptSupported;
    procedure TestTranscriptLineOnlyCrlfUnicode;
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

{ TRegionsScriptFrontend }

function TRegionsScriptFrontend.ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
  ATextRev: Int64; ADefines: TStringList;
  const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
var
  Provider: TSnapshotSourceProvider;
begin
  Provider := TSnapshotSourceProvider.Create();
  try
    Provider.SetOverlay(AFilePath, ASource);
    Result := TLspFrontend.ParseFileSyntax(AFileId, AFilePath, ASource, ATextRev, ADefines, Provider);
  finally
    Provider.Free();
  end;
end;

function TRegionsScriptFrontend.AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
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
  Result := TFileSemanticFacts.Create(AFileId, 'Regions', CtxId, ARev);
  Result.InterfaceFingerprint := 'regions-1';
  Result.ComputeInterfaceFingerprint();
end;

{ TTestLspRegions helpers }

function TTestLspRegions.OpenHost(out Host: TAnalysisHost; out UnitId, BrokenId, InactiveId: TFileId): TRegionsScriptFrontend;
begin
  Result := TRegionsScriptFrontend.Create();
  Host := TAnalysisHost.Create(Result);
  UnitId := Host.ApplyDocumentOpen(REGIONS_UNIT_URI, 'blaise', 1, REGIONS_UNIT_TEXT);
  BrokenId := Host.ApplyDocumentOpen(REGIONS_BROKEN_URI, 'blaise', 1, REGIONS_BROKEN_TEXT);
  InactiveId := Host.ApplyDocumentOpen(REGIONS_INACTIVE_URI, 'blaise', 1, REGIONS_INACTIVE_TEXT);
end;

function TTestLspRegions.RegOffset(const AText, ASub: string; ANth: Int): Int;
begin
  Result := ScanFind(AText, ASub, ANth);
end;

function TTestLspRegions.FindFold(AList: TList<TRegionFold>; AStart, AEnd: Int): Int;
var
  I: Int;
begin
  Result := -1;
  for I := 0 to AList.Count - 1 do
  begin
    if (AList[I].StartLine = AStart) and (AList[I].EndLine = AEnd) then
      Exit(I);
  end;
end;

function TTestLspRegions.HasFold(AList: TList<TRegionFold>; AStart, AEnd: Int; AKind: TFoldKind): Boolean;
var
  I: Int;
begin
  Result := False;
  for I := 0 to AList.Count - 1 do
  begin
    if (AList[I].StartLine = AStart) and (AList[I].EndLine = AEnd) and
      (AList[I].Kind = AKind) then
      Exit(True);
  end;
end;

function TTestLspRegions.CountKind(AList: TList<TRegionFold>; AKind: TFoldKind): Int;
var
  I: Int;
begin
  Result := 0;
  for I := 0 to AList.Count - 1 do
  begin
    if AList[I].Kind = AKind then
      Inc(Result);
  end;
end;

function TTestLspRegions.HasSpan(AList: TList<TByteSpan>; AStart, AEnd: Int): Boolean;
var
  I: Int;
begin
  Result := False;
  for I := 0 to AList.Count - 1 do
  begin
    if (AList[I].StartOffset = AStart) and (AList[I].EndOffset = AEnd) then
      Exit(True);
  end;
end;

function TTestLspRegions.JsonEscape(const S: string): String;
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

function TTestLspRegions.FrameMsg(const ABody: string): string;
begin
  Result := 'Content-Length: ' + IntToStr(Length(ABody)) + #13#10#13#10 + ABody;
end;

function TTestLspRegions.ReadAllFrames(const AData: string): TStringList;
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

{ LF-only helper for the ASCII unit fixture: CRLF/emoji expectations are
  pinned by hand in the Unicode tests below. }
procedure TTestLspRegions.LineCharOfOffset(const AText: string; AOffset: Int; out ALine, AChar: Int);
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

function TTestLspRegions.CollectFolds(AResult: TJSONData): TStringList;
var
  I: Int;
  Item, StartNode, EndNode, KindNode: TJSONData;
  Entry: string;
begin
  Result := TStringList.Create();
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  for I := 0 to TJSONArray(AResult).Count - 1 do
  begin
    Item := TJSONArray(AResult).Items[I];
    if (Item = nil) or (Item.JSONType <> jtObject) then
      Continue;
    StartNode := Item.FindPath('startLine');
    EndNode := Item.FindPath('endLine');
    KindNode := Item.FindPath('kind');
    if (StartNode = nil) or (EndNode = nil) then
      Continue;
    Entry := IntToStr(StartNode.AsInt64) + '-' + IntToStr(EndNode.AsInt64) + ':';
    if (KindNode <> nil) and (KindNode.JSONType = jtString) then
      Entry := Entry + KindNode.AsString
    else
      Entry := Entry + 'region';
    Result.Add(Entry);
  end;
end;

function TTestLspRegions.HasFoldJson(AResult: TJSONData; AStart, AEnd: Int; const AKind: string): Boolean;
var
  Folds: TStringList;
begin
  Folds := CollectFolds(AResult);
  try
    Result := Folds.IndexOf(IntToStr(AStart) + '-' + IntToStr(AEnd) + ':' + AKind) >= 0;
  finally
    Folds.Free();
  end;
end;

{ Depth of the nested selectionRange chain: innermost range counts 1. }
function TTestLspRegions.SelectionDepth(AResult: TJSONData; AIndex: Int): Int;
var
  Node, Parent: TJSONData;
begin
  Result := 0;
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  if (AIndex < 0) or (AIndex >= TJSONArray(AResult).Count) then
    Exit;
  Node := TJSONArray(AResult).Items[AIndex];
  while (Node <> nil) and (Node.JSONType = jtObject) do
  begin
    if Node.FindPath('range') = nil then
      Break;
    Result := Result + 1;
    Parent := Node.FindPath('parent');
    if (Parent <> nil) and (Parent.JSONType = jtObject) then
      Node := Parent
    else
      Break;
  end;
end;

function TTestLspRegions.InnermostRange(AResult: TJSONData; AIndex: Int; out AStartLine, AStartChar, AEndLine, AEndChar: Int): Boolean;
var
  Node, RangeNode, StartNode, EndNode: TJSONData;
begin
  Result := False;
  AStartLine := -1;
  AStartChar := -1;
  AEndLine := -1;
  AEndChar := -1;
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  if (AIndex < 0) or (AIndex >= TJSONArray(AResult).Count) then
    Exit;
  Node := TJSONArray(AResult).Items[AIndex];
  if (Node = nil) or (Node.JSONType <> jtObject) then
    Exit;
  RangeNode := Node.FindPath('range');
  if (RangeNode = nil) or (RangeNode.JSONType <> jtObject) then
    Exit;
  StartNode := RangeNode.FindPath('start');
  EndNode := RangeNode.FindPath('end');
  if (StartNode = nil) or (EndNode = nil) then
    Exit;
  AStartLine := Int(StartNode.FindPath('line').AsInt64);
  AStartChar := Int(StartNode.FindPath('character').AsInt64);
  AEndLine := Int(EndNode.FindPath('line').AsInt64);
  AEndChar := Int(EndNode.FindPath('character').AsInt64);
  Result := True;
end;

{ Published tests }

procedure TTestLspRegions.TestFoldsUnitStructure;
var
  Frontend: TRegionsScriptFrontend;
  Host: TAnalysisHost;
  UnitId, BrokenId, InactiveId: TFileId;
  Snap: TAnalysisSnapshot;
  Folds: TList<TRegionFold>;
  I: Int;
begin
  Frontend := OpenHost(Host, UnitId, BrokenId, InactiveId);
  try
    Snap := Host.CreateSnapshot();
    try
      Folds := FindFolds(Snap, UnitId);
      try
        AssertTrue('Unit has folds', Folds.Count > 0);
        for I := 0 to Folds.Count - 1 do
        begin
          AssertTrue('Fold starts before it ends',
            Folds[I].StartLine < Folds[I].EndLine);
          AssertTrue('Fold lines are non-negative', Folds[I].StartLine >= 0);
        end;
        AssertTrue('Interface section folds to implementation',
          HasFold(Folds, 1, 22, fkRegion));
        AssertTrue('Implementation section folds to initialization',
          HasFold(Folds, 23, 57, fkRegion));
        AssertTrue('Initialization folds to end of file',
          HasFold(Folds, 58, 60, fkRegion));
        AssertTrue('Class composite folds', HasFold(Folds, 6, 13, fkRegion));
        AssertTrue('Uses clause folds as imports',
          HasFold(Folds, 2, 4, fkImports));
        AssertTrue('Single-line implementation uses has no fold',
          FindFold(Folds, 24, 24) < 0);
        AssertTrue('PaintShape routine folds over its body',
          HasFold(Folds, 25, 50, fkRegion));
        AssertTrue('Create routine folds', HasFold(Folds, 51, 54, fkRegion));
        AssertTrue('Draw routine folds', HasFold(Folds, 55, 57, fkRegion));
        AssertEquals('Exactly one imports fold', Int64(1), Int64(CountKind(Folds, fkImports)));
      finally
        Folds.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspRegions.TestFoldsBlocksAndComments;
var
  Frontend: TRegionsScriptFrontend;
  Host: TAnalysisHost;
  UnitId, BrokenId, InactiveId: TFileId;
  Snap: TAnalysisSnapshot;
  Folds: TList<TRegionFold>;
begin
  Frontend := OpenHost(Host, UnitId, BrokenId, InactiveId);
  try
    Snap := Host.CreateSnapshot();
    try
      Folds := FindFolds(Snap, UnitId);
      try
        AssertTrue('Routine body block folds', HasFold(Folds, 28, 50, fkRegion));
        AssertTrue('Nested begin folds', HasFold(Folds, 30, 35, fkRegion));
        AssertTrue('Innermost begin folds', HasFold(Folds, 32, 34, fkRegion));
        AssertTrue('Try block folds', HasFold(Folds, 36, 41, fkRegion));
        AssertTrue('Case block folds', HasFold(Folds, 42, 46, fkRegion));
        AssertTrue('Repeat block folds', HasFold(Folds, 47, 49, fkRegion));
        AssertTrue('Adjacent block and line comments fold as one run',
          HasFold(Folds, 18, 21, fkComment));
        AssertEquals('Exactly one comment fold', Int64(1), Int64(CountKind(Folds, fkComment)));
      finally
        Folds.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspRegions.TestFoldsInactiveBranch;
var
  Frontend: TRegionsScriptFrontend;
  Host: TAnalysisHost;
  UnitId, BrokenId, InactiveId: TFileId;
  Snap: TAnalysisSnapshot;
  Folds: TList<TRegionFold>;
  I: Int;
  FoundInactive: Boolean;
begin
  Frontend := OpenHost(Host, UnitId, BrokenId, InactiveId);
  try
    Snap := Host.CreateSnapshot();
    try
      Folds := FindFolds(Snap, InactiveId);
      try
        AssertTrue('Inactive file has folds', Folds.Count > 0);
        FoundInactive := False;
        for I := 0 to Folds.Count - 1 do
        begin
          if (Folds[I].Kind = fkRegion) and (Folds[I].StartLine = 2) then
          begin
            FoundInactive := True;
            AssertTrue('Inactive fold covers the hidden class',
              Folds[I].EndLine >= 6);
          end;
        end;
        AssertTrue('Inactive branch folds as a region', FoundInactive);
        AssertTrue('Visible class still folds', HasFold(Folds, 9, 11, fkRegion));
      finally
        Folds.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspRegions.TestFoldsIncompleteSafe;
var
  Frontend: TRegionsScriptFrontend;
  Host: TAnalysisHost;
  UnitId, BrokenId, InactiveId: TFileId;
  Snap: TAnalysisSnapshot;
  Folds: TList<TRegionFold>;
  I: Int;
begin
  Frontend := OpenHost(Host, UnitId, BrokenId, InactiveId);
  try
    Snap := Host.CreateSnapshot();
    try
      Folds := FindFolds(Snap, BrokenId);
      try
        for I := 0 to Folds.Count - 1 do
        begin
          AssertTrue('Truncated fold starts before it ends',
            Folds[I].StartLine < Folds[I].EndLine);
          AssertTrue('Truncated fold stays in the buffer', Folds[I].EndLine <= 9);
        end;
        AssertTrue('Completed interface section still folds',
          HasFold(Folds, 1, 5, fkRegion));
        AssertTrue('Emoji comment run folds as one comment',
          HasFold(Folds, 3, 4, fkComment));
        AssertTrue('Unclosed begin contributes no fold',
          FindFold(Folds, 8, 9) < 0);
        AssertEquals('Truncated buffer yields exactly two folds',
          Int64(2), Int64(Folds.Count));
      finally
        Folds.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspRegions.TestSelectionGrowth;
var
  Frontend: TRegionsScriptFrontend;
  Host: TAnalysisHost;
  UnitId, BrokenId, InactiveId: TFileId;
  Snap: TAnalysisSnapshot;
  Chain: TList<TByteSpan>;
  DrawOff, DrawEnd, TextLen: Int;
  Text: string;
  I: Int;
begin
  Frontend := OpenHost(Host, UnitId, BrokenId, InactiveId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Second 'Draw' is the S.Draw() call inside the innermost begin. }
      DrawOff := RegOffset(REGIONS_UNIT_TEXT, 'Draw', 2);
      AssertTrue('Draw call found', DrawOff > 0);
      DrawEnd := DrawOff + Length('Draw');
      Chain := FindSelectionRanges(Snap, UnitId, DrawOff);
      try
        AssertTrue('Growth chain is nonempty', Chain.Count >= 5);
        AssertTrue('Chain starts at the name token',
          (Chain[0].StartOffset = DrawOff) and (Chain[0].EndOffset = DrawEnd));
        for I := 1 to Chain.Count - 1 do
        begin
          AssertTrue('Chain strictly contains the previous range',
            (Chain[I].StartOffset <= Chain[I - 1].StartOffset) and
            (Chain[I].EndOffset >= Chain[I - 1].EndOffset) and
            ((Chain[I].StartOffset < Chain[I - 1].StartOffset) or
             (Chain[I].EndOffset > Chain[I - 1].EndOffset)));
        end;
        { The 'end' keyword token ends before its semicolon, which is a
          separate token, so spans end after 'end' itself. }
        AssertTrue('Chain reaches the innermost begin block',
          HasSpan(Chain, RegOffset(REGIONS_UNIT_TEXT, 'begin', 3),
            ScanFind(REGIONS_UNIT_TEXT, 'end', 2) + Length('end')));
        AssertTrue('Chain reaches the PaintShape routine',
          HasSpan(Chain, RegOffset(REGIONS_UNIT_TEXT, 'procedure PaintShape(S: TShape);', 2),
            ScanFind(REGIONS_UNIT_TEXT, 'end', 6) + Length('end')));
        AssertTrue('Snapshot text is available', Snap.GetFileText(UnitId, Text));
        TextLen := Length(Text);
        AssertTrue('Chain ends at the whole file',
          (Chain[Chain.Count - 1].StartOffset = 0) and
          (Chain[Chain.Count - 1].EndOffset = TextLen));
      finally
        Chain.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspRegions.TestSelectionCommentEmoji;
var
  Frontend: TRegionsScriptFrontend;
  Host: TAnalysisHost;
  UnitId, BrokenId, InactiveId: TFileId;
  Snap: TAnalysisSnapshot;
  Chain: TList<TByteSpan>;
  Line3Start, EmojiOff: Int;
  Text: string;
begin
  Frontend := OpenHost(Host, UnitId, BrokenId, InactiveId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Line 3 is '// smile <emoji> here': 9 ASCII bytes, then the 4-byte
        emoji, so ' here' starts 13 bytes into the line. The query offset
        sits right after the emoji in byte space. }
      Line3Start := RegOffset(REGIONS_BROKEN_TEXT, '// smile ', 1);
      AssertTrue('Emoji comment found', Line3Start > 0);
      EmojiOff := Line3Start + 9 + 4;
      Chain := FindSelectionRanges(Snap, BrokenId, EmojiOff);
      try
        AssertEquals('Emoji chain: comment run, section, file',
          Int64(3), Int64(Chain.Count));
        AssertTrue('Chain starts at the comment run',
          (Chain[0].StartOffset = Line3Start) and
          (Chain[0].EndOffset = RegOffset(REGIONS_BROKEN_TEXT, '// second line', 1) +
           Length('// second line')));
        AssertTrue('Snapshot text is available', Snap.GetFileText(BrokenId, Text));
        AssertTrue('Chain ends at the whole file',
          (Chain[Chain.Count - 1].StartOffset = 0) and
          (Chain[Chain.Count - 1].EndOffset = Length(Text)));
      finally
        Chain.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

function TTestLspRegions.BuildFoldParams(const AUri: string): TJSONObject;
var
  TextDoc: TJSONObject;
begin
  Result := TJSONObject.Create();
  TextDoc := TJSONObject.Create();
  TextDoc.Add('uri', AUri);
  Result.Add('textDocument', TextDoc);
end;

function TTestLspRegions.BuildSelectionParams(const AUri: string; const ALines, AChars: array of Int): TJSONObject;
var
  TextDoc, PosObj: TJSONObject;
  PosArr: TJSONArray;
  I: Int;
begin
  Result := TJSONObject.Create();
  TextDoc := TJSONObject.Create();
  TextDoc.Add('uri', AUri);
  Result.Add('textDocument', TextDoc);
  PosArr := TJSONArray.Create();
  for I := 0 to Length(ALines) - 1 do
  begin
    PosObj := TJSONObject.Create();
    PosObj.Add('line', Int64(ALines[I]));
    PosObj.Add('character', Int64(AChars[I]));
    PosArr.Add(PosObj);
  end;
  Result.Add('positions', PosArr);
end;

procedure TTestLspRegions.TestHandlerDirect;
var
  Frontend: TRegionsScriptFrontend;
  Host: TAnalysisHost;
  UnitId, BrokenId, InactiveId: TFileId;
  Snap: TAnalysisSnapshot;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TRegionsHandler;
  HandlerIntf: ILspRequestHandler;
  Params: TJSONObject;
  CapsObj: TJSONObject;
  ClientCaps: TClientCapabilities;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  DrawLine, DrawChar, ClassLine, ClassChar: Int;
  Depth0: Int;
  SLine, SChar, ELine, EChar: Int;
  Lines: array of Int;
  Chars: array of Int;
begin
  Frontend := OpenHost(Host, UnitId, BrokenId, InactiveId);
  try
    Snap := Host.CreateSnapshot();
    try
      InStream := TMemoryInputStream.Create('');
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TRegionsHandler.Create(Server);
          HandlerIntf := Handler;
          Server.Handler := HandlerIntf;
          Handler.Snapshot := Snap;
          Server.Documents.DidOpen(REGIONS_UNIT_URI, 'blaise', 1, REGIONS_UNIT_TEXT);
          Server.Documents.DidOpen(REGIONS_BROKEN_URI, 'blaise', 1, REGIONS_BROKEN_TEXT);

          CapsObj := TJSONObject.Create();
          try
            ClientCaps := TClientCapabilities.Create();
            try
              Handler.PopulateServerCapabilities(ClientCaps, CapsObj);
              AssertTrue('foldingRangeProvider advertised',
                (CapsObj.FindPath('foldingRangeProvider') <> nil) and
                CapsObj.FindPath('foldingRangeProvider').AsBoolean);
              AssertTrue('selectionRangeProvider advertised',
                (CapsObj.FindPath('selectionRangeProvider') <> nil) and
                CapsObj.FindPath('selectionRangeProvider').AsBoolean);
            finally
              ClientCaps.Free();
            end;
          finally
            CapsObj.Free();
          end;

          { foldingRange over the unit. }
          Params := BuildFoldParams(REGIONS_UNIT_URI);
          try
            AssertTrue('foldingRange handled',
              Handler.HandleRequest('textDocument/foldingRange', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertTrue('Imports fold encoded',
                HasFoldJson(Res, 2, 4, 'imports'));
              AssertTrue('Comment fold encoded',
                HasFoldJson(Res, 18, 21, 'comment'));
              AssertTrue('Region fold carries no kind',
                HasFoldJson(Res, 1, 22, 'region'));
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          { selectionRange with two positions: the Draw call and the
            class keyword. }
          LineCharOfOffset(REGIONS_UNIT_TEXT, RegOffset(REGIONS_UNIT_TEXT, 'Draw', 2), DrawLine, DrawChar);
          LineCharOfOffset(REGIONS_UNIT_TEXT, RegOffset(REGIONS_UNIT_TEXT, 'class', 1), ClassLine, ClassChar);
          SetLength(Lines, 2);
          SetLength(Chars, 2);
          Lines[0] := DrawLine;
          Chars[0] := DrawChar;
          Lines[1] := ClassLine;
          Chars[1] := ClassChar;
          Params := BuildSelectionParams(REGIONS_UNIT_URI, Lines, Chars);
          try
            AssertTrue('selectionRange handled',
              Handler.HandleRequest('textDocument/selectionRange', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertEquals('One entry per position', Int64(2), Int64(TJSONArray(Res).Count));
              Depth0 := SelectionDepth(Res, 0);
              AssertTrue('Draw call grows through blocks to the file', Depth0 >= 5);
              AssertEquals('Class keyword grows to class, section, file',
                Int64(4), Int64(SelectionDepth(Res, 1)));
              AssertTrue('Innermost range read', InnermostRange(Res, 0, SLine, SChar, ELine, EChar));
              AssertEquals('Innermost starts on the Draw line', Int64(DrawLine), Int64(SLine));
              AssertEquals('Innermost starts at the Draw name', Int64(DrawChar), Int64(SChar));
              AssertEquals('Innermost ends after the name', Int64(DrawChar + 4), Int64(EChar));
            finally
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

procedure TTestLspRegions.TestTranscriptSupported;
var
  Frontend: TRegionsScriptFrontend;
  Host: TAnalysisHost;
  UnitId, BrokenId, InactiveId: TFileId;
  Snap: TAnalysisSnapshot;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TRegionsHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  FoundFold, FoundSel: Boolean;
  DrawLine, DrawChar, ClassLine, ClassChar: Int;
  SLine, SChar, ELine, EChar: Int;
begin
  Frontend := OpenHost(Host, UnitId, BrokenId, InactiveId);
  try
    Snap := Host.CreateSnapshot();
    try
      LineCharOfOffset(REGIONS_UNIT_TEXT, RegOffset(REGIONS_UNIT_TEXT, 'Draw', 2), DrawLine, DrawChar);
      LineCharOfOffset(REGIONS_UNIT_TEXT, RegOffset(REGIONS_UNIT_TEXT, 'class', 1), ClassLine, ClassChar);
      InputData :=
        FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"general":{"positionEncodings":["utf-8"]}}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + REGIONS_UNIT_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(REGIONS_UNIT_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/foldingRange","params":{"textDocument":{"uri":"' + REGIONS_UNIT_URI + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":3,"method":"textDocument/selectionRange","params":{"textDocument":{"uri":"' + REGIONS_UNIT_URI + '"},"positions":[{"line":' + IntToStr(DrawLine) + ',"character":' + IntToStr(DrawChar) + '},{"line":' + IntToStr(ClassLine) + ',"character":' + IntToStr(ClassChar) + '}]}}') +
        FrameMsg('{"jsonrpc":"2.0","id":4,"method":"shutdown","params":null}') +
        FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

      InStream := TMemoryInputStream.Create(InputData);
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TRegionsHandler.Create(Server);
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
          FoundFold := False;
          FoundSel := False;
          for I := 0 to Frames.Count - 1 do
          begin
            if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
              Continue;
            try
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
              begin
                AssertTrue('Folding response carries a result', Msg.Result <> nil);
                AssertTrue('Imports fold in transcript',
                  HasFoldJson(Msg.Result, 2, 4, 'imports'));
                AssertTrue('Comment fold in transcript',
                  HasFoldJson(Msg.Result, 18, 21, 'comment'));
                AssertTrue('Section fold in transcript',
                  HasFoldJson(Msg.Result, 1, 22, 'region'));
                Msg.Result.Free();
                Msg.Result := nil;
                FoundFold := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(3)) then
              begin
                AssertTrue('Selection response carries a result', Msg.Result <> nil);
                AssertEquals('Two entries for two positions',
                  Int64(2), Int64(TJSONArray(Msg.Result).Count));
                AssertTrue('Draw chain reaches the file',
                  SelectionDepth(Msg.Result, 0) >= 5);
                AssertEquals('Class chain depth',
                  Int64(4), Int64(SelectionDepth(Msg.Result, 1)));
                AssertTrue('Innermost range read',
                  InnermostRange(Msg.Result, 0, SLine, SChar, ELine, EChar));
                AssertEquals('Innermost starts at Draw', Int64(DrawChar), Int64(SChar));
                AssertEquals('Innermost ends after Draw', Int64(DrawChar + 4), Int64(EChar));
                Msg.Result.Free();
                Msg.Result := nil;
                FoundSel := True;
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
          AssertTrue('Folding response observed', FoundFold);
          AssertTrue('Selection response observed', FoundSel);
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

procedure TTestLspRegions.TestTranscriptLineOnlyCrlfUnicode;
var
  Frontend: TRegionsScriptFrontend;
  Host: TAnalysisHost;
  UnitId, BrokenId, InactiveId: TFileId;
  Snap: TAnalysisSnapshot;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TRegionsHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I, Folds: Int;
  FoundFold, FoundSel: Boolean;
  SLine, SChar, ELine, EChar: Int;
begin
  Frontend := OpenHost(Host, UnitId, BrokenId, InactiveId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Line-only folding client on the truncated CRLF buffer with an
        emoji comment. Positions use the default UTF-16 encoding, where
        the emoji counts two units: ' here' starts at character 11. }
      InputData :=
        FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"textDocument":{"foldingRange":{"lineFoldingOnly":true}}}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + REGIONS_BROKEN_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(REGIONS_BROKEN_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/foldingRange","params":{"textDocument":{"uri":"' + REGIONS_BROKEN_URI + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":3,"method":"textDocument/selectionRange","params":{"textDocument":{"uri":"' + REGIONS_BROKEN_URI + '"},"positions":[{"line":3,"character":11}]}}') +
        FrameMsg('{"jsonrpc":"2.0","id":4,"method":"shutdown","params":null}') +
        FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

      InStream := TMemoryInputStream.Create(InputData);
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TRegionsHandler.Create(Server);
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
          FoundFold := False;
          FoundSel := False;
          for I := 0 to Frames.Count - 1 do
          begin
            if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
              Continue;
            try
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
              begin
                AssertTrue('Folding response carries a result', Msg.Result <> nil);
                Folds := TJSONArray(Msg.Result).Count;
                AssertEquals('Only completed folds on truncated input',
                  Int64(2), Int64(Folds));
                AssertTrue('Section lines survive truncation',
                  HasFoldJson(Msg.Result, 1, 5, 'region'));
                AssertTrue('Emoji comment run folds by line',
                  HasFoldJson(Msg.Result, 3, 4, 'comment'));
                Msg.Result.Free();
                Msg.Result := nil;
                FoundFold := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(3)) then
              begin
                AssertTrue('Selection response carries a result', Msg.Result <> nil);
                AssertEquals('One entry for one position',
                  Int64(1), Int64(TJSONArray(Msg.Result).Count));
                AssertEquals('Comment, section, file', Int64(3),
                  Int64(SelectionDepth(Msg.Result, 0)));
                AssertTrue('Innermost range read',
                  InnermostRange(Msg.Result, 0, SLine, SChar, ELine, EChar));
                AssertEquals('Comment run starts at line 3 char 0', Int64(3), Int64(SLine));
                AssertEquals('Comment run starts at char 0', Int64(0), Int64(SChar));
                AssertEquals('Comment run ends on line 4', Int64(4), Int64(ELine));
                AssertEquals('Comment run ends after the text', Int64(14), Int64(EChar));
                Msg.Result.Free();
                Msg.Result := nil;
                FoundSel := True;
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
          AssertTrue('Folding response observed', FoundFold);
          AssertTrue('Selection response observed', FoundSel);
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
  RegisterTest(TTestLspRegions);

end.
