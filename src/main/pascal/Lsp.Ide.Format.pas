{
  blaise-lsp - Syntax-driven formatting provider (card F13).

  Document, range and on-type formatting computed from the pinned
  snapshot: file text comes from the snapshot store, inactive ranges from
  the snapshot syntax trivia, and only the formatting engine plus the
  snapshot line index touch coordinates. Every result is reparse-verified
  before it leaves the query core: a second format always yields zero
  edits, and an unverifiable result yields none at all.

  The wire adapter (TFormatHandler) negotiates indentation options and
  position encodings per client and encodes edits as LSP TextEdits.
}
unit Lsp.Ide.Format;

interface

uses
  SysUtils, Classes, Generics.Collections, StrUtils,
  Json.Types,
  Lsp.Types, Lsp.Text, Lsp.Server, Lsp.Facts, Lsp.Analysis, Lsp.Format;

{ Parses the LSP FormattingOptions object tolerantly: absent or
  mistyped fields keep the engine defaults. }
function FormatOptionsFromJson(AOptions: TJSONData): TFormatOptions;

{ Inactive-source spans from the snapshot syntax trivia. The caller owns
  the returned list; a nil syntax yields an empty list. }
function CollectInactiveSpans(ASyntax: TFileSyntaxFacts): TList<TByteSpan>;

{ Applies byte-span edits to ASource. Edits must be sorted and disjoint
  (as the query core produces); overlapping later edits are skipped. }
function ApplyByteEdits(const ASource: string;
  AEdits: TList<TByteTextEdit>): string;

{ Document formatting against the pinned snapshot. Returns the minimal
  edit list, or an empty list when the source is already formatted,
  unverifiable, unknown, or cancelled. Caller owns the result. }
function FormatDocumentInSnapshot(ASnapshot: TAnalysisSnapshot;
  AFileId: TFileId; const AOpts: TFormatOptions;
  ACancel: TCancelToken = nil): TList<TByteTextEdit>;

{ Range formatting clipped to the requested byte range. The range
  expands to full lines; a range starting or ending inside protected
  bytes is refused with an empty list. Caller owns the result. }
function FormatRangeInSnapshot(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  const ARange: TByteSpan; const AOpts: TFormatOptions;
  ACancel: TCancelToken = nil): TList<TByteTextEdit>;

{ On-type formatting for the trigger character just typed (currently
  ';' and LF): reindents the current line, or answers empty. }
function FormatOnTypeInSnapshot(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; const ATriggerChar: string; const AOpts: TFormatOptions;
  ACancel: TCancelToken = nil): TList<TByteTextEdit>;

type
  { Wire adapter: advertises documentFormattingProvider,
    documentRangeFormattingProvider and documentOnTypeFormattingProvider
    and answers textDocument/formatting, textDocument/rangeFormatting
    and textDocument/onTypeFormatting from the pinned snapshot. The
    snapshot is assigned by the owner (tests or the coordinator wiring);
    a nil snapshot answers with an empty array. }
  TFormatHandler = class(ILspRequestHandler)
  private
    [Weak] FServer: TLspServer;
    [Weak] FSnapshot: TAnalysisSnapshot;
    function SnapshotFileIdForUri(const AUri: string): TFileId;
    function EncodeEdits(AFileId: TFileId;
      AEdits: TList<TByteTextEdit>): TJSONArray;
  public
    constructor Create(AServer: TLspServer);
    property Snapshot: TAnalysisSnapshot read FSnapshot write FSnapshot;
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
  end;

implementation

function FormatOptionsFromJson(AOptions: TJSONData): TFormatOptions;
var
  Node: TJSONData;
