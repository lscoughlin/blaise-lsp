{
  blaise-lsp - Hierarchy provider tests (card F6).

  Direct snapshot queries and stdio transcripts. A call graph with two
  Render overloads checks call-site ranges and direction: incoming calls
  group callers, outgoing calls group callees, and a virtual Draw call
  additionally lists the overriding members as possible targets. An
  interface with two implementations checks ancestor direction through
  supertypes and subtypes. A rename edit drops an item's identity while
  a comment edit keeps it with refreshed spans. The resource files under
  src/test/resources/hierarchy mirror the inline texts below.
}
unit Lsp.Test.Hierarchy;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Server, Lsp.Project,
  Lsp.Facts, Lsp.Analysis, Lsp.Ide.Hierarchy;

const
  HIER_LIB_TEXT =
    'unit HierLib;'#10 +
    'interface'#10 +
    'procedure Render(Value: Int); overload;'#10 +
    'procedure Render(Value: Int; Width: Int); overload;'#10 +
    'procedure RunAll;'#10 +
    'type'#10 +
    '  IDevice = interface'#10 +
    '    procedure Draw;'#10 +
    '  end;'#10 +
    '  TRed = class(TObject, IDevice)'#10 +
    '  public'#10 +
    '    procedure Draw; override;'#10 +
    '  end;'#10 +
    '  TBlue = class(TObject, IDevice)'#10 +
    '  public'#10 +
    '    procedure Draw; override;'#10 +
    '  end;'#10 +
    'implementation'#10 +
    'procedure RunAll;'#10 +
    'begin'#10 +
    '  Render(1);'#10 +
    '  Render(1, 2);'#10 +
    'end;'#10 +
    'procedure TRed.Draw;'#10 +
    'begin'#10 +
    'end;'#10 +
    'procedure TBlue.Draw;'#10 +
    'begin'#10 +
    'end;'#10 +
    'end.'#10;

  HIER_APP_TEXT =
    'program HierApp;'#10 +
    'uses HierLib;'#10 +
    'var'#10 +
    '  R: IDevice;'#10 +
    'begin'#10 +
    '  Render(3);'#10 +
    '  RunAll;'#10 +
    '  R.Draw;'#10 +
    '  Bogus;'#10 +
    '  Ambig;'#10 +
    'end.'#10;

  HIER_LIB_RENAMED_TEXT =
    'unit HierLib;'#10 +
    'interface'#10 +
    'procedure Paint(Value: Int); overload;'#10 +
    'procedure Paint(Value: Int; Width: Int); overload;'#10 +
    'procedure RunAll;'#10 +
    'type'#10 +
    '  IDevice = interface'#10 +
    '    procedure Draw;'#10 +
    '  end;'#10 +
    '  TRed = class(TObject, IDevice)'#10 +
    '  public'#10 +
    '    procedure Draw; override;'#10 +
    '  end;'#10 +
    '  TBlue = class(TObject, IDevice)'#10 +
    '  public'#10 +
    '    procedure Draw; override;'#10 +
    '  end;'#10 +
    'implementation'#10 +
    'procedure RunAll;'#10 +
    'begin'#10 +
    '  Paint(1);'#10 +
    '  Paint(1, 2);'#10 +
    'end;'#10 +
    'procedure TRed.Draw;'#10 +
    'begin'#10 +
    'end;'#10 +
    'procedure TBlue.Draw;'#10 +
    'begin'#10 +
    'end.'#10 +
    'end.'#10;

  HIER_APP_RENAMED_TEXT =
    'program HierApp;'#10 +
    'uses HierLib;'#10 +
    'var'#10 +
    '  R: IDevice;'#10 +
    'begin'#10 +
    '  Paint(3);'#10 +
    '  RunAll;'#10 +
    '  R.Draw;'#10 +
    '  Bogus;'#10 +
    '  Ambig;'#10 +
    'end.'#10;

  HIER_LIB_URI = 'file:///hierlib.pas';
  HIER_APP_URI = 'file:///hierapp.pas';

type
  { Scripted frontend deriving fixed fact shapes from the open buffer
    text. Declaration, reference and edge spans are computed from the
    same texts the tests query, so every offset is exact; a renamed
    buffer (Render to Paint) yields renamed keys so a stale identity
    genuinely stops resolving. Call edges carry call-site spans and the
    virtual flag, type relations link each implementation to its
    interface. Real name resolution stays the compiler frontend's job. }
  THierarchyScriptFrontend = class(TObject, IAnalysisFrontend)
  public
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
  end;

  TTestLspHierarchy = class(TTestCase)
  private
    function OpenStandardHost(out Host: TAnalysisHost; out LibId, AppId: TFileId): THierarchyScriptFrontend;
    function HierOffset(const AText, ASub: string; ANth: Int): Int;
    function HasItemKey(AList: TList<THierarchyItem>; const AKey: string): Boolean;
    function HasLinkKey(AList: TList<THierarchyLink>; const AKey: string): Boolean;
    function LinkFor(AList: TList<THierarchyLink>; const AKey: string): THierarchyLink;
    function LinkHasRange(ALink: THierarchyLink; AStart: Int): Boolean;
    function JsonEscape(const S: string): string;
    function FrameMsg(const ABody: string): string;
    function ReadAllFrames(const AData: string): TStringList;
    procedure LineCharOfOffset(const AText: string; AOffset: Int; out ALine, AChar: Int);
    function BuildPrepareParams(const AUri: string; ALine, AChar: Int): TJSONObject;
    function BuildItemParams(const ADeclKey: string; AFileId: TFileId): TJSONObject;
    function CountArray(AResult: TJSONData): Int;
    function ItemKeyAt(AResult: TJSONData; AIndex: Int): string;
    function ItemNameAt(AResult: TJSONData; AIndex: Int): string;
    function ItemDetailAt(AResult: TJSONData; AIndex: Int): string;
    function ItemKindAt(AResult: TJSONData; AIndex: Int): Int64;
    function ItemDataKeyAt(AResult: TJSONData; AIndex: Int): string;
    function ItemDataFileAt(AResult: TJSONData; AIndex: Int): Int64;
    function LinkOtherKeyAt(AResult: TJSONData; AIndex: Int; AIncoming: Boolean): string;
    function LinkRangeCountAt(AResult: TJSONData; AIndex: Int; AIncoming: Boolean): Int;
    function LinkRangeStartAt(AResult: TJSONData; ALinkIdx, ARangeIdx: Int; AIncoming: Boolean; out ALine, AChar: Int): Boolean;
    function ItemSelectionStartAt(AResult: TJSONData; AIndex: Int; out ALine, AChar: Int): Boolean;
    procedure FreeLinks(AList: TList<THierarchyLink>);
  published
    procedure TestPrepareCallOverloadDistinct;
    procedure TestPrepareOnDeclaration;
    procedure TestPrepareZeroSpanRoutineUsesNameSpan;
    procedure TestUnboundPrepareYieldsEmpty;
    procedure TestIncomingDirectionAndRanges;
    procedure TestOutgoingDirectionAndRanges;
    procedure TestVirtualTargets;
    procedure TestTypeAncestors;
    procedure TestTypeDescendants;
    procedure TestRecheckAfterEdit;
    procedure TestHandlerPrepareAndFollowupsDirect;
    procedure TestTranscriptSupported;
    procedure TestTranscriptReduced;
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

function MakeHierSpan(const AText, ASub: string; ANth: Int): TByteSpan;
var
  P: Int;
begin
  P := ScanFind(AText, ASub, ANth);
  Result := MakeByteSpan(P, P + Length(ASub));
end;

procedure AddHierDecl(AFacts: TFileSemanticFacts; const AKey, AName: string;
  AKind: TSemanticDeclKind; const ASpan: TByteSpan; const ASignature, AOwner: string;
  AIsVirtual, AIsOverride: Boolean);
var
  D: TSemanticDecl;
begin
  D.DeclKey := AKey;
  D.FileId := AFacts.FileId;
  D.UnitName := AFacts.UnitName;
  D.OwnerName := AOwner;
  D.Name := AName;
  D.Signature := ASignature;
  D.TypeName := '';
  D.DocComment := '';
  D.GenericOriginUnit := '';
  D.GenericOriginKey := '';
  D.Kind := AKind;
  D.Visibility := svPublic;
  D.IsInterfaceSection := True;
  D.IsStatic := False;
  D.IsVirtual := AIsVirtual;
  D.IsOverride := AIsOverride;
  D.IsExternal := False;
  D.IsFromArtifactOnly := False;
  D.Span := ASpan;
  D.NameSpan := ASpan;
  D.Line := 1;
  D.Col := 1;
  D.ImplDeclKey := '';
  D.IntfDeclKey := '';
  AFacts.Decls.Add(D);
end;

procedure AddHierRef(AFacts: TFileSemanticFacts; const AName, ATarget: string;
  AKind: TSemanticRefKind; const ASpan: TByteSpan; AIsVirtualCall: Boolean);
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
  R.IsVirtualCall := AIsVirtualCall;
  AFacts.Refs.Add(R);
end;

procedure AddHierEdge(AFacts: TFileSemanticFacts; const ACallerKey, ACalleeKey: string;
  const ASpan: TByteSpan; AIsVirtual: Boolean);
var
  E: TSemanticCallEdge;
begin
  E.CallerDeclKey := ACallerKey;
  E.CalleeDeclKey := ACalleeKey;
  E.FileId := AFacts.FileId;
  E.UnitName := AFacts.UnitName;
  E.Span := ASpan;
  E.Line := 1;
  E.Col := 1;
  E.IsVirtual := AIsVirtual;
  AFacts.CallEdges.Add(E);
end;

procedure AddHierTypeRel(AFacts: TFileSemanticFacts; const ASubKey, ASuperKey,
  ASubName, ASuperName: string);
var
  T: TSemanticTypeRel;
begin
  T.SubTypeKey := ASubKey;
  T.SuperTypeKey := ASuperKey;
  T.SubName := ASubName;
  T.SuperName := ASuperName;
  T.UnitName := AFacts.UnitName;
  T.IsInterfaceImpl := True;
  AFacts.TypeRels.Add(T);
end;

{ THierarchyScriptFrontend }

function THierarchyScriptFrontend.ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
  ATextRev: Int64; ADefines: TStringList;
  const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
begin
  Result := TFileSyntaxFacts.Create(AFileId, AFilePath, ATextRev);
  Result.IsUnit := not EndsWithStr(AFilePath, 'hierapp.pas');
  if EndsWithStr(AFilePath, 'hierlib.pas') then
    Result.ModuleName := 'HierLib'
  else
    Result.ModuleName := 'HierApp';
end;

function THierarchyScriptFrontend.AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
  AContext: TCompilationContext;
  const AOverlays: TDictionary<string, string>;
  ARev: Int64): TFileSemanticFacts;
