{
  blaise-lsp - Unit tests for Lsp.Ide.Complete (card F2).

  Covers trigger detection at unfinished receivers in broken code (with and
  without parser recovery sites), typed member completion, locals with
  shadowing, dotted uses-unit names and qualified exports, lazy resolve by
  identity, plain versus snippet encoding, and the wire adapter.
}
unit Lsp.Test.Complete;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Text, Lsp.Server, Lsp.Facts, Lsp.Project, Lsp.Frontend,
  Lsp.Ide.Complete;

const
  COMPLETE_LIB_TEXT =
    'unit LibA;'#10 +
    'interface'#10 +
    'type'#10 +
    '  TCalc = class'#10 +
    '  private'#10 +
    '    FValue: Int;'#10 +
    '  public'#10 +
    '    constructor Create(AStart: Int);'#10 +
    '    function Add(A, B: Int): Int;'#10 +
    '    property Value: Int read FValue;'#10 +
    '  end;'#10 +
    '  TMode = (Idle, Running);'#10 +
    'implementation'#10 +
    'constructor TCalc.Create(AStart: Int);'#10 +
    'begin'#10 +
    '  FValue := AStart;'#10 +
    'end;'#10 +
    'function TCalc.Add(A, B: Int): Int;'#10 +
    'begin'#10 +
    '  Result := A + B;'#10 +
    'end;'#10 +
    'end.';

  { Unfinished receiver mid-buffer: the dotted line parses as member
    access into the next statement, so no recovery site fires and the
    raw cursor scan carries detection. }
  COMPLETE_APP_MID_TEXT =
    'unit AppB;'#10 +
    'interface'#10 +
    'uses LibA;'#10 +
    'var'#10 +
    '  GlobalCount: Int;'#10 +
    'procedure RunIt(ParamCount: Int);'#10 +
    'implementation'#10 +
    'var CalcObj: TCalc;'#10 +
    'procedure RunIt(ParamCount: Int);'#10 +
    'var LocalCount: Int;'#10 +
    'begin'#10 +
    '  CalcObj.'#10 +
    '  LocalCount := ParamCount + GlobalCount;'#10 +
    'end;'#10 +
    'end.';

  { Unfinished receiver before end: the parser recovers an incomplete
    member site for Customer. }
  COMPLETE_APP_END_TEXT =
    'unit AppB;'#10 +
    'interface'#10 +
    'uses LibA;'#10 +
    'implementation'#10 +
    'var CalcObj: TCalc;'#10 +
    'procedure RunIt;'#10 +
    'begin'#10 +
    '  CalcObj.'#10 +
    'end;'#10 +
    'end.';

  { Param shadows global: both named Count. }
  COMPLETE_SHADOW_PARAM_TEXT =
    'unit ShadowU;'#10 +
    'interface'#10 +
    'uses LibA;'#10 +
    'var'#10 +
    '  Count: Int;'#10 +
    'procedure Work(Count: TCalc);'#10 +
    'implementation'#10 +
    'procedure Work(Count: TCalc);'#10 +
    'begin'#10 +
    '  Count.'#10 +
    'end;'#10 +
    'end.';

  { Local shadows global: both named Count. }
  COMPLETE_SHADOW_LOCAL_TEXT =
    'unit ShadowU;'#10 +
    'interface'#10 +
    'var'#10 +
    '  Count: Int;'#10 +
    'procedure Other;'#10 +
    'implementation'#10 +
    'procedure Other;'#10 +
    'var Count: Int;'#10 +
    'begin'#10 +
    '  Count := 1;'#10 +
    'end;'#10 +
    'end.';

type
  { In-memory ICompletionFacts over owned fact objects for adapter tests. }
  TStaticCompletionFacts = class(TObject, ICompletionFacts)
  private
    FSyntax: TFileSyntaxFacts; { owned }
    FOwn: TFileSemanticFacts; { borrowed; the test frees it explicitly }
    FAll: TList<TFileSemanticFacts>; { owns its entries }
  public
    constructor Create;
    destructor Destroy; override;
    procedure SetSyntax(AFacts: TFileSyntaxFacts);
    procedure SetOwn(AFacts: TFileSemanticFacts);
    procedure AddSemantics(AFacts: TFileSemanticFacts);
    function GetSyntax(AFileId: TFileId): TFileSyntaxFacts;
    function GetOwnSemantics(AFileId: TFileId): TFileSemanticFacts;
    function GetAllSemantics: TList<TFileSemanticFacts>;
  end;

  TTestLspComplete = class(TTestCase)
  private
    function LibContext(out AProvider: TSnapshotSourceProvider;
      out AContext: TCompilationContext): TFileIdResolver;
    function FindItem(AItems: TList<TCompletionItem>;
      const ALabel: string): Int;
    function CountItems(AItems: TList<TCompletionItem>;
      const ALabel: string): Int;
    function ItemByLabel(AResult: TJSONData;
      const ALabel: string): TJSONData;
    function AllDecls(AFirst,
      ASecond: TFileSemanticFacts): TList<TSemanticDecl>;
    function TryReadFixture(const AName: string; out AText: string): Boolean;
    function TryReadPath(const APath: string; out AText: string): Boolean;
    function OffsetToPos(const AText: string; AOffset: Int): TLspPosition;
  published
    procedure TestDetectMemberMidCode;
    procedure TestDetectMemberWithSite;
    procedure TestDetectScopePrefix;
    procedure TestReceiverTypeResolution;
    procedure TestMemberCompletion;
    procedure TestScopeShadowParam;
    procedure TestScopeShadowLocal;
    procedure TestDottedUsesAndQualifiedExports;
    procedure TestUnitMembersExcludeParams;
    procedure TestLazyResolveIdentity;
    procedure TestPlainVsSnippetEncoding;
    procedure TestHandlerCompletionAndResolve;
    procedure TestHandlerCapabilities;
    procedure TestFixtureFilesOnDisk;
  end;

