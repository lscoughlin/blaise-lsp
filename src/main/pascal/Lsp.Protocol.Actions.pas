{
  blaise-lsp - Code action wire adapter (card F12).

  Maps the pure leaf in Lsp.Ide.Actions onto LSP 3.17
  textDocument/codeAction and codeAction/resolve. Only this unit knows
  about JSON, negotiated capabilities, URIs and line encodings.

  The snapshot comes from a provider the caller injects; the adapter never
  owns or frees snapshots. Clients without resolve support receive the
  edit inline; resolving clients receive an opaque data object and fetch
  the edit through codeAction/resolve, which revalidates diagnostic,
  target, region and dependency revision first. Edits encode as
  versioned documentChanges where the client supports them, otherwise as
  a plain changes map.
}
unit Lsp.Protocol.Actions;

interface

uses
  SysUtils, Classes, Generics.Collections,
  Json.Types,
  Lsp.Types, Lsp.Text, Lsp.Server, Lsp.Analysis,
  Lsp.Ide.Actions;

type
  { Snapshot source owned by the caller (the coordinator wires the
    analysis host; tests wire a pinned snapshot). The returned snapshot
    stays valid for the call; the handler never frees it. }
  TActionsSnapshotProvider = reference to function: TAnalysisSnapshot;

  { Wire adapter: answers textDocument/codeAction and codeAction/resolve
    for implementation-uses additions over unresolved names. Stateless:
    every request re-derives from current facts. }
  TActionsHandler = class(ILspRequestHandler)
  private
    [Weak] FServer: TLspServer;
    FProvider: TActionsSnapshotProvider;
    function SnapshotLineIndex(ASnap: TAnalysisSnapshot;
      AFileId: TFileId): TLineIndex;
    function RangeForOffset(ASnap: TAnalysisSnapshot; AFileId: TFileId;
      AOffset: Int; AFallback: TLineIndex;
      AEnc: TPositionEncoding): TLspRange;
    function EncodeDiagnostic(ASnap: TAnalysisSnapshot; AFileId: TFileId;
      const AAction: TUsesAddAction; AFallback: TLineIndex;
      AEnc: TPositionEncoding): TJSONObject;
    function EncodeEdit(ASnap: TAnalysisSnapshot; AFileId: TFileId;
      const AUri: string; AVersion: Int64; const AAction: TUsesAddAction;
      AFallback: TLineIndex; AEnc: TPositionEncoding;
      AVersioned: Boolean): TJSONData;
    function EncodeData(const AAction: TUsesAddAction;
      const AUri: string; const ARange: TByteSpan): TJSONObject;
    function EncodeAction(ASnap: TAnalysisSnapshot; AFileId: TFileId;
      const AUri: string; AVersion: Int64; const AAction: TUsesAddAction;
      const ARange: TByteSpan; AFallback: TLineIndex;
      AEnc: TPositionEncoding; AVersioned, AIncludeEdit: Boolean): TJSONObject;
    function AnswerCodeAction(AParams: TJSONData;
      out AResult: TJSONData; out AErrCode: Int32;
      out AErrMsg: string): Boolean;
    function AnswerResolve(AParams: TJSONData; out AResult: TJSONData;
      out AErrCode: Int32; out AErrMsg: string): Boolean;
  public
    constructor Create(AServer: TLspServer;
      AProvider: TActionsSnapshotProvider = nil);
    property SnapshotProvider: TActionsSnapshotProvider
      read FProvider write FProvider;
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData;
      ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32;
      out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
  end;

implementation

function EncodeRangeJson(const ARange: TLspRange): TJSONObject;
var
  StartObj, EndObj: TJSONObject;
begin
  Result := TJSONObject.Create();
  StartObj := TJSONObject.Create();
  StartObj.Add('line', Int64(ARange.StartPos.Line));
  StartObj.Add('character', Int64(ARange.StartPos.Character));
  Result.Add('start', StartObj);
  EndObj := TJSONObject.Create();
  EndObj.Add('line', Int64(ARange.EndPos.Line));
  EndObj.Add('character', Int64(ARange.EndPos.Character));
  Result.Add('end', EndObj);