var
  CtxId: string;
  RN: string;
begin
  if AContext <> nil then
    CtxId := AContext.ContextId
  else
    CtxId := 'default';
  if EndsWithStr(AFilePath, 'hierlib.pas') then
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'HierLib', CtxId, ARev);
    if ScanContains(ASource, 'Paint') then
      RN := 'Paint'
    else
      RN := 'Render';
    Result.InterfaceFingerprint := 'hier-lib-1';
    AddHierDecl(Result, 'HierLib', 'HierLib', sdkUnit,
      MakeHierSpan(ASource, 'HierLib', 1), '', '', False, False);
    AddHierDecl(Result, 'HierLib.' + RN + '$1', RN, sdkProcedure,
      MakeHierSpan(ASource, RN, 1),
      'procedure ' + RN + '(Value: Int); overload;', '', False, False);
    AddHierDecl(Result, 'HierLib.' + RN + '$2', RN, sdkProcedure,
      MakeHierSpan(ASource, RN, 2),
      'procedure ' + RN + '(Value: Int; Width: Int); overload;', '', False, False);
    AddHierDecl(Result, 'HierLib.RunAll', 'RunAll', sdkProcedure,
      MakeHierSpan(ASource, 'RunAll', 1), 'procedure RunAll;', '', False, False);
    AddHierDecl(Result, 'HierLib.IDevice', 'IDevice', sdkInterface,
      MakeHierSpan(ASource, 'IDevice', 1), '', '', False, False);
    AddHierDecl(Result, 'HierLib.IDevice.Draw', 'Draw', sdkMethod,
      MakeHierSpan(ASource, 'Draw', 1), 'procedure Draw;', 'IDevice', True, False);
    AddHierDecl(Result, 'HierLib.TRed', 'TRed', sdkClass,
      MakeHierSpan(ASource, 'TRed', 1), '', '', False, False);
    AddHierDecl(Result, 'HierLib.TRed.Draw', 'Draw', sdkMethod,
      MakeHierSpan(ASource, 'Draw', 2), 'procedure Draw; override;', 'TRed', False, True);
    AddHierDecl(Result, 'HierLib.TBlue', 'TBlue', sdkClass,
      MakeHierSpan(ASource, 'TBlue', 1), '', '', False, False);
    AddHierDecl(Result, 'HierLib.TBlue.Draw', 'Draw', sdkMethod,
      MakeHierSpan(ASource, 'Draw', 3), 'procedure Draw; override;', 'TBlue', False, True);
    AddHierRef(Result, RN, 'HierLib.' + RN + '$1', srkCall,
      MakeHierSpan(ASource, RN, 3), False);
    AddHierRef(Result, RN, 'HierLib.' + RN + '$2', srkCall,
      MakeHierSpan(ASource, RN, 4), False);
    AddHierEdge(Result, 'HierLib.RunAll', 'HierLib.' + RN + '$1',
      MakeHierSpan(ASource, RN, 3), False);
    AddHierEdge(Result, 'HierLib.RunAll', 'HierLib.' + RN + '$2',
      MakeHierSpan(ASource, RN, 4), False);
    AddHierTypeRel(Result, 'HierLib.TRed', 'HierLib.IDevice', 'TRed', 'IDevice');
    AddHierTypeRel(Result, 'HierLib.TBlue', 'HierLib.IDevice', 'TBlue', 'IDevice');
  end
  else
  begin
    Result := TFileSemanticFacts.Create(AFileId, 'HierApp', CtxId, ARev);
    if ScanContains(ASource, 'Paint') then
      RN := 'Paint'
    else
      RN := 'Render';
    Result.InterfaceFingerprint := 'hier-app-1';
    AddHierDecl(Result, 'HierApp', 'HierApp', sdkProgram,
      MakeHierSpan(ASource, 'HierApp', 1), '', '', False, False);
    AddHierRef(Result, 'HierLib', 'HierLib', srkUnitRef,
      MakeHierSpan(ASource, 'HierLib', 1), False);
    AddHierRef(Result, RN, 'HierLib.' + RN + '$1', srkCall,
      MakeHierSpan(ASource, RN, 1), False);
    AddHierRef(Result, 'RunAll', 'HierLib.RunAll', srkCall,
      MakeHierSpan(ASource, 'RunAll', 1), False);
    AddHierRef(Result, 'Draw', 'HierLib.IDevice.Draw', srkCall,
      MakeHierSpan(ASource, 'Draw', 1), True);
    AddHierRef(Result, 'Bogus', '', srkUnresolved,
      MakeHierSpan(ASource, 'Bogus', 1), False);
    AddHierRef(Result, 'Ambig', 'HierLib.Render$1', srkAmbiguous,
      MakeHierSpan(ASource, 'Ambig', 1), False);
    AddHierEdge(Result, 'HierApp', 'HierLib.' + RN + '$1',
      MakeHierSpan(ASource, RN, 1), False);
    AddHierEdge(Result, 'HierApp', 'HierLib.RunAll',
      MakeHierSpan(ASource, 'RunAll', 1), False);
    AddHierEdge(Result, 'HierApp', 'HierLib.IDevice.Draw',
      MakeHierSpan(ASource, 'Draw', 1), True);
  end;
  Result.ComputeInterfaceFingerprint();