begin
  Result := DefaultFormatOptions();
  if (AOptions = nil) or (AOptions.JSONType <> jtObject) then
    Exit;
  Node := AOptions.FindPath('tabSize');
  if (Node <> nil) and (Node.JSONType = jtNumber) then
    Result.TabSize := Int(Node.AsInt64);
  Node := AOptions.FindPath('insertSpaces');
  if (Node <> nil) and (Node.JSONType = jtBoolean) then
    Result.InsertSpaces := Node.AsBoolean;
  Node := AOptions.FindPath('trimTrailingWhitespace');
  if (Node <> nil) and (Node.JSONType = jtBoolean) then
    Result.TrimTrailingWhitespace := Node.AsBoolean;
  Node := AOptions.FindPath('insertFinalNewline');
  if (Node <> nil) and (Node.JSONType = jtBoolean) then
    Result.InsertFinalNewline := Node.AsBoolean;
  Node := AOptions.FindPath('trimFinalNewlines');
  if (Node <> nil) and (Node.JSONType = jtBoolean) then
    Result.TrimFinalNewlines := Node.AsBoolean;
end;

function CollectInactiveSpans(ASyntax: TFileSyntaxFacts): TList<TByteSpan>;
var
  I: Int;
  Span: TByteSpan;
begin
  Result := TList<TByteSpan>.Create();
  if ASyntax = nil then
    Exit;
  for I := 0 to ASyntax.Trivia.Count - 1 do
  begin
    if ASyntax.Trivia[I].Kind = strkInactiveSource then
    begin
      Span := ASyntax.Trivia[I].Span;
      Result.Add(Span);
    end;
  end;
end;

function ApplyByteEdits(const ASource: string;
  AEdits: TList<TByteTextEdit>): string;
var
  I, J, Cursor: Int;
  Cur: TByteTextEdit;
  Sb: TStringBuilder;
  Sorted: TList<TByteTextEdit>;
begin
  if (AEdits = nil) or (AEdits.Count = 0) then
    Exit(ASource);
  Sorted := TList<TByteTextEdit>.Create();
  try
    for I := 0 to AEdits.Count - 1 do
      Sorted.Add(AEdits[I]);
    for I := 1 to Sorted.Count - 1 do
    begin
      Cur := Sorted[I];
      J := I - 1;
      while (J >= 0) and (Sorted[J].Span.StartOffset > Cur.Span.StartOffset) do
      begin
        Sorted[J + 1] := Sorted[J];
        J := J - 1;
      end;
      Sorted[J + 1] := Cur;
    end;
    Sb := TStringBuilder.Create();
    try
      Cursor := 0;
      for I := 0 to Sorted.Count - 1 do
      begin
        Cur := Sorted[I];
        if (Cur.Span.StartOffset < Cursor) or
          (Cur.Span.EndOffset < Cur.Span.StartOffset) or
          (Cur.Span.StartOffset > Length(ASource)) or
          (Cur.Span.EndOffset > Length(ASource)) then
          Continue;
        Sb.Append(Copy(ASource, Cursor, Cur.Span.StartOffset - Cursor));
        Sb.Append(Cur.NewText);
        Cursor := Cur.Span.EndOffset;
      end;
      Sb.Append(Copy(ASource, Cursor, Length(ASource) - Cursor));
      Result := Sb.ToString();
    finally
      Sb.Free();
    end;
  finally
    Sorted.Free();
  end;
end;

function SnapshotText(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  ACancel: TCancelToken; out AText: string;
  out ASyntax: TFileSyntaxFacts): Boolean;
begin
  Result := False;
  AText := '';
  ASyntax := nil;
  if ASnapshot = nil then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  if not ASnapshot.GetFileText(AFileId, AText) then
    Exit;
  ASyntax := ASnapshot.GetSyntax(AFileId, ACancel);
  Result := True;
end;

function FormatDocumentInSnapshot(ASnapshot: TAnalysisSnapshot;
  AFileId: TFileId; const AOpts: TFormatOptions;
  ACancel: TCancelToken = nil): TList<TByteTextEdit>;
var
  Text: string;
  Syn: TFileSyntaxFacts;
  Inactive: TList<TByteSpan>;
  Edits: TList<TByteTextEdit>;
