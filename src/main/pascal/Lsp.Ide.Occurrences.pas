{
  blaise-lsp - Bound occurrences: references and document highlights (card F4).

  Answers references and documentHighlight from pinned snapshot facts only.
  Every occurrence is bound by declaration identity: the cursor resolves to
  a stable declaration key through a bound reference span or a declaration
  name span, and only spans carrying that exact key are returned. Overloads
  stay distinct through their own keys, and a shadowing local never leaks
  into its same-spelled outer declaration. Unresolved and ambiguous
  references yield no locations rather than invented ones.

  The wire adapter (TOccurrencesHandler) negotiates no per-client shape:
  references always encode as Location objects and highlights as
  DocumentHighlight objects with read/write kinds. Only the negotiated
  position encoding varies. A missing snapshot answers with an empty array
  so a request never blocks on analysis.
}
unit Lsp.Ide.Occurrences;

interface

uses
  SysUtils, Classes, Generics.Collections, Streams,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Text, Lsp.Server, Lsp.Facts, Lsp.Analysis;

type
  { Read/write classification carried into both responses. }
  TOccurrenceKind = (
    ockRead,
    ockWrite
  );

  { One bound occurrence in snapshot coordinates. IsDeclaration marks the
    declaration name span; all other entries are bound reference spans. }
  TOccurrence = record
    FileId:        TFileId;
    Span:          TByteSpan;
    TargetDeclKey: string;
    Name:          string;
    Kind:          TOccurrenceKind;
    IsDeclaration: Boolean;
  end;

{ True when ARef names a real declaration: a non-empty target key whose kind
  is neither unresolved nor ambiguous. }
function IsBoundRef(const ARef: TSemanticRef): Boolean;

{ Maps a bound reference kind onto a read/write classification. srkWrite is
  a write; every other bound kind (read, call, member access, type and unit
  references) is a read. Callers must check IsBoundRef first. }
function OccurrenceKindOfRef(const ARef: TSemanticRef): TOccurrenceKind;

{ Resolves the byte offset in AFileId to its bound declaration. A bound
  reference span wins; otherwise a declaration name span at the offset is
  used. Returns False (no invented location) for unbound references,
  whitespace, and offsets outside every known span. }
function ResolveOccurrenceTarget(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; out ADecl: TSemanticDecl): Boolean;

{ All occurrences of the declaration bound at (AFileId, AOffset) across
  every analysed root in the snapshot (main and test alike). Declaration
  name spans are included only when AIncludeDeclaration is set. Result is
  sorted by file then offset and carries no stale ranges: it reflects the
  facts of exactly the pinned snapshot. Caller owns the returned list. }
function FindOccurrences(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; AIncludeDeclaration: Boolean; ACancel: TCancelToken = nil): TList<TOccurrence>;

{ Highlights are occurrences restricted to the requested document. Caller
  owns the returned list. }
function FindDocumentHighlights(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; ACancel: TCancelToken = nil): TList<TOccurrence>;

type
  { Wire adapter: advertises referencesProvider and documentHighlightProvider
    and answers textDocument/references and textDocument/documentHighlight
    from the pinned snapshot. The snapshot is assigned by the owner (tests
    or the coordinator wiring); a nil snapshot answers empty arrays. }
  TOccurrencesHandler = class(ILspRequestHandler)
  private
    [Weak] FServer: TLspServer;
    [Weak] FSnapshot: TAnalysisSnapshot;
    function SnapshotFileIdForUri(const AUri: string): TFileId;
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

function IsBoundRef(const ARef: TSemanticRef): Boolean;
begin
  Result := (ARef.TargetDeclKey <> '') and
    (ARef.Kind <> srkUnresolved) and (ARef.Kind <> srkAmbiguous);
end;

function OccurrenceKindOfRef(const ARef: TSemanticRef): TOccurrenceKind;
begin
  if ARef.Kind = srkWrite then
    Result := ockWrite
  else
    Result := ockRead;
end;

function SpanContains(const ASpan: TByteSpan; AOffset: Int): Boolean;
begin
  Result := (AOffset >= ASpan.StartOffset) and (AOffset < ASpan.EndOffset);
end;