end;

{ TTestLspHierarchy helpers }

function TTestLspHierarchy.OpenStandardHost(out Host: TAnalysisHost; out LibId, AppId: TFileId): THierarchyScriptFrontend;
begin
  Result := THierarchyScriptFrontend.Create();
  Host := TAnalysisHost.Create(Result);
  LibId := Host.ApplyDocumentOpen(HIER_LIB_URI, 'blaise', 1, HIER_LIB_TEXT);
  AppId := Host.ApplyDocumentOpen(HIER_APP_URI, 'blaise', 1, HIER_APP_TEXT);
end;

function TTestLspHierarchy.HierOffset(const AText, ASub: string; ANth: Int): Int;
begin
  Result := ScanFind(AText, ASub, ANth);
end;

function TTestLspHierarchy.HasItemKey(AList: TList<THierarchyItem>; const AKey: string): Boolean;
var
  I: Int;
begin
  Result := False;
  for I := 0 to AList.Count - 1 do
  begin
    if AList[I].DeclKey = AKey then
      Exit(True);
  end;
end;

function TTestLspHierarchy.HasLinkKey(AList: TList<THierarchyLink>; const AKey: string): Boolean;
var
  I: Int;
begin
  Result := False;
  for I := 0 to AList.Count - 1 do
  begin
    if AList[I].Other.DeclKey = AKey then
      Exit(True);
  end;
end;

function TTestLspHierarchy.LinkFor(AList: TList<THierarchyLink>; const AKey: string): THierarchyLink;
var
  I: Int;
begin
  Result := nil;
  for I := 0 to AList.Count - 1 do
  begin
    if AList[I].Other.DeclKey = AKey then
      Exit(AList[I]);
  end;
end;

function TTestLspHierarchy.LinkHasRange(ALink: THierarchyLink; AStart: Int): Boolean;
var
  I: Int;
begin
  Result := False;
  if ALink = nil then
    Exit;
  for I := 0 to ALink.Ranges.Count - 1 do
  begin
    if ALink.Ranges[I].StartOffset = AStart then
      Exit(True);
  end;
end;

procedure TTestLspHierarchy.FreeLinks(AList: TList<THierarchyLink>);
var
  I: Int;
begin
  if AList = nil then
    Exit;
  for I := 0 to AList.Count - 1 do
    AList[I].Free();
  AList.Free();
end;

function TTestLspHierarchy.JsonEscape(const S: string): string;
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

function TTestLspHierarchy.FrameMsg(const ABody: string): string;
begin
  Result := 'Content-Length: ' + IntToStr(Length(ABody)) + #13#10#13#10 + ABody;
end;

function TTestLspHierarchy.ReadAllFrames(const AData: string): TStringList;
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

procedure TTestLspHierarchy.LineCharOfOffset(const AText: string; AOffset: Int; out ALine, AChar: Int);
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

function TTestLspHierarchy.BuildPrepareParams(const AUri: string; ALine, AChar: Int): TJSONObject;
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

function TTestLspHierarchy.BuildItemParams(const ADeclKey: string; AFileId: TFileId): TJSONObject;
var
  ItemObj, DataObj: TJSONObject;
begin
  Result := TJSONObject.Create();
  ItemObj := TJSONObject.Create();
  DataObj := TJSONObject.Create();
  DataObj.Add('declKey', ADeclKey);
  DataObj.Add('fileId', Int64(AFileId));
  ItemObj.Add('data', DataObj);
  Result.Add('item', ItemObj);
end;

function TTestLspHierarchy.CountArray(AResult: TJSONData): Int;
begin
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit(0);
  Result := TJSONArray(AResult).Count;
end;

function TTestLspHierarchy.ItemKeyAt(AResult: TJSONData; AIndex: Int): string;
var
  Item: TJSONData;
begin
  Result := '';
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  if (AIndex < 0) or (AIndex >= TJSONArray(AResult).Count) then
    Exit;
  Item := TJSONArray(AResult).Items[AIndex];
  if (Item = nil) or (Item.JSONType <> jtObject) then
    Exit;
  if (Item.FindPath('data') <> nil) and (Item.FindPath('data.declKey') <> nil) then
    Result := Item.FindPath('data.declKey').AsString;
end;

function TTestLspHierarchy.ItemNameAt(AResult: TJSONData; AIndex: Int): string;
var
  Item, Node: TJSONData;
begin
  Result := '';
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  if (AIndex < 0) or (AIndex >= TJSONArray(AResult).Count) then
    Exit;
  Item := TJSONArray(AResult).Items[AIndex];
  if (Item = nil) or (Item.JSONType <> jtObject) then
    Exit;
  Node := Item.FindPath('name');
  if (Node <> nil) and (Node.JSONType = jtString) then
    Result := Node.AsString;
end;

function TTestLspHierarchy.ItemDetailAt(AResult: TJSONData; AIndex: Int): string;
var
  Item, Node: TJSONData;
begin
  Result := '';
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  if (AIndex < 0) or (AIndex >= TJSONArray(AResult).Count) then
    Exit;
  Item := TJSONArray(AResult).Items[AIndex];
  if (Item = nil) or (Item.JSONType <> jtObject) then
    Exit;
  Node := Item.FindPath('detail');
  if (Node <> nil) and (Node.JSONType = jtString) then
    Result := Node.AsString;
end;

function TTestLspHierarchy.ItemKindAt(AResult: TJSONData; AIndex: Int): Int64;
var
  Item, Node: TJSONData;
begin
  Result := -1;
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  if (AIndex < 0) or (AIndex >= TJSONArray(AResult).Count) then
    Exit;
  Item := TJSONArray(AResult).Items[AIndex];
  if (Item = nil) or (Item.JSONType <> jtObject) then
    Exit;
  Node := Item.FindPath('kind');
  if (Node <> nil) and (Node.JSONType = jtNumber) then
    Result := Node.AsInt64;
end;

function TTestLspHierarchy.ItemDataKeyAt(AResult: TJSONData; AIndex: Int): string;
begin
  Result := ItemKeyAt(AResult, AIndex);
end;

function TTestLspHierarchy.ItemDataFileAt(AResult: TJSONData; AIndex: Int): Int64;
var
  Item, Node: TJSONData;
