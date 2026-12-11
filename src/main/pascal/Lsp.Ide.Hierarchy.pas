{
  blaise-lsp - Hierarchy provider (card F6).

  Answers textDocument/prepareCallHierarchy, callHierarchy/incomingCalls,
  callHierarchy/outgoingCalls, textDocument/prepareTypeHierarchy,
  typeHierarchy/supertypes and typeHierarchy/subtypes from a pinned
  analysis snapshot. The query core touches only immutable fact tables:
  declaration identity resolves through a bound reference span (honouring
  the chosen overload) or a declaration name span, call direction follows
  the published call edges grouped by the other endpoint, virtual call
  sites additionally list overriding members as possible targets, and
  ancestor direction follows the published type relations. Unresolved and
  ambiguous uses yield no item rather than an invented one, and a
  follow-up carrying a stale item identity answers with an empty array.

  The wire adapter (THierarchyHandler) owns the only JSON knowledge:
  capability advertisement, position/offset conversion with the negotiated
  encoding, and the item data round-trip that lets a follow-up recheck an
  item's identity and context against the current snapshot.
}
unit Lsp.Ide.Hierarchy;

interface

uses
  SysUtils, Classes, Generics.Collections,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Text, Lsp.Server, Lsp.Facts, Lsp.Analysis;