function ResolveOccurrenceTarget(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; out ADecl: TSemanticDecl): Boolean;
var
  Sem: TFileSemanticFacts;
  I: Int;
  Ref: TSemanticRef;
begin
  Result := False;
  if ASnapshot = nil then
    Exit;
  Sem := ASnapshot.GetSemantics(AFileId);
  if Sem = nil then
    Exit;
  { Bound reference spans win so a use resolves through overload choice and
    shadowing to the exact declaration it was bound to. }
  for I := 0 to Sem.Refs.Count - 1 do
  begin
    Ref := Sem.Refs[I];
    if IsBoundRef(Ref) and (Ref.FileId = AFileId) and SpanContains(Ref.Span, AOffset) then
    begin
      if ASnapshot.FindDeclByKey(Ref.TargetDeclKey, ADecl) then
        Exit(True);
      Exit(False);
    end;
  end;
  { Fall back to the declaration name span under the cursor. }
  for I := 0 to Sem.Decls.Count - 1 do
  begin
    if (Sem.Decls[I].FileId = AFileId) and SpanContains(Sem.Decls[I].NameSpan, AOffset) then
    begin
      ADecl := Sem.Decls[I];
      Exit(True);
    end;
  end;
end;

procedure SortOccurrences(AList: TList<TOccurrence>);
var
  I, J: Int;
  Cur: TOccurrence;
begin
  for I := 1 to AList.Count - 1 do
  begin
    Cur := AList[I];
    J := I - 1;
    while (J >= 0) and ((AList[J].FileId > Cur.FileId) or
      ((AList[J].FileId = Cur.FileId) and (AList[J].Span.StartOffset > Cur.Span.StartOffset))) do
    begin
      AList[J + 1] := AList[J];
      J := J - 1;
    end;
    AList[J + 1] := Cur;
  end;
end;

function SameOccurrence(const A, B: TOccurrence): Boolean;
begin
  Result := (A.FileId = B.FileId) and
    (A.Span.StartOffset = B.Span.StartOffset) and
    (A.Span.EndOffset = B.Span.EndOffset);
end;

procedure AddOccurrenceOnce(AList: TList<TOccurrence>; const AOcc: TOccurrence);
var
  I: Int;
begin
  for I := 0 to AList.Count - 1 do
  begin
    if SameOccurrence(AList[I], AOcc) then
      Exit;
  end;
  AList.Add(AOcc);
end;

procedure CollectOccurrences(ASnapshot: TAnalysisSnapshot; const ADecl: TSemanticDecl;
  AOnlyFileId: TFileId; AIncludeDeclaration: Boolean;
  ACancel: TCancelToken; AOut: TList<TOccurrence>);
var
  Refs: TList<TSemanticRef>;
  I: Int;
  Ref: TSemanticRef;
  Occ: TOccurrence;
begin
  { Every reference carrying this exact declaration key, across all analysed
    roots and contexts. Unbound spans never match a key, so only bound
    occurrences survive. }
  Refs := ASnapshot.FindAllRefsToDecl(ADecl.DeclKey);
  try
    for I := 0 to Refs.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Exit;
      Ref := Refs[I];
      if not IsBoundRef(Ref) then
        Continue;
      if (AOnlyFileId > 0) and (Ref.FileId <> AOnlyFileId) then
        Continue;
      Occ.FileId := Ref.FileId;
      Occ.Span := Ref.Span;
      Occ.TargetDeclKey := Ref.TargetDeclKey;
      Occ.Name := Ref.Name;
      Occ.Kind := OccurrenceKindOfRef(Ref);
      Occ.IsDeclaration := False;
      AddOccurrenceOnce(AOut, Occ);
    end;
  finally
    Refs.Free();
  end;
  if AIncludeDeclaration then
  begin
    if (ACancel <> nil) and ACancel.IsCancelled() then
      Exit;
    if (AOnlyFileId <= 0) or (ADecl.FileId = AOnlyFileId) then
    begin
      Occ.FileId := ADecl.FileId;
      Occ.Span := ADecl.NameSpan;
      Occ.TargetDeclKey := ADecl.DeclKey;
      Occ.Name := ADecl.Name;
      Occ.Kind := ockRead;
      Occ.IsDeclaration := True;
      AddOccurrenceOnce(AOut, Occ);
    end;
  end;
  { Stale ranges cannot appear: the snapshot holds the atomically replaced
    per-unit facts, so a removed import simply contributes no spans. }