begin
  Result := 0;
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  if (AIndex < 0) or (AIndex >= TJSONArray(AResult).Count) then
    Exit;
  Item := TJSONArray(AResult).Items[AIndex];
  if (Item = nil) or (Item.JSONType <> jtObject) then
    Exit;
  Node := Item.FindPath('data.fileId');
  if (Node <> nil) and (Node.JSONType = jtNumber) then
    Result := Node.AsInt64;
end;

function TTestLspHierarchy.LinkOtherKeyAt(AResult: TJSONData; AIndex: Int; AIncoming: Boolean): string;
var
  Link, Other: TJSONData;
  Side: string;
begin
  Result := '';
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  if (AIndex < 0) or (AIndex >= TJSONArray(AResult).Count) then
    Exit;
  Link := TJSONArray(AResult).Items[AIndex];
  if (Link = nil) or (Link.JSONType <> jtObject) then
    Exit;
  if AIncoming then
    Side := 'from'
  else
    Side := 'to';
  Other := Link.FindPath(Side);
  if (Other = nil) or (Other.JSONType <> jtObject) then
    Exit;
  if Other.FindPath('data.declKey') <> nil then
    Result := Other.FindPath('data.declKey').AsString;
end;

function TTestLspHierarchy.LinkRangeCountAt(AResult: TJSONData; AIndex: Int; AIncoming: Boolean): Int;
var
  Link, Ranges: TJSONData;
begin
  Result := 0;
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  if (AIndex < 0) or (AIndex >= TJSONArray(AResult).Count) then
    Exit;
  Link := TJSONArray(AResult).Items[AIndex];
  if (Link = nil) or (Link.JSONType <> jtObject) then
    Exit;
  if AIncoming then
    Ranges := Link.FindPath('fromRanges')
  else
    Ranges := Link.FindPath('toRanges');
  if (Ranges <> nil) and (Ranges.JSONType = jtArray) then
    Result := TJSONArray(Ranges).Count;
end;

function TTestLspHierarchy.ItemSelectionStartAt(AResult: TJSONData; AIndex: Int; out ALine, AChar: Int): Boolean;
var
  Item, SelObj, StartObj, LineNode, CharNode: TJSONData;
begin
  Result := False;
  ALine := 0;
  AChar := 0;
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  if (AIndex < 0) or (AIndex >= TJSONArray(AResult).Count) then
    Exit;
  Item := TJSONArray(AResult).Items[AIndex];
  if (Item = nil) or (Item.JSONType <> jtObject) then
    Exit;
  SelObj := Item.FindPath('selectionRange');
  if (SelObj = nil) or (SelObj.JSONType <> jtObject) then
    Exit;
  StartObj := SelObj.FindPath('start');
  if (StartObj = nil) or (StartObj.JSONType <> jtObject) then
    Exit;
  LineNode := StartObj.FindPath('line');
  CharNode := StartObj.FindPath('character');
  if (LineNode = nil) or (CharNode = nil) then
    Exit;
  ALine := Int(LineNode.AsInt64);
  AChar := Int(CharNode.AsInt64);
  Result := True;
end;

function TTestLspHierarchy.LinkRangeStartAt(AResult: TJSONData; ALinkIdx, ARangeIdx: Int; AIncoming: Boolean; out ALine, AChar: Int): Boolean;
var
  Link, Ranges, RangeObj, StartObj, LineNode, CharNode: TJSONData;
  Side: string;
begin
  Result := False;
  ALine := 0;
  AChar := 0;
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  if (ALinkIdx < 0) or (ALinkIdx >= TJSONArray(AResult).Count) then
    Exit;
  Link := TJSONArray(AResult).Items[ALinkIdx];
  if (Link = nil) or (Link.JSONType <> jtObject) then
    Exit;
  if AIncoming then
    Side := 'fromRanges'
  else
    Side := 'toRanges';
  Ranges := Link.FindPath(Side);
  if (Ranges = nil) or (Ranges.JSONType <> jtArray) then
    Exit;
  if (ARangeIdx < 0) or (ARangeIdx >= TJSONArray(Ranges).Count) then
    Exit;
  RangeObj := TJSONArray(Ranges).Items[ARangeIdx];
  if (RangeObj = nil) or (RangeObj.JSONType <> jtObject) then
    Exit;
  StartObj := RangeObj.FindPath('start');
  if (StartObj = nil) or (StartObj.JSONType <> jtObject) then
    Exit;
  LineNode := StartObj.FindPath('line');
  CharNode := StartObj.FindPath('character');
  if (LineNode = nil) or (CharNode = nil) then
    Exit;
  ALine := Int(LineNode.AsInt64);
  AChar := Int(CharNode.AsInt64);
  Result := True;
end;

{ Published tests }

procedure TTestLspHierarchy.TestPrepareCallOverloadDistinct;
var
  Frontend: THierarchyScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Items: TList<THierarchyItem>;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { First overload call site: the $1 declaration only. }
      Items := PrepareCallHierarchy(Snap, AppId, HierOffset(HIER_APP_TEXT, 'Render', 1));
      try
        AssertEquals('One item for the $1 call', Int64(1), Int64(Items.Count));
        AssertTrue('Item names Render', Items[0].Name = 'Render');
        AssertTrue('Item is the $1 overload', Items[0].DeclKey = 'HierLib.Render$1');
        AssertTrue('Detail carries the authored signature',
          Items[0].Detail = 'procedure Render(Value: Int); overload;');
        AssertTrue('Item carries its declaration span',
          Items[0].Span.StartOffset = HierOffset(HIER_LIB_TEXT, 'Render', 1));
      finally
        Items.Free();
      end;
      { Second overload call site in the library body: the $2 declaration. }
      Items := PrepareCallHierarchy(Snap, LibId, HierOffset(HIER_LIB_TEXT, 'Render', 4));
      try
        AssertEquals('One item for the $2 call', Int64(1), Int64(Items.Count));
        AssertTrue('Item is the $2 overload', Items[0].DeclKey = 'HierLib.Render$2');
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

procedure TTestLspHierarchy.TestPrepareOnDeclaration;
var
  Frontend: THierarchyScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Items: TList<THierarchyItem>;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { From the declaration name itself the same identity resolves. }
      Items := PrepareCallHierarchy(Snap, LibId, HierOffset(HIER_LIB_TEXT, 'Render', 1));
      try
        AssertEquals('Declaration name prepares one item', Int64(1), Int64(Items.Count));
        AssertTrue('Declaration resolves to $1', Items[0].DeclKey = 'HierLib.Render$1');
      finally
        Items.Free();
      end;
      Items := PrepareCallHierarchy(Snap, LibId, HierOffset(HIER_LIB_TEXT, 'IDevice', 1));
      try
        AssertEquals('Interface name prepares one item', Int64(1), Int64(Items.Count));
        AssertTrue('Interface resolves by key', Items[0].DeclKey = 'HierLib.IDevice');
        AssertTrue('Interface item names IDevice', Items[0].Name = 'IDevice');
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

procedure TTestLspHierarchy.TestPrepareZeroSpanRoutineUsesNameSpan;
var
  Frontend: THierarchyScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Sem: TFileSemanticFacts;
  Items: TList<THierarchyItem>;
  D: TSemanticDecl;
  I: Int;
  Found: Boolean;
