{
  blaise-lsp - Document links and link resolution (card F14).

  Answers textDocument/documentLink and documentLink/resolve from a pinned
  analysis snapshot. Uses-clause names (including dotted names) and embedded
  asset directives resolve through the selected context's actual search
  path: the source file's own directory plus the context's UnitPaths,
  SourceDir and TestSourceDir. Candidates already analysed in the snapshot
  win their document URI; otherwise the file on disk supplies the canonical
  file:// target. A missing target yields no link target, and two distinct
  files for one name mark the link ambiguous and likewise yield no target:
  no invented location is ever returned.

  The wire adapter (TLinksHandler) advertises documentLinkProvider with
  resolve support and encodes ranges in the negotiated position encoding.
  Resolve round-trips the source identity (document URI plus source byte
  offset) in the link's data field, since documentLink/resolve carries no
  document context of its own.
}
unit Lsp.Ide.Links;

interface

uses
  SysUtils, Classes, Generics.Collections,
  IO.Files,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Text, Lsp.Server, Lsp.Facts, Lsp.Analysis, Lsp.Project;

type
  { Which name a document link points at. }
  TLinkKind = (
    lkUnit,
    lkAsset
  );

  { One document link in snapshot coordinates. TargetUri is empty when the
    target is missing or ambiguous; Ambiguous distinguishes the two. }
  TDocumentLink = record
    Kind:       TLinkKind;
    Name:       string;
    SourceSpan: TByteSpan;
    TargetUri:  string;
    Ambiguous:  Boolean;
  end;

{ Every linkable name in AFileId: one link per uses edge with a published
  span plus one link per embedded asset with a published span and path.
  Edges or assets without a usable span, and names resolving to no (or to
  several) target files, are reported with an empty TargetUri rather than
  dropped, so callers can distinguish "no links here" from "unresolved".
  The caller owns the returned list. }
function FindDocumentLinks(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  ACancel: TCancelToken = nil): TList<TDocumentLink>;

{ The link whose source span covers AOffset (0-based UTF-8 byte offset),
  narrowest span winning. Returns False when no link covers the offset. }
function ResolveDocumentLinkAt(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; out ALink: TDocumentLink;
  ACancel: TCancelToken = nil): Boolean;