end;

constructor TActionsHandler.Create(AServer: TLspServer;
  AProvider: TActionsSnapshotProvider = nil);
begin
  inherited Create();
  FServer := AServer;
  FProvider := AProvider;
end;

function TActionsHandler.SnapshotLineIndex(ASnap: TAnalysisSnapshot;
  AFileId: TFileId): TLineIndex;
var
  Doc: TDocumentRecord;
begin
  Result := nil;
  if ASnap <> nil then
    Result := ASnap.GetLineIndex(AFileId);
  if (Result = nil) and (FServer <> nil) then
  begin
    Doc := FServer.Documents.GetDocument(AFileId);
    if Doc <> nil then
      Result := Doc.LineIndex;
  end;
end;

function TActionsHandler.RangeForOffset(ASnap: TAnalysisSnapshot;
  AFileId: TFileId; AOffset: Int; AFallback: TLineIndex;
  AEnc: TPositionEncoding): TLspRange;
var
  Index: TLineIndex;
begin
  Result.StartPos := MakeLspPosition(0, 0);
  Result.EndPos := MakeLspPosition(0, 0);
  Index := nil;
  if ASnap <> nil then
    Index := ASnap.GetLineIndex(AFileId);
  if Index = nil then
    Index := AFallback;
  if Index <> nil then
    Result := Index.ByteSpanToRange(MakeByteSpan(AOffset, AOffset), AEnc);
end;

function TActionsHandler.EncodeDiagnostic(ASnap: TAnalysisSnapshot;
  AFileId: TFileId; const AAction: TUsesAddAction; AFallback: TLineIndex;
  AEnc: TPositionEncoding): TJSONObject;
var
  Range: TLspRange;
  Index: TLineIndex;
begin
  Result := TJSONObject.Create();
  try
    Index := nil;
    if ASnap <> nil then
      Index := ASnap.GetLineIndex(AFileId);
    if Index = nil then
      Index := AFallback;
    if (Index <> nil) and AAction.HasDiagSpan and
      (AAction.DiagSpan.EndOffset > AAction.DiagSpan.StartOffset) then
      Range := Index.ByteSpanToRange(AAction.DiagSpan, AEnc)
    else
    begin
      Range.StartPos := MakeLspPosition(0, 0);
      Range.EndPos := MakeLspPosition(0, 0);
    end;
    Result.Add('range', EncodeRangeJson(Range));
    Result.Add('severity', Int64(LSP_DIAG_ERROR));
    if AAction.DiagCode <> '' then
      Result.Add('code', AAction.DiagCode);
    Result.Add('source', 'blaise');
    Result.Add('message', AAction.DiagMessage);
  except
    Result.Free();
    raise;
  end;
end;

function TActionsHandler.EncodeEdit(ASnap: TAnalysisSnapshot;
  AFileId: TFileId; const AUri: string; AVersion: Int64;
  const AAction: TUsesAddAction; AFallback: TLineIndex;
  AEnc: TPositionEncoding; AVersioned: Boolean): TJSONData;
var
  Range: TLspRange;
  EditObj, TextDocObj, EntryObj: TJSONObject;
  EditsArr, DocChangesArr: TJSONArray;
  ChangesObj: TJSONObject;