begin
  { The real frontend publishes zero routine extents until compiler
    tooling spans land; the authored name span must still prepare. }
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Sem := Snap.GetSemantics(LibId);
      AssertTrue('Library semantics present', Sem <> nil);
      Found := False;
      for I := 0 to Sem.Decls.Count - 1 do
      begin
        if Sem.Decls[I].DeclKey = 'HierLib.Render$1' then
        begin
          D := Sem.Decls[I];
          D.Span := MakeByteSpan(0, 0);
          Sem.Decls[I] := D;
          Found := True;
          Break;
        end;
      end;
      AssertTrue('Render$1 decl present', Found);
      Items := PrepareCallHierarchy(Snap, LibId, HierOffset(HIER_LIB_TEXT, 'Render', 1));
      try
        AssertEquals('Zero-span routine still prepares one item', Int64(1), Int64(Items.Count));
        AssertTrue('Zero-span routine resolves to $1', Items[0].DeclKey = 'HierLib.Render$1');
        AssertTrue('Item range falls back to the name span',
          (Items[0].Span.StartOffset = D.NameSpan.StartOffset) and
          (Items[0].Span.EndOffset = D.NameSpan.EndOffset));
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

procedure TTestLspHierarchy.TestUnboundPrepareYieldsEmpty;
var
  Frontend: THierarchyScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Items: TList<THierarchyItem>;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Items := PrepareCallHierarchy(Snap, AppId, HierOffset(HIER_APP_TEXT, 'Bogus', 1));
      try
        AssertEquals('Unresolved reference yields nothing', Int64(0), Int64(Items.Count));
      finally
        Items.Free();
      end;
      Items := PrepareCallHierarchy(Snap, AppId, HierOffset(HIER_APP_TEXT, 'Ambig', 1));
      try
        AssertEquals('Ambiguous reference yields nothing', Int64(0), Int64(Items.Count));
      finally
        Items.Free();
      end;
      Items := PrepareCallHierarchy(Snap, AppId, 0);
      try
        AssertEquals('Whitespace outside every span yields nothing', Int64(0), Int64(Items.Count));
      finally
        Items.Free();
      end;
      Items := PrepareTypeHierarchy(Snap, AppId, HierOffset(HIER_APP_TEXT, 'Bogus', 1));
      try
        AssertEquals('Unresolved type prepare yields nothing', Int64(0), Int64(Items.Count));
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

procedure TTestLspHierarchy.TestIncomingDirectionAndRanges;
var
  Frontend: THierarchyScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Links: TList<THierarchyLink>;
  L: THierarchyLink;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Incoming calls point at callers: the $1 overload is called from
        both the application and RunAll. }
      Links := FindIncomingHierarchy(Snap, 'HierLib.Render$1');
      try
        AssertEquals('Two callers of the $1 overload', Int64(2), Int64(Links.Count));
        AssertTrue('Application is a caller', HasLinkKey(Links, 'HierApp'));
        AssertTrue('RunAll is a caller', HasLinkKey(Links, 'HierLib.RunAll'));
        L := LinkFor(Links, 'HierApp');
        AssertTrue('Application call site range is exact',
          LinkHasRange(L, HierOffset(HIER_APP_TEXT, 'Render', 1)));
        AssertTrue('Application call site lives in the application',
          L.RangesFile = AppId);
        L := LinkFor(Links, 'HierLib.RunAll');
        AssertTrue('RunAll call site range is exact',
          LinkHasRange(L, HierOffset(HIER_LIB_TEXT, 'Render', 3)));
        AssertTrue('RunAll call site lives in the library', L.RangesFile = LibId);
      finally
        FreeLinks(Links);
      end;
      { The $2 overload has a single caller: direction distinguishes the
        overloads. }
      Links := FindIncomingHierarchy(Snap, 'HierLib.Render$2');
      try
        AssertEquals('One caller of the $2 overload', Int64(1), Int64(Links.Count));
        AssertTrue('Only RunAll calls $2', HasLinkKey(Links, 'HierLib.RunAll'));
        L := LinkFor(Links, 'HierLib.RunAll');
        AssertTrue('RunAll $2 call site range is exact',
          LinkHasRange(L, HierOffset(HIER_LIB_TEXT, 'Render', 4)));
      finally
        FreeLinks(Links);
      end;
      { Unknown keys have no callers rather than invented ones. }
      Links := FindIncomingHierarchy(Snap, 'HierLib.NoSuch');
      try
        AssertEquals('Unknown key yields no callers', Int64(0), Int64(Links.Count));
      finally
        FreeLinks(Links);
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspHierarchy.TestOutgoingDirectionAndRanges;
var
  Frontend: THierarchyScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Links: TList<THierarchyLink>;
  L: THierarchyLink;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Outgoing calls point at callees: RunAll calls both overloads. }
      Links := FindOutgoingHierarchy(Snap, 'HierLib.RunAll');
      try
        AssertEquals('RunAll calls both overloads', Int64(2), Int64(Links.Count));
        AssertTrue('RunAll reaches $1', HasLinkKey(Links, 'HierLib.Render$1'));
        AssertTrue('RunAll reaches $2', HasLinkKey(Links, 'HierLib.Render$2'));
        L := LinkFor(Links, 'HierLib.Render$1');
        AssertTrue('$1 call site range is exact',
          LinkHasRange(L, HierOffset(HIER_LIB_TEXT, 'Render', 3)));
        L := LinkFor(Links, 'HierLib.Render$2');
        AssertTrue('$2 call site range is exact',
          LinkHasRange(L, HierOffset(HIER_LIB_TEXT, 'Render', 4)));
      finally
        FreeLinks(Links);
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspHierarchy.TestVirtualTargets;
var
  Frontend: THierarchyScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Links: TList<THierarchyLink>;
  L: THierarchyLink;
  DrawSite: Int;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      DrawSite := HierOffset(HIER_APP_TEXT, 'Draw', 1);
      { The virtual call binds to the interface method, and the outgoing
        set additionally lists both overrides as possible targets. }
      Links := FindOutgoingHierarchy(Snap, 'HierApp');
      try
        AssertTrue('Static interface target present',
          HasLinkKey(Links, 'HierLib.IDevice.Draw'));
        AssertTrue('TRed override is a possible target',
          HasLinkKey(Links, 'HierLib.TRed.Draw'));
        AssertTrue('TBlue override is a possible target',
          HasLinkKey(Links, 'HierLib.TBlue.Draw'));
        L := LinkFor(Links, 'HierLib.TRed.Draw');
        AssertTrue('Override target carries the virtual call site',
          LinkHasRange(L, DrawSite));
        AssertTrue('Virtual call site lives in the application',
          L.RangesFile = AppId);
        L := LinkFor(Links, 'HierLib.TBlue.Draw');
        AssertTrue('Second override carries the same call site',
          LinkHasRange(L, DrawSite));
        L := LinkFor(Links, 'HierLib.IDevice.Draw');
        AssertTrue('Static target carries the call site too',
          LinkHasRange(L, DrawSite));
      finally
        FreeLinks(Links);
      end;
      { The virtual call binds to the interface, so no direct edge names
        an override as its callee. }
      Links := FindIncomingHierarchy(Snap, 'HierLib.TRed.Draw');
      try
        AssertEquals('No direct incoming call names the override', Int64(0), Int64(Links.Count));
      finally
        FreeLinks(Links);
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspHierarchy.TestTypeAncestors;
var
  Frontend: THierarchyScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Items: TList<THierarchyItem>;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Supertypes walk toward the ancestor: each implementation names
        the interface. }
      Items := FindSupertypeItems(Snap, 'HierLib.TRed');
      try
        AssertEquals('TRed has one supertype', Int64(1), Int64(Items.Count));
        AssertTrue('TRed ancestor is IDevice', Items[0].DeclKey = 'HierLib.IDevice');
        AssertTrue('Ancestor item names IDevice', Items[0].Name = 'IDevice');
      finally
        Items.Free();
      end;
      Items := FindSupertypeItems(Snap, 'HierLib.TBlue');
      try
        AssertEquals('TBlue has one supertype', Int64(1), Int64(Items.Count));
        AssertTrue('TBlue ancestor is IDevice', Items[0].DeclKey = 'HierLib.IDevice');
      finally
        Items.Free();
      end;
      Items := FindSupertypeItems(Snap, 'HierLib.IDevice');
      try
        AssertEquals('The interface itself has no supertype', Int64(0), Int64(Items.Count));
      finally
        Items.Free();
      end;
      { Preparing a type hierarchy on a routine yields nothing. }
      Items := PrepareTypeHierarchy(Snap, LibId, HierOffset(HIER_LIB_TEXT, 'Render', 1));
      try
        AssertEquals('Routine prepare yields no type item', Int64(0), Int64(Items.Count));
      finally
        Items.Free();
      end;
      { Preparing on the interface name yields the typed item. }
      Items := PrepareTypeHierarchy(Snap, LibId, HierOffset(HIER_LIB_TEXT, 'IDevice', 1));
      try
        AssertEquals('Interface prepare yields one item', Int64(1), Int64(Items.Count));
        AssertTrue('Prepared item is the interface', Items[0].DeclKey = 'HierLib.IDevice');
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

