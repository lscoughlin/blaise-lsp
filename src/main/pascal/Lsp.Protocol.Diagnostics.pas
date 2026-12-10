{
  blaise-lsp - Diagnostics wire adapter (card F10).

  Maps the pure leaf in Lsp.Ide.Diagnostics onto LSP 3.17 pull
  (textDocument/diagnostic, workspace/diagnostic) and the push fallback
  (textDocument/publishDiagnostics). Only this unit knows about JSON,
  negotiated capabilities, URIs and line encodings.

  The analysis snapshot comes from an ISnapshotProvider the coordinator
  wires to the analysis host. The adapter never owns or frees snapshots;
  every pull reads the single snapshot the provider returns, so a pinned
  (possibly superseded) snapshot yields its own revision's report and a
  fresh snapshot yields fresh diagnostics: a superseded result can never
  overwrite a newer one.

  Push fallback: OnDocumentChanged publishes only when the client did not
  negotiate pull diagnostics, and then for every open file whose report
  moved against the retained ids -- a dependency edit re-analyses
  dependents, so the caller of a breaking import is republished too.
  The notification carries the document version only where the client
  supports it, and an empty array once the file is clean again.
  OnDocumentClosed clears a push client's markers best-effort via the
  snapshot's retained URI.
}
unit Lsp.Protocol.Diagnostics;

interface

uses
  SysUtils, Classes, Generics.Collections, Streams,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Text, Lsp.Server, Lsp.Analysis,
  Lsp.Facts, Lsp.Ide.Diagnostics;

type
  { Snapshot source owned by the caller (the coordinator wires the
    analysis host; tests wire a pinned snapshot). }
  ISnapshotProvider = interface
    function CurrentSnapshot: TAnalysisSnapshot;
  end;

  { Wire adapter: advertises diagnosticProvider and answers pull requests
    from the pinned snapshot; pushes versioned notifications for clients
    without pull support. }
  TDiagnosticsHandler = class(ILspRequestHandler)
  private
    [Weak] FServer: TLspServer;
    FProvider: ISnapshotProvider;
    { Last served result id per file. Pulls and pushes record here so the
      push fallback and the refresh check agree on what the client holds. }
    FRetainedIds: TDictionary<TFileId, string>;
    function CurrentSnapshot: TAnalysisSnapshot;
    function SnapshotLineIndex(ASnap: TAnalysisSnapshot; AFileId: TFileId): TLineIndex;
    function RangeForFile(ASnap: TAnalysisSnapshot; AFileId: TFileId;
      const ASpan: TByteSpan; AFallback: TLineIndex;
      AEnc: TPositionEncoding): TLspRange;
    function EncodeDiagnostic(ASnap: TAnalysisSnapshot; AFileId: TFileId;
      const ADiag: TLspDiagnostic; AFallback: TLineIndex;
      AEnc: TPositionEncoding; const AFallbackUri: string): TJSONObject;
    function EncodeItems(ASnap: TAnalysisSnapshot; AFileId: TFileId;
      AItems: TList<TLspDiagnostic>; AFallback: TLineIndex;
      AEnc: TPositionEncoding; const AFallbackUri: string): TJSONArray;
    function AnswerDocumentPull(const AUri, APreviousId: string;
      ACancel: TCancelToken): TJSONObject;
    function AnswerWorkspacePull(APrevIds: TDictionary<string, string>;
      ACancel: TCancelToken): TJSONObject;
  public
    constructor Create(AServer: TLspServer; AProvider: ISnapshotProvider);
    destructor Destroy; override;
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
  end;

implementation

{ Local LSP range encoder; Lsp.Server keeps its own copy private. }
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

constructor TDiagnosticsHandler.Create(AServer: TLspServer;
  AProvider: ISnapshotProvider);
begin
  inherited Create();
  FServer := AServer;
  FProvider := AProvider;
  FRetainedIds := TDictionary<TFileId, string>.Create();
end;