implementation

{ TStaticCompletionFacts }

constructor TStaticCompletionFacts.Create;
begin
  inherited Create();
  FSyntax := nil;
  FOwn := nil;
  FAll := TList<TFileSemanticFacts>.Create();
end;

destructor TStaticCompletionFacts.Destroy;
var
  I: Int;
begin
  for I := 0 to FAll.Count - 1 do
    FAll[I].Free();
  FAll.Free();
  if FSyntax <> nil then
    FSyntax.Free();
  inherited Destroy();
end;

procedure TStaticCompletionFacts.SetSyntax(AFacts: TFileSyntaxFacts);
begin
  if FSyntax <> nil then
    FSyntax.Free();
  FSyntax := AFacts;
end;

procedure TStaticCompletionFacts.SetOwn(AFacts: TFileSemanticFacts);
begin
  FOwn := AFacts;
end;

procedure TStaticCompletionFacts.AddSemantics(AFacts: TFileSemanticFacts);
begin
  FAll.Add(AFacts);
end;

function TStaticCompletionFacts.GetSyntax(
  AFileId: TFileId): TFileSyntaxFacts;
begin
  Result := FSyntax;
end;

function TStaticCompletionFacts.GetOwnSemantics(
  AFileId: TFileId): TFileSemanticFacts;
begin
  Result := FOwn;
end;

function TStaticCompletionFacts.GetAllSemantics: TList<TFileSemanticFacts>;
begin
  Result := FAll;
end;

function TTestLspComplete.LibContext(out AProvider: TSnapshotSourceProvider;
  out AContext: TCompilationContext): TFileIdResolver;
begin
  AProvider := TSnapshotSourceProvider.Create();
  AContext := TCompilationContext.Create();
  AProvider.SetOverlay('LibA.pas', COMPLETE_LIB_TEXT);
  AContext.UnitPaths.Add('.');
  AContext.SourceDir := '.';
  Result := function(const AName: string): TFileId
  begin
    if AName = 'LibA' then
      Result := 10
    else
      Result := 20;
  end;
end;

function TTestLspComplete.FindItem(AItems: TList<TCompletionItem>;
  const ALabel: string): Int;
var
  I: Int;
begin
  Result := -1;
  for I := 0 to AItems.Count - 1 do
  begin
    if AItems[I].ItemLabel = ALabel then
      Exit(I);
  end;
end;

function TTestLspComplete.CountItems(AItems: TList<TCompletionItem>;
  const ALabel: string): Int;
var
  I: Int;
begin
  Result := 0;
  for I := 0 to AItems.Count - 1 do
  begin
    if AItems[I].ItemLabel = ALabel then
      Inc(Result);
  end;
end;

function TTestLspComplete.ItemByLabel(AResult: TJSONData;
  const ALabel: string): TJSONData;
var
  ItemsNode: TJSONData;
  I: Int;
  Item: TJSONData;
  LabelNode: TJSONData;
begin
  Result := nil;
  if (AResult = nil) or (AResult.JSONType <> jtObject) then
    Exit;
  ItemsNode := AResult.FindPath('items');
  if (ItemsNode = nil) or (ItemsNode.JSONType <> jtArray) then
    Exit;
  for I := 0 to TJSONArray(ItemsNode).Count - 1 do
  begin
    Item := TJSONArray(ItemsNode).Items[I];
    if (Item = nil) or (Item.JSONType <> jtObject) then
      Continue;
    LabelNode := Item.FindPath('label');
    if (LabelNode <> nil) and (LabelNode.JSONType = jtString) and
      (LabelNode.AsString = ALabel) then
      Exit(Item);
  end;
end;

function TTestLspComplete.TryReadPath(const APath: string;
  out AText: string): Boolean;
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

function TTestLspComplete.TryReadFixture(const AName: string;
  out AText: string): Boolean;
var
  ExeDir: string;
begin
  Result := False;
  AText := '';
  if TryReadPath('src/test/resources/complete/' + AName, AText) then
    Exit(True);
  if TryReadPath('../blaise-lsp/src/test/resources/complete/' + AName,
    AText) then
    Exit(True);
  if TryReadPath('test-resources/complete/' + AName, AText) then
    Exit(True);
  { pasbuild runs the runner from the target directory, so no CWD-relative
    path resolves there: fall back to the executable location, which is
    <root>/target/TestRunner in every checkout layout. }
  ExeDir := ExtractFilePath(ParamStr(0));
  if (ExeDir <> '') and
    TryReadPath(ExeDir + '../src/test/resources/complete/' + AName,
      AText) then
    Exit(True);
end;

function TTestLspComplete.OffsetToPos(const AText: string;
  AOffset: Int): TLspPosition;
var
  Index: TLineIndex;
begin
  Index := TLineIndex.Create(AText);
  try
    Result := Index.OffsetToPosition(AOffset, peUtf16);
  finally
    Index.Free();
  end;
end;

function TTestLspComplete.AllDecls(AFirst,
  ASecond: TFileSemanticFacts): TList<TSemanticDecl>;
var
  I: Int;
begin
  Result := TList<TSemanticDecl>.Create();
  if AFirst <> nil then
  begin
    for I := 0 to AFirst.Decls.Count - 1 do
      Result.Add(AFirst.Decls[I]);
  end;
  if ASecond <> nil then
  begin
    for I := 0 to ASecond.Decls.Count - 1 do
      Result.Add(ASecond.Decls[I]);
  end;
end;

procedure TTestLspComplete.TestDetectMemberMidCode;
var
  Provider: TSnapshotSourceProvider;
  Context: TCompilationContext;
  IdResolver: TFileIdResolver;
  Syntax: TFileSyntaxFacts;
  Ctx: TCompletionContext;
  Offset, PrefixOff: Int;
  WithPrefix: string;