procedure TTestLspHierarchy.TestTypeDescendants;
var
  Frontend: THierarchyScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  Items: TList<THierarchyItem>;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      Items := FindSubtypeItems(Snap, 'HierLib.IDevice');
      try
        AssertEquals('Interface has two subtypes', Int64(2), Int64(Items.Count));
        AssertTrue('TRed is a subtype', HasItemKey(Items, 'HierLib.TRed'));
        AssertTrue('TBlue is a subtype', HasItemKey(Items, 'HierLib.TBlue'));
      finally
        Items.Free();
      end;
      Items := FindSubtypeItems(Snap, 'HierLib.TRed');
      try
        AssertEquals('An implementation has no subtypes', Int64(0), Int64(Items.Count));
      finally
        Items.Free();
      end;
      Items := FindSubtypeItems(Snap, 'HierLib.NoSuch');
      try
        AssertEquals('Unknown key yields no subtypes', Int64(0), Int64(Items.Count));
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

procedure TTestLspHierarchy.TestRecheckAfterEdit;
var
  Frontend: THierarchyScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  SnapA, SnapB, SnapC: TAnalysisSnapshot;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
  Item: THierarchyItem;
  Items: TList<THierarchyItem>;
  Links: TList<THierarchyLink>;
  OldStart, CommentText: string;
  Shift: Int;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    OldStart := '';
    SnapA := Host.CreateSnapshot();
    try
      AssertTrue('Old identity resolves before the edit',
        RecheckHierarchyItem(SnapA, 'HierLib.Render$1', LibId, Item));
      AssertTrue('Rechecked span matches the declaration',
        Item.Span.StartOffset = HierOffset(HIER_LIB_TEXT, 'Render', 1));
      OldStart := IntToStr(Item.Span.StartOffset);
    finally
      SnapA.Free();
    end;
    { Comment-only edit: the key survives with refreshed spans. }
    CommentText := '// hierarchy note'#10 + HIER_LIB_TEXT;
    Shift := Length('// hierarchy note') + 1;
    Changes[0].HasRange := False;
    Changes[0].NewText := CommentText;
    AssertTrue('Comment edit applies', Host.ApplyDocumentChange(HIER_LIB_URI, 2, Changes, peUtf16, Err));
    SnapB := Host.CreateSnapshot();
    try
      AssertTrue('Identity survives a comment edit',
        RecheckHierarchyItem(SnapB, 'HierLib.Render$1', LibId, Item));
      AssertTrue('Span shifts by the comment line: ' + OldStart,
        Item.Span.StartOffset = HierOffset(HIER_LIB_TEXT, 'Render', 1) + Shift);
      Links := FindIncomingHierarchy(SnapB, 'HierLib.Render$1');
      try
        AssertEquals('Callers survive a comment edit', Int64(2), Int64(Links.Count));
        AssertTrue('Library call site shifts too',
          LinkHasRange(LinkFor(Links, 'HierLib.RunAll'),
            HierOffset(HIER_LIB_TEXT, 'Render', 3) + Shift));
      finally
        FreeLinks(Links);
      end;
    finally
      SnapB.Free();
    end;
    { Rename the routine in both files: the old key drops out everywhere. }
    Changes[0].HasRange := False;
    Changes[0].NewText := HIER_LIB_RENAMED_TEXT;
    AssertTrue('Library rename applies', Host.ApplyDocumentChange(HIER_LIB_URI, 3, Changes, peUtf16, Err));
    Changes[0].HasRange := False;
    Changes[0].NewText := HIER_APP_RENAMED_TEXT;
    AssertTrue('Application rename applies', Host.ApplyDocumentChange(HIER_APP_URI, 2, Changes, peUtf16, Err));
    SnapC := Host.CreateSnapshot();
    try
      AssertTrue('Stale identity fails the recheck',
        not RecheckHierarchyItem(SnapC, 'HierLib.Render$1', LibId, Item));
      AssertTrue('Renamed identity resolves',
        RecheckHierarchyItem(SnapC, 'HierLib.Paint$1', LibId, Item));
      AssertTrue('Renamed declaration carries the new spelling', Item.Name = 'Paint');
      Items := PrepareCallHierarchy(SnapC, LibId, HierOffset(HIER_LIB_RENAMED_TEXT, 'Paint', 3));
      try
        AssertEquals('Renamed call site prepares the new key', Int64(1), Int64(Items.Count));
        AssertTrue('Prepared item is Paint$1', Items[0].DeclKey = 'HierLib.Paint$1');
      finally
        Items.Free();
      end;
      Items := PrepareCallHierarchy(SnapC, AppId, HierOffset(HIER_APP_RENAMED_TEXT, 'Paint', 1));
      try
        AssertEquals('Renamed application call prepares the new key', Int64(1), Int64(Items.Count));
        AssertTrue('Application item is Paint$1', Items[0].DeclKey = 'HierLib.Paint$1');
      finally
        Items.Free();
      end;
      Links := FindIncomingHierarchy(SnapC, 'HierLib.Render$1');
      try
        AssertEquals('Stale key has no callers after the rename', Int64(0), Int64(Links.Count));
      finally
        FreeLinks(Links);
      end;
    finally
      SnapC.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspHierarchy.TestHandlerPrepareAndFollowupsDirect;