destructor TDiagnosticsHandler.Destroy;
begin
  FRetainedIds.Free();
  inherited Destroy();
end;

function TDiagnosticsHandler.CurrentSnapshot: TAnalysisSnapshot;
begin
  if FProvider <> nil then
    Result := FProvider.CurrentSnapshot()
  else
    Result := nil;
end;

function TDiagnosticsHandler.SnapshotLineIndex(ASnap: TAnalysisSnapshot;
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

function TDiagnosticsHandler.RangeForFile(ASnap: TAnalysisSnapshot;
  AFileId: TFileId; const ASpan: TByteSpan; AFallback: TLineIndex;
  AEnc: TPositionEncoding): TLspRange;
var
  Index: TLineIndex;
begin
  Result.StartPos.Line := 0;
  Result.StartPos.Character := 0;
  Result.EndPos.Line := 0;
  Result.EndPos.Character := 0;
  Index := nil;
  if ASnap <> nil then
    Index := ASnap.GetLineIndex(AFileId);
  if Index = nil then
    Index := AFallback;
  if Index <> nil then
    Result := Index.ByteSpanToRange(ASpan, AEnc);
end;

function TDiagnosticsHandler.EncodeDiagnostic(ASnap: TAnalysisSnapshot;
  AFileId: TFileId; const ADiag: TLspDiagnostic; AFallback: TLineIndex;
  AEnc: TPositionEncoding; const AFallbackUri: string): TJSONObject;
var
  Range, RelRange: TLspRange;
  RelObj, LocObj: TJSONObject;
  RelatedArr: TJSONArray;
  RelUri: string;
  J: Int;
begin
  Result := TJSONObject.Create();
  try
    Range := RangeForFile(ASnap, AFileId, ADiag.Span, AFallback, AEnc);
    Result.Add('range', EncodeRangeJson(Range));
    if ADiag.Severity > 0 then
      Result.Add('severity', Int64(ADiag.Severity))
    else
      Result.Add('severity', Int64(LSP_DIAG_ERROR));
    if ADiag.Code <> '' then
      Result.Add('code', ADiag.Code);
    if ADiag.Source <> '' then
      Result.Add('source', ADiag.Source)
    else
      Result.Add('source', 'blaise');
    Result.Add('message', ADiag.Message);
    if Length(ADiag.Related) > 0 then
    begin
      RelatedArr := TJSONArray.Create();
      Result.Add('relatedInformation', RelatedArr);
      for J := 0 to Length(ADiag.Related) - 1 do
      begin
        RelUri := AFallbackUri;
        if (ASnap <> nil) and (ADiag.Related[J].FileId > 0) then
        begin
          RelUri := ASnap.GetFileUri(ADiag.Related[J].FileId);
          if RelUri = '' then
            RelUri := AFallbackUri;
        end;
        RelRange := RangeForFile(ASnap, ADiag.Related[J].FileId,
          ADiag.Related[J].Span, AFallback, AEnc);
        RelObj := TJSONObject.Create();
        LocObj := TJSONObject.Create();
        LocObj.Add('uri', RelUri);
        LocObj.Add('range', EncodeRangeJson(RelRange));
        RelObj.Add('location', LocObj);
        RelObj.Add('message', ADiag.Related[J].Message);
        RelatedArr.Add(RelObj);
      end;
    end;
  except
    Result.Free();
    raise;
  end;
end;

function TDiagnosticsHandler.EncodeItems(ASnap: TAnalysisSnapshot;
  AFileId: TFileId; AItems: TList<TLspDiagnostic>; AFallback: TLineIndex;
  AEnc: TPositionEncoding; const AFallbackUri: string): TJSONArray;
var
  I: Int;
begin
  Result := TJSONArray.Create();
  try
    if AItems <> nil then
      for I := 0 to AItems.Count - 1 do
        Result.Add(EncodeDiagnostic(ASnap, AFileId, AItems[I], AFallback,
          AEnc, AFallbackUri));
  except
    Result.Free();
    raise;
  end;
end;

function TDiagnosticsHandler.AnswerDocumentPull(const AUri,
  APreviousId: string; ACancel: TCancelToken): TJSONObject;
var
  Snap: TAnalysisSnapshot;
  FileId: TFileId;
  Report: TDiagnosticsReport;
  Index: TLineIndex;
  Enc: TPositionEncoding;
begin
  Result := TJSONObject.Create();
  try
    if (FServer = nil) then
    begin
      Result.Add('kind', 'full');
      Result.Add('resultId', 'blaise-diag:unknown');
      Result.Add('items', TJSONArray.Create());
      Exit;
    end;
    FileId := FServer.Documents.FindByUri(AUri);
    Snap := CurrentSnapshot();
    if (Snap = nil) or (FileId <= 0) then
    begin
      { No analysis (or no such document) yet: echo a retained report, or
        an empty one when the client holds nothing. }
      if APreviousId <> '' then
      begin
        Result.Add('kind', 'unchanged');
        Result.Add('resultId', APreviousId);
      end
      else
      begin
        Result.Add('kind', 'full');
        Result.Add('resultId', 'blaise-diag:pending');
        Result.Add('items', TJSONArray.Create());
      end;
      Exit;
    end;
    Report := PullFileDiagnostics(Snap, FileId, APreviousId, ACancel);
    if Report = nil then
    begin
      { Cancelled: the dispatcher reports RequestCancelled itself; hand it
        an empty full report to discard. }
      Result.Add('kind', 'full');
      Result.Add('resultId', APreviousId);
      Result.Add('items', TJSONArray.Create());
      Exit;
    end;
    try
      FRetainedIds[FileId] := Report.ResultId;
      if Report.Unchanged then
      begin
        Result.Add('kind', 'unchanged');
        Result.Add('resultId', Report.ResultId);
      end
      else
      begin
        Enc := FServer.ClientCaps.PositionEncoding;
        Index := SnapshotLineIndex(Snap, FileId);
        Result.Add('kind', 'full');
        Result.Add('resultId', Report.ResultId);
        Result.Add('items', EncodeItems(Snap, FileId, Report.Items, Index,
          Enc, AUri));
      end;
    finally
      Report.Free();
    end;
  except
    Result.Free();
    raise;
  end;
end;

function TDiagnosticsHandler.AnswerWorkspacePull(
  APrevIds: TDictionary<string, string>; ACancel: TCancelToken): TJSONObject;
var
  Snap: TAnalysisSnapshot;
  Ids: TList<TFileId>;
  ItemsArr: TJSONArray;
  Entry: TJSONObject;
  FileId: TFileId;
  Uri, PrevId: string;
  Report: TDiagnosticsReport;
  Index: TLineIndex;
  Enc: TPositionEncoding;
  WithVersion: Boolean;
begin
  Result := TJSONObject.Create();
  try
    ItemsArr := TJSONArray.Create();
    Result.Add('items', ItemsArr);
    if (FServer = nil) then
      Exit;
    Snap := CurrentSnapshot();
    if Snap = nil then
      Exit;
    Enc := FServer.ClientCaps.PositionEncoding;
    WithVersion := FServer.ClientCaps.SupportsPublishDiagnosticsVersion;
    Ids := Snap.GetAllFileIds();
    try
      for FileId in Ids do
      begin
        if (ACancel <> nil) and ACancel.IsCancelled() then
          Exit;
        Uri := Snap.GetFileUri(FileId);
        if Uri = '' then
          Continue;
        PrevId := '';
        if (APrevIds <> nil) and not APrevIds.TryGetValue(Uri, PrevId) then
          PrevId := '';
        Report := PullFileDiagnostics(Snap, FileId, PrevId, ACancel);
        if Report = nil then
          Continue;
        try
          Entry := TJSONObject.Create();
          Entry.Add('uri', Uri);
          if WithVersion then
            Entry.Add('version', Snap.GetFileVersion(FileId));
          FRetainedIds[FileId] := Report.ResultId;
          if Report.Unchanged then
          begin
            Entry.Add('kind', 'unchanged');
            Entry.Add('resultId', Report.ResultId);
          end
          else
          begin
            Index := SnapshotLineIndex(Snap, FileId);
            Entry.Add('kind', 'full');
            Entry.Add('resultId', Report.ResultId);
            Entry.Add('items', EncodeItems(Snap, FileId, Report.Items, Index,
              Enc, Uri));
          end;
          ItemsArr.Add(Entry);
        finally
          Report.Free();
        end;
      end;
    finally
      Ids.Free();
    end;
  except
    Result.Free();
    raise;
  end;
end;

procedure TDiagnosticsHandler.PopulateServerCapabilities(
  const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
var
  DiagObj: TJSONObject;
begin
  { This card owns the diagnosticProvider key the way S1 owns
    documentSymbolProvider; the shared capability table stays with the
    coordinator. Pull plus workspace pull with inter-file dependencies. }
  DiagObj := TJSONObject.Create();
  DiagObj.Add('identifier', DIAG_IDENTIFIER);
  DiagObj.Add('interFileDependencies', True);
  DiagObj.Add('workspaceDiagnostics', True);
  ACapsObj.Add('diagnosticProvider', DiagObj);
end;

function TDiagnosticsHandler.HandleRequest(const AMethod: string;
  AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData;
  out AErrCode: Int32; out AErrMsg: string): Boolean;
var
  TextDoc, UriNode, PrevNode, PrevIdsNode, Item, UriItem, ValueItem: TJSONData;
  Uri, PrevId: string;
  PrevIds: TDictionary<string, string>;
  I: Int;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  Result := False;
  if (AMethod <> 'textDocument/diagnostic') and
    (AMethod <> 'workspace/diagnostic') then
    Exit;
  Result := True;
  if AMethod = 'textDocument/diagnostic' then
  begin
    Uri := '';
    PrevId := '';
    if (AParams <> nil) and (AParams.JSONType = jtObject) then
    begin
      TextDoc := AParams.FindPath('textDocument');
      if (TextDoc <> nil) and (TextDoc.JSONType = jtObject) then
      begin
        UriNode := TextDoc.FindPath('uri');
        if (UriNode <> nil) and (UriNode.JSONType = jtString) then
          Uri := UriNode.AsString;
      end;
      PrevNode := AParams.FindPath('previousResultId');
      if (PrevNode <> nil) and (PrevNode.JSONType = jtString) then
        PrevId := PrevNode.AsString;
    end;
    if Uri = '' then
    begin
      { Report unhandled: the dispatcher answers with this code and message.
        (When Handled is True the dispatcher sends a success response and
        drops the handler's error, so errors must take the False path.) }
      Result := False;
      AErrCode := LSP_ERR_INVALID_PARAMS;
      AErrMsg := 'diagnostic requires textDocument.uri';
      Exit;
    end;
    AResult := AnswerDocumentPull(Uri, PrevId, ACancel);
    AErrCode := 0;
    AErrMsg := '';
    Exit;
  end;
  { workspace/diagnostic }
  PrevIds := TDictionary<string, string>.Create();
  try
    if (AParams <> nil) and (AParams.JSONType = jtObject) then
    begin
      PrevIdsNode := AParams.FindPath('previousResultIds');
      if (PrevIdsNode <> nil) and (PrevIdsNode.JSONType = jtArray) then
        for I := 0 to TJSONArray(PrevIdsNode).Count - 1 do
        begin
          Item := TJSONArray(PrevIdsNode)[I];
          if (Item = nil) or (Item.JSONType <> jtObject) then
            Continue;
          UriItem := Item.FindPath('uri');
          ValueItem := Item.FindPath('value');
          if (UriItem <> nil) and (UriItem.JSONType = jtString) and
            (ValueItem <> nil) and (ValueItem.JSONType = jtString) then
            PrevIds[UriItem.AsString] := ValueItem.AsString;
        end;
    end;
    AResult := AnswerWorkspacePull(PrevIds, ACancel);
    AErrCode := 0;
    AErrMsg := '';
  finally
    PrevIds.Free();
  end;
end;

procedure TDiagnosticsHandler.OnDocumentChanged(AFileId: TFileId;
  AServer: TObject);
var
  Srv: TLspServer;
  Doc: TDocumentRecord;
  Snap: TAnalysisSnapshot;
  Report: TDiagnosticsReport;
  Arr: array of TLspDiagnostic;
  Ids: TList<TFileId>;
  Id: TFileId;
  PrevId: string;
  I: Int;
begin
  if (FServer = nil) or not (AServer is TLspServer) then
    Exit;
  Srv := TLspServer(AServer);
  Snap := CurrentSnapshot();
  if Snap = nil then
    Exit;
  if Srv.ClientCaps.SupportsPullDiagnostics then
  begin
    { Pull clients fetch reports themselves; ask for a refresh only when
      some open file's report actually moved, so typing that changes
      nothing stays silent. Unrelated files are stable by construction of
      the content-based id, so a dependency edit surfaces through its
      dependents here. }
    if DetectChangedReports(Snap, FRetainedIds, nil) then
      Srv.RequestDiagnosticRefresh();
    Exit;
  end;
  { Push fallback: publish here, since a pull client would double-deliver.
    A dependency edit re-analyses dependents, so publish every open file
    whose report moved against the retained ids -- not just the edited
    file -- or callers keep stale markers after a breaking import edit. }
  Ids := Snap.GetAllFileIds();
  try
    for Id in Ids do
    begin
      Doc := Srv.Documents.GetDocument(Id);
      if (Doc = nil) or not Doc.IsOpen then
        Continue;
      PrevId := '';
      FRetainedIds.TryGetValue(Id, PrevId);
      Report := PullFileDiagnostics(Snap, Id, PrevId, nil);
      if Report = nil then
        Continue;
      try
        if Report.Unchanged then
          Continue;
        FRetainedIds[Id] := Report.ResultId;
        if Report.Items <> nil then
        begin
          SetLength(Arr, Report.Items.Count);
          for I := 0 to Report.Items.Count - 1 do
            Arr[I] := Report.Items[I];
        end
        else
          SetLength(Arr, 0);
        { An empty array after a correction clears the client's markers;
          the version rides along only where the client supports it. }
        Srv.PublishDiagnostics(Doc.Uri, Doc.Version,
          Srv.ClientCaps.SupportsPublishDiagnosticsVersion, Arr);
      finally
        Report.Free();
      end;
    end;
  finally
    Ids.Free();
  end;
end;

procedure TDiagnosticsHandler.OnDocumentClosed(AFileId: TFileId;
  AServer: TObject);
var
  Srv: TLspServer;
  Snap: TAnalysisSnapshot;
  Uri: string;
  Empty: array of TLspDiagnostic;
begin
  { The document store already forgot the URI (DidClose runs first), so
    clear markers best-effort through the snapshot's retained URI. }
  if (FServer = nil) or not (AServer is TLspServer) then
    Exit;
  Srv := TLspServer(AServer);
  FRetainedIds.Remove(AFileId);
  if Srv.ClientCaps.SupportsPullDiagnostics then
    Exit;
  Snap := CurrentSnapshot();
  if Snap = nil then
    Exit;
  Uri := Snap.GetFileUri(AFileId);
  if Uri = '' then
    Exit;
  SetLength(Empty, 0);
  Srv.PublishDiagnostics(Uri, 0, False, Empty);
end;

procedure TDiagnosticsHandler.OnWorkspaceChanged(const AAdded,
  ARemoved: TStringList; AServer: TObject);
begin
  { Pull has no retained per-workspace state here; the next pull reads the
    fresh snapshot, and push clients are refreshed per document change. }
end;

end.
