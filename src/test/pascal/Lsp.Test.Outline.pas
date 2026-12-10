{
  blaise-lsp - Syntax-only document outline (card S1) unit tests.

  Covers module/type/routine nesting, missing-semicolon recovery, the
  resolver-barrier acceptance (outline while semantic work is parked),
  hierarchical/flat negotiation, and end-to-end stdio transcripts.
}
unit Lsp.Test.Outline;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Server, Lsp.Ide.Outline;

const
  OUTLINE_SHAPES_TEXT =
    'unit Shapes;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'uses SysUtils;'#10 +
    ''#10 +
    'type'#10 +
    '  TShape = class'#10 +
    '  private'#10 +
    '    FSize: Int;'#10 +
    '  public'#10 +
    '    constructor Create(ASize: Int);'#10 +
    '    procedure Draw; virtual;'#10 +
    '    property Size: Int read FSize;'#10 +
    '  end;'#10 +
    ''#10 +
    '  TColor = (Red, Green, Blue);'#10 +
    ''#10 +
    '  TAlias = Int;'#10 +
    ''#10 +
    'const'#10 +
    '  DefaultColor = 1;'#10 +
    ''#10 +
    'var'#10 +
    '  ShapeCount: Int;'#10 +
    ''#10 +
    'procedure PaintShape(S: TShape);'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'procedure PaintShape(S: TShape);'#10 +
    'begin'#10 +
    'end;'#10 +
    ''#10 +
    'constructor TShape.Create(ASize: Int);'#10 +
    'begin'#10 +
    'end;'#10 +
    ''#10 +
    'procedure TShape.Draw;'#10 +
    'begin'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  { Standalone unit with a broken routine header: the missing semicolon
    after BrokenRoutine must not swallow FollowingRoutine. }
  OUTLINE_RECOVERY_TEXT =
    'unit Recovery;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'procedure BrokenRoutine'#10 +
    'procedure FollowingRoutine; forward;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'procedure BrokenRoutine;'#10 +
    'begin'#10 +
    'end;'#10 +
    ''#10 +
    'procedure FollowingRoutine;'#10 +
    'begin'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

type
  { Fake resolver that parks on a gate like a real analysis job waiting
    for project state. The outline path must never touch this object. }
  TBlockingResolver = class(TThread)
  private
    FGate: TEvent;
  public
    constructor Create(AGate: TEvent);
    procedure Execute; override;
  end;

  TTestLspOutline = class(TTestCase)
  private
    function CollectNames(ADoc: TOutlineDocument): TStringList;
    function CountName(AList: TStringList; const AName: string): Int;
    function FindNode(ANodes: TList<TOutlineNode>; const AName: string): TOutlineNode;
    function FindNodeDeep(ANodes: TList<TOutlineNode>; const AName: string): TOutlineNode;
    function JsonEscape(const S: string): string;
    function FrameMsg(const ABody: string): string;
    function ReadAllFrames(const AData: string): TStringList;
    function CollectResultNames(AResult: TJSONData): TStringList;
    function FindResultByName(AResult: TJSONData; const AName: string): TJSONData;
  published
    procedure TestModuleAndNesting;
    procedure TestMissingSemicolonRecovery;
    procedure TestResolverBarrierDirect;
    procedure TestHierarchicalVsFlat;
    procedure TestTranscriptOutlineHierarchical;
    procedure TestTranscriptOutlineFlat;
    procedure TestEmptyAndProgram;
  end;

implementation

{ TBlockingResolver }

constructor TBlockingResolver.Create(AGate: TEvent);
begin
  { Create(False) starts the thread after this constructor returns, so
    FGate is assigned before Execute can run. }
  inherited Create(False);
  FGate := AGate;
end;

procedure TBlockingResolver.Execute;
begin
  if FGate <> nil then
    FGate.WaitFor(INFINITE);
end;