var
  Frontend: THierarchyScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: THierarchyHandler;
  HandlerIntf: ILspRequestHandler;
  Doc: TDocumentRecord;
  LspPos: TLspPosition;
  Params: TJSONObject;
  CapsObj: TJSONObject;
  ClientCaps: TClientCapabilities;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  LineNum, CharNum: Int;
  EchoKey: string;
  EchoFile: Int64;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      InStream := TMemoryInputStream.Create('');
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := THierarchyHandler.Create(Server);
          HandlerIntf := Handler;
          Server.Handler := HandlerIntf;
          Handler.Snapshot := Snap;
          Server.Documents.DidOpen(HIER_LIB_URI, 'blaise', 1, HIER_LIB_TEXT);
          Server.Documents.DidOpen(HIER_APP_URI, 'blaise', 1, HIER_APP_TEXT);

          CapsObj := TJSONObject.Create();
          try
            ClientCaps := TClientCapabilities.Create();
            try
              Handler.PopulateServerCapabilities(ClientCaps, CapsObj);
              AssertTrue('callHierarchyProvider advertised',
                (CapsObj.FindPath('callHierarchyProvider') <> nil) and
                (CapsObj.FindPath('callHierarchyProvider').JSONType = jtBoolean) and
                CapsObj.FindPath('callHierarchyProvider').AsBoolean);
              AssertTrue('typeHierarchyProvider advertised',
                (CapsObj.FindPath('typeHierarchyProvider') <> nil) and
                (CapsObj.FindPath('typeHierarchyProvider').JSONType = jtBoolean) and
                CapsObj.FindPath('typeHierarchyProvider').AsBoolean);
            finally
              ClientCaps.Free();
            end;
          finally
            CapsObj.Free();
          end;

          { prepareCallHierarchy at the $1 call site. }
          Doc := Server.Documents.GetDocument(Server.Documents.FindByUri(HIER_APP_URI));
          LspPos := Doc.LineIndex.OffsetToPosition(HierOffset(HIER_APP_TEXT, 'Render', 1), peUtf16);
          Params := BuildPrepareParams(HIER_APP_URI, LspPos.Line, LspPos.Character);
          try
            AssertTrue('prepareCallHierarchy handled',
              Handler.HandleRequest('textDocument/prepareCallHierarchy', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertEquals('One prepared item', Int64(1), Int64(CountArray(Res)));
              AssertTrue('Prepared name is Render', ItemNameAt(Res, 0) = 'Render');
              AssertTrue('Prepared kind is Function', ItemKindAt(Res, 0) = 12);
              AssertTrue('Prepared detail carries the signature',
                ItemDetailAt(Res, 0) = 'procedure Render(Value: Int); overload;');
              EchoKey := ItemDataKeyAt(Res, 0);
              EchoFile := ItemDataFileAt(Res, 0);
              AssertTrue('Identity round-trips the declaration key',
                EchoKey = 'HierLib.Render$1');
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          { incomingCalls echoes the prepared identity back: the echoed
            file must equal the library snapshot file or the follow-up
            answers nothing (see the stale case below). }
          AssertTrue('Echoed file is the library snapshot file', EchoFile = Int64(LibId));
          Params := BuildItemParams(EchoKey, LibId);
          try
            AssertTrue('incomingCalls handled',
              Handler.HandleRequest('callHierarchy/incomingCalls', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertEquals('Two callers', Int64(2), Int64(CountArray(Res)));
              AssertTrue('First caller is the application',
                LinkOtherKeyAt(Res, 0, True) = 'HierApp');
              AssertTrue('Second caller is RunAll',
                LinkOtherKeyAt(Res, 1, True) = 'HierLib.RunAll');
              AssertTrue('Caller ranges are present',
                (LinkRangeCountAt(Res, 0, True) > 0) and (LinkRangeCountAt(Res, 1, True) > 0));
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          { outgoingCalls for RunAll reaches both overloads. }
          Params := BuildItemParams('HierLib.RunAll', LibId);
          try
            AssertTrue('outgoingCalls handled',
              Handler.HandleRequest('callHierarchy/outgoingCalls', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertEquals('Two callees', Int64(2), Int64(CountArray(Res)));
              AssertTrue('First callee is $1',
                LinkOtherKeyAt(Res, 0, False) = 'HierLib.Render$1');
              AssertTrue('Second callee is $2',
                LinkOtherKeyAt(Res, 1, False) = 'HierLib.Render$2');
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          { prepareTypeHierarchy on the interface, then both directions. }
          LineCharOfOffset(HIER_LIB_TEXT, HierOffset(HIER_LIB_TEXT, 'IDevice', 1), LineNum, CharNum);
          Params := BuildPrepareParams(HIER_LIB_URI, LineNum, CharNum);
          try
            AssertTrue('prepareTypeHierarchy handled',
              Handler.HandleRequest('textDocument/prepareTypeHierarchy', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertEquals('One type item', Int64(1), Int64(CountArray(Res)));
              AssertTrue('Type kind is Interface', ItemKindAt(Res, 0) = 11);
              AssertTrue('Type item is IDevice',
                ItemDataKeyAt(Res, 0) = 'HierLib.IDevice');
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          Params := BuildItemParams('HierLib.TRed', LibId);
          try
            AssertTrue('supertypes handled',
              Handler.HandleRequest('typeHierarchy/supertypes', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertEquals('One supertype', Int64(1), Int64(CountArray(Res)));
              AssertTrue('Supertype is IDevice', ItemKeyAt(Res, 0) = 'HierLib.IDevice');
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          Params := BuildItemParams('HierLib.IDevice', LibId);
          try
            AssertTrue('subtypes handled',
              Handler.HandleRequest('typeHierarchy/subtypes', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertEquals('Two subtypes', Int64(2), Int64(CountArray(Res)));
              AssertTrue('First subtype is TBlue', ItemKeyAt(Res, 0) = 'HierLib.TBlue');
              AssertTrue('Second subtype is TRed', ItemKeyAt(Res, 1) = 'HierLib.TRed');
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          { A stale identity yields an empty array, not a location. }
          Params := BuildItemParams('HierLib.Render$1', AppId);
          try
            AssertTrue('Stale follow-up handled',
              Handler.HandleRequest('callHierarchy/incomingCalls', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertEquals('Stale identity yields nothing', Int64(0), Int64(CountArray(Res)));
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;
          Params := BuildItemParams('HierLib.NoSuch', LibId);
          try
            AssertTrue('Unknown key handled',
              Handler.HandleRequest('typeHierarchy/subtypes', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('Unknown key yields nothing', Int64(0), Int64(CountArray(Res)));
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

procedure TTestLspHierarchy.TestTranscriptSupported;
var
  Frontend: THierarchyScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: THierarchyHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  FoundCaps, FoundPrep, FoundIn, FoundOut, FoundTypePrep, FoundSuper, FoundSub: Boolean;
  LineNum, CharNum: Int;
  RLine, RChar: Int;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Default UTF-16 client: prepare, both call directions, type
        prepare, and both type directions. }
      LineCharOfOffset(HIER_APP_TEXT, HierOffset(HIER_APP_TEXT, 'Render', 1), LineNum, CharNum);
      InputData :=
        FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + HIER_LIB_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(HIER_LIB_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + HIER_APP_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(HIER_APP_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/prepareCallHierarchy","params":{"textDocument":{"uri":"' + HIER_APP_URI + '"},"position":{"line":' + IntToStr(LineNum) + ',"character":' + IntToStr(CharNum) + '}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":3,"method":"callHierarchy/incomingCalls","params":{"item":{"data":{"declKey":"HierLib.Render$1","fileId":' + IntToStr(LibId) + '}}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":4,"method":"callHierarchy/outgoingCalls","params":{"item":{"data":{"declKey":"HierLib.RunAll","fileId":' + IntToStr(LibId) + '}}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":5,"method":"textDocument/prepareTypeHierarchy","params":{"textDocument":{"uri":"' + HIER_LIB_URI + '"},"position":{"line":6,"character":4}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":6,"method":"typeHierarchy/supertypes","params":{"item":{"data":{"declKey":"HierLib.TRed","fileId":' + IntToStr(LibId) + '}}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":7,"method":"typeHierarchy/subtypes","params":{"item":{"data":{"declKey":"HierLib.IDevice","fileId":' + IntToStr(LibId) + '}}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":8,"method":"shutdown","params":null}') +
        FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

      InStream := TMemoryInputStream.Create(InputData);
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := THierarchyHandler.Create(Server);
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
          FoundCaps := False;
          FoundPrep := False;
          FoundIn := False;
          FoundOut := False;
          FoundTypePrep := False;
          FoundSuper := False;
          FoundSub := False;
          for I := 0 to Frames.Count - 1 do
          begin
            if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
              Continue;
            try
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(1)) then
              begin
                AssertTrue('Initialize response carries a result', Msg.Result <> nil);
                if (Msg.Result.FindPath('capabilities.callHierarchyProvider') <> nil) and
                  Msg.Result.FindPath('capabilities.callHierarchyProvider').AsBoolean then
                  FoundCaps := True;
                Msg.Result.Free();
                Msg.Result := nil;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
              begin
                AssertTrue('Prepare response carries a result', Msg.Result <> nil);
                AssertEquals('One prepared call item', Int64(1), Int64(CountArray(Msg.Result)));
                AssertTrue('Prepared item names Render', ItemNameAt(Msg.Result, 0) = 'Render');
                AssertTrue('Prepared identity is Render$1',
                  ItemDataKeyAt(Msg.Result, 0) = 'HierLib.Render$1');
                Msg.Result.Free();
                Msg.Result := nil;
                FoundPrep := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(3)) then
              begin
                AssertTrue('Incoming response carries a result', Msg.Result <> nil);
                AssertEquals('Two incoming callers', Int64(2), Int64(CountArray(Msg.Result)));
                AssertTrue('First caller is the application',
                  LinkOtherKeyAt(Msg.Result, 0, True) = 'HierApp');
                LineCharOfOffset(HIER_APP_TEXT, HierOffset(HIER_APP_TEXT, 'Render', 1), RLine, RChar);
                AssertTrue('Application call site encoded',
                  LinkRangeStartAt(Msg.Result, 0, 0, True, LineNum, CharNum) and
                  (LineNum = RLine) and (CharNum = RChar));
                Msg.Result.Free();
                Msg.Result := nil;
                FoundIn := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(4)) then
              begin
                AssertTrue('Outgoing response carries a result', Msg.Result <> nil);
                AssertEquals('Two outgoing callees', Int64(2), Int64(CountArray(Msg.Result)));
                AssertTrue('First callee is $1',
                  LinkOtherKeyAt(Msg.Result, 0, False) = 'HierLib.Render$1');
                AssertTrue('Second callee is $2',
                  LinkOtherKeyAt(Msg.Result, 1, False) = 'HierLib.Render$2');
                Msg.Result.Free();
                Msg.Result := nil;
                FoundOut := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(5)) then
              begin
                AssertTrue('Type prepare carries a result', Msg.Result <> nil);
                AssertEquals('One prepared type item', Int64(1), Int64(CountArray(Msg.Result)));
                AssertTrue('Prepared type is IDevice',
                  ItemDataKeyAt(Msg.Result, 0) = 'HierLib.IDevice');
                Msg.Result.Free();
                Msg.Result := nil;
                FoundTypePrep := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(6)) then
              begin
                AssertTrue('Supertypes response carries a result', Msg.Result <> nil);
                AssertEquals('One supertype', Int64(1), Int64(CountArray(Msg.Result)));
                AssertTrue('Supertype is IDevice', ItemKeyAt(Msg.Result, 0) = 'HierLib.IDevice');
                Msg.Result.Free();
                Msg.Result := nil;
                FoundSuper := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(7)) then
              begin
                AssertTrue('Subtypes response carries a result', Msg.Result <> nil);
                AssertEquals('Two subtypes', Int64(2), Int64(CountArray(Msg.Result)));
                AssertTrue('First subtype is TBlue', ItemKeyAt(Msg.Result, 0) = 'HierLib.TBlue');
                AssertTrue('Second subtype is TRed', ItemKeyAt(Msg.Result, 1) = 'HierLib.TRed');
                Msg.Result.Free();
                Msg.Result := nil;
                FoundSub := True;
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
          AssertTrue('Capabilities advertised through initialize', FoundCaps);
          AssertTrue('Prepare response observed', FoundPrep);
          AssertTrue('Incoming response observed', FoundIn);
          AssertTrue('Outgoing response observed', FoundOut);
          AssertTrue('Type prepare observed', FoundTypePrep);
          AssertTrue('Supertypes observed', FoundSuper);
          AssertTrue('Subtypes observed', FoundSub);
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

procedure TTestLspHierarchy.TestTranscriptReduced;
var
  Frontend: THierarchyScriptFrontend;
  Host: TAnalysisHost;
  LibId, AppId: TFileId;
  Snap: TAnalysisSnapshot;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: THierarchyHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  FoundPrep, FoundSub: Boolean;
  LineNum, CharNum: Int;
  RLine, RChar: Int;
begin
  Frontend := OpenStandardHost(Host, LibId, AppId);
  try
    Snap := Host.CreateSnapshot();
    try
      { Reduced UTF-8 client: only call prepare and type subtypes. }
      LineCharOfOffset(HIER_APP_TEXT, HierOffset(HIER_APP_TEXT, 'Render', 1), LineNum, CharNum);
      InputData :=
        FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"general":{"positionEncodings":["utf-8"]}}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + HIER_LIB_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(HIER_LIB_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + HIER_APP_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(HIER_APP_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/prepareCallHierarchy","params":{"textDocument":{"uri":"' + HIER_APP_URI + '"},"position":{"line":' + IntToStr(LineNum) + ',"character":' + IntToStr(CharNum) + '}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":3,"method":"typeHierarchy/subtypes","params":{"item":{"data":{"declKey":"HierLib.IDevice","fileId":' + IntToStr(LibId) + '}}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":4,"method":"shutdown","params":null}') +
        FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

      InStream := TMemoryInputStream.Create(InputData);
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := THierarchyHandler.Create(Server);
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
          FoundPrep := False;
          FoundSub := False;
          for I := 0 to Frames.Count - 1 do
          begin
            if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
              Continue;
            try
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
              begin
                AssertTrue('Prepare response carries a result', Msg.Result <> nil);
                AssertEquals('One prepared item under UTF-8', Int64(1), Int64(CountArray(Msg.Result)));
                AssertTrue('Prepared identity is Render$1',
                  ItemDataKeyAt(Msg.Result, 0) = 'HierLib.Render$1');
                LineCharOfOffset(HIER_LIB_TEXT, HierOffset(HIER_LIB_TEXT, 'Render', 1), RLine, RChar);
                AssertTrue('UTF-8 selection matches UTF-16 for ASCII text',
                  ItemSelectionStartAt(Msg.Result, 0, LineNum, CharNum) and
                  (LineNum = RLine) and (CharNum = RChar));
                Msg.Result.Free();
                Msg.Result := nil;
                FoundPrep := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(3)) then
              begin
                AssertTrue('Subtypes response carries a result', Msg.Result <> nil);
                AssertEquals('Two subtypes for the reduced client', Int64(2), Int64(CountArray(Msg.Result)));
                Msg.Result.Free();
                Msg.Result := nil;
                FoundSub := True;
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
          AssertTrue('Reduced prepare observed', FoundPrep);
          AssertTrue('Reduced subtypes observed', FoundSub);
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
  RegisterTest(TTestLspHierarchy);

end.
