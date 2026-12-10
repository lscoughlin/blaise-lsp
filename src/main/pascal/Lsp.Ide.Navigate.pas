{
  blaise-lsp - Navigate provider (card F3).

  Answers textDocument/declaration, textDocument/definition,
  textDocument/typeDefinition and textDocument/implementation from a
  pinned analysis snapshot. The query touches only immutable fact tables:
  it never waits on the resolver and never invents a location. A use with
  no bound target, an ambiguous or unresolved use, and a declaration that
  exists only as a compiled artifact (no authored .pas source) all yield
  an empty result.

  The wire adapter (TNavigateHandler) negotiates LocationLink against
  Location results from the client capabilities already parsed by
  Lsp.Server and advertises the four provider flags.
}
unit Lsp.Ide.Navigate;

interface

uses
  SysUtils, Classes, Generics.Collections,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Text, Lsp.Server, Lsp.Facts, Lsp.Analysis;

type
  { Which LSP navigate request is being answered. }
  TNavigateKind = (
    navDeclaration,
    navDefinition,
    navTypeDefinition,
    navImplementation
  );

  { One navigation answer in snapshot coordinates. Span is the target
    range (enclosing heading or body); NameSpan is the target selection
    range (the declared name); OriginSpan is the origin selection range
    (the use-site reference span). }
  TNavigateTarget = record
    DeclKey:    string;
    FileId:     TFileId;
    Span:       TByteSpan;
    NameSpan:   TByteSpan;
    OriginSpan: TByteSpan;
  end;

{ Maps an LSP method name to its navigate kind. Returns False for any
  other method. }
function NavigateMethodToKind(const AMethod: string; out AKind: TNavigateKind): Boolean;

{ Finds the narrowest semantic reference covering AOffset (0-based UTF-8
  byte offset) in AFileId's facts. Returns False when no reference covers
  the offset. }
function FindRefAtOffset(AFacts: TFileSemanticFacts; AOffset: Int; out ARef: TSemanticRef): Boolean;

{ Answers a navigate request against a pinned snapshot. Never returns a
  target without authored source: unknown or ambiguous bindings and
  artifact-only declarations yield an empty list. The caller owns the
  returned list. }
function NavigateInSnapshot(ASnap: TAnalysisSnapshot; AFileId: TFileId; AOffset: Int;
  AKind: TNavigateKind; ACancel: TCancelToken = nil): TList<TNavigateTarget>;