function TTestLspOutline.CollectNames(ADoc: TOutlineDocument): TStringList;
begin
  Result := TStringList.Create();
  ADoc.CollectNames(Result);
end;

function TTestLspOutline.CountName(AList: TStringList; const AName: string): Int;
var
  I: Int;
begin
  Result := 0;
  for I := 0 to AList.Count - 1 do
  begin
    if AList[I] = AName then
      Inc(Result);
  end;
end;

function TTestLspOutline.FindNode(ANodes: TList<TOutlineNode>; const AName: string): TOutlineNode;
var
  I: Int;
begin
  Result := nil;
  for I := 0 to ANodes.Count - 1 do
  begin
    if ANodes[I].Name = AName then
      Exit(ANodes[I]);
  end;
end;

function TTestLspOutline.FindNodeDeep(ANodes: TList<TOutlineNode>; const AName: string): TOutlineNode;
var
  I: Int;
begin
  Result := FindNode(ANodes, AName);
  if Result <> nil then
    Exit;
  for I := 0 to ANodes.Count - 1 do
  begin
    Result := FindNodeDeep(ANodes[I].Children, AName);
    if Result <> nil then
      Exit;
  end;
end;

function TTestLspOutline.JsonEscape(const S: string): string;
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

function TTestLspOutline.FrameMsg(const ABody: string): string;
begin
  Result := 'Content-Length: ' + IntToStr(Length(ABody)) + #13#10#13#10 + ABody;
end;

function TTestLspOutline.ReadAllFrames(const AData: string): TStringList;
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

function TTestLspOutline.CollectResultNames(AResult: TJSONData): TStringList;

  procedure Walk(ANode: TJSONData);
  var
    NameNode, ChildrenNode: TJSONData;
    K: Int;
  begin
    if (ANode = nil) or (ANode.JSONType <> jtObject) then
      Exit;
    NameNode := ANode.FindPath('name');
    if (NameNode <> nil) and (NameNode.JSONType = jtString) then
      Result.Add(NameNode.AsString);
    ChildrenNode := ANode.FindPath('children');
    if (ChildrenNode <> nil) and (ChildrenNode.JSONType = jtArray) then
    begin
      for K := 0 to TJSONArray(ChildrenNode).Count - 1 do
        Walk(TJSONArray(ChildrenNode).Items[K]);
    end;
  end;

var
  I: Int;
begin
  Result := TStringList.Create();
  if (AResult <> nil) and (AResult.JSONType = jtArray) then
  begin
    for I := 0 to TJSONArray(AResult).Count - 1 do
      Walk(TJSONArray(AResult).Items[I]);
  end;
end;

function TTestLspOutline.FindResultByName(AResult: TJSONData; const AName: string): TJSONData;

  function Walk(ANode: TJSONData): TJSONData;
  var
    NameNode, ChildrenNode: TJSONData;
    K: Int;
    Found: TJSONData;
  begin
    Result := nil;
    if (ANode = nil) or (ANode.JSONType <> jtObject) then
      Exit;
    NameNode := ANode.FindPath('name');
    if (NameNode <> nil) and (NameNode.JSONType = jtString) and (NameNode.AsString = AName) then
      Exit(ANode);
    ChildrenNode := ANode.FindPath('children');
    if (ChildrenNode <> nil) and (ChildrenNode.JSONType = jtArray) then
    begin
      for K := 0 to TJSONArray(ChildrenNode).Count - 1 do
      begin
        Found := Walk(TJSONArray(ChildrenNode).Items[K]);
        if Found <> nil then
          Exit(Found);
      end;
    end;
  end;

var
  I: Int;
  Found: TJSONData;
begin
  Result := nil;
  if (AResult = nil) or (AResult.JSONType <> jtArray) then
    Exit;
  for I := 0 to TJSONArray(AResult).Count - 1 do
  begin
    Found := Walk(TJSONArray(AResult).Items[I]);
    if Found <> nil then
      Exit(Found);
  end;