begin
  Range := RangeForOffset(ASnap, AFileId, AAction.EditOffset, AFallback,
    AEnc);
  EditObj := TJSONObject.Create();
  EditObj.Add('range', EncodeRangeJson(Range));
  EditObj.Add('newText', AAction.EditText);
  EditsArr := TJSONArray.Create();
  EditsArr.Add(EditObj);
  if AVersioned then
  begin
    TextDocObj := TJSONObject.Create();
    TextDocObj.Add('uri', AUri);
    TextDocObj.Add('version', AVersion);
    EntryObj := TJSONObject.Create();
    EntryObj.Add('textDocument', TextDocObj);
    EntryObj.Add('edits', EditsArr);
    DocChangesArr := TJSONArray.Create();
    DocChangesArr.Add(EntryObj);
  end
  else
  begin
    ChangesObj := TJSONObject.Create();
    ChangesObj.Add(AUri, EditsArr);
  end;
  Result := TJSONObject.Create();
  try
    if AVersioned then
      TJSONObject(Result).Add('documentChanges', DocChangesArr)
    else
      TJSONObject(Result).Add('changes', ChangesObj);
  except
    Result.Free();
    raise;
  end;
end;

function TActionsHandler.EncodeData(const AAction: TUsesAddAction;
  const AUri: string; const ARange: TByteSpan): TJSONObject;
begin
  Result := TJSONObject.Create();
  try
    Result.Add('kind', ACTION_USES_ADD);
    Result.Add('target', AAction.TargetUnit);
    Result.Add('symbol', AAction.SymbolName);
    Result.Add('uri', AUri);
    Result.Add('rangeStart', Int64(ARange.StartOffset));
    Result.Add('rangeEnd', Int64(ARange.EndOffset));
    Result.Add('editOffset', Int64(AAction.EditOffset));
    Result.Add('editText', AAction.EditText);
    Result.Add('diagCode', AAction.DiagCode);
    Result.Add('diagStart', Int64(AAction.DiagSpan.StartOffset));
    Result.Add('diagEnd', Int64(AAction.DiagSpan.EndOffset));
    Result.Add('hasDiagSpan', AAction.HasDiagSpan);
    Result.Add('fingerprint', AAction.TargetFingerprint);
    Result.Add('contextId', AAction.TargetContextId);
  except
    Result.Free();
    raise;
  end;
end;

function TActionsHandler.EncodeAction(ASnap: TAnalysisSnapshot;
  AFileId: TFileId; const AUri: string; AVersion: Int64;
  const AAction: TUsesAddAction; const ARange: TByteSpan;
  AFallback: TLineIndex; AEnc: TPositionEncoding; AVersioned,
  AIncludeEdit: Boolean): TJSONObject;
var
  DiagsArr: TJSONArray;
begin
  Result := TJSONObject.Create();
  try
    Result.Add('title', AAction.Title);
    Result.Add('kind', AAction.Kind);
    DiagsArr := TJSONArray.Create();
    DiagsArr.Add(EncodeDiagnostic(ASnap, AFileId, AAction, AFallback,
      AEnc));
    Result.Add('diagnostics', DiagsArr);
    if AIncludeEdit then
      Result.Add('edit', EncodeEdit(ASnap, AFileId, AUri, AVersion,
        AAction, AFallback, AEnc, AVersioned));
    Result.Add('data', EncodeData(AAction, AUri, ARange));
  except
    Result.Free();
    raise;
  end;
end;

