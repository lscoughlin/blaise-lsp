{
  blaise-lsp - Incremental analysis host, revision snapshots, unit graph, and frontend orchestration.
}
unit Lsp.Analysis;

interface

uses
  SysUtils, Classes, Generics.Collections, StrUtils,
  Lsp.Types, Lsp.Text, Lsp.Project, Lsp.Facts;

type
  { Frontend analysis contract implemented by Lsp.Frontend or mocks. }
  IAnalysisFrontend = interface
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
  end;

  { Unit Dependency Graph tracking interface vs implementation uses edges separately. }
  TUnitGraph = class
  private
    FUnitToFileId: TDictionary<string, TFileId>;
    FInterfaceUses: TDictionary<string, TStringList>;
    FImplementationUses: TDictionary<string, TStringList>;
    FUnitEdges: TDictionary<string, TList<TUsesEdge>>;
    procedure FreeOwnedEdgeLists;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Clear;
    procedure AddUnitEdges(const AUnitName: string; AFileId: TFileId; AEdges: TList<TUsesEdge>);
    function DetectInterfaceCycle(const AStartUnit: string; out ACyclePath: string): Boolean;
    function GetDirectDependents(const AUnitName: string): TStringList;
    function GetTransitiveDependents(const AUnitName: string): TStringList;
    { File id that last provided AUnitName (keys are upper-cased), or 0. }
    function FindFileId(const AUnitName: string): TFileId;
    function ResolveUnitFile(const AUnitName: string; AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>; out ASourcePath, AObjectPath: string): Boolean;
  end;

  { Semantic cache entry holding revision, fingerprint, and facts }
  TSemanticCacheEntry = class
  public
    TextRevision: Int64;
    DepsHash: string;
    InterfaceFingerprint: string;
    Facts: TFileSemanticFacts;
    constructor Create(ARev: Int64; const ADepsHash, AFingerprint: string; AFacts: TFileSemanticFacts);
    destructor Destroy; override;
  end;

  { Immutable revision snapshot of workspace analysis state. }
  TAnalysisSnapshot = class
  private
    FRevision: Int64;
    FProjectGraph: TProjectGraph;
    FStore: TDocumentStore;
    FUnitGraph: TUnitGraph;
    FSemanticsMap: TDictionary<string, TFileSemanticFacts>;
    FSyntaxMap: TDictionary<TFileId, TFileSyntaxFacts>;
    function EachFactsKeys: TList<string>;
  public
    constructor Create(ARevision: Int64; AProjectGraph: TProjectGraph; AStore: TDocumentStore;
      AUnitGraph: TUnitGraph; ASyntaxMap: TDictionary<TFileId, TFileSyntaxFacts>;
      ASemanticsMap: TDictionary<string, TFileSemanticFacts>);
    destructor Destroy; override;

    property Revision: Int64 read FRevision;
    property ProjectGraph: TProjectGraph read FProjectGraph;

    function GetFileText(AFileId: TFileId; out AText: string): Boolean;
    function GetLineIndex(AFileId: TFileId): TLineIndex;
    function GetFileUri(AFileId: TFileId): string;
    function GetFilePath(AFileId: TFileId): string;
    function GetFileVersion(AFileId: TFileId): Int64;
    function IsFileOpen(AFileId: TFileId): Boolean;
    function IsSyncBroken(AFileId: TFileId): Boolean;
    function GetContextForFile(AFileId: TFileId; out AAmbiguous: Boolean): TCompilationContext;
    function GetSyntax(AFileId: TFileId; ACancel: TCancelToken = nil): TFileSyntaxFacts;
    function GetSemantics(AFileId: TFileId; ACancel: TCancelToken = nil): TFileSemanticFacts;
    function GetAllFileIds(): TList<TFileId>;
    function GetAllSemantics(): TList<TFileSemanticFacts>;
    function GetDiagnosticsResultId(AFileId: TFileId): string;

    function FindDeclByKey(const ADeclKey: string; out ADecl: TSemanticDecl): Boolean;
    function FindAllRefsToDecl(const ADeclKey: string): TList<TSemanticRef>;
    function FindAllDeclsByName(const AQuery: string): TList<TSemanticDecl>;
    function FindIncomingCalls(const ACalleeKey: string): TList<TSemanticCallEdge>;
    function FindOutgoingCalls(const ACallerKey: string): TList<TSemanticCallEdge>;
    function FindSupertypes(const ATypeKey: string): TList<TSemanticTypeRel>;
    function FindSubtypes(const ATypeKey: string): TList<TSemanticTypeRel>;
  end;

  { Mutable Analysis Host coordinating store, frontend, unit graph, caching, and snapshots. }
  TAnalysisHost = class
  private
    FLock: TCriticalSection;
    FRevision: Int64;
    FFrontend: IAnalysisFrontend;
    FStore: TDocumentStore;
    FProjectGraph: TProjectGraph;
    FUnitGraph: TUnitGraph;
    FSyntaxCache: TDictionary<string, TFileSyntaxFacts>;
    FSemanticCache: TDictionary<string, TSemanticCacheEntry>; { Key: ContextId + ':' + FileId }
    FReanalyseVisited: TList<TFileId>; { cycle guard for dependent reanalysis }
    FLastReanalysedCount: Int;
    FTotalSyntaxParses: Int;
    FTotalSemanticAnalyses: Int;
    FCacheHitCount: Int;
    FMaxClosedFileCache: Int;

    function BuildSyntaxKey(AFileId: TFileId; ATextRev: Int64; const AConfigHash: string): string;
    function BuildSemanticKey(const AContextId: string; AFileId: TFileId): string;
    procedure AnalyseDocumentLocked(AFileId: TFileId);
    { Re-analyses transitive dependents after an interface change.
      Caller must hold FLock. FReanalyseVisited guards import cycles. }
    procedure ReanalyseDependentsLocked(ADependents: TStringList);
  public
    constructor Create(AFrontend: IAnalysisFrontend = nil);
    destructor Destroy; override;

    function ApplyDocumentChange(const AUri: string; AVersion: Int64;
      const AChanges: array of TTextContentChange; AEncoding: TPositionEncoding; out AError: string): Boolean;
    function ApplyDocumentOpen(const AUri, ALanguageId: string; AVersion: Int64; const AText: string): TFileId;
    function ApplyDocumentClose(const AUri: string): Boolean;
    function ApplyDocumentSave(const AUri: string; AHasText: Boolean; const AText: string): Boolean;
    { Server-mirror text update for an open document: replaces the buffer
      (DidSave ignores text on open buffers) without analysing. The caller
      re-analyses when the new text needs facts. }
    function ApplyDocumentText(const AUri: string; AVersion: Int64; const AText: string): Boolean;
    { Mirror a server-side open/change notification: unknown URIs go
      through open (which analyses), known URIs save the current text and
      re-analyse. Safe to call without holding FLock. }
    procedure SyncServerDocument(const AUri, ALanguageId: string; AVersion: Int64; const AText: string);
    function ApplyProjectGraph(AGraph: TProjectGraph): Boolean;
    function ApplyDiskChange(const APath: string): Boolean;
    function ApplyDiskDeleted(const APath: string): Boolean;
    { Revision bump only: nothing in snapshot code reads the configuration
      (the compiler path and profiles reach analysis through the project
      graph's contexts), so AConfig is not stored. }
    function ApplyConfigChange(AConfig: TWorkspaceConfig): Boolean;
    { Re-analyses every open document after the project graph changed, so its
      context follows the new graph. Cached facts of other contexts for those
      files are dropped first (a snapshot looks facts up by file id). Call it
      from the dispatcher thread only: it frees facts that a snapshot shares. }
    procedure ReanalyseOpenDocuments;

    function CreateSnapshot(): TAnalysisSnapshot;

    property Revision: Int64 read FRevision;
    property LastReanalysedCount: Int read FLastReanalysedCount;
    property TotalSyntaxParses: Int read FTotalSyntaxParses;
    property TotalSemanticAnalyses: Int read FTotalSemanticAnalyses;
    property CacheHitCount: Int read FCacheHitCount;
    property MaxClosedFileCache: Int read FMaxClosedFileCache write FMaxClosedFileCache;
  end;

implementation

{ TUnitGraph }

constructor TUnitGraph.Create;
begin
  inherited Create();
  FUnitToFileId := TDictionary<string, TFileId>.Create();
  FInterfaceUses := TDictionary<string, TStringList>.Create();
  FImplementationUses := TDictionary<string, TStringList>.Create();
  FUnitEdges := TDictionary<string, TList<TUsesEdge>>.Create();
end;

procedure TUnitGraph.FreeOwnedEdgeLists;
var
  OwnedLists: TList<TStringList>;
  OwnedEdgeLists: TList<TList<TUsesEdge>>;
  L: TStringList;
  EL: TList<TUsesEdge>;
begin
  OwnedLists := FInterfaceUses.Values();
  try
    for L in OwnedLists do
      L.Free();
  finally
    OwnedLists.Free();
  end;
  OwnedLists := FImplementationUses.Values();
  try
    for L in OwnedLists do
      L.Free();
  finally
    OwnedLists.Free();
  end;
  OwnedEdgeLists := FUnitEdges.Values();
  try
    for EL in OwnedEdgeLists do
      EL.Free();
  finally
    OwnedEdgeLists.Free();
  end;
end;

destructor TUnitGraph.Destroy;
begin
  FreeOwnedEdgeLists();
  FInterfaceUses.Free();
  FImplementationUses.Free();
  FUnitEdges.Free();
  FUnitToFileId.Free();
  inherited Destroy();
end;

procedure TUnitGraph.Clear;
begin
  FreeOwnedEdgeLists();
  FInterfaceUses.Clear();
  FImplementationUses.Clear();
  FUnitEdges.Clear();
  FUnitToFileId.Clear();
end;

procedure TUnitGraph.AddUnitEdges(const AUnitName: string; AFileId: TFileId; AEdges: TList<TUsesEdge>);
var
  UName: string;
  IntfList, ImplList: TStringList;
  EdgeList: TList<TUsesEdge>;
  I: Int;
  Edge: TUsesEdge;
  TargetName: string;
begin
  UName := UpperCase(AUnitName);
  FUnitToFileId[UName] := AFileId;

  if FInterfaceUses.ContainsKey(UName) then
  begin
    FInterfaceUses[UName].Free();
    FInterfaceUses.Remove(UName);
  end;
  if FImplementationUses.ContainsKey(UName) then
  begin
    FImplementationUses[UName].Free();
    FImplementationUses.Remove(UName);
  end;
  if FUnitEdges.ContainsKey(UName) then
  begin
    FUnitEdges[UName].Free();
    FUnitEdges.Remove(UName);
  end;

  IntfList := TStringList.Create();
  ImplList := TStringList.Create();
  EdgeList := TList<TUsesEdge>.Create();

  if AEdges <> nil then
  begin
    for I := 0 to AEdges.Count - 1 do
    begin
      Edge := AEdges[I];
      EdgeList.Add(Edge);
      TargetName := UpperCase(Edge.UnitName);
      if Edge.IsInterfaceSection then
      begin
        if IntfList.IndexOf(TargetName) < 0 then
          IntfList.Add(TargetName);
      end
      else
      begin
        if ImplList.IndexOf(TargetName) < 0 then
          ImplList.Add(TargetName);
      end;
    end;
  end;

  FInterfaceUses[UName] := IntfList;
  FImplementationUses[UName] := ImplList;
  FUnitEdges[UName] := EdgeList;
end;

function TUnitGraph.DetectInterfaceCycle(const AStartUnit: string; out ACyclePath: string): Boolean;
var
  Visited: TDictionary<string, Boolean>;
  RecStack: TDictionary<string, Boolean>;
  PathList: TStringList;

  function Dfs(const U: string): Boolean;
  var
    Targets: TStringList;
    I: Int;
    T: string;
  begin
    Visited[U] := True;
    RecStack[U] := True;
    PathList.Add(U);

    if FInterfaceUses.TryGetValue(U, Targets) then
    begin
      for I := 0 to Targets.Count - 1 do
      begin
        T := Targets[I];
        if not Visited.ContainsKey(T) then
        begin
          if Dfs(T) then
            Exit(True);
        end
        else if RecStack.ContainsKey(T) and RecStack[T] then
        begin
          PathList.Add(T);
          Exit(True);
        end;
      end;
    end;

    RecStack[U] := False;
    PathList.Delete(PathList.Count - 1);
    Result := False;
  end;

var
  Start: string;
  I: Int;
  Sb: TStringBuilder;
begin
  ACyclePath := '';
  Start := UpperCase(AStartUnit);
  Visited := TDictionary<string, Boolean>.Create();
  RecStack := TDictionary<string, Boolean>.Create();
  PathList := TStringList.Create();
  try
    if Dfs(Start) then
    begin
      Sb := TStringBuilder.Create();
      try
        for I := 0 to PathList.Count - 1 do
        begin
          if I > 0 then
            Sb.Append(' -> ');
          Sb.Append(PathList[I]);
        end;
        ACyclePath := Sb.ToString();
      finally
        Sb.Free();
      end;
      Exit(True);
    end;
    Result := False;
  finally
    PathList.Free();
    RecStack.Free();
    Visited.Free();
  end;
end;

function TUnitGraph.GetDirectDependents(const AUnitName: string): TStringList;
var
  Target: string;
  KeyList: TList<string>;
  U: string;
begin
  Result := TStringList.Create();
  Target := UpperCase(AUnitName);
  KeyList := FInterfaceUses.Keys();
  try
    for U in KeyList do
    begin
      if FInterfaceUses[U].IndexOf(Target) >= 0 then
        Result.Add(U);
    end;
  finally
    KeyList.Free();
  end;
  KeyList := FImplementationUses.Keys();
  try
    for U in KeyList do
    begin
      if (Result.IndexOf(U) < 0) and (FImplementationUses[U].IndexOf(Target) >= 0) then
        Result.Add(U);
    end;
  finally
    KeyList.Free();
  end;
end;

function TUnitGraph.FindFileId(const AUnitName: string): TFileId;
begin
  if not FUnitToFileId.TryGetValue(UpperCase(AUnitName), Result) then
    Result := 0;
end;

function TUnitGraph.GetTransitiveDependents(const AUnitName: string): TStringList;
var
  Target: string;
  Visited: TDictionary<string, Boolean>;
  Queue: TList<string>;
  Curr: string;
  KeyList: TList<string>;
  U: string;
begin
  Result := TStringList.Create();
  Target := UpperCase(AUnitName);
  Visited := TDictionary<string, Boolean>.Create();
  Queue := TList<string>.Create();
  try
    Queue.Add(Target);
    Visited[Target] := True;

    while Queue.Count > 0 do
    begin
      Curr := Queue[0];
      Queue.Delete(0);

      KeyList := FInterfaceUses.Keys();
      try
        for U in KeyList do
        begin
          if FInterfaceUses[U].IndexOf(Curr) >= 0 then
          begin
            if not Visited.ContainsKey(U) then
            begin
              Visited[U] := True;
              Queue.Add(U);
              Result.Add(U);
            end;
          end;
        end;
      finally
        KeyList.Free();
      end;
    end;
  finally
    Queue.Free();
    Visited.Free();
  end;
end;

function TUnitGraph.ResolveUnitFile(const AUnitName: string; AContext: TCompilationContext;
  const AOverlays: TDictionary<string, string>; out ASourcePath, AObjectPath: string): Boolean;
var
  UName, PascalName: string;
  I: Int;
  Dir, Candidate: string;
  OverlayKeys: TList<string>;
  OKey: string;
begin
  ASourcePath := '';
  AObjectPath := '';
  UName := LowerCase(AUnitName);
  PascalName := UName + '.pas';

  { Check overlays }
  if AOverlays <> nil then
  begin
    OverlayKeys := AOverlays.Keys();
    try
      for OKey in OverlayKeys do
      begin
        if SameText(ExtractFileName(OKey), PascalName) or SameText(ExtractFileName(OKey), UName) then
        begin
          ASourcePath := OKey;
          Exit(True);
        end;
      end;
    finally
      OverlayKeys.Free();
    end;
  end;

  if AContext = nil then
    Exit(False);

  { Check SourceDir }
  if AContext.SourceDir <> '' then
  begin
    Candidate := IncludeTrailingPathDelimiter(AContext.SourceDir) + PascalName;
    if FileExists(Candidate) then
    begin
      ASourcePath := Candidate;
      Exit(True);
    end;
  end;

  { Check UnitPaths }
  if AContext.UnitPaths <> nil then
  begin
    for I := 0 to AContext.UnitPaths.Count - 1 do
    begin
      Dir := AContext.UnitPaths[I];
      Candidate := IncludeTrailingPathDelimiter(Dir) + PascalName;
      if FileExists(Candidate) then
      begin
        ASourcePath := Candidate;
        Exit(True);
      end;
    end;
  end;

  Result := False;
end;

{ TSemanticCacheEntry }

constructor TSemanticCacheEntry.Create(ARev: Int64; const ADepsHash, AFingerprint: string; AFacts: TFileSemanticFacts);
begin
  inherited Create();
  TextRevision := ARev;
  DepsHash := ADepsHash;
  InterfaceFingerprint := AFingerprint;
  Facts := AFacts;
end;

destructor TSemanticCacheEntry.Destroy;
begin
  if Facts <> nil then
    Facts.Free();
  inherited Destroy();
end;

{ TAnalysisSnapshot }

constructor TAnalysisSnapshot.Create(ARevision: Int64; AProjectGraph: TProjectGraph; AStore: TDocumentStore;
  AUnitGraph: TUnitGraph; ASyntaxMap: TDictionary<TFileId, TFileSyntaxFacts>;
  ASemanticsMap: TDictionary<string, TFileSemanticFacts>);
begin
  inherited Create();
  FRevision := ARevision;
  FProjectGraph := AProjectGraph;
  FStore := AStore;
  FUnitGraph := AUnitGraph;
  FSyntaxMap := ASyntaxMap;
  FSemanticsMap := ASemanticsMap;
end;

destructor TAnalysisSnapshot.Destroy;
begin
  { Maps are owned by AnalysisHost or copied references }
  inherited Destroy();
end;

function TAnalysisSnapshot.GetFileText(AFileId: TFileId; out AText: string): Boolean;
begin
  Result := FStore.GetEffectiveText(AFileId, AText);
end;

function TAnalysisSnapshot.GetLineIndex(AFileId: TFileId): TLineIndex;
var
  Doc: TDocumentRecord;
begin
  Doc := FStore.GetDocument(AFileId);
  if Doc <> nil then
    Result := Doc.LineIndex
  else
    Result := nil;
end;

function TAnalysisSnapshot.GetFileUri(AFileId: TFileId): string;
var
  Doc: TDocumentRecord;
begin
  Doc := FStore.GetDocument(AFileId);
  if Doc <> nil then
    Result := Doc.Uri
  else
    Result := '';
end;

function TAnalysisSnapshot.GetFilePath(AFileId: TFileId): string;
var
  Doc: TDocumentRecord;
begin
  Doc := FStore.GetDocument(AFileId);
  if Doc <> nil then
    Result := Doc.FilePath
  else
    Result := '';
end;

function TAnalysisSnapshot.GetFileVersion(AFileId: TFileId): Int64;
var
  Doc: TDocumentRecord;
begin
  Doc := FStore.GetDocument(AFileId);
  if Doc <> nil then
    Result := Doc.Version
  else
    Result := 0;
end;

function TAnalysisSnapshot.IsFileOpen(AFileId: TFileId): Boolean;
var
  Doc: TDocumentRecord;
begin
  Doc := FStore.GetDocument(AFileId);
  if Doc <> nil then
    Result := Doc.IsOpen
  else
    Result := False;
end;

function TAnalysisSnapshot.IsSyncBroken(AFileId: TFileId): Boolean;
var
  Doc: TDocumentRecord;
begin
  Doc := FStore.GetDocument(AFileId);
  if Doc <> nil then
    Result := Doc.SyncBroken
  else
    Result := False;
end;

function TAnalysisSnapshot.GetContextForFile(AFileId: TFileId; out AAmbiguous: Boolean): TCompilationContext;
var
  Path: string;
begin
  AAmbiguous := False;
  Result := nil;
  Path := GetFilePath(AFileId);
  if (FProjectGraph <> nil) and (Path <> '') then
  begin
    Result := FProjectGraph.SelectContextForFile(Path, '', AAmbiguous);
  end;
end;

function TAnalysisSnapshot.GetSyntax(AFileId: TFileId; ACancel: TCancelToken = nil): TFileSyntaxFacts;
begin
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit(nil);
  FSyntaxMap.TryGetValue(AFileId, Result);
end;

function TAnalysisSnapshot.GetSemantics(AFileId: TFileId; ACancel: TCancelToken = nil): TFileSemanticFacts;
var
  SemKeys: TList<string>;
  SKey: string;
  Facts: TFileSemanticFacts;
begin
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit(nil);
  SemKeys := FSemanticsMap.Keys();
  try
    for SKey in SemKeys do
    begin
      Facts := FSemanticsMap[SKey];
      if Facts.FileId = AFileId then
        Exit(Facts);
    end;
  finally
    SemKeys.Free();
  end;
  Result := nil;
end;

function TAnalysisSnapshot.GetAllFileIds(): TList<TFileId>;
var
  IdKeys: TList<TFileId>;
  Key: TFileId;
begin
  Result := TList<TFileId>.Create();
  IdKeys := FSyntaxMap.Keys();
  try
    for Key in IdKeys do
      Result.Add(Key);
  finally
    IdKeys.Free();
  end;
end;

function TAnalysisSnapshot.GetAllSemantics(): TList<TFileSemanticFacts>;
var
  SemKeys: TList<string>;
  SKey: string;
begin
  Result := TList<TFileSemanticFacts>.Create();
  SemKeys := FSemanticsMap.Keys();
  try
    for SKey in SemKeys do
      Result.Add(FSemanticsMap[SKey]);
  finally
    SemKeys.Free();
  end;
end;

function TAnalysisSnapshot.GetDiagnosticsResultId(AFileId: TFileId): string;
var
  Syn: TFileSyntaxFacts;
  Sem: TFileSemanticFacts;
  Sb: TStringBuilder;
  I: Int;
begin
  Sb := TStringBuilder.Create();
  try
    Sb.Append('file:');
    Sb.Append(IntToStr(AFileId));
    Sb.Append(':rev:');
    Sb.Append(IntToStr(FRevision));
    if FSyntaxMap.TryGetValue(AFileId, Syn) then
    begin
      Sb.Append(':syn:');
      Sb.Append(IntToStr(Syn.Diagnostics.Count));
      for I := 0 to Syn.Diagnostics.Count - 1 do
      begin
        Sb.Append(':');
        Sb.Append(Syn.Diagnostics[I].Message);
      end;
    end;
    Sem := GetSemantics(AFileId);
    if Sem <> nil then
    begin
      Sb.Append(':sem:');
      Sb.Append(IntToStr(Sem.Diagnostics.Count));
      for I := 0 to Sem.Diagnostics.Count - 1 do
      begin
        Sb.Append(':');
        Sb.Append(Sem.Diagnostics[I].Message);
      end;
    end;
    Result := Sb.ToString();
  finally
    Sb.Free();
  end;
end;

function TAnalysisSnapshot.EachFactsKeys: TList<string>;
begin
  Result := FSemanticsMap.Keys();
end;

function TAnalysisSnapshot.FindDeclByKey(const ADeclKey: string; out ADecl: TSemanticDecl): Boolean;
var
  SemKeys: TList<string>;
  SKey: string;
begin
  SemKeys := EachFactsKeys();
  try
    for SKey in SemKeys do
    begin
      if FSemanticsMap[SKey].FindDeclByKey(ADeclKey, ADecl) then
        Exit(True);
    end;
  finally
    SemKeys.Free();
  end;
  Result := False;
end;

function TAnalysisSnapshot.FindAllRefsToDecl(const ADeclKey: string): TList<TSemanticRef>;
var
  SemKeys: TList<string>;
  SKey: string;
  Facts: TFileSemanticFacts;
  I: Int;
  Ref: TSemanticRef;
begin
  Result := TList<TSemanticRef>.Create();
  SemKeys := EachFactsKeys();
  try
    for SKey in SemKeys do
    begin
      Facts := FSemanticsMap[SKey];
      for I := 0 to Facts.Refs.Count - 1 do
      begin
        Ref := Facts.Refs[I];
        if Ref.TargetDeclKey = ADeclKey then
          Result.Add(Ref);
      end;
    end;
  finally
    SemKeys.Free();
  end;
end;

function TAnalysisSnapshot.FindAllDeclsByName(const AQuery: string): TList<TSemanticDecl>;
var
  SemKeys: TList<string>;
  SKey: string;
  Facts: TFileSemanticFacts;
  I: Int;
  Decl: TSemanticDecl;
begin
  Result := TList<TSemanticDecl>.Create();
  SemKeys := EachFactsKeys();
  try
    for SKey in SemKeys do
    begin
      Facts := FSemanticsMap[SKey];
      for I := 0 to Facts.Decls.Count - 1 do
      begin
        Decl := Facts.Decls[I];
        if SameText(Decl.Name, AQuery) then
          Result.Add(Decl);
      end;
    end;
  finally
    SemKeys.Free();
  end;
end;

function TAnalysisSnapshot.FindIncomingCalls(const ACalleeKey: string): TList<TSemanticCallEdge>;
var
  SemKeys: TList<string>;
  SKey: string;
  Facts: TFileSemanticFacts;
  I: Int;
  Edge: TSemanticCallEdge;
begin
  Result := TList<TSemanticCallEdge>.Create();
  SemKeys := EachFactsKeys();
  try
    for SKey in SemKeys do
    begin
      Facts := FSemanticsMap[SKey];
      for I := 0 to Facts.CallEdges.Count - 1 do
      begin
        Edge := Facts.CallEdges[I];
        if Edge.CalleeDeclKey = ACalleeKey then
          Result.Add(Edge);
      end;
    end;
  finally
    SemKeys.Free();
  end;
end;

function TAnalysisSnapshot.FindOutgoingCalls(const ACallerKey: string): TList<TSemanticCallEdge>;
var
  SemKeys: TList<string>;
  SKey: string;
  Facts: TFileSemanticFacts;
  I: Int;
  Edge: TSemanticCallEdge;
begin
  Result := TList<TSemanticCallEdge>.Create();
  SemKeys := EachFactsKeys();
  try
    for SKey in SemKeys do
    begin
      Facts := FSemanticsMap[SKey];
      for I := 0 to Facts.CallEdges.Count - 1 do
      begin
        Edge := Facts.CallEdges[I];
        if Edge.CallerDeclKey = ACallerKey then
          Result.Add(Edge);
      end;
    end;
  finally
    SemKeys.Free();
  end;
end;

function TAnalysisSnapshot.FindSupertypes(const ATypeKey: string): TList<TSemanticTypeRel>;
var
  SemKeys: TList<string>;
  SKey: string;
  Facts: TFileSemanticFacts;
  I: Int;
  Rel: TSemanticTypeRel;
begin
  Result := TList<TSemanticTypeRel>.Create();
  SemKeys := EachFactsKeys();
  try
    for SKey in SemKeys do
    begin
      Facts := FSemanticsMap[SKey];
      for I := 0 to Facts.TypeRels.Count - 1 do
      begin
        Rel := Facts.TypeRels[I];
        if Rel.SubTypeKey = ATypeKey then
          Result.Add(Rel);
      end;
    end;
  finally
    SemKeys.Free();
  end;
end;

function TAnalysisSnapshot.FindSubtypes(const ATypeKey: string): TList<TSemanticTypeRel>;
var
  SemKeys: TList<string>;
  SKey: string;
  Facts: TFileSemanticFacts;
  I: Int;
  Rel: TSemanticTypeRel;
begin
  Result := TList<TSemanticTypeRel>.Create();
  SemKeys := EachFactsKeys();
  try
    for SKey in SemKeys do
    begin
      Facts := FSemanticsMap[SKey];
      for I := 0 to Facts.TypeRels.Count - 1 do
      begin
        Rel := Facts.TypeRels[I];
        if Rel.SuperTypeKey = ATypeKey then
          Result.Add(Rel);
      end;
    end;
  finally
    SemKeys.Free();
  end;
end;

{ TAnalysisHost }

constructor TAnalysisHost.Create(AFrontend: IAnalysisFrontend = nil);
begin
  inherited Create();
  FLock := TCriticalSection.Create();
  FRevision := 1;
  FFrontend := AFrontend;
  FStore := TDocumentStore.Create();
  FProjectGraph := TProjectGraph.Create();
  FUnitGraph := TUnitGraph.Create();
  FSyntaxCache := TDictionary<string, TFileSyntaxFacts>.Create();
  FSemanticCache := TDictionary<string, TSemanticCacheEntry>.Create();
  FLastReanalysedCount := 0;
  FTotalSyntaxParses := 0;
  FTotalSemanticAnalyses := 0;
  FCacheHitCount := 0;
  FMaxClosedFileCache := 256;
  FReanalyseVisited := nil;
end;

destructor TAnalysisHost.Destroy;
var
  SyntaxVals: TList<TFileSyntaxFacts>;
  SemVals: TList<TSemanticCacheEntry>;
  Syn: TFileSyntaxFacts;
  Entry: TSemanticCacheEntry;
begin
  FLock.Enter();
  try
    SyntaxVals := FSyntaxCache.Values();
    try
      for Syn in SyntaxVals do
        Syn.Free();
    finally
      SyntaxVals.Free();
    end;
    FSyntaxCache.Free();
    SemVals := FSemanticCache.Values();
    try
      for Entry in SemVals do
        Entry.Free();
    finally
      SemVals.Free();
    end;
    FSemanticCache.Free();
    FUnitGraph.Free();
    FProjectGraph.Free();
    FStore.Free();
    if FReanalyseVisited <> nil then
    begin
      FReanalyseVisited.Free();
      FReanalyseVisited := nil;
    end;
  finally
    FLock.Leave();
    FLock.Free();
  end;
  inherited Destroy();
end;

function TAnalysisHost.BuildSyntaxKey(AFileId: TFileId; ATextRev: Int64; const AConfigHash: string): string;
begin
  Result := IntToStr(AFileId) + '_' + IntToStr(ATextRev) + '_' + AConfigHash;
end;

function TAnalysisHost.BuildSemanticKey(const AContextId: string; AFileId: TFileId): string;
begin
  Result := AContextId + ':' + IntToStr(AFileId);
end;

procedure TAnalysisHost.ReanalyseDependentsLocked(ADependents: TStringList);
var
  I: Int;
  DepFileId: TFileId;
  OwnsVisited: Boolean;
  SavedCount: Int;
begin
  if (ADependents = nil) or (ADependents.Count = 0) then
    Exit;
  OwnsVisited := FReanalyseVisited = nil;
  if OwnsVisited then
    FReanalyseVisited := TList<TFileId>.Create();
  try
    SavedCount := FLastReanalysedCount;
    for I := 0 to ADependents.Count - 1 do
    begin
      DepFileId := FUnitGraph.FindFileId(ADependents[I]);
      if (DepFileId <= 0) or (FReanalyseVisited.IndexOf(DepFileId) >= 0) then
        Continue;
      FReanalyseVisited.Add(DepFileId);
      AnalyseDocumentLocked(DepFileId);
      { A nested interface change assigns its own subtree count; the top
        operation already counted every transitive dependent. }
      if FLastReanalysedCount < SavedCount then
        FLastReanalysedCount := SavedCount;
    end;
  finally
    if OwnsVisited then
    begin
      FReanalyseVisited.Free();
      FReanalyseVisited := nil;
    end;
  end;
end;

{ Parse and analyse one open document, refreshing caches, fingerprints and
  the unit graph. Caller must hold FLock. Shared by open (initial facts) and
  change (incremental reanalysis). }
procedure TAnalysisHost.AnalyseDocumentLocked(AFileId: TFileId);
var
  Doc: TDocumentRecord;
  Context: TCompilationContext;
  Ambiguous: Boolean;
  Syntax, OldSyntax: TFileSyntaxFacts;
  SemKey: string;
  OldEntry: TSemanticCacheEntry;
  NewFacts: TFileSemanticFacts;
  Text: string;
  Defines: TStringList;
  Overlays: TDictionary<string, string>;
  Contexts: TList<TCompilationContext>;
  Dependents: TStringList;
begin
    Doc := FStore.GetDocument(AFileId);
    if Doc = nil then
      Exit;

    Overlays := TDictionary<string, string>.Create();
    try
      { Seed every open buffer, not just the file under analysis: imports
        resolve through these overlays, so without them a dependent
        re-analysis after an unsaved import edit reads the stale on-disk
        interface and the caller stays silent. Closed files still resolve
        from disk via the provider fallback. }
      FStore.CollectOpenOverlays(Overlays);
      Overlays[Doc.FilePath] := Doc.Text;
      Defines := TStringList.Create();
      try
        Context := nil;
        { Re-parse syntax }
        Inc(FTotalSyntaxParses);
        Syntax := nil;
        if FFrontend <> nil then
          Syntax := FFrontend.ParseFileSyntax(AFileId, Doc.FilePath, Doc.Text, Doc.Version, Defines, Overlays);
        
        if Syntax <> nil then
        begin
          if FSyntaxCache.TryGetValue(BuildSyntaxKey(AFileId, Doc.Version,
            'default'), OldSyntax) then
            OldSyntax.Free();
          FSyntaxCache[BuildSyntaxKey(AFileId, Doc.Version, 'default')] := Syntax;
          FUnitGraph.AddUnitEdges(Syntax.ModuleName, AFileId, Syntax.UsesEdges);
        end;

        { Analyse semantics or check fingerprint }
        { Find context }
        Ambiguous := False;
        { We can find context from project graph if available }
        if FProjectGraph <> nil then
        begin
          Contexts := FProjectGraph.FindContextsForFile(Doc.FilePath);
          try
            if Contexts.Count > 0 then
              Context := Contexts[0];
          finally
            Contexts.Free();
          end;
        end;

        if Context <> nil then
          SemKey := BuildSemanticKey(Context.ContextId, AFileId)
        else
          SemKey := BuildSemanticKey('default', AFileId);
        Inc(FTotalSemanticAnalyses);
        if FFrontend <> nil then
          NewFacts := FFrontend.AnalyseFileSemantics(AFileId, Doc.FilePath, Doc.Text, Context, Overlays, FRevision)
        else
          NewFacts := nil;

        if NewFacts <> nil then
        begin
          if FSemanticCache.TryGetValue(SemKey, OldEntry) then
          begin
            if (OldEntry.Facts <> nil) and (OldEntry.Facts.InterfaceFingerprint = NewFacts.InterfaceFingerprint) then
            begin
              { Private body edit: reuse dependent units! }
              FLastReanalysedCount := 1; { Only edited unit }
              OldEntry.Free();
              FSemanticCache[SemKey] := TSemanticCacheEntry.Create(Doc.Version, '', NewFacts.InterfaceFingerprint, NewFacts);
            end
            else
            begin
              { Interface edit: re-analyse transitive dependents so their
                facts (and diagnostics) reflect the new interface. The own
                entry lands first so a dependency cycle re-meets the fresh
                fingerprint instead of looping. }
              OldEntry.Free();
              FSemanticCache[SemKey] := TSemanticCacheEntry.Create(Doc.Version, '', NewFacts.InterfaceFingerprint, NewFacts);
              Dependents := FUnitGraph.GetTransitiveDependents(NewFacts.UnitName);
              try
                FLastReanalysedCount := 1 + Dependents.Count;
                ReanalyseDependentsLocked(Dependents);
              finally
                Dependents.Free();
              end;
            end;
          end
          else
          begin
            FLastReanalysedCount := 1;
            FSemanticCache[SemKey] := TSemanticCacheEntry.Create(Doc.Version, '', NewFacts.InterfaceFingerprint, NewFacts);
          end;
        end;

      finally
        Defines.Free();
      end;
    finally
      Overlays.Free();
    end;
end;

function TAnalysisHost.ApplyDocumentChange(const AUri: string; AVersion: Int64;
  const AChanges: array of TTextContentChange; AEncoding: TPositionEncoding; out AError: string): Boolean;
var
  FileId: TFileId;
  Doc: TDocumentRecord;
begin
  FLock.Enter();
  try
    Inc(FRevision);
    Result := FStore.DidChange(AUri, AVersion, AChanges, AEncoding, AError);
    if not Result then
      Exit(False);

    FileId := FStore.FindByUri(AUri);
    Doc := FStore.GetDocument(FileId);
    if Doc = nil then
      Exit(True);
    AnalyseDocumentLocked(FileId);
  finally
    FLock.Leave();
  end;
end;

function TAnalysisHost.ApplyDocumentOpen(const AUri, ALanguageId: string; AVersion: Int64; const AText: string): TFileId;
begin
  FLock.Enter();
  try
    Inc(FRevision);
    Result := FStore.DidOpen(AUri, ALanguageId, AVersion, AText);
    AnalyseDocumentLocked(Result);
  finally
    FLock.Leave();
  end;
end;

function TAnalysisHost.ApplyDocumentClose(const AUri: string): Boolean;
begin
  FLock.Enter();
  try
    Inc(FRevision);
    Result := FStore.DidClose(AUri);
  finally
    FLock.Leave();
  end;
end;

function TAnalysisHost.ApplyDocumentSave(const AUri: string; AHasText: Boolean; const AText: string): Boolean;
begin
  FLock.Enter();
  try
    Inc(FRevision);
    Result := FStore.DidSave(AUri, AHasText, AText);
  finally
    FLock.Leave();
  end;
end;

function TAnalysisHost.ApplyDocumentText(const AUri: string; AVersion: Int64;
  const AText: string): Boolean;
begin
  FLock.Enter();
  try
    Inc(FRevision);
    Result := FStore.ApplyServerText(AUri, AVersion, AText);
  finally
    FLock.Leave();
  end;
end;

procedure TAnalysisHost.SyncServerDocument(const AUri, ALanguageId: string; AVersion: Int64; const AText: string);
var
  Id: TFileId;
begin
  FLock.Enter();
  try
    Id := FStore.FindByUri(AUri);
  finally
    FLock.Leave();
  end;
  if Id <= 0 then
    ApplyDocumentOpen(AUri, ALanguageId, AVersion, AText)
  else
  begin
    { Mirror the server buffer: DidSave deliberately ignores text on open
      documents, so a save-shaped update would re-analyse stale text. }
    if not ApplyDocumentText(AUri, AVersion, AText) then
      Exit;
    FLock.Enter();
    try
      { Re-resolve the id: save and open share the id for a known URI. }
      Id := FStore.FindByUri(AUri);
      if Id > 0 then
        AnalyseDocumentLocked(Id);
    finally
      FLock.Leave();
    end;
  end;
end;

function TAnalysisHost.ApplyProjectGraph(AGraph: TProjectGraph): Boolean;
begin
  FLock.Enter();
  try
    Inc(FRevision);
    if FProjectGraph <> nil then
      FProjectGraph.Free();
    FProjectGraph := AGraph;
    Result := True;
  finally
    FLock.Leave();
  end;
end;

function TAnalysisHost.ApplyDiskChange(const APath: string): Boolean;
begin
  FLock.Enter();
  try
    Inc(FRevision);
    FStore.OnDiskChanged(APath);
    Result := True;
  finally
    FLock.Leave();
  end;
end;

function TAnalysisHost.ApplyDiskDeleted(const APath: string): Boolean;
begin
  FLock.Enter();
  try
    Inc(FRevision);
    FStore.OnDiskDeleted(APath);
    Result := True;
  finally
    FLock.Leave();
  end;
end;

function TAnalysisHost.ApplyConfigChange(AConfig: TWorkspaceConfig): Boolean;
begin
  FLock.Enter();
  try
    Inc(FRevision);
    Result := True;
  finally
    FLock.Leave();
  end;
end;

procedure TAnalysisHost.ReanalyseOpenDocuments;
var
  Overlays: TDictionary<string, string>;
  Paths, CacheKeys: TList<string>;
  Path, CacheKey, Suffix: string;
  FileId: TFileId;
  Entry: TSemanticCacheEntry;
begin
  FLock.Enter();
  try
    Inc(FRevision);
    Overlays := TDictionary<string, string>.Create();
    try
      FStore.CollectOpenOverlays(Overlays);
      Paths := Overlays.Keys();
      try
        for Path in Paths do
        begin
          FileId := FStore.FindByPath(Path);
          if FileId <= 0 then
            Continue;
          Suffix := ':' + IntToStr(FileId);
          CacheKeys := FSemanticCache.Keys();
          try
            for CacheKey in CacheKeys do
            begin
              if EndsStr(Suffix, CacheKey) and
                 FSemanticCache.TryGetValue(CacheKey, Entry) then
              begin
                Entry.Free();
                FSemanticCache.Remove(CacheKey);
              end;
            end;
          finally
            CacheKeys.Free();
          end;
          AnalyseDocumentLocked(FileId);
        end;
      finally
        Paths.Free();
      end;
    finally
      Overlays.Free();
    end;
  finally
    FLock.Leave();
  end;
end;

function TAnalysisHost.CreateSnapshot(): TAnalysisSnapshot;
var
  SyntaxCopy: TDictionary<TFileId, TFileSyntaxFacts>;
  SemCopy: TDictionary<string, TFileSemanticFacts>;
  CacheKeys: TList<string>;
  SynKeys: TList<string>;
  SKey, SynKey: string;
  Entry: TSemanticCacheEntry;
  SynFacts, ExistingSyn: TFileSyntaxFacts;
begin
  FLock.Enter();
  try
    SyntaxCopy := TDictionary<TFileId, TFileSyntaxFacts>.Create();
    SemCopy := TDictionary<string, TFileSemanticFacts>.Create();

    { The snapshot shares the live syntax references (the host owns them;
      the snapshot never frees). Keys carry text revisions, so the newest
      parse per file wins deterministically. }
    SynKeys := FSyntaxCache.Keys();
    try
      for SynKey in SynKeys do
      begin
        SynFacts := FSyntaxCache[SynKey];
        if SynFacts = nil then
          Continue;
        if SyntaxCopy.TryGetValue(SynFacts.FileId, ExistingSyn) then
        begin
          if (ExistingSyn = nil) or
            (SynFacts.TextRevision > ExistingSyn.TextRevision) then
            SyntaxCopy[SynFacts.FileId] := SynFacts;
        end
        else
          SyntaxCopy[SynFacts.FileId] := SynFacts;
      end;
    finally
      SynKeys.Free();
    end;

    { Semantic facts are copied by key. }
    CacheKeys := FSemanticCache.Keys();
    try
      for SKey in CacheKeys do
      begin
        Entry := FSemanticCache[SKey];
        if Entry.Facts <> nil then
          SemCopy[SKey] := Entry.Facts;
      end;
    finally
      CacheKeys.Free();
    end;

    Result := TAnalysisSnapshot.Create(FRevision, FProjectGraph, FStore, FUnitGraph, SyntaxCopy, SemCopy);
  finally
    FLock.Leave();
  end;
end;

end.