end;

procedure TTestLspOutline.TestModuleAndNesting;
var
  Doc: TOutlineDocument;
  Names: TStringList;
  ModuleNode, ShapeNode, ColorNode, PaintNode, DrawNode, SizeNode, CtorNode, FieldNode: TOutlineNode;
begin
  Doc := BuildOutline(11, OUTLINE_SHAPES_TEXT);
  try
    AssertEquals('One module root', Int64(1), Int64(Doc.Roots.Count));
    ModuleNode := Doc.Roots[0];
    AssertEquals('Module name', 'Shapes', ModuleNode.Name);
    AssertEquals('Module kind', Int64(LSK_MODULE), Int64(ModuleNode.Kind));

    Names := CollectNames(Doc);
    try
      AssertTrue('TShape outlined', CountName(Names, 'TShape') > 0);
      AssertTrue('Draw outlined', CountName(Names, 'Draw') > 0);
      AssertTrue('PaintShape outlined', CountName(Names, 'PaintShape') > 0);
      AssertTrue('Enum members outlined', CountName(Names, 'Green') > 0);
    finally
      Names.Free();
    end;

    ShapeNode := FindNode(ModuleNode.Children, 'TShape');
    AssertTrue('TShape is a direct module child', ShapeNode <> nil);
    AssertEquals('TShape kind', Int64(LSK_CLASS), Int64(ShapeNode.Kind));
    Names := CollectNames(Doc);

    DrawNode := FindNode(ShapeNode.Children, 'Draw');
    AssertTrue('Draw nests under TShape', DrawNode <> nil);
    AssertEquals('Draw kind', Int64(LSK_METHOD), Int64(DrawNode.Kind));

    CtorNode := FindNode(ShapeNode.Children, 'Create');
    AssertTrue('Create nests under TShape', CtorNode <> nil);
    AssertEquals('Create kind', Int64(LSK_CONSTRUCTOR), Int64(CtorNode.Kind));

    SizeNode := FindNode(ShapeNode.Children, 'Size');
    AssertTrue('Size nests under TShape', SizeNode <> nil);
    AssertEquals('Size kind', Int64(LSK_PROPERTY), Int64(SizeNode.Kind));

    FieldNode := FindNode(ShapeNode.Children, 'FSize');
    AssertTrue('FSize nests under TShape', FieldNode <> nil);
    AssertEquals('FSize kind', Int64(LSK_FIELD), Int64(FieldNode.Kind));

    ColorNode := FindNode(ModuleNode.Children, 'TColor');
    AssertTrue('TColor is a direct module child', ColorNode <> nil);
    AssertEquals('TColor kind', Int64(LSK_ENUM), Int64(ColorNode.Kind));
    AssertEquals('Three enum members', Int64(3), Int64(ColorNode.Children.Count));
    AssertEquals('First member', 'Red', ColorNode.Children[0].Name);
    AssertEquals('Member kind', Int64(LSK_ENUMMEMBER), Int64(ColorNode.Children[0].Kind));

    PaintNode := FindNode(ModuleNode.Children, 'PaintShape');
    AssertTrue('PaintShape is a direct module child', PaintNode <> nil);
    AssertEquals('PaintShape kind', Int64(LSK_FUNCTION), Int64(PaintNode.Kind));
    AssertTrue('PaintShape range is ordered',
      PaintNode.Span.EndOffset > PaintNode.Span.StartOffset);
    AssertTrue('PaintShape name range sits inside its range',
      (PaintNode.NameSpan.StartOffset >= PaintNode.Span.StartOffset) and
      (PaintNode.NameSpan.EndOffset <= PaintNode.Span.EndOffset));
  finally
    Doc.Free();
  end;
end;

procedure TTestLspOutline.TestMissingSemicolonRecovery;
var
  Doc: TOutlineDocument;
  Names: TStringList;
  ModuleNode, BrokenNode, FollowingNode: TOutlineNode;