begin
  Provider := TSnapshotSourceProvider.Create();
  Context := TCompilationContext.Create();
  try
    IdResolver := LibContext(Provider, Context);
    Provider.SetOverlay('AppB.pas', COMPLETE_APP_MID_TEXT);
    Syntax := TLspFrontend.ParseFileSyntax(20, 'AppB.pas',
      COMPLETE_APP_MID_TEXT, 1, nil, Provider);
    try
      { Mid-code dotted line parses as member access into the next
        statement, so no recovery site fires here. }
      AssertEquals('Mid-code shape has no recovery site', Int64(0),
        Int64(Syntax.IncompleteMembers.Count));
      Offset := Pos('CalcObj.', COMPLETE_APP_MID_TEXT) +
        Length('CalcObj.');
      Ctx := DetectCompletionContext(COMPLETE_APP_MID_TEXT, Offset, Syntax);
      AssertTrue('Dot triggers member completion',
        Ctx.Trigger = ctMember);
      AssertEquals('Receiver is the variable', 'CalcObj',
        Ctx.ReceiverName);
      AssertEquals('No prefix right after the dot', '', Ctx.Prefix);
      { A typed fragment narrows without syntax facts at all. }
      WithPrefix := Copy(COMPLETE_APP_MID_TEXT, 0, Offset) + 'Ad' +
        Copy(COMPLETE_APP_MID_TEXT, Offset,
        Length(COMPLETE_APP_MID_TEXT) - Offset);
      PrefixOff := Offset + Length('Ad');
      Ctx := DetectCompletionContext(WithPrefix, PrefixOff, nil);
      AssertTrue('Prefix keeps member trigger', Ctx.Trigger = ctMember);
      AssertEquals('Receiver survives the prefix', 'CalcObj',
        Ctx.ReceiverName);
      AssertEquals('Fragment becomes the prefix', 'Ad', Ctx.Prefix);
    finally
      Syntax.Free();
    end;
  finally
    Context.Free();
    Provider.Free();
  end;
end;

procedure TTestLspComplete.TestDetectMemberWithSite;
var
  Provider: TSnapshotSourceProvider;
  Context: TCompilationContext;
  IdResolver: TFileIdResolver;
  Syntax: TFileSyntaxFacts;
  Ctx: TCompletionContext;
  Offset: Int;
begin
  Provider := TSnapshotSourceProvider.Create();
  Context := TCompilationContext.Create();
  try
    IdResolver := LibContext(Provider, Context);
    Provider.SetOverlay('AppB.pas', COMPLETE_APP_END_TEXT);
    Syntax := TLspFrontend.ParseFileSyntax(20, 'AppB.pas',
      COMPLETE_APP_END_TEXT, 1, nil, Provider);
    try
      AssertTrue('End shape recovers a member site',
        Syntax.IncompleteMembers.Count > 0);
      AssertEquals('Site names the receiver', 'CalcObj',
        Syntax.IncompleteMembers[0].ReceiverName);
      Offset := Pos('CalcObj.', COMPLETE_APP_END_TEXT) +
        Length('CalcObj.');
      Ctx := DetectCompletionContext(COMPLETE_APP_END_TEXT, Offset, Syntax);
      AssertTrue('Site shape triggers member completion',
        Ctx.Trigger = ctMember);
      AssertEquals('Receiver matches the site', 'CalcObj',
        Ctx.ReceiverName);
      Ctx := DetectCompletionContext(COMPLETE_APP_END_TEXT, Offset, nil);
      AssertTrue('Raw scan agrees without facts', Ctx.Trigger = ctMember);
      AssertEquals('Raw scan names the receiver', 'CalcObj',
        Ctx.ReceiverName);
    finally
      Syntax.Free();
    end;
  finally
    Context.Free();
    Provider.Free();
  end;
end;

procedure TTestLspComplete.TestDetectScopePrefix;
var
  Ctx: TCompletionContext;
  Offset: Int;
begin
  Offset := Pos('LocalCount := ParamCount', COMPLETE_APP_MID_TEXT) +
    Length('LocalCount := ParamC');
  Ctx := DetectCompletionContext(COMPLETE_APP_MID_TEXT, Offset, nil);
  AssertTrue('Identifier triggers scope completion',
    Ctx.Trigger = ctScope);
  AssertEquals('Fragment becomes the scope prefix', 'ParamC', Ctx.Prefix);
  Offset := Pos('CalcObj.', COMPLETE_APP_MID_TEXT);
  Ctx := DetectCompletionContext(COMPLETE_APP_MID_TEXT, Offset, nil);
  AssertTrue('Line start is scope', Ctx.Trigger = ctScope);
  AssertEquals('Line start has no prefix', '', Ctx.Prefix);
  { A dotted line continues across the newline, exactly as the parser
    sees the statement-follows shape: member access on the receiver. }
  Offset := Pos('LocalCount := ParamCount', COMPLETE_APP_MID_TEXT) +
    Length('LocalC');
  Ctx := DetectCompletionContext(COMPLETE_APP_MID_TEXT, Offset, nil);
  AssertTrue('Continuation line stays member access',
    Ctx.Trigger = ctMember);
  AssertEquals('Continuation names the receiver', 'CalcObj',
    Ctx.ReceiverName);
  AssertEquals('Continuation keeps the fragment', 'LocalC', Ctx.Prefix);
end;

procedure TTestLspComplete.TestReceiverTypeResolution;
var
  Provider: TSnapshotSourceProvider;
  Context: TCompilationContext;
  IdResolver: TFileIdResolver;
  LibFacts, AppFacts: TFileSemanticFacts;
  Decls: TList<TSemanticDecl>;
  Cursor: Int;