begin
  Result := TList<TByteTextEdit>.Create();
  if not SnapshotText(ASnapshot, AFileId, ACancel, Text, Syn) then
    Exit;
  Inactive := CollectInactiveSpans(Syn);
  try
    Edits := FormatDocumentEditsProtected(AFileId, Text, AOpts, Inactive);
    try
      if not VerifyFormatPreserved(Text, ApplyByteEdits(Text, Edits)) then
        Exit;
      Result.Free();
      Result := Edits;
      Edits := nil;
    finally
      if Edits <> nil then
        Edits.Free();
    end;
  finally
    Inactive.Free();
  end;
end;

function FormatRangeInSnapshot(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  const ARange: TByteSpan; const AOpts: TFormatOptions;
  ACancel: TCancelToken = nil): TList<TByteTextEdit>;
var
  Text: string;
  Syn: TFileSyntaxFacts;
  Inactive: TList<TByteSpan>;
  Edits: TList<TByteTextEdit>;
begin
  Result := TList<TByteTextEdit>.Create();
  if not SnapshotText(ASnapshot, AFileId, ACancel, Text, Syn) then
    Exit;
  Inactive := CollectInactiveSpans(Syn);
  try
    Edits := FormatRangeEditsProtected(AFileId, Text, ARange, AOpts, Inactive);
    try
      if not VerifyFormatPreserved(Text, ApplyByteEdits(Text, Edits)) then
        Exit;
      Result.Free();
      Result := Edits;
      Edits := nil;
    finally
      if Edits <> nil then
        Edits.Free();
    end;
  finally
    Inactive.Free();
  end;
end;

function FormatOnTypeInSnapshot(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; const ATriggerChar: string; const AOpts: TFormatOptions;
  ACancel: TCancelToken = nil): TList<TByteTextEdit>;
var
  Text: string;
  Syn: TFileSyntaxFacts;
  Inactive: TList<TByteSpan>;
  Edits: TList<TByteTextEdit>;
begin
  Result := TList<TByteTextEdit>.Create();
  if not SnapshotText(ASnapshot, AFileId, ACancel, Text, Syn) then
    Exit;
  Inactive := CollectInactiveSpans(Syn);
  try
    Edits := FormatOnTypeEditsProtected(AFileId, Text, AOffset,
      ATriggerChar, AOpts, Inactive);
    try
      if not VerifyFormatPreserved(Text, ApplyByteEdits(Text, Edits)) then
        Exit;
      Result.Free();
      Result := Edits;
      Edits := nil;
    finally
      if Edits <> nil then
        Edits.Free();
    end;
  finally
    Inactive.Free();
  end;
end;

{ ------------------------------------------------------------------ }
{ Wire adapter                                                       }
{ ------------------------------------------------------------------ }

constructor TFormatHandler.Create(AServer: TLspServer);
begin
  inherited Create();
  FServer := AServer;
  FSnapshot := nil;
end;

function TFormatHandler.SnapshotFileIdForUri(const AUri: string): TFileId;
var
  Ids: TList<TFileId>;
  I: Int;
begin
  Result := 0;
  if FSnapshot = nil then
    Exit;
  { The handler bridges the server document store and the pinned analysis
    snapshot by URI so the two stores never need shared file IDs. Any
    analysed file qualifies, even one whose semantic analysis failed. }
  Ids := FSnapshot.GetAllFileIds();
  try
    for I := 0 to Ids.Count - 1 do
    begin
      if FSnapshot.GetFileUri(Ids[I]) = AUri then
        Exit(Ids[I]);
    end;
  finally
    Ids.Free();
  end;
end;