begin
  Doc := BuildOutline(12, OUTLINE_RECOVERY_TEXT);
  try
    AssertEquals('One module root', Int64(1), Int64(Doc.Roots.Count));
    ModuleNode := Doc.Roots[0];
    AssertEquals('Module name', 'Recovery', ModuleNode.Name);

    Names := CollectNames(Doc);
    try
      AssertTrue('Broken routine still outlined', CountName(Names, 'BrokenRoutine') > 0);
      AssertTrue('Routine after the break still outlined',
        CountName(Names, 'FollowingRoutine') > 0);
    finally
      Names.Free();
    end;

    { The interface forward and the implementation body both appear. }
    BrokenNode := FindNodeDeep(ModuleNode.Children, 'BrokenRoutine');
    AssertTrue('BrokenRoutine node found', BrokenNode <> nil);
    FollowingNode := FindNodeDeep(ModuleNode.Children, 'FollowingRoutine');
    AssertTrue('FollowingRoutine node found', FollowingNode <> nil);
    AssertTrue('FollowingRoutine range is ordered',
      FollowingNode.Span.EndOffset > FollowingNode.Span.StartOffset);
    AssertTrue('FollowingRoutine starts on its own line',
      FollowingNode.NameLine > BrokenNode.NameLine);
  finally
    Doc.Free();
  end;
end;

procedure TTestLspOutline.TestResolverBarrierDirect;
var
  Gate: TEvent;
  Resolver: TBlockingResolver;
  BeforeNames, AfterNames: TStringList;
  Doc: TOutlineDocument;
  I: Int;
  Same: Boolean;
begin
  { Park the fake resolver like analysis waiting on project state. }
  Gate := TEvent.Create(True, False);
  Resolver := TBlockingResolver.Create(Gate);
  try
    { The outline completes while the gate is still closed: it only reads
      buffer text through the tokenizer. }
    Doc := BuildOutline(13, OUTLINE_RECOVERY_TEXT);
    try
      BeforeNames := CollectNames(Doc);
      try
        AssertTrue('Outline before resolver completes finds the routine',
          CountName(BeforeNames, 'FollowingRoutine') > 0);
      finally
        { Kept for the after-release comparison below. }
      end;
    finally
      Doc.Free();
    end;

    Gate.SetEvent();
    Resolver.WaitFor();
    AssertTrue('Parked resolver released', Resolver.Finished);

    Doc := BuildOutline(13, OUTLINE_RECOVERY_TEXT);
    try
      AfterNames := CollectNames(Doc);
      try
        AssertTrue('Outline after release finds the routine',
          CountName(AfterNames, 'FollowingRoutine') > 0);
        Same := BeforeNames.Count = AfterNames.Count;
        if Same then
        begin
          for I := 0 to BeforeNames.Count - 1 do
          begin
            if BeforeNames[I] <> AfterNames[I] then
            begin
              Same := False;
              Break;
            end;
          end;
        end;
        AssertTrue('Outline identical before and after the barrier', Same);
      finally
        AfterNames.Free();
      end;
    finally
      Doc.Free();
    end;
    BeforeNames.Free();
  finally
    Resolver.Free();
    Gate.Free();
  end;
end;

procedure TTestLspOutline.TestHierarchicalVsFlat;
var
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TOutlineHandler;
  HandlerIntf: ILspRequestHandler;
  Params, TextDoc: TJSONObject;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  HierItem, FlatItem: TJSONData;
  ChildrenNode, LocNode: TJSONData;