type
  { Wire adapter: advertises documentLinkProvider with resolve support and
    answers textDocument/documentLink plus documentLink/resolve from the
    analysis host's pinned snapshot. }
  TLinksHandler = class(ILspRequestHandler)
  private
    [Weak] FServer: TLspServer;
    [Weak] FHost: TAnalysisHost;
    { Finds the snapshot-side file ID for a document URI by matching the
      URI against analysed files. Returns 0 when the snapshot has no
      analysed file under that URI. }
    function ResolveSnapshotFile(ASnap: TAnalysisSnapshot; const AUri: string): TFileId;
    { Encodes one link: range in the negotiated encoding, target and
      tooltip when resolved, and the source identity in data for resolve. }
    function EncodeLink(ASnap: TAnalysisSnapshot; AOriginIndex: TLineIndex;
      const ASourceUri: string; const ALink: TDocumentLink): TJSONObject;
  public
    constructor Create(AServer: TLspServer; AHost: TAnalysisHost);
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
  end;

implementation

{ A link needs a real source range: edges and assets without one (as the
  compiler frontend publishes today) cannot be encoded and are skipped. }
function LinkSpanUsable(const ASpan: TByteSpan): Boolean;
begin
  Result := ByteSpanValid(ASpan) and (ASpan.EndOffset > ASpan.StartOffset);
end;

function CanonicalKey(const APath: string): string;
begin
  Result := UpperCase(CanonicalizePath(APath));
end;

procedure AddUniqueDir(ADirs, AKeys: TStringList; const ADir: string);
var
  Key: string;
begin
  if Trim(ADir) = '' then
    Exit;
  Key := CanonicalKey(ADir);
  if (Key <> '') and (AKeys.IndexOf(Key) < 0) then
  begin
    AKeys.Add(Key);
    ADirs.Add(ADir);
  end;
end;

{ The actual search path for AFileId: its own directory first, then the
  selected context's UnitPaths, SourceDir and TestSourceDir, deduplicated.
  Without a selected context (standalone file, no project graph) only the
  file's own directory applies. }
procedure CollectSearchDirs(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  ADirs: TStringList);
var
  Keys: TStringList;
  SourcePath, SourceDir: string;
  Ctx: TCompilationContext;
  Ambiguous: Boolean;
  I: Int;
begin
  Keys := TStringList.Create();
  try
    SourcePath := ASnap.GetFilePath(AFileId);
    if SourcePath <> '' then
    begin
      SourceDir := ExtractFilePath(CanonicalizePath(SourcePath));
      AddUniqueDir(ADirs, Keys, SourceDir);
    end;
    Ctx := ASnap.GetContextForFile(AFileId, Ambiguous);
    if Ctx = nil then
      Exit;
    if Ctx.UnitPaths <> nil then
    begin
      for I := 0 to Ctx.UnitPaths.Count - 1 do
        AddUniqueDir(ADirs, Keys, Ctx.UnitPaths[I]);
    end;
    AddUniqueDir(ADirs, Keys, Ctx.SourceDir);
    AddUniqueDir(ADirs, Keys, Ctx.TestSourceDir);
  finally
    Keys.Free();
  end;
end;

procedure AddUniqueCandidate(ACandidates, AKeys: TStringList; const APath: string);
var
  Key: string;
begin
  if Trim(APath) = '' then
    Exit;
  Key := CanonicalKey(APath);
  if (Key = '') or (AKeys.IndexOf(Key) >= 0) then
    Exit;
  AKeys.Add(Key);
  ACandidates.Add(CanonicalizePath(APath));
end;

{ Mirrors the unit loader's spelling probes inside one directory: the
  all-lowercase Blaise convention first, the name exactly as written next,
  then a case-insensitive directory scan (unit names are matched
  case-insensitively). }
procedure ProbeUnitInDir(const ADir, AUnitName: string;
  ACandidates, AKeys: TStringList);
var
  Base, Candidate: string;
  Entries: TList<TDirEntry>;
  I: Int;
begin
  if (Trim(ADir) = '') or (Trim(AUnitName) = '') then
    Exit;
  Base := IncludeTrailingPathDelimiter(ADir);
  Candidate := Base + LowerCase(AUnitName) + '.pas';
  if FileExists(Candidate) then
    AddUniqueCandidate(ACandidates, AKeys, Candidate);
  Candidate := Base + AUnitName + '.pas';
  if FileExists(Candidate) then
    AddUniqueCandidate(ACandidates, AKeys, Candidate);
  try
    Entries := ListDirectory(ADir);
  except
    Entries := nil;
  end;
  if Entries = nil then
    Exit;
  try
    for I := 0 to Entries.Count - 1 do
    begin
      if LowerCase(Entries[I].Name) = LowerCase(AUnitName) + '.pas' then
        AddUniqueCandidate(ACandidates, AKeys, Base + Entries[I].Name);
    end;
  finally
    Entries.Free();
  end;
end;

{ Every file that could supply AUnitName: snapshot-analysed files whose
  base name matches and which live under the search path, plus every
  spelling the loader would accept on disk. Dotted names map to one file
  carrying the dots (Vendor.Widget -> vendor.widget.pas), never to
  subdirectories. }
procedure FindUnitCandidates(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  const AUnitName: string; ACandidates: TStringList);
var
  Keys: TStringList;
  Dirs: TStringList;
  I: Int;
  FileIds: TList<TFileId>;
  J: Int;
  SnapPath, SnapDir, SnapBase: string;
  DirKey: string;
  DirKeys: TStringList;
begin
  Keys := TStringList.Create();
  Dirs := TStringList.Create();
  try
    CollectSearchDirs(ASnap, AFileId, Dirs);
    { Snapshot-analysed files first so an open buffer supplies the live
      document URI for its own path. }
    DirKeys := TStringList.Create();
    try
      for I := 0 to Dirs.Count - 1 do
        DirKeys.Add(CanonicalKey(Dirs[I]));
      FileIds := ASnap.GetAllFileIds();
      try
        for J := 0 to FileIds.Count - 1 do
        begin
          SnapPath := ASnap.GetFilePath(FileIds[J]);
          if SnapPath = '' then
            Continue;
          SnapBase := ExtractFileName(SnapPath);
          if LowerCase(SnapBase) <> LowerCase(AUnitName) + '.pas' then
            Continue;
          SnapDir := ExtractFilePath(CanonicalizePath(SnapPath));
          DirKey := CanonicalKey(SnapDir);
          if DirKeys.IndexOf(DirKey) < 0 then
            Continue;
          AddUniqueCandidate(ACandidates, Keys, SnapPath);
        end;
      finally
        FileIds.Free();
      end;
    finally
      DirKeys.Free();
    end;
    for I := 0 to Dirs.Count - 1 do
      ProbeUnitInDir(Dirs[I], AUnitName, ACandidates, Keys);
  finally
    Dirs.Free();
    Keys.Free();
  end;
end;

{ Absolute asset paths are taken as written, mirroring the lexer's
  ResolveEmbedPath; anything else is relative to the source file. }
function IsAbsoluteAssetPath(const APath: string): Boolean;
var
  S: string;
begin
  S := Trim(APath);
  Result := False;
  if S = '' then
    Exit;
  if (OrdAt(S, 0) = Ord('/')) or (OrdAt(S, 0) = Ord('\')) then
  begin
    Result := True;
    Exit;
  end;
  if (Length(S) >= 3) and (OrdAt(S, 1) = Ord(':')) and
     ((OrdAt(S, 2) = Ord('/')) or (OrdAt(S, 2) = Ord('\'))) then
    Result := True;
end;

{ Every file that could be the embedded asset AAssetPath: the lexer's rule
  resolves against the source file's own directory first (absolute paths as
  written), and the context search path is tried as well so shared asset
  roots work. Snapshot-analysed files match by canonical path, which also
  covers overlay-only buffers. }
procedure FindAssetCandidates(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  const AAssetPath: string; ACandidates: TStringList);
var
  Keys: TStringList;
  Dirs: TStringList;
  I: Int;
  Candidate: string;
  Anchor: string;
  FileIds: TList<TFileId>;
  J: Int;
  SnapPath: string;
begin
  if Trim(AAssetPath) = '' then
    Exit;
  Keys := TStringList.Create();
  Dirs := TStringList.Create();
  try
    CollectSearchDirs(ASnap, AFileId, Dirs);
    if IsAbsoluteAssetPath(AAssetPath) then
    begin
      Anchor := AAssetPath;
      if FileExists(Anchor) then
        AddUniqueCandidate(ACandidates, Keys, Anchor);
    end
    else
    begin
      Anchor := '';
      for I := 0 to Dirs.Count - 1 do
      begin
        Candidate := IncludeTrailingPathDelimiter(Dirs[I]) + AAssetPath;
        if I = 0 then
          Anchor := Candidate;
        if FileExists(Candidate) then
          AddUniqueCandidate(ACandidates, Keys, Candidate);
      end;
    end;
    { Overlay-only buffers never hit the disk probes above. }
    if Anchor <> '' then
    begin
      FileIds := ASnap.GetAllFileIds();
      try
        for J := 0 to FileIds.Count - 1 do
        begin
          SnapPath := ASnap.GetFilePath(FileIds[J]);
          if (SnapPath <> '') and (CanonicalKey(SnapPath) = CanonicalKey(Anchor)) then
            AddUniqueCandidate(ACandidates, Keys, SnapPath);
        end;
      finally
        FileIds.Free();
      end;
    end;
  finally
    Dirs.Free();
    Keys.Free();
  end;
end;

{ Collapses candidates to one canonical target URI. Zero candidates is a
  missing target, several distinct files an ambiguous one: both leave the
  URI empty. An analysed file keeps its live document URI. }
function ResolveCandidates(ASnap: TAnalysisSnapshot;
  ACandidates: TStringList; out AAmbiguous: Boolean): string;
var
  FileIds: TList<TFileId>;
  I: Int;
  SnapPath: string;
begin
  Result := '';
  AAmbiguous := False;
  if ACandidates.Count = 0 then
    Exit;
  if ACandidates.Count > 1 then
  begin
    AAmbiguous := True;
    Exit;
  end;
  FileIds := ASnap.GetAllFileIds();
  try
    for I := 0 to FileIds.Count - 1 do
    begin
      SnapPath := ASnap.GetFilePath(FileIds[I]);
      if (SnapPath <> '') and (CanonicalKey(SnapPath) = CanonicalKey(ACandidates[0])) then
        Exit(ASnap.GetFileUri(FileIds[I]));
    end;
  finally
    FileIds.Free();
  end;
  Result := FilePathToUri(CanonicalizePath(ACandidates[0]));
end;

procedure SortLinksByOffset(ALinks: TList<TDocumentLink>);
var
  I, J: Int;
  Cur: TDocumentLink;
begin
  for I := 1 to ALinks.Count - 1 do
  begin
    Cur := ALinks[I];
    J := I - 1;
    while (J >= 0) and (ALinks[J].SourceSpan.StartOffset > Cur.SourceSpan.StartOffset) do
    begin
      ALinks[J + 1] := ALinks[J];
      J := J - 1;
    end;
    ALinks[J + 1] := Cur;
  end;
end;

function FindDocumentLinks(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  ACancel: TCancelToken = nil): TList<TDocumentLink>;
var
  Syn: TFileSyntaxFacts;
  I: Int;
  Candidates: TStringList;
  Link: TDocumentLink;
begin
  Result := TList<TDocumentLink>.Create();
  if ASnap = nil then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  Syn := ASnap.GetSyntax(AFileId, ACancel);
  if Syn = nil then
    Exit;
  for I := 0 to Syn.UsesEdges.Count - 1 do
  begin
    if (ACancel <> nil) and ACancel.IsCancelled() then
      Exit;
    if Trim(Syn.UsesEdges[I].UnitName) = '' then
      Continue;
    if not LinkSpanUsable(Syn.UsesEdges[I].Span) then
      Continue;
    Candidates := TStringList.Create();
    try
      FindUnitCandidates(ASnap, AFileId, Syn.UsesEdges[I].UnitName, Candidates);
      Link.Kind := lkUnit;
      Link.Name := Syn.UsesEdges[I].UnitName;
      Link.SourceSpan := Syn.UsesEdges[I].Span;
      Link.TargetUri := ResolveCandidates(ASnap, Candidates, Link.Ambiguous);
      Result.Add(Link);
    finally
      Candidates.Free();
    end;
  end;
  for I := 0 to Syn.EmbedAssets.Count - 1 do
  begin
    if (ACancel <> nil) and ACancel.IsCancelled() then
      Exit;
    if Trim(Syn.EmbedAssets[I].AssetPath) = '' then
      Continue;
    if not LinkSpanUsable(Syn.EmbedAssets[I].DirectiveSpan) then
      Continue;
    Candidates := TStringList.Create();
    try
      FindAssetCandidates(ASnap, AFileId, Syn.EmbedAssets[I].AssetPath, Candidates);
      Link.Kind := lkAsset;
      Link.Name := Syn.EmbedAssets[I].AssetPath;
      Link.SourceSpan := Syn.EmbedAssets[I].DirectiveSpan;
      Link.TargetUri := ResolveCandidates(ASnap, Candidates, Link.Ambiguous);
      Result.Add(Link);
    finally
      Candidates.Free();
    end;
  end;
  SortLinksByOffset(Result);
end;

function ResolveDocumentLinkAt(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; out ALink: TDocumentLink;
  ACancel: TCancelToken = nil): Boolean;
var
  Links: TList<TDocumentLink>;
  I: Int;
  BestWidth, Width: Int;
begin
  Result := False;
  if ASnap = nil then
    Exit;
  Links := FindDocumentLinks(ASnap, AFileId, ACancel);
  try
    BestWidth := -1;
    for I := 0 to Links.Count - 1 do
    begin
      if (AOffset >= Links[I].SourceSpan.StartOffset) and
         (AOffset < Links[I].SourceSpan.EndOffset) then
      begin
        Width := Links[I].SourceSpan.EndOffset - Links[I].SourceSpan.StartOffset;
        if (not Result) or (Width < BestWidth) then
        begin
          ALink := Links[I];
          BestWidth := Width;
          Result := True;
        end;
      end;
    end;
  finally
    Links.Free();
  end;
end;

{ TLinksHandler }

constructor TLinksHandler.Create(AServer: TLspServer; AHost: TAnalysisHost);
begin
  inherited Create();
  FServer := AServer;
  FHost := AHost;
end;

procedure TLinksHandler.PopulateServerCapabilities(
  const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
var
  ProviderObj: TJSONObject;
begin
  ProviderObj := TJSONObject.Create();
  ProviderObj.Add('resolveProvider', True);
  ACapsObj.Add('documentLinkProvider', ProviderObj);
end;

function TLinksHandler.ResolveSnapshotFile(ASnap: TAnalysisSnapshot; const AUri: string): TFileId;
var
  FileIds: TList<TFileId>;
  I: Int;
begin
  Result := 0;
  if (ASnap = nil) or (AUri = '') then
    Exit;
  FileIds := ASnap.GetAllFileIds();
  try
    for I := 0 to FileIds.Count - 1 do
    begin
      if ASnap.GetFileUri(FileIds[I]) = AUri then
        Exit(FileIds[I]);
    end;
  finally
    FileIds.Free();
  end;
end;

function EncodeLinkRange(AIndex: TLineIndex; const ASpan: TByteSpan; AEnc: TPositionEncoding): TJSONObject;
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

function TLinksHandler.EncodeLink(ASnap: TAnalysisSnapshot; AOriginIndex: TLineIndex;
  const ASourceUri: string; const ALink: TDocumentLink): TJSONObject;
var
  DataObj: TJSONObject;
  Enc: TPositionEncoding;
  Tip: string;
begin
  if FServer <> nil then
    Enc := FServer.ClientCaps.PositionEncoding
  else
    Enc := peUtf16;
  Result := TJSONObject.Create();
  Result.Add('range', EncodeLinkRange(AOriginIndex, ALink.SourceSpan, Enc));
  if ALink.TargetUri <> '' then
    Result.Add('target', ALink.TargetUri);
  if ALink.Kind = lkUnit then
    Tip := 'unit ' + ALink.Name
  else
    Tip := 'asset ' + ALink.Name;
  if ALink.Ambiguous then
    Tip := Tip + ' (ambiguous)';
  Result.Add('tooltip', Tip);
  DataObj := TJSONObject.Create();
  DataObj.Add('uri', ASourceUri);
  DataObj.Add('offset', Int64(ALink.SourceSpan.StartOffset));
  Result.Add('data', DataObj);
end;

function ReadDocumentUri(AParams: TJSONData; out AUri: string): Boolean;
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

{ Copies a request range node into a fresh object so the resolve echo
  owns its JSON. Reads start/end line/character numbers; anything else is
  not a range. }
function CopyLinkRange(AEcho: TJSONObject; ARangeNode: TJSONData): Boolean;
var
  StartNode, EndNode: TJSONData;

  function ReadPos(APosNode: TJSONData; out ALine, AChar: Int64): Boolean;
  var
    LineNode, CharNode: TJSONData;
  begin
    Result := False;
    if (APosNode = nil) or (APosNode.JSONType <> jtObject) then
      Exit;
    LineNode := APosNode.FindPath('line');
    CharNode := APosNode.FindPath('character');
    if (LineNode = nil) or (LineNode.JSONType <> jtNumber) then
      Exit;
    if (CharNode = nil) or (CharNode.JSONType <> jtNumber) then
      Exit;
    ALine := LineNode.AsInt64;
    AChar := CharNode.AsInt64;
    Result := (ALine >= 0) and (AChar >= 0);
  end;

var
  SLine, SChar, ELine, EChar: Int64;
  StartObj, EndObj, RangeObj: TJSONObject;
begin
  Result := False;
  if (ARangeNode = nil) or (ARangeNode.JSONType <> jtObject) then
    Exit;
  StartNode := ARangeNode.FindPath('start');
  EndNode := ARangeNode.FindPath('end');
  if not ReadPos(StartNode, SLine, SChar) then
    Exit;
  if not ReadPos(EndNode, ELine, EChar) then
    Exit;
  StartObj := TJSONObject.Create();
  StartObj.Add('line', SLine);
  StartObj.Add('character', SChar);
  EndObj := TJSONObject.Create();
  EndObj.Add('line', ELine);
  EndObj.Add('character', EChar);
  RangeObj := TJSONObject.Create();
  RangeObj.Add('start', StartObj);
  RangeObj.Add('end', EndObj);
  AEcho.Add('range', RangeObj);
  Result := True;
end;

function ReadResolveIdentity(AParams: TJSONData; out AUri: string; out AOffset: Int): Boolean;
var
  DataNode, UriNode, OffNode: TJSONData;
begin
  Result := False;
  AUri := '';
  AOffset := -1;
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;
  DataNode := AParams.FindPath('data');
  if (DataNode = nil) or (DataNode.JSONType <> jtObject) then
    Exit;
  UriNode := DataNode.FindPath('uri');
  OffNode := DataNode.FindPath('offset');
  if (UriNode = nil) or (UriNode.JSONType <> jtString) then
    Exit;
  if (OffNode = nil) or (OffNode.JSONType <> jtNumber) then
    Exit;
  AUri := UriNode.AsString;
  AOffset := Int(OffNode.AsInt64);
  Result := (AUri <> '') and (AOffset >= 0);
end;

function TLinksHandler.HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
var
  Uri: string;
  FileId, HostFile: TFileId;
  Doc: TDocumentRecord;
  Snap: TAnalysisSnapshot;
  Links: TList<TDocumentLink>;
  I: Int;
  Link: TDocumentLink;
  Arr: TJSONArray;
  DataUri: string;
  DataOffset: Int;
  RangeNode: TJSONData;
  Echo: TJSONObject;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  Result := False;
  if (AMethod <> 'textDocument/documentLink') and (AMethod <> 'documentLink/resolve') then
    Exit;
  { A missing server or analysis host cannot answer: return an empty
    result rather than an error, like the syntax-only providers. }
  if (FServer = nil) or (FHost = nil) then
  begin
    if AMethod = 'textDocument/documentLink' then
      AResult := TJSONArray.Create()
    else
      AResult := TJSONObject.Create();
    AErrCode := 0;
    AErrMsg := '';
    Exit(True);
  end;
  if AMethod = 'textDocument/documentLink' then
  begin
    if not ReadDocumentUri(AParams, Uri) then
    begin
      AErrCode := LSP_ERR_INVALID_PARAMS;
      AErrMsg := 'documentLink requires textDocument.uri';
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
    Snap := FHost.CreateSnapshot();
    try
      HostFile := ResolveSnapshotFile(Snap, Uri);
      if HostFile <= 0 then
      begin
        AResult := TJSONArray.Create();
        AErrCode := 0;
        AErrMsg := '';
        Exit(True);
      end;
      Links := FindDocumentLinks(Snap, HostFile, ACancel);
      try
        Arr := TJSONArray.Create();
        for I := 0 to Links.Count - 1 do
          Arr.Add(EncodeLink(Snap, Doc.LineIndex, Uri, Links[I]));
        AResult := Arr;
      finally
        Links.Free();
      end;
    finally
      Snap.Free();
    end;
    AErrCode := 0;
    AErrMsg := '';
    Exit(True);
  end;
  { documentLink/resolve: the request is the link itself, with the source
    identity in data. Re-resolve against a fresh snapshot; an identity
    that no longer resolves echoes the request range with no target. }
  if not ReadResolveIdentity(AParams, DataUri, DataOffset) then
  begin
    AErrCode := LSP_ERR_INVALID_PARAMS;
    AErrMsg := 'documentLink/resolve requires data.uri and data.offset';
    Exit(True);
  end;
  Snap := FHost.CreateSnapshot();
  try
    HostFile := ResolveSnapshotFile(Snap, DataUri);
    if (HostFile > 0) and ResolveDocumentLinkAt(Snap, HostFile, DataOffset, Link, ACancel) then
    begin
      FileId := FServer.Documents.FindByUri(DataUri);
      Doc := nil;
      if FileId > 0 then
        Doc := FServer.Documents.GetDocument(FileId);
      if Doc <> nil then
        AResult := EncodeLink(Snap, Doc.LineIndex, DataUri, Link)
      else
        AResult := EncodeLink(Snap, nil, DataUri, Link);
    end
    else
    begin
      { The identity names a file or offset with no link: echo the request
        range with no target, leaving the link unresolved. }
      Echo := TJSONObject.Create();
      RangeNode := nil;
      if (AParams <> nil) then
        RangeNode := AParams.FindPath('range');
      if not CopyLinkRange(Echo, RangeNode) then
      begin
        Echo.Free();
        AErrCode := LSP_ERR_INVALID_PARAMS;
        AErrMsg := 'documentLink/resolve requires data.uri and data.offset';
        Exit(True);
      end;
      AResult := Echo;
    end;
  finally
    Snap.Free();
  end;
  AErrCode := 0;
  AErrMsg := '';
  Result := True;
end;

procedure TLinksHandler.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
begin
  { Links read a freshly pinned snapshot per request, so overlay edits
    need no eager cached work here. }
end;

procedure TLinksHandler.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
end;

procedure TLinksHandler.OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
begin
end;

end.