begin
  Provider := TSnapshotSourceProvider.Create();
  Context := TCompilationContext.Create();
  try
    IdResolver := LibContext(Provider, Context);
    Provider.SetOverlay('AppB.pas', COMPLETE_APP_MID_TEXT);
    LibFacts := TLspFrontend.AnalyseFileSemantics(10, 'LibA.pas',
      COMPLETE_LIB_TEXT, Context, Provider, 1, IdResolver);
    try
      AppFacts := TLspFrontend.AnalyseFileSemantics(20, 'AppB.pas',
        COMPLETE_APP_MID_TEXT, Context, Provider, 1, IdResolver);
      try
        Decls := AllDecls(LibFacts, AppFacts);
        try
          Cursor := Pos('CalcObj.', COMPLETE_APP_MID_TEXT) +
            Length('CalcObj.');
          AssertEquals('Variable resolves to its type', 'TCalc',
            ResolveReceiverType('CalcObj', 20, 'AppB', Cursor, Decls));
          AssertEquals('Lookup is case blind', 'TCalc',
            ResolveReceiverType('calcobj', 20, 'AppB', Cursor, Decls));
          AssertEquals('Type name resolves to itself', 'TCalc',
            ResolveReceiverType('TCalc', 20, 'AppB', Cursor, Decls));
          AssertEquals('Unknown receiver resolves empty', '',
            ResolveReceiverType('Nope', 20, 'AppB', Cursor, Decls));
        finally
          Decls.Free();
        end;
      finally
        AppFacts.Free();
      end;
    finally
      LibFacts.Free();
    end;
  finally
    Context.Free();
    Provider.Free();
  end;
end;

procedure TTestLspComplete.TestMemberCompletion;
var
  Provider: TSnapshotSourceProvider;
  Context: TCompilationContext;
  IdResolver: TFileIdResolver;
  LibFacts, AppFacts: TFileSemanticFacts;
  Decls: TList<TSemanticDecl>;
  Items, Prefixed: TList<TCompletionItem>;
  Idx: Int;
begin
  Provider := TSnapshotSourceProvider.Create();
  Context := TCompilationContext.Create();
  try
    IdResolver := LibContext(Provider, Context);
    Provider.SetOverlay('AppB.pas', COMPLETE_APP_MID_TEXT);
    LibFacts := TLspFrontend.AnalyseFileSemantics(10, 'LibA.pas',
      COMPLETE_LIB_TEXT, Context, Provider, 1, IdResolver);
    try
      AppFacts := TLspFrontend.AnalyseFileSemantics(20, 'AppB.pas',
        COMPLETE_APP_MID_TEXT, Context, Provider, 1, IdResolver);
      try
        Decls := AllDecls(LibFacts, AppFacts);
        try
          Items := BuildTypeMemberItems('TCalc', Decls, '', 0);
          try
            AssertTrue('Add completes', FindItem(Items, 'Add') >= 0);
            AssertTrue('Create completes', FindItem(Items, 'Create') >= 0);
            AssertTrue('Value completes', FindItem(Items, 'Value') >= 0);
            AssertTrue('FValue completes', FindItem(Items, 'FValue') >= 0);
            Idx := FindItem(Items, 'Add');
            AssertEquals('Add is a method', Int64(LCK_METHOD),
              Int64(Items[Idx].Kind));
            AssertEquals('Create is a constructor',
              Int64(LCK_CONSTRUCTOR),
              Int64(Items[FindItem(Items, 'Create')].Kind));
            AssertEquals('Value is a property', Int64(LCK_PROPERTY),
              Int64(Items[FindItem(Items, 'Value')].Kind));
            AssertEquals('FValue is a field', Int64(LCK_FIELD),
              Int64(Items[FindItem(Items, 'FValue')].Kind));
            AssertTrue('Add carries a snippet',
              Items[Idx].HasParams);
            AssertTrue('Snippet holds a tab stop',
              Pos('${1:', Items[Idx].SnippetText) >= 0);
            AssertTrue('Identity uses the decl scheme',
              Pos(COMPLETE_ID_DECL, Items[Idx].Identity) = 0);
            AssertTrue('Field has no snippet',
              not Items[FindItem(Items, 'FValue')].HasParams);
          finally
            Items.Free();
          end;
          Prefixed := BuildTypeMemberItems('TCalc', Decls, 'Ad', 0);
          try
            AssertEquals('Prefix narrows to Add', Int64(1),
              Int64(CountItems(Prefixed, 'Add')));
            AssertEquals('Prefix drops Create', Int64(0),
              Int64(CountItems(Prefixed, 'Create')));
          finally
            Prefixed.Free();
          end;
        finally
          Decls.Free();
        end;
      finally
        AppFacts.Free();
      end;
    finally
      LibFacts.Free();
    end;
  finally
    Context.Free();
    Provider.Free();
  end;
end;

{ DeclKey for the named binding of the requested kind, or empty. }
function DeclKeyByName(AFacts: TFileSemanticFacts;
  AKind: TSemanticDeclKind; const AName: string): string;
var
  I: Int;
begin
  Result := '';
  if AFacts = nil then
    Exit;
  for I := 0 to AFacts.Decls.Count - 1 do
  begin
    if (AFacts.Decls[I].Kind = AKind) and
      SameText(AFacts.Decls[I].Name, AName) then
      Exit(AFacts.Decls[I].DeclKey);
  end;
end;

procedure TTestLspComplete.TestScopeShadowParam;
var
  Provider: TSnapshotSourceProvider;
  Context: TCompilationContext;
  IdResolver: TFileIdResolver;
  LibFacts, ShadowFacts: TFileSemanticFacts;
  Decls: TList<TSemanticDecl>;
  Items: TList<TCompletionItem>;
  Idx: Int;
  Cursor: Int;