begin
  InStream := TMemoryInputStream.Create('');
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := TOutlineHandler.Create(Server);
      HandlerIntf := Handler;
      Server.Handler := HandlerIntf;
      Server.Documents.DidOpen('file:///shapes.pas', 'blaise', 1, OUTLINE_SHAPES_TEXT);

      { Hierarchical negotiation on. }
      Server.ClientCaps.SupportsHierarchicalDocumentSymbols := True;
      Params := TJSONObject.Create();
      TextDoc := TJSONObject.Create();
      TextDoc.Add('uri', 'file:///shapes.pas');
      Params.Add('textDocument', TextDoc);
      try
        AssertTrue('Hierarchical request handled',
          Handler.HandleRequest('textDocument/documentSymbol', Params, nil, Res, ErrCode, ErrMsg));
        try
          AssertEquals('No error', Int64(0), Int64(ErrCode));
          AssertTrue('Array result', (Res <> nil) and (Res.JSONType = jtArray));
          HierItem := FindResultByName(Res, 'TShape');
          AssertTrue('TShape present', HierItem <> nil);
          ChildrenNode := HierItem.FindPath('children');
          AssertTrue('Hierarchical children present',
            (ChildrenNode <> nil) and (ChildrenNode.JSONType = jtArray) and
            (TJSONArray(ChildrenNode).Count = 4));
          AssertTrue('selectionRange present',
            HierItem.FindPath('selectionRange') <> nil);
        finally
          Res.Free();
        end;
      finally
        Params.Free();
      end;

      { Flat fallback negotiated off. }
      Server.ClientCaps.SupportsHierarchicalDocumentSymbols := False;
      Params := TJSONObject.Create();
      TextDoc := TJSONObject.Create();
      TextDoc.Add('uri', 'file:///shapes.pas');
      Params.Add('textDocument', TextDoc);
      try
        AssertTrue('Flat request handled',
          Handler.HandleRequest('textDocument/documentSymbol', Params, nil, Res, ErrCode, ErrMsg));
        try
          AssertEquals('No error', Int64(0), Int64(ErrCode));
          AssertTrue('Array result', (Res <> nil) and (Res.JSONType = jtArray));
          FlatItem := FindResultByName(Res, 'Draw');
          AssertTrue('Draw present', FlatItem <> nil);
          LocNode := FlatItem.FindPath('location.uri');
          AssertTrue('Flat location carries the URI', (LocNode <> nil) and
            (LocNode.JSONType = jtString) and (LocNode.AsString = 'file:///shapes.pas'));
          LocNode := FlatItem.FindPath('containerName');
          AssertTrue('Flat container names the owner', (LocNode <> nil) and
            (LocNode.JSONType = jtString) and (LocNode.AsString = 'Shapes.TShape'));
        finally
          Res.Free();
        end;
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
end;

procedure TTestLspOutline.TestTranscriptOutlineHierarchical;
var
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TOutlineHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  Found: Boolean;
  Names: TStringList;
begin
  InputData :=
    FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"textDocument":{"documentSymbol":{"hierarchicalDocumentSymbolSupport":true}}}}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///recovery.pas","languageId":"blaise","version":1,"text":"' + JsonEscape(OUTLINE_RECOVERY_TEXT) + '"}}}') +
    FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/documentSymbol","params":{"textDocument":{"uri":"file:///recovery.pas"}}}') +
    FrameMsg('{"jsonrpc":"2.0","id":3,"method":"shutdown","params":null}') +
    FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

  InStream := TMemoryInputStream.Create(InputData);
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := TOutlineHandler.Create(Server);
      HandlerIntf := Handler;
      Server.Handler := HandlerIntf;
      ExitCode := Server.Run();
      AssertEquals('Clean exit after shutdown', Int64(0), Int64(ExitCode));
    finally
      Server.Free();
    end;

    Frames := ReadAllFrames(OutStream.ToString());
    try
      AssertTrue('Frames emitted', Frames.Count >= 3);
      Found := False;
      for I := 0 to Frames.Count - 1 do
      begin
        if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
          Continue;
        try
          if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
          begin
            AssertTrue('Outline response carries a result', Msg.Result <> nil);
            Names := CollectResultNames(Msg.Result);
            try
              AssertTrue('Transcript finds the routine after the break',
                CountName(Names, 'FollowingRoutine') > 0);
              AssertTrue('Transcript finds the broken routine too',
                CountName(Names, 'BrokenRoutine') > 0);
              AssertTrue('Transcript names the module',
                CountName(Names, 'Recovery') > 0);
            finally
              Names.Free();
            end;
            Found := True;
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
      AssertTrue('Outline response frame observed', Found);
    finally
      Frames.Free();
    end;
  finally
    OutStream.Free();
    InStream.Free();
  end;