function IsIdentByte(const C: string): Boolean;
begin
  if C = '' then
    Exit(False);
  if C = '_' then
    Exit(True);
  if (CompareStr(C, 'a') >= 0) and (CompareStr(C, 'z') <= 0) then
    Exit(True);
  if (CompareStr(C, 'A') >= 0) and (CompareStr(C, 'Z') <= 0) then
    Exit(True);
  if (CompareStr(C, '0') >= 0) and (CompareStr(C, '9') <= 0) then
    Exit(True);
  Result := CompareStr(C, #127) > 0;
end;

{ Extracts the identifier at ASpan in AText into ASymbol with its exact
  byte span in AFull: a covered range must spell exactly one identifier,
  a cursor expands to the identifier under it. Returns False for anything
  else (whitespace, operators, numbers, empty text). }
function ExtractSymbol(const AText: string; const ASpan: TByteSpan;
  out ASymbol: string; out AFull: TByteSpan): Boolean;
var
  StartOff, EndOff, I: Int;
begin
  Result := False;
  ASymbol := '';
  AFull := MakeByteSpan(0, 0);
  if (ASpan.StartOffset < 0) or (ASpan.EndOffset < ASpan.StartOffset) or
    (ASpan.EndOffset > Length(AText)) then
    Exit;
  StartOff := ASpan.StartOffset;
  EndOff := ASpan.EndOffset;
  if EndOff = StartOff then
  begin
    while (StartOff > 0) and
      IsIdentByte(Copy(AText, StartOff - 1, 1)) do
      Dec(StartOff);
    while (EndOff < Length(AText)) and
      IsIdentByte(Copy(AText, EndOff, 1)) do
      Inc(EndOff);
  end
  else
  begin
    for I := StartOff to EndOff - 1 do
      if not IsIdentByte(Copy(AText, I, 1)) then
        Exit;
  end;
  if EndOff <= StartOff then
    Exit;
  if (CompareStr(Copy(AText, StartOff, 1), '0') >= 0) and
    (CompareStr(Copy(AText, StartOff, 1), '9') <= 0) then
    Exit;
  ASymbol := Copy(AText, StartOff, EndOff - StartOff);
  AFull := MakeByteSpan(StartOff, EndOff);
  Result := True;
end;

function ReadLspRange(AParams: TJSONData; out ARange: TLspRange): Boolean;
var
  RangeNode, StartNode, EndNode, LineNode, CharNode: TJSONData;
begin
  Result := False;
  ARange := MakeLspRange(MakeLspPosition(0, 0), MakeLspPosition(0, 0));
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;
  RangeNode := AParams.FindPath('range');
  if (RangeNode = nil) or (RangeNode.JSONType <> jtObject) then
    Exit;
  StartNode := RangeNode.FindPath('start');
  EndNode := RangeNode.FindPath('end');
  if (StartNode = nil) or (EndNode = nil) then
    Exit;
  LineNode := StartNode.FindPath('line');
  CharNode := StartNode.FindPath('character');
  if (LineNode = nil) or (CharNode = nil) then
    Exit;
  if (LineNode.JSONType <> jtNumber) or (CharNode.JSONType <> jtNumber) then
    Exit;
  ARange.StartPos := MakeLspPosition(Int(LineNode.AsInt64),
    Int(CharNode.AsInt64));
  LineNode := EndNode.FindPath('line');
  CharNode := EndNode.FindPath('character');
  if (LineNode = nil) or (CharNode = nil) then
    Exit;
  if (LineNode.JSONType <> jtNumber) or (CharNode.JSONType <> jtNumber) then
    Exit;
  ARange.EndPos := MakeLspPosition(Int(LineNode.AsInt64),
    Int(CharNode.AsInt64));
  Result := True;
end;

function ReadCodeActionUri(AParams: TJSONData; out AUri: string): Boolean;
var
  TextDoc, UriNode: TJSONData;
begin
  Result := False;
  AUri := '';
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;
  TextDoc := AParams.FindPath('textDocument');
  if (TextDoc = nil) or (TextDoc.JSONType <> jtObject) then
    Exit;
  UriNode := TextDoc.FindPath('uri');
  if (UriNode = nil) or (UriNode.JSONType <> jtString) then
    Exit;
  AUri := UriNode.AsString;
  Result := AUri <> '';
end;

{ True when the client's `only` filter rules out quickfixes. Absent or
  empty means every kind is wanted. }
function OnlyExcludesQuickfix(AParams: TJSONData): Boolean;
var
  CtxNode, OnlyNode, Item: TJSONData;
  I: Int;
begin
  Result := False;
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;
  CtxNode := AParams.FindPath('context');
  if (CtxNode = nil) or (CtxNode.JSONType <> jtObject) then
    Exit;
  OnlyNode := CtxNode.FindPath('only');
  if (OnlyNode = nil) or (OnlyNode.JSONType <> jtArray) then
    Exit;
  if TJSONArray(OnlyNode).Count = 0 then
    Exit;
  Result := True;
  for I := 0 to TJSONArray(OnlyNode).Count - 1 do
  begin
    Item := TJSONArray(OnlyNode).Items[I];
    if (Item <> nil) and (Item.JSONType = jtString) and
      (Item.AsString = ACTION_KIND_QUICKFIX) then
      Exit(False);
  end;
end;

function TActionsHandler.AnswerCodeAction(AParams: TJSONData;
  out AResult: TJSONData; out AErrCode: Int32;
  out AErrMsg: string): Boolean;
var
  Uri, Symbol: string;
  ReqRange: TLspRange;
  ByteSpan: TByteSpan;
  FileId: TFileId;
  Doc: TDocumentRecord;
  Snap: TAnalysisSnapshot;
  Index: TLineIndex;
  Enc: TPositionEncoding;
  Actions: TList<TUsesAddAction>;
  Arr: TJSONArray;
  I: Int;
  IncludeEdit, Versioned: Boolean;
begin
  AResult := nil;
  AErrCode := LSP_ERR_INVALID_PARAMS;
  AErrMsg := 'codeAction requires textDocument.uri and range';
  Result := False;
  if not ReadCodeActionUri(AParams, Uri) then
    Exit(True);
  if not ReadLspRange(AParams, ReqRange) then
    Exit(True);
  if OnlyExcludesQuickfix(AParams) then
  begin
    AResult := TJSONArray.Create();
    AErrCode := 0;
    AErrMsg := '';
    Exit(True);
  end;
  if FServer = nil then
  begin
    AResult := TJSONArray.Create();
    AErrCode := 0;
    AErrMsg := '';
    Exit(True);
  end;
  FileId := FServer.Documents.FindByUri(Uri);
  if FileId <= 0 then
  begin
    AResult := TJSONArray.Create();
    AErrCode := 0;
    AErrMsg := '';
    Exit(True);
  end;
  Doc := FServer.Documents.GetDocument(FileId);
  if (Doc = nil) or (Doc.SyncBroken) then
  begin
    AResult := TJSONArray.Create();
    AErrCode := 0;
    AErrMsg := '';
    Exit(True);
  end;
  Enc := FServer.ClientCaps.PositionEncoding;
  if not Doc.LineIndex.RangeToByteSpan(ReqRange, Enc, ByteSpan) then
  begin
    AErrCode := LSP_ERR_INVALID_PARAMS;
    AErrMsg := 'codeAction range outside the document';
    Exit(True);
  end;
  { Re-anchor the query on the exact identifier so a wide client range
    cannot smear the symbol check. }
  if not ExtractSymbol(Doc.Text, ByteSpan, Symbol, ByteSpan) then
  begin
    AResult := TJSONArray.Create();
    AErrCode := 0;
    AErrMsg := '';
    Exit(True);
  end;
  if not Assigned(FProvider) then
  begin
    AResult := TJSONArray.Create();
    AErrCode := 0;
    AErrMsg := '';
    Exit(True);
  end;
  Snap := FProvider();
  if Snap = nil then
  begin
    AResult := TJSONArray.Create();
    AErrCode := 0;
    AErrMsg := '';
    Exit(True);
  end;
  if Snap.GetSyntax(FileId) = nil then
  begin
    AResult := TJSONArray.Create();
    AErrCode := 0;
    AErrMsg := '';
    Exit(True);
  end;
  Actions := CollectUsesAddActions(Snap, FileId, ByteSpan, Symbol, nil);
  try
    Arr := TJSONArray.Create();
    AResult := Arr;
    Index := SnapshotLineIndex(Snap, FileId);
    IncludeEdit := not FServer.ClientCaps.SupportsCodeActionResolve;
    Versioned := FServer.ClientCaps.SupportsVersionedDocumentChanges;
    for I := 0 to Actions.Count - 1 do
      Arr.Add(EncodeAction(Snap, FileId, Uri, Doc.Version, Actions[I],
        ByteSpan, Index, Enc, Versioned, IncludeEdit));
  finally
    Actions.Free();
  end;
  AErrCode := 0;
  AErrMsg := '';
  Result := True;
end;

function ReadResolveData(AParams: TJSONData; out AAction: TUsesAddAction;
  out AUri: string; out ARange: TByteSpan): Boolean;
var
  DataNode, Node: TJSONData;

  function ReadStr(const AName: string; out AValue: string): Boolean;
  begin
    Result := False;
    AValue := '';
    Node := DataNode.FindPath(AName);
    if (Node = nil) or (Node.JSONType <> jtString) then
      Exit;
    AValue := Node.AsString;
    Result := True;
  end;

  function ReadInt(const AName: string; out AValue: Int): Boolean;
  begin
    Result := False;
    AValue := 0;
    Node := DataNode.FindPath(AName);
    if (Node = nil) or (Node.JSONType <> jtNumber) then
      Exit;
    AValue := Int(Node.AsInt64);
    Result := True;
  end;

  function ReadBool(const AName: string; out AValue: Boolean): Boolean;
  begin
    Result := False;
    AValue := False;
    Node := DataNode.FindPath(AName);
    if (Node = nil) or (Node.JSONType <> jtBoolean) then
      Exit;
    AValue := Node.AsBoolean;
    Result := True;
  end;

var
  Kind: string;
  RangeStart, RangeEnd: Int;
begin
  Result := False;
  AUri := '';
  ARange := MakeByteSpan(0, 0);
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;
  DataNode := AParams.FindPath('data');
  if (DataNode = nil) or (DataNode.JSONType <> jtObject) then
    Exit;
  if not ReadStr('kind', Kind) or (Kind <> ACTION_USES_ADD) then
    Exit;
  if not ReadStr('target', AAction.TargetUnit) or
    (AAction.TargetUnit = '') then
    Exit;
  if not ReadStr('symbol', AAction.SymbolName) or
    (AAction.SymbolName = '') then
    Exit;
  if not ReadStr('uri', AUri) or (AUri = '') then
    Exit;
  if not ReadInt('rangeStart', RangeStart) or
    not ReadInt('rangeEnd', RangeEnd) or (RangeEnd <= RangeStart) then
    Exit;
  ARange := MakeByteSpan(RangeStart, RangeEnd);
  if not ReadInt('editOffset', AAction.EditOffset) or
    (AAction.EditOffset < 0) then
    Exit;
  if not ReadStr('editText', AAction.EditText) or
    (AAction.EditText = '') then
    Exit;
  if not ReadStr('diagCode', AAction.DiagCode) then
    Exit;
  if not ReadInt('diagStart', AAction.DiagSpan.StartOffset) then
    Exit;
  if not ReadInt('diagEnd', AAction.DiagSpan.EndOffset) then
    Exit;
  if not ReadBool('hasDiagSpan', AAction.HasDiagSpan) then
    Exit;
  if not ReadStr('fingerprint', AAction.TargetFingerprint) then
    Exit;
  if not ReadStr('contextId', AAction.TargetContextId) then
    Exit;
  AAction.Title := '';
  AAction.Kind := ACTION_KIND_QUICKFIX;
  AAction.DiagMessage := '';
  AAction.SnapRevision := 0;
  Result := True;
end;

function TActionsHandler.AnswerResolve(AParams: TJSONData;
  out AResult: TJSONData; out AErrCode: Int32;
  out AErrMsg: string): Boolean;
var
  Stored, Fresh: TUsesAddAction;
  Uri: string;
  ReqRange: TByteSpan;
  FileId: TFileId;
  Doc: TDocumentRecord;
  Snap: TAnalysisSnapshot;
  Index: TLineIndex;
  Enc: TPositionEncoding;
  Status: TResolveActionStatus;
  Versioned: Boolean;
begin
  AResult := nil;
  AErrCode := LSP_ERR_INVALID_PARAMS;
  AErrMsg := 'codeAction/resolve requires a uses-add data object';
  Result := False;
  if not ReadResolveData(AParams, Stored, Uri, ReqRange) then
    Exit(True);
  if (FServer = nil) or not Assigned(FProvider) then
  begin
    AErrCode := LSP_ERR_REQUEST_FAILED;
    AErrMsg := 'no code action facts available';
    Exit(True);
  end;
  FileId := FServer.Documents.FindByUri(Uri);
  if FileId <= 0 then
  begin
    AErrCode := LSP_ERR_CONTENT_MODIFIED;
    AErrMsg := 'code action no longer valid: document closed';
    Exit(True);
  end;
  Snap := FProvider();
  if Snap = nil then
  begin
    AErrCode := LSP_ERR_REQUEST_FAILED;
    AErrMsg := 'no code action facts available';
    Exit(True);
  end;
  { Re-anchor on the stored identifier span; the stored evidence span may
    be positionless while the request range always spells the symbol. }
  Status := TryResolveUsesAddAction(Snap, FileId, ReqRange, Stored, Fresh,
    nil);
  if Status = rasUnknown then
  begin
    AErrCode := LSP_ERR_REQUEST_FAILED;
    AErrMsg := 'cannot revalidate code action';
    Exit(True);
  end;
  if Status = rasStale then
  begin
    AErrCode := LSP_ERR_CONTENT_MODIFIED;
    AErrMsg := 'code action no longer valid: diagnostic, target, region' +
      ' or dependency revision changed';
    Exit(True);
  end;
  Doc := FServer.Documents.GetDocument(FileId);
  Index := SnapshotLineIndex(Snap, FileId);
  Enc := FServer.ClientCaps.PositionEncoding;
  Versioned := FServer.ClientCaps.SupportsVersionedDocumentChanges;
  if Doc <> nil then
    AResult := EncodeAction(Snap, FileId, Uri, Doc.Version, Fresh,
      ReqRange, Index, Enc, Versioned, True)
  else
    AResult := EncodeAction(Snap, FileId, Uri, 0, Fresh, ReqRange,
      Index, Enc, Versioned, True);
  AErrCode := 0;
  AErrMsg := '';
  Result := True;
end;

procedure TActionsHandler.PopulateServerCapabilities(
  const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
var
  ProviderObj: TJSONObject;
  KindsArr: TJSONArray;
begin
  ProviderObj := TJSONObject.Create();
  ProviderObj.Add('resolveProvider', True);
  KindsArr := TJSONArray.Create();
  KindsArr.Add(ACTION_KIND_QUICKFIX);
  ProviderObj.Add('codeActionKinds', KindsArr);
  ACapsObj.Add('codeActionProvider', ProviderObj);
end;

function TActionsHandler.HandleRequest(const AMethod: string;
  AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData;
  out AErrCode: Int32; out AErrMsg: string): Boolean;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  Result := False;
  if AMethod = 'textDocument/codeAction' then
    Exit(AnswerCodeAction(AParams, AResult, AErrCode, AErrMsg));
  if AMethod = 'codeAction/resolve' then
    Exit(AnswerResolve(AParams, AResult, AErrCode, AErrMsg));
end;

procedure TActionsHandler.OnDocumentChanged(AFileId: TFileId;
  AServer: TObject);
begin
  { Stateless: every request reads current facts, so overlay edits need
    no eager work here. }
end;

procedure TActionsHandler.OnDocumentClosed(AFileId: TFileId;
  AServer: TObject);
begin
end;

procedure TActionsHandler.OnWorkspaceChanged(const AAdded,
  ARemoved: TStringList; AServer: TObject);
begin
end;

end.