begin
  Provider := TSnapshotSourceProvider.Create();
  Context := TCompilationContext.Create();
  try
    IdResolver := LibContext(Provider, Context);
    Provider.SetOverlay('ShadowU.pas', COMPLETE_SHADOW_PARAM_TEXT);
    LibFacts := TLspFrontend.AnalyseFileSemantics(10, 'LibA.pas',
      COMPLETE_LIB_TEXT, Context, Provider, 1, IdResolver);
    try
      ShadowFacts := TLspFrontend.AnalyseFileSemantics(30, 'ShadowU.pas',
        COMPLETE_SHADOW_PARAM_TEXT, Context, Provider, 1, IdResolver);
      try
        Decls := AllDecls(LibFacts, ShadowFacts);
        try
          Cursor := Pos('Count.', COMPLETE_SHADOW_PARAM_TEXT) +
            Length('Count.');
          Items := BuildScopeItems(Decls, nil, 30, 'ShadowU', Cursor,
            '', 0);
          try
            AssertEquals('Shadowed name completes once', Int64(1),
              Int64(CountItems(Items, 'Count')));
            Idx := FindItem(Items, 'Count');
            AssertTrue('Count is present', Idx >= 0);
            AssertEquals('Param shadows the global',
              DeclKeyByName(ShadowFacts, sdkParam, 'Count'),
              Items[Idx].DeclKey);
            AssertEquals('Winner detail names the param type',
              'Count: TCalc', Items[Idx].Detail);
          finally
            Items.Free();
          end;
        finally
          Decls.Free();
        end;
      finally
        ShadowFacts.Free();
      end;
    finally
      LibFacts.Free();
    end;
  finally
    Context.Free();
    Provider.Free();
  end;
end;

procedure TTestLspComplete.TestScopeShadowLocal;
var
  Provider: TSnapshotSourceProvider;
  Context: TCompilationContext;
  IdResolver: TFileIdResolver;
  LibFacts, ShadowFacts: TFileSemanticFacts;
  Decls: TList<TSemanticDecl>;
  Items: TList<TCompletionItem>;
  Idx: Int;
  Cursor: Int;
begin
  Provider := TSnapshotSourceProvider.Create();
  Context := TCompilationContext.Create();
  try
    IdResolver := LibContext(Provider, Context);
    Provider.SetOverlay('ShadowU.pas', COMPLETE_SHADOW_LOCAL_TEXT);
    LibFacts := TLspFrontend.AnalyseFileSemantics(10, 'LibA.pas',
      COMPLETE_LIB_TEXT, Context, Provider, 1, IdResolver);
    try
      ShadowFacts := TLspFrontend.AnalyseFileSemantics(30, 'ShadowU.pas',
        COMPLETE_SHADOW_LOCAL_TEXT, Context, Provider, 1, IdResolver);
      try
        Decls := AllDecls(LibFacts, ShadowFacts);
        try
          Cursor := Pos('Count := 1', COMPLETE_SHADOW_LOCAL_TEXT);
          Items := BuildScopeItems(Decls, nil, 30, 'ShadowU', Cursor,
            '', 0);
          try
            AssertEquals('Shadowed name completes once', Int64(1),
              Int64(CountItems(Items, 'Count')));
            Idx := FindItem(Items, 'Count');
            AssertTrue('Count is present', Idx >= 0);
            AssertEquals('Local shadows the global',
              DeclKeyByName(ShadowFacts, sdkLocalVar, 'Count'),
              Items[Idx].DeclKey);
          finally
            Items.Free();
          end;
        finally
          Decls.Free();
        end;
      finally
        ShadowFacts.Free();
      end;
    finally
      LibFacts.Free();
    end;
  finally
    Context.Free();
    Provider.Free();
  end;
end;

procedure TTestLspComplete.TestDottedUsesAndQualifiedExports;
var
  Provider: TSnapshotSourceProvider;
  Context: TCompilationContext;
  IdResolver: TFileIdResolver;
  Syntax: TFileSyntaxFacts;
  LibFacts, AppFacts: TFileSemanticFacts;
  Decls: TList<TSemanticDecl>;
  Items: TList<TCompletionItem>;
  Idx: Int;
  Cursor: Int;
begin
  Provider := TSnapshotSourceProvider.Create();
  Context := TCompilationContext.Create();
  try
    IdResolver := LibContext(Provider, Context);
    Provider.SetOverlay('AppB.pas', COMPLETE_APP_MID_TEXT);
    Syntax := TLspFrontend.ParseFileSyntax(20, 'AppB.pas',
      COMPLETE_APP_MID_TEXT, 1, nil, Provider);
    try
      LibFacts := TLspFrontend.AnalyseFileSemantics(10, 'LibA.pas',
        COMPLETE_LIB_TEXT, Context, Provider, 1, IdResolver);
      try
        AppFacts := TLspFrontend.AnalyseFileSemantics(20, 'AppB.pas',
          COMPLETE_APP_MID_TEXT, Context, Provider, 1, IdResolver);
        try
          Decls := AllDecls(LibFacts, AppFacts);
          try
            Cursor := Pos('LocalCount := ParamCount',
              COMPLETE_APP_MID_TEXT);
            Items := BuildScopeItems(Decls, Syntax.UsesEdges, 20, 'AppB',
              Cursor, '', 0);
            try
              Idx := FindItem(Items, 'LibA');
              AssertTrue('Uses unit completes dotted', Idx >= 0);
              AssertEquals('Unit item is a module', Int64(LCK_MODULE),
                Int64(Items[Idx].Kind));
              AssertEquals('Unit identity resolves', 'unit:LibA',
                Items[Idx].Identity);
              Idx := FindItem(Items, 'LibA.TCalc');
              AssertTrue('Qualified export completes', Idx >= 0);
              AssertEquals('Export links the decl identity',
                IdentityOfDecl(DeclKeyByName(LibFacts, sdkClass, 'TCalc')),
                Items[Idx].Identity);
              AssertEquals('Routine param is not an export', Int64(0),
                Int64(CountItems(Items, 'LibA.A')));
              AssertTrue('Visible local completes',
                FindItem(Items, 'LocalCount') >= 0);
              AssertTrue('Visible param completes',
                FindItem(Items, 'ParamCount') >= 0);
              AssertTrue('Visible global completes',
                FindItem(Items, 'GlobalCount') >= 0);
            finally
              Items.Free();
            end;
          finally
            Decls.Free();
          end;
        finally
          AppFacts.Free();
        end;
      finally
        LibFacts.Free();
      end;
    finally
      Syntax.Free();
    end;
  finally
    Context.Free();
    Provider.Free();
  end;