end;

procedure TTestLspOutline.TestTranscriptOutlineFlat;
var
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TOutlineHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I: Int;
  Found: Boolean;
  Item, LocNode: TJSONData;
  FlatCount: Int;
begin
  { No documentSymbol capability: the server must fall back to flat
    SymbolInformation objects with location URIs. }
  InputData :=
    FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
    FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///shapes.pas","languageId":"blaise","version":1,"text":"' + JsonEscape(OUTLINE_SHAPES_TEXT) + '"}}}') +
    FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/documentSymbol","params":{"textDocument":{"uri":"file:///shapes.pas"}}}') +
    FrameMsg('{"jsonrpc":"2.0","id":3,"method":"shutdown","params":null}') +
    FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

  InStream := TMemoryInputStream.Create(InputData);
  OutStream := TMemoryOutputStream.Create();
  try
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := TOutlineHandler.Create(Server);
      HandlerIntf := Handler;
      Server.Handler := HandlerIntf;
      ExitCode := Server.Run();
      AssertEquals('Clean exit after shutdown', Int64(0), Int64(ExitCode));
    finally
      Server.Free();
    end;

    Frames := ReadAllFrames(OutStream.ToString());
    try
      Found := False;
      FlatCount := 0;
      for I := 0 to Frames.Count - 1 do
      begin
        if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
          Continue;
        try
          if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
          begin
            AssertTrue('Flat response carries a result', Msg.Result <> nil);
            AssertTrue('Flat result is an array',
              (Msg.Result <> nil) and (Msg.Result.JSONType = jtArray));
            FlatCount := TJSONArray(Msg.Result).Count;
            Item := FindResultByName(Msg.Result, 'TShape');
            AssertTrue('TShape present in flat outline', Item <> nil);
            LocNode := Item.FindPath('location.uri');
            AssertTrue('Flat item carries the document URI', (LocNode <> nil) and
              (LocNode.AsString = 'file:///shapes.pas'));
            Found := True;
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
      AssertTrue('Flat outline response observed', Found);
      AssertTrue('Flat outline is nonempty', FlatCount > 5);
    finally
      Frames.Free();
    end;
  finally
    OutStream.Free();
    InStream.Free();
  end;
end;

procedure TTestLspOutline.TestEmptyAndProgram;
var
  Doc: TOutlineDocument;
  Arr: TJSONArray;
  ModuleNode: TOutlineNode;
begin
  Doc := BuildOutline(14, 'program Main;'#10'begin'#10'end.'#10);
  try
    AssertEquals('Program yields one root', Int64(1), Int64(Doc.Roots.Count));
    ModuleNode := Doc.Roots[0];
    AssertEquals('Program module name', 'Main', ModuleNode.Name);
  finally
    Doc.Free();
  end;

  Doc := BuildOutline(15, '');
  try
    AssertEquals('Empty buffer yields no roots', Int64(0), Int64(Doc.Roots.Count));
    Arr := EncodeOutlineHierarchical(Doc, nil, peUtf16);
    try
      AssertEquals('Empty buffer encodes to an empty array', Int64(0), Int64(Arr.Count));
    finally
      Arr.Free();
    end;
  finally
    Doc.Free();
  end;
end;

initialization
  RegisterTest(TTestLspOutline);

end.