type
  { Wire adapter: advertises the four navigate providers and answers
    them from the analysis host's pinned snapshot. }
  TNavigateHandler = class(ILspRequestHandler)
  private
    [Weak] FServer: TLspServer;
    [Weak] FHost: TAnalysisHost;
    { Finds the snapshot-side file ID for a document URI by matching the
      URI against analysed files. Returns 0 when the snapshot has no
      analysed file under that URI. }
    function ResolveSnapshotFile(ASnap: TAnalysisSnapshot; const AUri: string): TFileId;
    { Encodes targets as LocationLink objects when the client negotiated
      link support, else as plain Location objects. Targets whose file
      has no URI or line index in the snapshot are dropped. }
    function EncodeTargets(ASnap: TAnalysisSnapshot; AOriginIndex: TLineIndex;
      ATargets: TList<TNavigateTarget>): TJSONArray;
  public
    constructor Create(AServer: TLspServer; AHost: TAnalysisHost);
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
  end;

implementation

function NavigateMethodToKind(const AMethod: string; out AKind: TNavigateKind): Boolean;
begin
  if AMethod = 'textDocument/declaration' then
  begin
    AKind := navDeclaration;
    Exit(True);
  end;
  if AMethod = 'textDocument/definition' then
  begin
    AKind := navDefinition;
    Exit(True);
  end;
  if AMethod = 'textDocument/typeDefinition' then
  begin
    AKind := navTypeDefinition;
    Exit(True);
  end;
  if AMethod = 'textDocument/implementation' then
  begin
    AKind := navImplementation;
    Exit(True);
  end;
  Result := False;
end;

function FindRefAtOffset(AFacts: TFileSemanticFacts; AOffset: Int; out ARef: TSemanticRef): Boolean;
var
  I: Int;
  Cand: TSemanticRef;
  BestWidth: Int;
  Width: Int;
begin
  Result := False;
  if AFacts = nil then
    Exit;
  BestWidth := -1;
  for I := 0 to AFacts.Refs.Count - 1 do
  begin
    Cand := AFacts.Refs[I];
    if (AOffset >= Cand.Span.StartOffset) and (AOffset < Cand.Span.EndOffset) then
    begin
      Width := Cand.Span.EndOffset - Cand.Span.StartOffset;
      if (not Result) or (Width < BestWidth) then
      begin
        ARef := Cand;
        BestWidth := Width;
        Result := True;
      end;
    end;
  end;
end;

{ A span carries a usable navigation location when it is valid and
  non-empty. The real frontend publishes only NameSpan for routines
  (routine extents stay zero so locals are not hidden), so either span
  qualifies a target. }
function HasUsableSpan(const ASpan: TByteSpan): Boolean;
begin
  Result := ByteSpanValid(ASpan) and (ASpan.EndOffset > ASpan.StartOffset);
end;

{ A declaration is a real navigation target only when it has authored
  source: a valid file, a usable span and no artifact-only flag. }
function IsAuthoredTarget(const ADecl: TSemanticDecl): Boolean;
begin
  Result := (ADecl.FileId > 0) and (not ADecl.IsFromArtifactOnly) and
    (HasUsableSpan(ADecl.Span) or HasUsableSpan(ADecl.NameSpan));
end;

function MakeTarget(const ADecl: TSemanticDecl; const AOriginSpan: TByteSpan): TNavigateTarget;
begin
  Result.DeclKey := ADecl.DeclKey;
  Result.FileId := ADecl.FileId;
  if HasUsableSpan(ADecl.Span) then
    Result.Span := ADecl.Span
  else
    Result.Span := ADecl.NameSpan;
  if HasUsableSpan(ADecl.NameSpan) then
    Result.NameSpan := ADecl.NameSpan
  else
    Result.NameSpan := ADecl.Span;
  Result.OriginSpan := AOriginSpan;
end;

{ Follows the interface/implementation link of ADecl. With
  APreferInterface, resolves to the heading (IntfDeclKey); otherwise to
  the body (ImplDeclKey). Falls back to ADecl itself when the link is
  absent or dangling. Returns False when nothing authored is found. }
function ResolveLinkedDecl(ASnap: TAnalysisSnapshot; const ADecl: TSemanticDecl;
  APreferInterface: Boolean; out ATarget: TSemanticDecl): Boolean;
var
  Key: string;
begin
  Result := False;
  Key := ADecl.DeclKey;
  if APreferInterface then
  begin
    if ADecl.IntfDeclKey <> '' then
      Key := ADecl.IntfDeclKey;
  end
  else
  begin
    if ADecl.ImplDeclKey <> '' then
      Key := ADecl.ImplDeclKey;
  end;
  if (Key <> ADecl.DeclKey) and ASnap.FindDeclByKey(Key, ATarget) then
  begin
    if IsAuthoredTarget(ATarget) then
      Exit(True);
  end;
  ATarget := ADecl;
  Result := IsAuthoredTarget(ATarget);
end;

{ Splits a possibly qualified type name ('Unit.TShape' or 'TShape') into
  its unit prefix and base name. }
procedure SplitTypeName(const ATypeName: string; out AUnitName, ABaseName: string);
var
  I, LastDot: Int;
begin
  LastDot := -1;
  for I := 0 to Length(ATypeName) - 1 do
  begin
    if Copy(ATypeName, I, 1) = '.' then
      LastDot := I;
  end;
  if LastDot < 0 then
  begin
    AUnitName := '';
    ABaseName := ATypeName;
  end
  else
  begin
    AUnitName := Copy(ATypeName, 0, LastDot);
    ABaseName := Copy(ATypeName, LastDot + 1, Length(ATypeName) - LastDot - 1);
  end;
end;

function IsTypeKind(AKind: TSemanticDeclKind): Boolean;
begin
  Result := (AKind = sdkType) or (AKind = sdkClass) or (AKind = sdkRecord) or
    (AKind = sdkInterface) or (AKind = sdkEnum);
end;

{ Resolves the declared type of a use: the target declaration's TypeName
  first, then the reference's expression type. Generic instantiations
  fall back to their generic origin. }
procedure CollectTypeTargets(ASnap: TAnalysisSnapshot; const ADecl: TSemanticDecl;
  const ARef: TSemanticRef; const AOriginSpan: TByteSpan; AOut: TList<TNavigateTarget>;
  ACancel: TCancelToken);
var
  TypeName, WantedUnit, BaseName: string;
  Cands: TList<TSemanticDecl>;
  I, J: Int;
  Cand: TSemanticDecl;
  Seen: Boolean;
  OriginDecl: TSemanticDecl;
begin
  TypeName := ADecl.TypeName;
  if TypeName = '' then
    TypeName := ARef.ExprTypeName;
  if TypeName = '' then
  begin
    if (ADecl.GenericOriginKey <> '') and ASnap.FindDeclByKey(ADecl.GenericOriginKey, OriginDecl) then
    begin
      if IsAuthoredTarget(OriginDecl) then
        AOut.Add(MakeTarget(OriginDecl, AOriginSpan));
    end;
    Exit;
  end;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  SplitTypeName(TypeName, WantedUnit, BaseName);
  Cands := ASnap.FindAllDeclsByName(BaseName);
  try
    for I := 0 to Cands.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Exit;
      Cand := Cands[I];
      if not IsTypeKind(Cand.Kind) then
        Continue;
      if (WantedUnit <> '') and (not SameText(Cand.UnitName, WantedUnit)) then
        Continue;
      if not IsAuthoredTarget(Cand) then
        Continue;
      Seen := False;
      for J := 0 to AOut.Count - 1 do
      begin
        if AOut[J].DeclKey = Cand.DeclKey then
        begin
          Seen := True;
          Break;
        end;
      end;
      if not Seen then
        AOut.Add(MakeTarget(Cand, AOriginSpan));
    end;
  finally
    Cands.Free();
  end;
end;

{ Collects implementing and overriding members for an interface-side
  declaration: every declaration linked back to the interface key, the
  linked primary body, and override members that share the member name
  under a different owner. }
procedure CollectImplementationTargets(ASnap: TAnalysisSnapshot; const ADecl: TSemanticDecl;
  const AOriginSpan: TByteSpan; AOut: TList<TNavigateTarget>; ACancel: TCancelToken);
var
  Base: TSemanticDecl;
  DirectBody: string;
  SemList: TList<TFileSemanticFacts>;
  I, J, K: Int;
  Cand: TSemanticDecl;
  Seen: Boolean;
begin
  Base := ADecl;
  if (ADecl.IntfDeclKey <> '') and ASnap.FindDeclByKey(ADecl.IntfDeclKey, Base) then
  begin
    { Base is now the interface declaration. }
  end
  else
    Base := ADecl;
  DirectBody := Base.ImplDeclKey;
  SemList := ASnap.GetAllSemantics();
  try
    for I := 0 to SemList.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Exit;
      if SemList[I] = nil then
        Continue;
      for J := 0 to SemList[I].Decls.Count - 1 do
      begin
        Cand := SemList[I].Decls[J];
        if (Cand.IntfDeclKey <> '') and (Cand.IntfDeclKey = Base.DeclKey) then
        begin
          { Linked back to the interface (a body or a sibling heading). }
        end
        else if (DirectBody <> '') and (Cand.DeclKey = DirectBody) then
        begin
          { The linked primary body. }
        end
        else if Cand.IsOverride and SameText(Cand.Name, Base.Name) and
          (Cand.DeclKey <> Base.DeclKey) and (not SameText(Cand.OwnerName, Base.OwnerName)) then
        begin
          { An overriding member under a different owner. }
        end
        else
          Continue;
        if not IsAuthoredTarget(Cand) then
          Continue;
        Seen := False;
        for K := 0 to AOut.Count - 1 do
        begin
          if AOut[K].DeclKey = Cand.DeclKey then
          begin
            Seen := True;
            Break;
          end;
        end;
        if not Seen then
          AOut.Add(MakeTarget(Cand, AOriginSpan));
      end;
    end;
  finally
    SemList.Free();
  end;
end;

function NavigateInSnapshot(ASnap: TAnalysisSnapshot; AFileId: TFileId; AOffset: Int;
  AKind: TNavigateKind; ACancel: TCancelToken = nil): TList<TNavigateTarget>;
var
  Sem: TFileSemanticFacts;
  Ref: TSemanticRef;
  DeclKey: string;
  Decl, Linked: TSemanticDecl;
begin
  Result := TList<TNavigateTarget>.Create();
  if ASnap = nil then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  Sem := ASnap.GetSemantics(AFileId, ACancel);
  if Sem = nil then
    Exit;
  if not FindRefAtOffset(Sem, AOffset, Ref) then
    Exit;
  { Unresolved and ambiguous uses have no single binding: report no
    invented location. A chosen-overload key refines the target when the
    frontend publishes one. }
  if (Ref.Kind = srkUnresolved) or (Ref.Kind = srkAmbiguous) then
    Exit;
  DeclKey := Ref.TargetDeclKey;
  if Ref.ChosenOverloadKey <> '' then
    DeclKey := Ref.ChosenOverloadKey;
  if DeclKey = '' then
    Exit;
  if not ASnap.FindDeclByKey(DeclKey, Decl) then
    Exit;
  case AKind of
    navDeclaration:
      begin
        if ResolveLinkedDecl(ASnap, Decl, True, Linked) then
          Result.Add(MakeTarget(Linked, Ref.Span));
      end;
    navDefinition:
      begin
        if ResolveLinkedDecl(ASnap, Decl, False, Linked) then
          Result.Add(MakeTarget(Linked, Ref.Span));
      end;
    navTypeDefinition:
      CollectTypeTargets(ASnap, Decl, Ref, Ref.Span, Result, ACancel);
    navImplementation:
      CollectImplementationTargets(ASnap, Decl, Ref.Span, Result, ACancel);
  end;
end;

{ TNavigateHandler }

constructor TNavigateHandler.Create(AServer: TLspServer; AHost: TAnalysisHost);
begin
  inherited Create();
  FServer := AServer;
  FHost := AHost;
end;

procedure TNavigateHandler.PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
begin
  { The query needs nothing but snapshot facts, so the providers are
    unconditional on the server side; the client drives LocationLink vs
    Location through its own linkSupport flags. }
  ACapsObj.Add('declarationProvider', True);
  ACapsObj.Add('definitionProvider', True);
  ACapsObj.Add('typeDefinitionProvider', True);
  ACapsObj.Add('implementationProvider', True);
end;

function TNavigateHandler.ResolveSnapshotFile(ASnap: TAnalysisSnapshot; const AUri: string): TFileId;
var
  SemList: TList<TFileSemanticFacts>;
  I: Int;
begin
  Result := 0;
  if (ASnap = nil) or (AUri = '') then
    Exit;
  SemList := ASnap.GetAllSemantics();
  try
    for I := 0 to SemList.Count - 1 do
    begin
      if (SemList[I] <> nil) and (ASnap.GetFileUri(SemList[I].FileId) = AUri) then
        Exit(SemList[I].FileId);
    end;
  finally
    SemList.Free();
  end;
end;

function EncodeNavigateRange(AIndex: TLineIndex; const ASpan: TByteSpan; AEnc: TPositionEncoding): TJSONObject;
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

function TNavigateHandler.EncodeTargets(ASnap: TAnalysisSnapshot; AOriginIndex: TLineIndex;
  ATargets: TList<TNavigateTarget>): TJSONArray;
var
  I: Int;
  TargetUri: string;
  TargetIndex: TLineIndex;
  ItemObj: TJSONObject;
  UseLink: Boolean;
  Enc: TPositionEncoding;
begin
  Result := TJSONArray.Create();
  if FServer <> nil then
    Enc := FServer.ClientCaps.PositionEncoding
  else
    Enc := peUtf16;
  if FServer <> nil then
    UseLink := FServer.ClientCaps.SupportsLocationLink
  else
    UseLink := False;
  for I := 0 to ATargets.Count - 1 do
  begin
    TargetUri := ASnap.GetFileUri(ATargets[I].FileId);
    if TargetUri = '' then
      Continue;
    TargetIndex := ASnap.GetLineIndex(ATargets[I].FileId);
    if TargetIndex = nil then
      Continue;
    ItemObj := TJSONObject.Create();
    if UseLink then
    begin
      ItemObj.Add('originSelectionRange',
        EncodeNavigateRange(AOriginIndex, ATargets[I].OriginSpan, Enc));
      ItemObj.Add('targetUri', TargetUri);
      ItemObj.Add('targetRange',
        EncodeNavigateRange(TargetIndex, ATargets[I].Span, Enc));
      ItemObj.Add('targetSelectionRange',
        EncodeNavigateRange(TargetIndex, ATargets[I].NameSpan, Enc));
    end
    else
    begin
      ItemObj.Add('uri', TargetUri);
      ItemObj.Add('range',
        EncodeNavigateRange(TargetIndex, ATargets[I].Span, Enc));
    end;
    Result.Add(ItemObj);
  end;
end;

function TNavigateHandler.HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
var
  Kind: TNavigateKind;
  TextDoc, UriNode, PosNode, LineNode, CharNode: TJSONData;
  Uri: string;
  Pos: TLspPosition;
  FileId, HostFile: TFileId;
  Doc: TDocumentRecord;
  Offset: Int;
  Snap: TAnalysisSnapshot;
  Targets: TList<TNavigateTarget>;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  Result := False;
  if not NavigateMethodToKind(AMethod, Kind) then
    Exit;
  { A missing server or analysis host cannot answer: return an empty
    result rather than an error, like the syntax-only providers. }
  if (FServer = nil) or (FHost = nil) then
  begin
    AResult := TJSONArray.Create();
    AErrCode := 0;
    AErrMsg := '';
    Exit(True);
  end;
  Uri := '';
  Pos.Line := -1;
  Pos.Character := -1;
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
      CharNode := PosNode.FindPath('character');
      if (LineNode <> nil) and (LineNode.JSONType = jtNumber) then
        Pos.Line := Int(LineNode.AsInt64);
      if (CharNode <> nil) and (CharNode.JSONType = jtNumber) then
        Pos.Character := Int(CharNode.AsInt64);
    end;
  end;
  if (Uri = '') or (Pos.Line < 0) or (Pos.Character < 0) then
  begin
    AErrCode := LSP_ERR_INVALID_PARAMS;
    AErrMsg := 'navigate requires textDocument.uri and position';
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
  if not Doc.LineIndex.PositionToOffset(Pos, FServer.ClientCaps.PositionEncoding, Offset) then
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
    Targets := NavigateInSnapshot(Snap, HostFile, Offset, Kind, ACancel);
    try
      AResult := EncodeTargets(Snap, Doc.LineIndex, Targets);
    finally
      Targets.Free();
    end;
  finally
    Snap.Free();
  end;
  AErrCode := 0;
  AErrMsg := '';
  Result := True;
end;

procedure TNavigateHandler.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
begin
  { Navigation answers read a freshly pinned snapshot per request, so
    overlay edits need no eager cached work here. }
end;

procedure TNavigateHandler.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
end;

procedure TNavigateHandler.OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
begin
end;

end.