end;

procedure TTestLspComplete.TestUnitMembersExcludeParams;
var
  Provider: TSnapshotSourceProvider;
  Context: TCompilationContext;
  IdResolver: TFileIdResolver;
  LibFacts, AppFacts: TFileSemanticFacts;
  Decls: TList<TSemanticDecl>;
  Items: TList<TCompletionItem>;
begin
  Provider := TSnapshotSourceProvider.Create();
  Context := TCompilationContext.Create();
  try
    IdResolver := LibContext(Provider, Context);
    Provider.SetOverlay('AppB.pas', COMPLETE_APP_MID_TEXT);
    LibFacts := TLspFrontend.AnalyseFileSemantics(10, 'LibA.pas',
      COMPLETE_LIB_TEXT, Context, Provider, 1, IdResolver);
    try
      AppFacts := TLspFrontend.AnalyseFileSemantics(20, 'AppB.pas',
        COMPLETE_APP_MID_TEXT, Context, Provider, 1, IdResolver);
      try
        Decls := AllDecls(LibFacts, AppFacts);
        try
          Items := BuildUnitMemberItems('LibA', Decls, '', 0);
          try
            AssertTrue('Unit type completes', FindItem(Items, 'TCalc') >= 0);
            AssertTrue('Unit method completes', FindItem(Items, 'Add') >= 0);
            AssertTrue('Enum member completes',
              FindItem(Items, 'Idle') >= 0);
            AssertEquals('Routine param is not a unit member', Int64(0),
              Int64(CountItems(Items, 'A')));
            AssertEquals('Ctor param is not a unit member', Int64(0),
              Int64(CountItems(Items, 'AStart')));
          finally
            Items.Free();
          end;
        finally
          Decls.Free();
        end;
      finally
        AppFacts.Free();
      end;
    finally
      LibFacts.Free();
    end;
  finally
    Context.Free();
    Provider.Free();
  end;
end;

procedure TTestLspComplete.TestLazyResolveIdentity;
var
  Provider: TSnapshotSourceProvider;
  Context: TCompilationContext;
  IdResolver: TFileIdResolver;
  LibFacts, AppFacts: TFileSemanticFacts;
  Decls: TList<TSemanticDecl>;
  Items: TList<TCompletionItem>;
  Item: TCompletionItem;
begin
  Provider := TSnapshotSourceProvider.Create();
  Context := TCompilationContext.Create();
  try
    IdResolver := LibContext(Provider, Context);
    Provider.SetOverlay('AppB.pas', COMPLETE_APP_MID_TEXT);
    LibFacts := TLspFrontend.AnalyseFileSemantics(10, 'LibA.pas',
      COMPLETE_LIB_TEXT, Context, Provider, 1, IdResolver);
    try
      AppFacts := TLspFrontend.AnalyseFileSemantics(20, 'AppB.pas',
        COMPLETE_APP_MID_TEXT, Context, Provider, 1, IdResolver);
      try
        Decls := AllDecls(LibFacts, AppFacts);
        try
          { Round trip through the listed identity, as the client does. }
          Items := BuildTypeMemberItems('TCalc', Decls, '', 0);
          try
            AssertTrue('Add item exists',
              FindItem(Items, 'Add') >= 0);
            AssertTrue('Listed identity resolves',
              TryResolveCompletionIdentity(
              Items[FindItem(Items, 'Add')].Identity, Decls, Item));
          finally
            Items.Free();
          end;
          AssertEquals('Resolve fills the signature',
            'function Add(A: Int64; B: Int64): Int64', Item.Detail);
          AssertEquals('Resolve keeps the label', 'Add', Item.ItemLabel);
          AssertTrue('Unknown decl identity fails',
            not TryResolveCompletionIdentity('decl:no-such-decl', Decls,
            Item));
          AssertTrue('Garbage identity fails',
            not TryResolveCompletionIdentity('bogus', Decls, Item));
          AssertTrue('Unit identity resolves',
            TryResolveCompletionIdentity('unit:LibA', Decls, Item));
          AssertEquals('Unit resolve names the unit', 'LibA',
            Item.ItemLabel);
          AssertEquals('Unit resolve is a module', Int64(LCK_MODULE),
            Int64(Item.Kind));
        finally
          Decls.Free();
        end;
      finally
        AppFacts.Free();
      end;
    finally
      LibFacts.Free();
    end;
  finally
    Context.Free();
    Provider.Free();
  end;
end;

procedure TTestLspComplete.TestPlainVsSnippetEncoding;
var
  Provider: TSnapshotSourceProvider;
  Context: TCompilationContext;
  IdResolver: TFileIdResolver;
  LibFacts, AppFacts: TFileSemanticFacts;
  Decls: TList<TSemanticDecl>;
  Items: TList<TCompletionItem>;
  SnippetObj, PlainObj, FieldObj, ListObj: TJSONObject;
  ItemsNode: TJSONData;