end;

function FindOccurrences(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; AIncludeDeclaration: Boolean; ACancel: TCancelToken = nil): TList<TOccurrence>;
var
  Decl: TSemanticDecl;
begin
  Result := TList<TOccurrence>.Create();
  if ASnapshot = nil then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  if not ResolveOccurrenceTarget(ASnapshot, AFileId, AOffset, Decl) then
    Exit;
  CollectOccurrences(ASnapshot, Decl, 0, AIncludeDeclaration, ACancel, Result);
  SortOccurrences(Result);
end;

function FindDocumentHighlights(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; ACancel: TCancelToken = nil): TList<TOccurrence>;
var
  Decl: TSemanticDecl;
begin
  Result := TList<TOccurrence>.Create();
  if ASnapshot = nil then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  if not ResolveOccurrenceTarget(ASnapshot, AFileId, AOffset, Decl) then
    Exit;
  { Highlights always include the declaration when it lives in this
    document; references never leave it. }
  CollectOccurrences(ASnapshot, Decl, AFileId, True, ACancel, Result);
  SortOccurrences(Result);
end;

{ ------------------------------------------------------------------ }
{ Wire adapter                                                       }
{ ------------------------------------------------------------------ }

constructor TOccurrencesHandler.Create(AServer: TLspServer);
begin
  inherited Create();
  FServer := AServer;
  FSnapshot := nil;
end;

function TOccurrencesHandler.SnapshotFileIdForUri(const AUri: string): TFileId;
var
  Sems: TList<TFileSemanticFacts>;
  I: Int;
begin
  Result := 0;
  if FSnapshot = nil then
    Exit;
  { The handler bridges the server document store and the pinned analysis
    snapshot by URI so the two stores never need shared file IDs. Semantics
    carry every analysed file; the URI comes from the snapshot store. }
  Sems := FSnapshot.GetAllSemantics();
  try
    for I := 0 to Sems.Count - 1 do
    begin
      if FSnapshot.GetFileUri(Sems[I].FileId) = AUri then
        Exit(Sems[I].FileId);
    end;
  finally
    Sems.Free();
  end;
end;

procedure TOccurrencesHandler.PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
begin
  { References and highlights have one encoding each; only the position
    encoding is negotiated per client. }
  ACapsObj.Add('referencesProvider', True);
  ACapsObj.Add('documentHighlightProvider', True);
end;

function EncodeLspRange(AIndex: TLineIndex; const ASpan: TByteSpan; AEnc: TPositionEncoding): TJSONObject;
var
  R: TLspRange;
  StartObj, EndObj: TJSONObject;
begin
  if AIndex <> nil then
    R := AIndex.ByteSpanToRange(ASpan, AEnc)
  else
  begin
    R.StartPos := MakeLspPosition(0, 0);
    R.EndPos := MakeLspPosition(0, 0);
  end;
  Result := TJSONObject.Create();
  StartObj := TJSONObject.Create();
  StartObj.Add('line', Int64(R.StartPos.Line));
  StartObj.Add('character', Int64(R.StartPos.Character));
  Result.Add('start', StartObj);
  EndObj := TJSONObject.Create();
  EndObj.Add('line', Int64(R.EndPos.Line));
  EndObj.Add('character', Int64(R.EndPos.Character));
  Result.Add('end', EndObj);
end;