type
  { One hierarchy item in snapshot coordinates. Span is the enclosing
    heading range; NameSpan is the declared name. Data (declKey + fileId)
    is carried on the wire so a follow-up can recheck identity. }
  THierarchyItem = record
    DeclKey:  string;
    FileId:   TFileId;
    Name:     string;
    Detail:   string;
    Kind:     TSemanticDeclKind;
    Span:     TByteSpan;
    NameSpan: TByteSpan;
  end;

  { One directed hierarchy link: Other is the caller (incoming), the
    callee (outgoing), the supertype or the subtype; Ranges holds the
    call-site spans in RangesFile (the caller's document). }
  THierarchyLink = class
  public
    Other:      THierarchyItem;
    RangesFile: TFileId;
    Ranges:     TList<TByteSpan>;
    constructor Create;
    destructor Destroy; override;
  end;

{ Resolves the byte offset in AFileId to its bound declaration. A bound
  reference span wins (refined by the chosen overload when the frontend
  publishes one); otherwise a declaration name span at the offset is
  used. Returns False for unbound references and offsets outside every
  known span. }
function ResolveHierarchyDecl(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; out ADecl: TSemanticDecl): Boolean;

{ Builds the wire-neutral item for a resolved declaration. Detail carries
  the authored signature, falling back to a kind label. }
function HierarchyItemOf(const ADecl: TSemanticDecl): THierarchyItem;

{ Prepare queries against a pinned snapshot. Call prepare returns the
  single bound declaration (any authored kind); type prepare returns it
  only for type declarations, else an empty list. Callers own the
  returned lists. }
function PrepareCallHierarchy(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; ACancel: TCancelToken = nil): TList<THierarchyItem>;
function PrepareTypeHierarchy(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; ACancel: TCancelToken = nil): TList<THierarchyItem>;

{ Rechecks a wire item's identity and context: the declaration key must
  still resolve to a declaration owned by the same file. A rename (or
  any edit that drops the key) fails the check; a comment-only edit
  passes it with refreshed spans. }
function RecheckHierarchyItem(ASnapshot: TAnalysisSnapshot;
  const ADeclKey: string; AFileId: TFileId;
  out AItem: THierarchyItem): Boolean;

{ Directional queries by declaration key. Incoming groups call edges by
  caller, outgoing by callee; a virtual call site additionally links
  overriding members (same name, different owner) as possible targets.
  Supertypes walk toward ancestors, subtypes toward descendants. Callers
  own the returned lists. }
function FindIncomingHierarchy(ASnapshot: TAnalysisSnapshot;
  const ADeclKey: string; ACancel: TCancelToken = nil): TList<THierarchyLink>;
function FindOutgoingHierarchy(ASnapshot: TAnalysisSnapshot;
  const ADeclKey: string; ACancel: TCancelToken = nil): TList<THierarchyLink>;
function FindSupertypeItems(ASnapshot: TAnalysisSnapshot;
  const ATypeKey: string; ACancel: TCancelToken = nil): TList<THierarchyItem>;
function FindSubtypeItems(ASnapshot: TAnalysisSnapshot;
  const ATypeKey: string; ACancel: TCancelToken = nil): TList<THierarchyItem>;

type
  { Wire adapter: advertises callHierarchyProvider and
    typeHierarchyProvider and answers all six hierarchy methods from the
    pinned snapshot. The snapshot is assigned by the owner (tests or the
    coordinator wiring); a nil snapshot answers empty arrays so a request
    never blocks on analysis. Only the negotiated position encoding
    varies per client. }
  THierarchyHandler = class(ILspRequestHandler)
  private
    [Weak] FServer: TLspServer;
    [Weak] FSnapshot: TAnalysisSnapshot;
    function SnapshotFileIdForUri(const AUri: string): TFileId;
    function ParseTextPosition(AParams: TJSONData; out AUri: string;
      out ALine, AChar: Int): Boolean;
    function ParseItemIdentity(AParams: TJSONData; out ADeclKey: string;
      out AFileId: TFileId): Boolean;
    function EncodeItem(ASnap: TAnalysisSnapshot; const AItem: THierarchyItem;
      AEnc: TPositionEncoding): TJSONObject;
    function EncodeRanges(ASnap: TAnalysisSnapshot; AFileId: TFileId;
      ARanges: TList<TByteSpan>; AEnc: TPositionEncoding): TJSONArray;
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

function SpanContains(const ASpan: TByteSpan; AOffset: Int): Boolean;
begin
  Result := (AOffset >= ASpan.StartOffset) and (AOffset < ASpan.EndOffset);
end;

function IsBoundHierRef(const ARef: TSemanticRef): Boolean;
begin
  Result := (ARef.TargetDeclKey <> '') and
    (ARef.Kind <> srkUnresolved) and (ARef.Kind <> srkAmbiguous);
end;

function ResolveHierarchyDecl(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; out ADecl: TSemanticDecl): Boolean;
var
  Sem: TFileSemanticFacts;
  I: Int;
  Ref: TSemanticRef;
  Key: string;
begin
  Result := False;
  if ASnapshot = nil then
    Exit;
  Sem := ASnapshot.GetSemantics(AFileId);
  if Sem = nil then
    Exit;
  { Bound reference spans win so a use resolves through overload choice
    to the exact declaration it was bound to. }
  for I := 0 to Sem.Refs.Count - 1 do
  begin
    Ref := Sem.Refs[I];
    if IsBoundHierRef(Ref) and (Ref.FileId = AFileId) and SpanContains(Ref.Span, AOffset) then
    begin
      Key := Ref.TargetDeclKey;
      if Ref.ChosenOverloadKey <> '' then
        Key := Ref.ChosenOverloadKey;
      if ASnapshot.FindDeclByKey(Key, ADecl) then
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

function HierKindLabel(AKind: TSemanticDeclKind): string;
begin
  if AKind = sdkProcedure then
    Result := 'procedure'
  else if AKind = sdkFunction then
    Result := 'function'
  else if AKind = sdkMethod then
    Result := 'method'
  else if AKind = sdkConstructor then
    Result := 'constructor'
  else if AKind = sdkDestructor then
    Result := 'destructor'
  else if AKind = sdkOperator then
    Result := 'operator'
  else if AKind = sdkProperty then
    Result := 'property'
  else if AKind = sdkClass then
    Result := 'class'
  else if AKind = sdkRecord then
    Result := 'record'
  else if AKind = sdkInterface then
    Result := 'interface'
  else if AKind = sdkEnum then
    Result := 'enum'
  else if AKind = sdkUnit then
    Result := 'unit'
  else if AKind = sdkProgram then
    Result := 'program'
  else
    Result := 'declaration';
end;

function HierarchyItemOf(const ADecl: TSemanticDecl): THierarchyItem;
begin
  Result.DeclKey := ADecl.DeclKey;
  Result.FileId := ADecl.FileId;
  Result.Name := ADecl.Name;
  if ADecl.Signature <> '' then
    Result.Detail := ADecl.Signature
  else
    Result.Detail := HierKindLabel(ADecl.Kind);
  Result.Kind := ADecl.Kind;
  Result.NameSpan := ADecl.NameSpan;
  { Routine extents need compiler tooling spans; until they land, the
    authored name span stands in for the range so hierarchy items stay
    locatable. Same fallback as cross-file definition. }
  if ByteSpanValid(ADecl.Span) and (ADecl.Span.EndOffset > ADecl.Span.StartOffset) then
    Result.Span := ADecl.Span
  else
    Result.Span := ADecl.NameSpan;
end;

function SpanUsable(const ASpan: TByteSpan): Boolean;
begin
  Result := ByteSpanValid(ASpan) and (ASpan.EndOffset > ASpan.StartOffset);
end;

function IsAuthoredHierDecl(const ADecl: TSemanticDecl): Boolean;
begin
  Result := (ADecl.FileId > 0) and
    (SpanUsable(ADecl.Span) or SpanUsable(ADecl.NameSpan));
end;

function IsTypeHierKind(AKind: TSemanticDeclKind): Boolean;
begin
  Result := (AKind = sdkType) or (AKind = sdkClass) or (AKind = sdkRecord) or
    (AKind = sdkInterface) or (AKind = sdkEnum);
end;

function PrepareCallHierarchy(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; ACancel: TCancelToken = nil): TList<THierarchyItem>;
var
  Decl: TSemanticDecl;
begin
  Result := TList<THierarchyItem>.Create();
  if ASnapshot = nil then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  if not ResolveHierarchyDecl(ASnapshot, AFileId, AOffset, Decl) then
    Exit;
  if not IsAuthoredHierDecl(Decl) then
    Exit;
  Result.Add(HierarchyItemOf(Decl));
end;

function PrepareTypeHierarchy(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; ACancel: TCancelToken = nil): TList<THierarchyItem>;
var
  Decl: TSemanticDecl;
begin
  Result := TList<THierarchyItem>.Create();
  if ASnapshot = nil then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  if not ResolveHierarchyDecl(ASnapshot, AFileId, AOffset, Decl) then
    Exit;
  if not IsTypeHierKind(Decl.Kind) then
    Exit;
  if not IsAuthoredHierDecl(Decl) then
    Exit;
  Result.Add(HierarchyItemOf(Decl));
end;

function RecheckHierarchyItem(ASnapshot: TAnalysisSnapshot;
  const ADeclKey: string; AFileId: TFileId;
  out AItem: THierarchyItem): Boolean;
var
  Decl: TSemanticDecl;
begin
  Result := False;
  if (ASnapshot = nil) or (ADeclKey = '') then
    Exit;
  if not ASnapshot.FindDeclByKey(ADeclKey, Decl) then
    Exit;
  { Identity is the declaration key; context is the owning file. A
    rename drops the key and fails the check even when a same-spelled
    declaration appears elsewhere. }
  if Decl.FileId <> AFileId then
    Exit;
  if not IsAuthoredHierDecl(Decl) then
    Exit;
  AItem := HierarchyItemOf(Decl);
  Result := True;
end;

{ THierarchyLink }

constructor THierarchyLink.Create;
begin
  inherited Create();
  RangesFile := 0;
  Ranges := TList<TByteSpan>.Create();
end;

destructor THierarchyLink.Destroy;
begin
  Ranges.Free();
  inherited Destroy();
end;

function FindLinkByKey(AList: TList<THierarchyLink>; const ADeclKey: string): THierarchyLink;
var
  I: Int;
begin
  Result := nil;
  for I := 0 to AList.Count - 1 do
  begin
    if AList[I].Other.DeclKey = ADeclKey then
      Exit(AList[I]);
  end;
end;

procedure AddLinkRange(ALink: THierarchyLink; const ASpan: TByteSpan);
var
  I: Int;
begin
  for I := 0 to ALink.Ranges.Count - 1 do
  begin
    if (ALink.Ranges[I].StartOffset = ASpan.StartOffset) and
      (ALink.Ranges[I].EndOffset = ASpan.EndOffset) then
      Exit;
  end;
  ALink.Ranges.Add(ASpan);
end;

procedure SortHierarchyLinks(AList: TList<THierarchyLink>);
var
  I, J: Int;
  Cur: THierarchyLink;
  Swap: Boolean;
  AFirst, BFirst: Int;
begin
  for I := 1 to AList.Count - 1 do
  begin
    Cur := AList[I];
    J := I - 1;
    while J >= 0 do
    begin
      Swap := False;
      if AList[J].Other.DeclKey > Cur.Other.DeclKey then
        Swap := True
      else if (AList[J].Other.DeclKey = Cur.Other.DeclKey) and
        (AList[J].Ranges.Count > 0) and (Cur.Ranges.Count > 0) then
      begin
        AFirst := AList[J].Ranges[0].StartOffset;
        BFirst := Cur.Ranges[0].StartOffset;
        if AFirst > BFirst then
          Swap := True;
      end;
      if not Swap then
        Break;
      AList[J + 1] := AList[J];
      J := J - 1;
    end;
    AList[J + 1] := Cur;
  end;
end;

procedure SortHierarchyItems(AList: TList<THierarchyItem>);
var
  I, J: Int;
  Cur: THierarchyItem;
begin
  for I := 1 to AList.Count - 1 do
  begin
    Cur := AList[I];
    J := I - 1;
    while (J >= 0) and (AList[J].DeclKey > Cur.DeclKey) do
    begin
      AList[J + 1] := AList[J];
      J := J - 1;
    end;
    AList[J + 1] := Cur;
  end;
end;

function FindIncomingHierarchy(ASnapshot: TAnalysisSnapshot;
  const ADeclKey: string; ACancel: TCancelToken = nil): TList<THierarchyLink>;
var
  Edges: TList<TSemanticCallEdge>;
  I: Int;
  Caller: TSemanticDecl;
  Link: THierarchyLink;
begin
  Result := TList<THierarchyLink>.Create();
  if (ASnapshot = nil) or (ADeclKey = '') then
    Exit;
  Edges := ASnapshot.FindIncomingCalls(ADeclKey);
  try
    for I := 0 to Edges.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Exit;
      { A caller without an authored declaration contributes no item. }
      if not ASnapshot.FindDeclByKey(Edges[I].CallerDeclKey, Caller) then
        Continue;
      if not IsAuthoredHierDecl(Caller) then
        Continue;
      Link := FindLinkByKey(Result, Caller.DeclKey);
      if Link = nil then
      begin
        Link := THierarchyLink.Create();
        Link.Other := HierarchyItemOf(Caller);
        Link.RangesFile := Edges[I].FileId;
        Result.Add(Link);
      end;
      AddLinkRange(Link, Edges[I].Span);
    end;
  finally
    Edges.Free();
  end;
  SortHierarchyLinks(Result);
end;

{ Collects overriding members that could receive a virtual call bound to
  the interface-side declaration ABase: same name, different owner, and
  an authored declaration. Mirrors the implementation-target collection
  used by navigation. }
procedure CollectVirtualTargets(ASnapshot: TAnalysisSnapshot;
  const ABase: TSemanticDecl; const ACallSpan: TByteSpan; ARangesFile: TFileId;
  ACancel: TCancelToken; AOut: TList<THierarchyLink>);
var
  SemList: TList<TFileSemanticFacts>;
  I, J: Int;
  Cand: TSemanticDecl;
  Link: THierarchyLink;
begin
  SemList := ASnapshot.GetAllSemantics();
  try
    for I := 0 to SemList.Count - 1 do
    begin
      if SemList[I] = nil then
        Continue;
      for J := 0 to SemList[I].Decls.Count - 1 do
      begin
        if (ACancel <> nil) and ACancel.IsCancelled() then
          Exit;
        Cand := SemList[I].Decls[J];
        if not Cand.IsOverride then
          Continue;
        if not SameText(Cand.Name, ABase.Name) then
          Continue;
        if Cand.DeclKey = ABase.DeclKey then
          Continue;
        if SameText(Cand.OwnerName, ABase.OwnerName) then
          Continue;
        if not IsAuthoredHierDecl(Cand) then
          Continue;
        { The call site lives in the caller's file, not the target's. }
        Link := FindLinkByKey(AOut, Cand.DeclKey);
        if Link = nil then
        begin
          Link := THierarchyLink.Create();
          Link.Other := HierarchyItemOf(Cand);
          Link.RangesFile := ARangesFile;
          AOut.Add(Link);
        end;
        AddLinkRange(Link, ACallSpan);
      end;
    end;
  finally
    SemList.Free();
  end;
end;

function FindOutgoingHierarchy(ASnapshot: TAnalysisSnapshot;
  const ADeclKey: string; ACancel: TCancelToken = nil): TList<THierarchyLink>;
var
  Edges: TList<TSemanticCallEdge>;
  I: Int;
  Callee: TSemanticDecl;
  Link: THierarchyLink;
begin
  Result := TList<THierarchyLink>.Create();
  if (ASnapshot = nil) or (ADeclKey = '') then
    Exit;
  Edges := ASnapshot.FindOutgoingCalls(ADeclKey);
  try
    for I := 0 to Edges.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Exit;
      if not ASnapshot.FindDeclByKey(Edges[I].CalleeDeclKey, Callee) then
        Continue;
      if not IsAuthoredHierDecl(Callee) then
        Continue;
      Link := FindLinkByKey(Result, Callee.DeclKey);
      if Link = nil then
      begin
        Link := THierarchyLink.Create();
        Link.Other := HierarchyItemOf(Callee);
        Link.RangesFile := Edges[I].FileId;
        Result.Add(Link);
      end;
      AddLinkRange(Link, Edges[I].Span);
      { A virtual call site may dispatch to any override, so the static
        target is joined by its possible dynamic targets. }
      if Edges[I].IsVirtual then
        CollectVirtualTargets(ASnapshot, Callee, Edges[I].Span, Edges[I].FileId,
          ACancel, Result);
    end;
  finally
    Edges.Free();
  end;
  SortHierarchyLinks(Result);
end;

function FindSupertypeItems(ASnapshot: TAnalysisSnapshot;
  const ATypeKey: string; ACancel: TCancelToken = nil): TList<THierarchyItem>;
var
  Rels: TList<TSemanticTypeRel>;
  I: Int;
  Super: TSemanticDecl;
  Item: THierarchyItem;
  Seen: Boolean;
  K: Int;
begin
  Result := TList<THierarchyItem>.Create();
  if (ASnapshot = nil) or (ATypeKey = '') then
    Exit;
  Rels := ASnapshot.FindSupertypes(ATypeKey);
  try
    for I := 0 to Rels.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Exit;
      if not ASnapshot.FindDeclByKey(Rels[I].SuperTypeKey, Super) then
        Continue;
      Item := HierarchyItemOf(Super);
      Seen := False;
      for K := 0 to Result.Count - 1 do
      begin
        if Result[K].DeclKey = Item.DeclKey then
        begin
          Seen := True;
          Break;
        end;
      end;
      if not Seen then
        Result.Add(Item);
    end;
  finally
    Rels.Free();
  end;
  SortHierarchyItems(Result);
end;

function FindSubtypeItems(ASnapshot: TAnalysisSnapshot;
  const ATypeKey: string; ACancel: TCancelToken = nil): TList<THierarchyItem>;
var
  Rels: TList<TSemanticTypeRel>;
  I: Int;
  Sub: TSemanticDecl;
  Item: THierarchyItem;
  Seen: Boolean;
  K: Int;
begin
  Result := TList<THierarchyItem>.Create();
  if (ASnapshot = nil) or (ATypeKey = '') then
    Exit;
  Rels := ASnapshot.FindSubtypes(ATypeKey);
  try
    for I := 0 to Rels.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Exit;
      if not ASnapshot.FindDeclByKey(Rels[I].SubTypeKey, Sub) then
        Continue;
      Item := HierarchyItemOf(Sub);
      Seen := False;
      for K := 0 to Result.Count - 1 do
      begin
        if Result[K].DeclKey = Item.DeclKey then
        begin
          Seen := True;
          Break;
        end;
      end;
      if not Seen then
        Result.Add(Item);
    end;
  finally
    Rels.Free();
  end;
  SortHierarchyItems(Result);
end;

{ THierarchyHandler }

constructor THierarchyHandler.Create(AServer: TLspServer);
begin
  inherited Create();
  FServer := AServer;
  FSnapshot := nil;
end;

function THierarchyHandler.SnapshotFileIdForUri(const AUri: string): TFileId;
var
  Sems: TList<TFileSemanticFacts>;
  I: Int;
begin
  Result := 0;
  if FSnapshot = nil then
    Exit;
  { The handler bridges the server document store and the pinned analysis
    snapshot by URI so the two stores never need shared file IDs. }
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

procedure THierarchyHandler.PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
begin
  { The queries need nothing but snapshot facts, so both providers are
    unconditional on the server side; only the position encoding is
    negotiated per client. }
  ACapsObj.Add('callHierarchyProvider', True);
  ACapsObj.Add('typeHierarchyProvider', True);
end;

function EncodeHierRange(AIndex: TLineIndex; const ASpan: TByteSpan; AEnc: TPositionEncoding): TJSONObject;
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

{ Maps a semantic declaration kind onto an LSP SymbolKind number. }
function HierKindNumber(AKind: TSemanticDeclKind): Int;
begin
  if AKind = sdkClass then
    Result := 5
  else if AKind = sdkMethod then
    Result := 6
  else if AKind = sdkProperty then
    Result := 7
  else if (AKind = sdkField) then
    Result := 8
  else if AKind = sdkConstructor then
    Result := 9
  else if AKind = sdkEnum then
    Result := 10
  else if AKind = sdkInterface then
    Result := 11
  else if (AKind = sdkFunction) or (AKind = sdkProcedure) then
    Result := 12
  else if (AKind = sdkParam) or (AKind = sdkLocalVar) or
    (AKind = sdkGlobalVar) or (AKind = sdkThreadVar) then
    Result := 13
  else if AKind = sdkConst then
    Result := 14
  else if AKind = sdkUnit then
    Result := 2
  else if AKind = sdkProgram then
    Result := 2
  else if AKind = sdkEnumMember then
    Result := 22
  else if AKind = sdkRecord then
    Result := 23
  else if AKind = sdkOperator then
    Result := 25
  else if AKind = sdkDestructor then
    Result := 6
  else
    Result := 12;
end;

function THierarchyHandler.EncodeItem(ASnap: TAnalysisSnapshot; const AItem: THierarchyItem;
  AEnc: TPositionEncoding): TJSONObject;
var
  TargetUri: string;
  TargetIndex: TLineIndex;
  DataObj: TJSONObject;
begin
  Result := nil;
  TargetUri := ASnap.GetFileUri(AItem.FileId);
  if TargetUri = '' then
    Exit;
  TargetIndex := ASnap.GetLineIndex(AItem.FileId);
  if TargetIndex = nil then
    Exit;
  Result := TJSONObject.Create();
  Result.Add('name', AItem.Name);
  Result.Add('kind', Int64(HierKindNumber(AItem.Kind)));
  Result.Add('detail', AItem.Detail);
  Result.Add('uri', TargetUri);
  Result.Add('range', EncodeHierRange(TargetIndex, AItem.Span, AEnc));
  Result.Add('selectionRange', EncodeHierRange(TargetIndex, AItem.NameSpan, AEnc));
  DataObj := TJSONObject.Create();
  DataObj.Add('declKey', AItem.DeclKey);
  DataObj.Add('fileId', Int64(AItem.FileId));
  Result.Add('data', DataObj);
end;

function THierarchyHandler.EncodeRanges(ASnap: TAnalysisSnapshot; AFileId: TFileId;
  ARanges: TList<TByteSpan>; AEnc: TPositionEncoding): TJSONArray;
var
  Idx: TLineIndex;
  I: Int;
begin
  Result := TJSONArray.Create();
  Idx := nil;
  if ASnap <> nil then
    Idx := ASnap.GetLineIndex(AFileId);
  for I := 0 to ARanges.Count - 1 do
    Result.Add(EncodeHierRange(Idx, ARanges[I], AEnc));
end;

function THierarchyHandler.ParseTextPosition(AParams: TJSONData; out AUri: string;
  out ALine, AChar: Int): Boolean;
var
  TextDoc, PosNode, LineNode, CharNode: TJSONData;
begin
  Result := False;
  AUri := '';
  ALine := 0;
  AChar := 0;
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;
  TextDoc := AParams.FindPath('textDocument');
  if (TextDoc = nil) or (TextDoc.JSONType <> jtObject) then
    Exit;
  if (TextDoc.FindPath('uri') = nil) or (TextDoc.FindPath('uri').JSONType <> jtString) then
    Exit;
  AUri := TextDoc.FindPath('uri').AsString;
  PosNode := AParams.FindPath('position');
  if (PosNode = nil) or (PosNode.JSONType <> jtObject) then
    Exit;
  LineNode := PosNode.FindPath('line');
  CharNode := PosNode.FindPath('character');
  if (LineNode = nil) or (LineNode.JSONType <> jtNumber) then
    Exit;
  if (CharNode = nil) or (CharNode.JSONType <> jtNumber) then
    Exit;
  ALine := Int(LineNode.AsInt64);
  AChar := Int(CharNode.AsInt64);
  Result := AUri <> '';
end;

function THierarchyHandler.ParseItemIdentity(AParams: TJSONData; out ADeclKey: string;
  out AFileId: TFileId): Boolean;
var
  ItemNode, DataNode, KeyNode, IdNode: TJSONData;
begin
  Result := False;
  ADeclKey := '';
  AFileId := 0;
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;
  ItemNode := AParams.FindPath('item');
  if (ItemNode = nil) or (ItemNode.JSONType <> jtObject) then
    Exit;
  DataNode := ItemNode.FindPath('data');
  if (DataNode = nil) or (DataNode.JSONType <> jtObject) then
    Exit;
  KeyNode := DataNode.FindPath('declKey');
  IdNode := DataNode.FindPath('fileId');
  if (KeyNode = nil) or (KeyNode.JSONType <> jtString) then
    Exit;
  if (IdNode = nil) or (IdNode.JSONType <> jtNumber) then
    Exit;
  ADeclKey := KeyNode.AsString;
  AFileId := Int(IdNode.AsInt64);
  Result := ADeclKey <> '';
end;

function THierarchyHandler.HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
var
  IsPrepCall, IsIncoming, IsOutgoing: Boolean;
  IsPrepType, IsSupers, IsSubs: Boolean;
  Uri: string;
  LineNum, CharNum: Int;
  DeclKey: string;
  ItemFileId: TFileId;
  ServerFileId, SnapFileId: TFileId;
  Doc: TDocumentRecord;
  Enc: TPositionEncoding;
  LspPos: TLspPosition;
  Offset: Int;
  Items: TList<THierarchyItem>;
  Links: TList<THierarchyLink>;
  Arr: TJSONArray;
  I: Int;
  ItemObj, LinkObj: TJSONObject;
  CheckItem: THierarchyItem;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  Result := False;
  IsPrepCall := AMethod = 'textDocument/prepareCallHierarchy';
  IsIncoming := AMethod = 'callHierarchy/incomingCalls';
  IsOutgoing := AMethod = 'callHierarchy/outgoingCalls';
  IsPrepType := AMethod = 'textDocument/prepareTypeHierarchy';
  IsSupers := AMethod = 'typeHierarchy/supertypes';
  IsSubs := AMethod = 'typeHierarchy/subtypes';
  if not (IsPrepCall or IsIncoming or IsOutgoing or IsPrepType or IsSupers or IsSubs) then
    Exit;
  { Cancellation is reported by the dispatcher; without a server or a
    snapshot there are no facts to read, so answer with an empty array.
    A stale item identity likewise yields an empty array, never a
    resurrected location. }
  Arr := TJSONArray.Create();
  AResult := Arr;
  AErrCode := 0;
  AErrMsg := '';
  Result := True;
  if (FServer = nil) or (FSnapshot = nil) then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  Enc := FServer.ClientCaps.PositionEncoding;

  if IsPrepCall or IsPrepType then
  begin
    if not ParseTextPosition(AParams, Uri, LineNum, CharNum) then
      Exit;
    ServerFileId := FServer.Documents.FindByUri(Uri);
    if ServerFileId <= 0 then
      Exit;
    Doc := FServer.Documents.GetDocument(ServerFileId);
    if (Doc = nil) or (Doc.SyncBroken) then
      Exit;
    LspPos := MakeLspPosition(LineNum, CharNum);
    if not Doc.LineIndex.PositionToOffset(LspPos, Enc, Offset) then
      Exit;
    SnapFileId := SnapshotFileIdForUri(Uri);
    if SnapFileId <= 0 then
      Exit;
    if IsPrepCall then
      Items := PrepareCallHierarchy(FSnapshot, SnapFileId, Offset, ACancel)
    else
      Items := PrepareTypeHierarchy(FSnapshot, SnapFileId, Offset, ACancel);
    try
      for I := 0 to Items.Count - 1 do
      begin
        if (ACancel <> nil) and ACancel.IsCancelled() then
          Break;
        ItemObj := EncodeItem(FSnapshot, Items[I], Enc);
        if ItemObj <> nil then
          Arr.Add(ItemObj);
      end;
    finally
      Items.Free();
    end;
    Exit;
  end;

  { Follow-up calls carry the prepared item; its data rechecks identity
    and context against the current snapshot. }
  if not ParseItemIdentity(AParams, DeclKey, ItemFileId) then
    Exit;
  if not RecheckHierarchyItem(FSnapshot, DeclKey, ItemFileId, CheckItem) then
    Exit;
  if IsIncoming then
    Links := FindIncomingHierarchy(FSnapshot, DeclKey, ACancel)
  else if IsOutgoing then
    Links := FindOutgoingHierarchy(FSnapshot, DeclKey, ACancel)
  else
    Links := nil;
  if Links <> nil then
  begin
    try
      for I := 0 to Links.Count - 1 do
      begin
        if (ACancel <> nil) and ACancel.IsCancelled() then
          Break;
        ItemObj := EncodeItem(FSnapshot, Links[I].Other, Enc);
        if ItemObj = nil then
          Continue;
        LinkObj := TJSONObject.Create();
        if IsIncoming then
        begin
          LinkObj.Add('from', ItemObj);
          LinkObj.Add('fromRanges', EncodeRanges(FSnapshot, Links[I].RangesFile, Links[I].Ranges, Enc));
        end
        else
        begin
          LinkObj.Add('to', ItemObj);
          LinkObj.Add('toRanges', EncodeRanges(FSnapshot, Links[I].RangesFile, Links[I].Ranges, Enc));
        end;
        Arr.Add(LinkObj);
      end;
    finally
      for I := 0 to Links.Count - 1 do
        Links[I].Free();
      Links.Free();
    end;
    Exit;
  end;

  if IsSupers then
    Items := FindSupertypeItems(FSnapshot, DeclKey, ACancel)
  else
    Items := FindSubtypeItems(FSnapshot, DeclKey, ACancel);
  try
    for I := 0 to Items.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Break;
      ItemObj := EncodeItem(FSnapshot, Items[I], Enc);
      if ItemObj <> nil then
        Arr.Add(ItemObj);
    end;
  finally
    Items.Free();
  end;
end;

procedure THierarchyHandler.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
begin
  { Hierarchy answers are computed on demand from the pinned snapshot; no
    cached per-file state is retained here, so overlay edits need no eager
    work. A fresh snapshot from the host picks up the new facts, and item
    data rechecks identity against it. }
end;

procedure THierarchyHandler.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
end;

procedure THierarchyHandler.OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
begin
end;

end.