begin
  Provider := TSnapshotSourceProvider.Create();
  Context := TCompilationContext.Create();
  try
    IdResolver := LibContext(Provider, Context);
    Provider.SetOverlay('AppB.pas', COMPLETE_APP_MID_TEXT);
    LibFacts := TLspFrontend.AnalyseFileSemantics(10, 'LibA.pas',
      COMPLETE_LIB_TEXT, Context, Provider, 1, IdResolver);
    try
      AppFacts := TLspFrontend.AnalyseFileSemantics(20, 'AppB.pas',
        COMPLETE_APP_MID_TEXT, Context, Provider, 1, IdResolver);
      try
        Decls := AllDecls(LibFacts, AppFacts);
        try
          Items := BuildTypeMemberItems('TCalc', Decls, '', 0);
          try
            SnippetObj := EncodeCompletionItem(
              Items[FindItem(Items, 'Add')], True, False);
            try
              AssertEquals('Snippet format for callables',
                Int64(COMPLETE_INSERT_SNIPPET),
                SnippetObj.FindPath('insertTextFormat').AsInt64);
              AssertTrue('Snippet carries a tab stop',
                Pos('${1:',
                SnippetObj.FindPath('insertText').AsString) >= 0);
              AssertTrue('Snippet omits docs until resolve',
                SnippetObj.FindPath('documentation') = nil);
            finally
              SnippetObj.Free();
            end;
            PlainObj := EncodeCompletionItem(
              Items[FindItem(Items, 'Add')], False, False);
            try
              AssertEquals('Plain format without snippets',
                Int64(COMPLETE_INSERT_PLAIN),
                PlainObj.FindPath('insertTextFormat').AsInt64);
              AssertEquals('Plain insert is the label', 'Add',
                PlainObj.FindPath('insertText').AsString);
            finally
              PlainObj.Free();
            end;
            FieldObj := EncodeCompletionItem(
              Items[FindItem(Items, 'FValue')], True, False);
            try
              AssertEquals('Field stays plain for snippet clients',
                Int64(COMPLETE_INSERT_PLAIN),
                FieldObj.FindPath('insertTextFormat').AsInt64);
            finally
              FieldObj.Free();
            end;
            ListObj := EncodeCompletionList(Items, True, False);
            try
              AssertEquals('List carries items',
                Int64(Items.Count),
                Int64(TJSONArray(ListObj.FindPath('items')).Count));
              ItemsNode := ListObj.FindPath('isIncomplete');
              AssertTrue('List marks completeness',
                (ItemsNode <> nil) and
                (ItemsNode.JSONType = jtBoolean) and
                (not ItemsNode.AsBoolean));
            finally
              ListObj.Free();
            end;
          finally
            Items.Free();
          end;
        finally
          Decls.Free();
        end;
      finally
        AppFacts.Free();
      end;
    finally
      LibFacts.Free();
    end;
  finally
    Context.Free();
    Provider.Free();
  end;
end;

procedure TTestLspComplete.TestHandlerCompletionAndResolve;
var
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TCompleteHandler;
  HandlerIntf: ILspRequestHandler;
  FactsObj: TStaticCompletionFacts;
  FactsIntf: ICompletionFacts;
  Provider: TSnapshotSourceProvider;
  Context: TCompilationContext;
  Syntax: TFileSyntaxFacts;
  LibFacts, AppFacts: TFileSemanticFacts;
  FileId: TFileId;
  Params, TextDoc, PosObj, ResolveParams: TJSONObject;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  AddItem, ScopeItem, DataNode: TJSONData;
  DataStr: string;
  P: TLspPosition;
  Offset: Int;