procedure TFormatHandler.PopulateServerCapabilities(
  const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
var
  OnTypeOpts: TJSONObject;
  Triggers: TJSONArray;
begin
  { Formatting negotiates no per-client shape beyond the position
    encoding every range already honours. }
  ACapsObj.Add('documentFormattingProvider', True);
  ACapsObj.Add('documentRangeFormattingProvider', True);
  OnTypeOpts := TJSONObject.Create();
  OnTypeOpts.Add('firstTriggerCharacter', ';');
  Triggers := TJSONArray.Create();
  Triggers.Add(#10);
  OnTypeOpts.Add('moreTriggerCharacter', Triggers);
  ACapsObj.Add('documentOnTypeFormattingProvider', OnTypeOpts);
end;

function TFormatHandler.EncodeEdits(AFileId: TFileId;
  AEdits: TList<TByteTextEdit>): TJSONArray;
var
  I: Int;
  Idx: TLineIndex;
  R: TLspRange;
  ItemObj, RangeObj, StartObj, EndObj: TJSONObject;
  Enc: TPositionEncoding;
begin
  Result := TJSONArray.Create();
  if (AEdits = nil) or (AEdits.Count = 0) then
    Exit;
  Enc := peUtf16;
  if FServer <> nil then
    Enc := FServer.ClientCaps.PositionEncoding;
  Idx := nil;
  if FSnapshot <> nil then
    Idx := FSnapshot.GetLineIndex(AFileId);
  for I := 0 to AEdits.Count - 1 do
  begin
    if Idx <> nil then
      R := Idx.ByteSpanToRange(AEdits[I].Span, Enc)
    else
    begin
      R.StartPos := MakeLspPosition(0, 0);
      R.EndPos := MakeLspPosition(0, 0);
    end;
    ItemObj := TJSONObject.Create();
    RangeObj := TJSONObject.Create();
    StartObj := TJSONObject.Create();
    StartObj.Add('line', Int64(R.StartPos.Line));
    StartObj.Add('character', Int64(R.StartPos.Character));
    RangeObj.Add('start', StartObj);
    EndObj := TJSONObject.Create();
    EndObj.Add('line', Int64(R.EndPos.Line));
    EndObj.Add('character', Int64(R.EndPos.Character));
    RangeObj.Add('end', EndObj);
    ItemObj.Add('range', RangeObj);
    ItemObj.Add('newText', AEdits[I].NewText);
    Result.Add(ItemObj);
  end;
end;

function ParseFormattingParams(AParams: TJSONData; out AUri: string;
  out AOpts: TFormatOptions): Boolean;
var
  TextDoc, OptsNode: TJSONData;
  UriNode: TJSONData;
begin
  Result := False;
  AUri := '';
  AOpts := DefaultFormatOptions();
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;
  TextDoc := AParams.FindPath('textDocument');
  if (TextDoc = nil) or (TextDoc.JSONType <> jtObject) then
    Exit;
  UriNode := TextDoc.FindPath('uri');
  if (UriNode = nil) or (UriNode.JSONType <> jtString) then
    Exit;
  AUri := UriNode.AsString;
  OptsNode := AParams.FindPath('options');
  if OptsNode <> nil then
    AOpts := FormatOptionsFromJson(OptsNode);
  Result := True;
end;

function TFormatHandler.HandleRequest(const AMethod: string; AParams: TJSONData;
  ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32;
  out AErrMsg: string): Boolean;
var
  IsFormat, IsRange, IsOnType: Boolean;
  Uri: string;
  Opts: TFormatOptions;
  ServerFileId, SnapFileId: TFileId;
  Doc: TDocumentRecord;
  Enc: TPositionEncoding;
  RangeNode, PosNode, ChNode, LineNode, CharNode: TJSONData;
  StartNode, EndNode: TJSONData;
  LspPos, LspEnd: TLspPosition;
  LspRange: TLspRange;
  ByteRange: TByteSpan;
  Offset: Int;
  LineNum, CharNum: Int;
  Trigger: string;
  Edits: TList<TByteTextEdit>;
  Arr: TJSONArray;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  Result := False;
  IsFormat := AMethod = 'textDocument/formatting';
  IsRange := AMethod = 'textDocument/rangeFormatting';
  IsOnType := AMethod = 'textDocument/onTypeFormatting';
  if not (IsFormat or IsRange or IsOnType) then
    Exit;
  { Without a server or a snapshot there are no facts to read, so answer
    with an empty array rather than an error. }
  Arr := TJSONArray.Create();
  AResult := Arr;
  AErrCode := 0;
  AErrMsg := '';
  Result := True;
  if (FServer = nil) or (FSnapshot = nil) then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  if not ParseFormattingParams(AParams, Uri, Opts) then
    Exit;
  if Uri = '' then
    Exit;
  ServerFileId := FServer.Documents.FindByUri(Uri);
  if ServerFileId <= 0 then
    Exit;
  Doc := FServer.Documents.GetDocument(ServerFileId);
  if (Doc = nil) or (Doc.SyncBroken) then
    Exit;
  Enc := FServer.ClientCaps.PositionEncoding;
  SnapFileId := SnapshotFileIdForUri(Uri);
  if SnapFileId <= 0 then
    Exit;

  Edits := nil;
  if IsFormat then
    Edits := FormatDocumentInSnapshot(FSnapshot, SnapFileId, Opts, ACancel)
  else if IsRange then
  begin
    { Range endpoints are decoded field by field like the sibling
      handlers: absent numbers default to the document start. }
    RangeNode := AParams.FindPath('range');
    if (RangeNode = nil) or (RangeNode.JSONType <> jtObject) then
      Exit;
    LspPos := MakeLspPosition(0, 0);
    LspEnd := MakeLspPosition(0, 0);
    StartNode := RangeNode.FindPath('start');
    if (StartNode <> nil) and (StartNode.JSONType = jtObject) then
    begin
      LineNode := StartNode.FindPath('line');
      if (LineNode <> nil) and (LineNode.JSONType = jtNumber) then
        LspPos.Line := Int(LineNode.AsInt64);
      CharNode := StartNode.FindPath('character');
      if (CharNode <> nil) and (CharNode.JSONType = jtNumber) then
        LspPos.Character := Int(CharNode.AsInt64);
    end;
    EndNode := RangeNode.FindPath('end');
    if (EndNode <> nil) and (EndNode.JSONType = jtObject) then
    begin
      LineNode := EndNode.FindPath('line');
      if (LineNode <> nil) and (LineNode.JSONType = jtNumber) then
        LspEnd.Line := Int(LineNode.AsInt64);
      CharNode := EndNode.FindPath('character');
      if (CharNode <> nil) and (CharNode.JSONType = jtNumber) then
        LspEnd.Character := Int(CharNode.AsInt64);
    end;
    LspRange := MakeLspRange(LspPos, LspEnd);
    if not Doc.LineIndex.RangeToByteSpan(LspRange, Enc, ByteRange) then
      Exit;
    Edits := FormatRangeInSnapshot(FSnapshot, SnapFileId, ByteRange, Opts,
      ACancel);
  end
  else
  begin
    PosNode := AParams.FindPath('position');
    ChNode := AParams.FindPath('ch');
    if (PosNode = nil) or (ChNode = nil) then
      Exit;
    LineNum := 0;
    CharNum := 0;
    LineNode := PosNode.FindPath('line');
    if (LineNode <> nil) and (LineNode.JSONType = jtNumber) then
      LineNum := Int(LineNode.AsInt64);
    CharNode := PosNode.FindPath('character');
    if (CharNode <> nil) and (CharNode.JSONType = jtNumber) then
      CharNum := Int(CharNode.AsInt64);
    LspPos := MakeLspPosition(LineNum, CharNum);
    if not Doc.LineIndex.PositionToOffset(LspPos, Enc, Offset) then
      Exit;
    if (ChNode.JSONType = jtString) then
      Trigger := ChNode.AsString
    else
      Trigger := '';
    Edits := FormatOnTypeInSnapshot(FSnapshot, SnapFileId, Offset, Trigger,
      Opts, ACancel);
  end;
  try
    Arr.Free();
    AResult := EncodeEdits(SnapFileId, Edits);
  finally
    if Edits <> nil then
      Edits.Free();
  end;
end;

procedure TFormatHandler.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
begin
  { Formatting is computed on demand from the pinned snapshot; no cached
    per-file state is retained here, so overlay edits need no eager work.
    A fresh snapshot from the host picks up the new facts. }
end;

procedure TFormatHandler.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
end;

procedure TFormatHandler.OnWorkspaceChanged(const AAdded, ARemoved: TStringList;
  AServer: TObject);
begin
end;

end.