function TOccurrencesHandler.HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
var
  IsRefs, IsHighlight: Boolean;
  Uri: string;
  LineNum: Int;
  CharNum: Int;
  IncludeDecl: Boolean;
  TextDoc, PosNode, CtxNode, FlagNode: TJSONData;
  UriNode, LineNode, CharNode: TJSONData;
  ServerFileId, SnapFileId: TFileId;
  Doc: TDocumentRecord;
  Enc: TPositionEncoding;
  LspPos: TLspPosition;
  Offset: Int;
  Occs: TList<TOccurrence>;
  Arr: TJSONArray;
  I: Int;
  ItemObj, RangeObj: TJSONObject;
  Idx: TLineIndex;
  FileUri: string;
  RangeKind: Int;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  Result := False;
  IsRefs := AMethod = 'textDocument/references';
  IsHighlight := AMethod = 'textDocument/documentHighlight';
  if not (IsRefs or IsHighlight) then
    Exit;
  { Cancellation is reported by the dispatcher; without a server or a
    snapshot there are no facts to read, so answer with an empty array. }
  Arr := TJSONArray.Create();
  AResult := Arr;
  AErrCode := 0;
  AErrMsg := '';
  Result := True;
  if (FServer = nil) or (FSnapshot = nil) then
    Exit;
  if ACancel <> nil then
  begin
    if ACancel.IsCancelled() then
      Exit;
  end;

  Uri := '';
  LineNum := 0;
  CharNum := 0;
  IncludeDecl := True;
  if (AParams <> nil) and (AParams.JSONType = jtObject) then
  begin
    TextDoc := AParams.FindPath('textDocument');
    if (TextDoc <> nil) and (TextDoc.JSONType = jtObject) then
    begin
      UriNode := TextDoc.FindPath('uri');
      if (UriNode <> nil) and (UriNode.JSONType = jtString) then
        Uri := UriNode.AsString;
    end;
    PosNode := AParams.FindPath('position');
    if (PosNode <> nil) and (PosNode.JSONType = jtObject) then
    begin
      LineNode := PosNode.FindPath('line');
      if (LineNode <> nil) and (LineNode.JSONType = jtNumber) then
        LineNum := Int(LineNode.AsInt64);
      CharNode := PosNode.FindPath('character');
      if (CharNode <> nil) and (CharNode.JSONType = jtNumber) then
        CharNum := Int(CharNode.AsInt64);
    end;
    if IsRefs then
    begin
      CtxNode := AParams.FindPath('context');
      if (CtxNode <> nil) and (CtxNode.JSONType = jtObject) then
      begin
        FlagNode := CtxNode.FindPath('includeDeclaration');
        if (FlagNode <> nil) and (FlagNode.JSONType = jtBoolean) then
          IncludeDecl := FlagNode.AsBoolean;
      end;
    end;
  end;
  if Uri = '' then
    Exit;
  ServerFileId := FServer.Documents.FindByUri(Uri);
  if ServerFileId <= 0 then
    Exit;
  Doc := FServer.Documents.GetDocument(ServerFileId);
  if (Doc = nil) or (Doc.SyncBroken) then
    Exit;
  Enc := FServer.ClientCaps.PositionEncoding;
  LspPos := MakeLspPosition(LineNum, CharNum);
  if not Doc.LineIndex.PositionToOffset(LspPos, Enc, Offset) then
    Exit;
  SnapFileId := SnapshotFileIdForUri(Uri);
  if SnapFileId <= 0 then
    Exit;

  if IsHighlight then
    Occs := FindDocumentHighlights(FSnapshot, SnapFileId, Offset, ACancel)
  else
    Occs := FindOccurrences(FSnapshot, SnapFileId, Offset, IncludeDecl, ACancel);
  try
    for I := 0 to Occs.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Break;
      Idx := FSnapshot.GetLineIndex(Occs[I].FileId);
      FileUri := FSnapshot.GetFileUri(Occs[I].FileId);
      RangeObj := EncodeLspRange(Idx, Occs[I].Span, Enc);
      if IsHighlight then
      begin
        ItemObj := TJSONObject.Create();
        ItemObj.Add('range', RangeObj);
        if Occs[I].Kind = ockWrite then
          RangeKind := 3
        else
          RangeKind := 2;
        ItemObj.Add('kind', Int64(RangeKind));
        Arr.Add(ItemObj);
      end
      else
      begin
        ItemObj := TJSONObject.Create();
        ItemObj.Add('uri', FileUri);
        ItemObj.Add('range', RangeObj);
        Arr.Add(ItemObj);
      end;
    end;
  finally
    Occs.Free();
  end;
end;

procedure TOccurrencesHandler.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
begin
  { Occurrences are computed on demand from the pinned snapshot; no cached
    per-file state is retained here, so overlay edits need no eager work.
    A fresh snapshot from the host picks up the new facts. }
end;

procedure TOccurrencesHandler.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
end;

procedure TOccurrencesHandler.OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
begin
end;

end.