begin
  InStream := TMemoryInputStream.Create('');
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      FileId := Server.Documents.DidOpen('file:///app.pas', 'blaise', 1,
        COMPLETE_APP_MID_TEXT);
      FactsObj := TStaticCompletionFacts.Create();
      FactsIntf := FactsObj;
      Handler := TCompleteHandler.Create(Server, FactsIntf);
      HandlerIntf := Handler;
      Server.Handler := HandlerIntf;
      Provider := TSnapshotSourceProvider.Create();
      Context := TCompilationContext.Create();
      try
        Provider.SetOverlay('LibA.pas', COMPLETE_LIB_TEXT);
        Provider.SetOverlay('AppB.pas', COMPLETE_APP_MID_TEXT);
        Context.UnitPaths.Add('.');
        Context.SourceDir := '.';
        Syntax := TLspFrontend.ParseFileSyntax(FileId, 'AppB.pas',
          COMPLETE_APP_MID_TEXT, 1, nil, Provider);
        FactsObj.SetSyntax(Syntax);
        LibFacts := TLspFrontend.AnalyseFileSemantics(10, 'LibA.pas',
          COMPLETE_LIB_TEXT, Context, Provider, 1,
          function(const AName: string): TFileId
          begin
            if AName = 'LibA' then
              Result := 10
            else
              Result := FileId;
          end);
        FactsObj.AddSemantics(LibFacts);
        AppFacts := TLspFrontend.AnalyseFileSemantics(FileId, 'AppB.pas',
          COMPLETE_APP_MID_TEXT, Context, Provider, 1,
          function(const AName: string): TFileId
          begin
            if AName = 'LibA' then
              Result := 10
            else
              Result := FileId;
          end);
        try
          { FOwn is borrowed; the test frees AppFacts explicitly. }
          FactsObj.SetOwn(AppFacts);
          Server.ClientCaps.SupportsSnippets := True;
        { Member request right after the unfinished receiver dot. }
        Offset := Pos('CalcObj.', COMPLETE_APP_MID_TEXT) +
          Length('CalcObj.');
        P := OffsetToPos(COMPLETE_APP_MID_TEXT, Offset);
        Params := TJSONObject.Create();
        TextDoc := TJSONObject.Create();
        TextDoc.Add('uri', 'file:///app.pas');
        Params.Add('textDocument', TextDoc);
        PosObj := TJSONObject.Create();
        PosObj.Add('line', Int64(P.Line));
        PosObj.Add('character', Int64(P.Character));
        Params.Add('position', PosObj);
        try
          AssertTrue('Completion handled',
            Handler.HandleRequest('textDocument/completion', Params, nil,
            Res, ErrCode, ErrMsg));
          try
            AssertEquals('Completion has no error', Int64(0),
              Int64(ErrCode));
            AddItem := ItemByLabel(Res, 'Add');
            AssertTrue('Handler completes Add', AddItem <> nil);
            DataNode := AddItem.FindPath('data');
            AssertTrue('Item carries a resolve identity',
              (DataNode <> nil) and (DataNode.JSONType = jtString) and
              (DataNode.AsString <> ''));
            DataStr := DataNode.AsString;
          finally
            Res.Free();
          end;
        finally
          Params.Free();
        end;
        { Resolve round trip fills the signature detail. }
        ResolveParams := TJSONObject.Create();
        ResolveParams.Add('label', 'Add');
        ResolveParams.Add('data', DataStr);
        try
          AssertTrue('Resolve handled',
            Handler.HandleRequest('completionItem/resolve', ResolveParams,
            nil, Res, ErrCode, ErrMsg));
          try
            AssertEquals('Resolve has no error', Int64(0),
              Int64(ErrCode));
            DataNode := Res.FindPath('detail');
            AssertTrue('Resolve fills detail',
              (DataNode <> nil) and (DataNode.JSONType = jtString) and
              (Pos('Add(', DataNode.AsString) >= 0));
          finally
            Res.Free();
          end;
        finally
          ResolveParams.Free();
        end;
        { Scope request at a bare line start completes visible names. }
        Offset := Pos('CalcObj.', COMPLETE_APP_MID_TEXT);
        P := OffsetToPos(COMPLETE_APP_MID_TEXT, Offset);
        Params := TJSONObject.Create();
        TextDoc := TJSONObject.Create();
        TextDoc.Add('uri', 'file:///app.pas');
        Params.Add('textDocument', TextDoc);
        PosObj := TJSONObject.Create();
        PosObj.Add('line', Int64(P.Line));
        PosObj.Add('character', Int64(P.Character));
        Params.Add('position', PosObj);
        try
          AssertTrue('Scope completion handled',
            Handler.HandleRequest('textDocument/completion', Params, nil,
            Res, ErrCode, ErrMsg));
          try
            AssertEquals('Scope has no error', Int64(0), Int64(ErrCode));
            ScopeItem := ItemByLabel(Res, 'CalcObj');
            AssertTrue('Scope completes the global', ScopeItem <> nil);
            AssertTrue('Scope completes the unit',
              ItemByLabel(Res, 'LibA') <> nil);
          finally
            Res.Free();
          end;
        finally
          Params.Free();
        end;
        { Unknown methods are not ours; missing params are errors. }
        AssertTrue('Unknown method declined',
          not Handler.HandleRequest('textDocument/hover', nil, nil, Res,
          ErrCode, ErrMsg));
        Params := TJSONObject.Create();
        try
          AssertTrue('Missing uri reported',
            Handler.HandleRequest('textDocument/completion', Params, nil,
            Res, ErrCode, ErrMsg));
          AssertEquals('Missing uri is invalid params',
            Int64(LSP_ERR_INVALID_PARAMS), Int64(ErrCode));
        finally
          Params.Free();
        end;
      finally
        AppFacts.Free();
      end;
      finally
        Context.Free();
        Provider.Free();
      end;
    finally
      Server.Free();
    end;
  finally
    OutStream.Free();
    InStream.Free();
  end;
end;

procedure TTestLspComplete.TestHandlerCapabilities;
var
  Handler: TCompleteHandler;
  ClientCaps: TClientCapabilities;
  CapsObj: TJSONObject;
  Node: TJSONData;
begin
  Handler := TCompleteHandler.Create(nil, nil);
  ClientCaps := TClientCapabilities.Create();
  CapsObj := TJSONObject.Create();
  try
    Handler.PopulateServerCapabilities(ClientCaps, CapsObj);
    Node := CapsObj.FindPath('completionProvider.resolveProvider');
    AssertTrue('Resolve provider advertised',
      (Node <> nil) and (Node.JSONType = jtBoolean) and Node.AsBoolean);
    Node := CapsObj.FindPath('completionProvider.triggerCharacters');
    AssertTrue('Dot trigger advertised',
      (Node <> nil) and (Node.JSONType = jtArray) and
      (TJSONArray(Node).Count = 1) and
      (TJSONArray(Node).Items[0].AsString = '.'));
  finally
    CapsObj.Free();
    ClientCaps.Free();
    Handler.Free();
  end;
end;

procedure TTestLspComplete.TestFixtureFilesOnDisk;
var
  DiskLib, DiskApp: string;
begin
  AssertTrue('liba fixture loads', TryReadFixture('liba.pas', DiskLib));
  AssertTrue('app fixture loads', TryReadFixture('app.pas', DiskApp));
  AssertEquals('liba fixture matches inline', Trim(COMPLETE_LIB_TEXT),
    Trim(DiskLib));
  AssertEquals('app fixture matches inline', Trim(COMPLETE_APP_MID_TEXT),
    Trim(DiskApp));
  AssertTrue('liba fixture names the class',
    Pos('TCalc = class', DiskLib) >= 0);
  AssertTrue('app fixture has the broken receiver',
    Pos('CalcObj.', DiskApp) >= 0);
end;

initialization
  RegisterTest(TTestLspComplete);

end.
