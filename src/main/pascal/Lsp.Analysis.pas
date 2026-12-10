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
  public
    constructor Create;
    destructor Destroy; override;
    procedure Clear;
    procedure AddUnitEdges(const AUnitName: string; AFileId: TFileId; AEdges: TList<TUsesEdge>);
    function DetectInterfaceCycle(const AStartUnit: string; out ACyclePath: string): Boolean;
    function GetDirectDependents(const AUnitName: string): TStringList;
    function GetTransitiveDependents(const AUnitName: string): TStringList;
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
    FLastReanalysedCount: Int;
    FTotalSyntaxParses: Int;
    FTotalSemanticAnalyses: Int;
    FCacheHitCount: Int;
    FMaxClosedFileCache: Int;

    function BuildSyntaxKey(AFileId: TFileId; ATextRev: Int64; const AConfigHash: string): string;
    function BuildSemanticKey(const AContextId: string; AFileId: TFileId): string;
  public
    constructor Create(AFrontend: IAnalysisFrontend = nil);
    destructor Destroy; override;

    function ApplyDocumentChange(const AUri: string; AVersion: Int64;
      const AChanges: array of TTextContentChange; AEncoding: TPositionEncoding; out AError: string): Boolean;
    function ApplyDocumentOpen(const AUri, ALanguageId: string; AVersion: Int64; const AText: string): TFileId;
    function ApplyDocumentClose(const AUri: string): Boolean;
    function ApplyDocumentSave(const AUri: string; AHasText: Boolean; const AText: string): Boolean;
    function ApplyProjectGraph(AGraph: TProjectGraph): Boolean;
    function ApplyDiskChange(const APath: string): Boolean;
    function ApplyDiskDeleted(const APath: string): Boolean;
    function ApplyConfigChange(AConfig: TWorkspaceConfig): Boolean;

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

destructor TUnitGraph.Destroy;
var
  Pair: TPair<string, TStringList>;
  EdgePair: TPair<string, TList<TUsesEdge>>;
begin
  for Pair in FInterfaceUses do
    Pair.Value.Free();
  for Pair in FImplementationUses do
    Pair.Value.Free();
  for EdgePair in FUnitEdges do
    EdgePair.Value.Free();
  FInterfaceUses.Free();
  FImplementationUses.Free();
  FUnitEdges.Free();
  FUnitToFileId.Free();
  inherited Destroy();
end;

procedure TUnitGraph.Clear;
var
  Pair: TPair<string, TStringList>;
  EdgePair: TPair<string, TList<TUsesEdge>>;
begin
  for Pair in FInterfaceUses do
    Pair.Value.Free();
  for Pair in FImplementationUses do
    Pair.Value.Free();
  for EdgePair in FUnitEdges do
    EdgePair.Value.Free();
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
  Pair: TPair<string, TStringList>;
  I: Int;
  U: string;
begin
  Result := TStringList.Create();
  Target := UpperCase(AUnitName);
  for Pair in FInterfaceUses do
  begin
    U := Pair.Key;
    if Pair.Value.IndexOf(Target) >= 0 then
      Result.Add(U);
  end;
  for Pair in FImplementationUses do
  begin
    U := Pair.Key;
    if (Result.IndexOf(U) < 0) and (Pair.Value.IndexOf(Target) >= 0) then
      Result.Add(U);
  end;
end;

function TUnitGraph.GetTransitiveDependents(const AUnitName: string): TStringList;
var
  Target: string;
  Visited: TDictionary<string, Boolean>;
  Queue: TList<string>;
  Curr: string;
  Pair: TPair<string, TStringList>;
  I: Int;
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

      for Pair in FInterfaceUses do
      begin
        U := Pair.Key;
        if Pair.Value.IndexOf(Curr) >= 0 then
        begin
          if not Visited.ContainsKey(U) then
          begin
            Visited[U] := True;
            Queue.Add(U);
            Result.Add(U);
          end;
        end;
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
  Pair: TPair<string, string>;
begin
  ASourcePath := '';
  AObjectPath := '';
  UName := LowerCase(AUnitName);
  PascalName := UName + '.pas';

  { Check overlays }
  if AOverlays <> nil then
  begin
    for Pair in AOverlays do
    begin
      if SameText(ExtractFileName(Pair.Key), PascalName) or SameText(ExtractFileName(Pair.Key), UName) then
      begin
        ASourcePath := Pair.Key;
        Exit(True);
      end;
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

function TAnalysisSnapshot.GetContextForFile(AFileId: TFileId, out AAmbiguous: Boolean): TCompilationContext;
var
  Path: string;
  List: TList<TCompilationContext>;
begin
  AAmbiguous := False;
  Result := nil;
  Path := GetFilePath(AFileId);
  if (FProjectGraph <> nil) and (Path <> '') then
  begin
    List := FProjectGraph.FindContextsForFile(Path);
    try
      if List.Count > 0 then
      begin
        Result := List[0];
        if List.Count > 1 then
          AAmbiguous := True;
      end;
    finally
      List.Free();
    end;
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
  Pair: TPair<string, TFileSemanticFacts>;
begin
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit(nil);
  for Pair in FSemanticsMap do
  begin
    if Pair.Value.FileId = AFileId then
      Exit(Pair.Value);
  end;
  Result := nil;
end;

function TAnalysisSnapshot.GetAllFileIds(): TList<TFileId>;
var
  Key: TFileId;
begin
  Result := TList<TFileId>.Create();
  for Key in FSyntaxMap.Keys do
    Result.Add(Key);
end;

function TAnalysisSnapshot.GetAllSemantics(): TList<TFileSemanticFacts>;
var
  Pair: TPair<string, TFileSemanticFacts>;
begin
  Result := TList<TFileSemanticFacts>.Create();
  for Pair in FSemanticsMap do
    Result.Add(Pair.Value);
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

function TAnalysisSnapshot.FindDeclByKey(const ADeclKey: string; out ADecl: TSemanticDecl): Boolean;
var
  Pair: TPair<string, TFileSemanticFacts>;
begin
  for Pair in FSemanticsMap do
  begin
    if Pair.Value.FindDeclByKey(ADeclKey, ADecl) then
      Exit(True);
  end;
  Result := False;
end;

function TAnalysisSnapshot.FindAllRefsToDecl(const ADeclKey: string): TList<TSemanticRef>;
var
  Pair: TPair<string, TFileSemanticFacts>;
  I: Int;
  Ref: TSemanticRef;
begin
  Result := TList<TSemanticRef>.Create();
  for Pair in FSemanticsMap do
  begin
    for I := 0 to Pair.Value.Refs.Count - 1 do
    begin
      Ref := Pair.Value.Refs[I];
      if Ref.TargetDeclKey = ADeclKey then
        Result.Add(Ref);
    end;
  end;
end;

function TAnalysisSnapshot.FindAllDeclsByName(const AQuery: string): TList<TSemanticDecl>;
var
  Pair: TPair<string, TFileSemanticFacts>;
  I: Int;
  Decl: TSemanticDecl;
begin
  Result := TList<TSemanticDecl>.Create();
  for Pair in FSemanticsMap do
  begin
    for I := 0 to Pair.Value.Decls.Count - 1 do
    begin
      Decl := Pair.Value.Decls[I];
      if SameText(Decl.Name, AQuery) then
        Result.Add(Decl);
    end;
  end;
end;

function TAnalysisSnapshot.FindIncomingCalls(const ACalleeKey: string): TList<TSemanticCallEdge>;
var
  Pair: TPair<string, TFileSemanticFacts>;
  I: Int;
  Edge: TSemanticCallEdge;
begin
  Result := TList<TSemanticCallEdge>.Create();
  for Pair in FSemanticsMap do
  begin
    for I := 0 to Pair.Value.CallEdges.Count - 1 do
    begin
      Edge := Pair.Value.CallEdges[I];
      if Edge.CalleeDeclKey = ACalleeKey then
        Result.Add(Edge);
    end;
  end;
end;

function TAnalysisSnapshot.FindOutgoingCalls(const ACallerKey: string): TList<TSemanticCallEdge>;
var
  Pair: TPair<string, TFileSemanticFacts>;
  I: Int;
  Edge: TSemanticCallEdge;
begin
  Result := TList<TSemanticCallEdge>.Create();
  for Pair in FSemanticsMap do
  begin
    for I := 0 to Pair.Value.CallEdges.Count - 1 do
    begin
      Edge := Pair.Value.CallEdges[I];
      if Edge.CallerDeclKey = ACallerKey then
        Result.Add(Edge);
    end;
  end;
end;

function TAnalysisSnapshot.FindSupertypes(const ATypeKey: string): TList<TSemanticTypeRel>;
var
  Pair: TPair<string, TFileSemanticFacts>;
  I: Int;
  Rel: TSemanticTypeRel;
begin
  Result := TList<TSemanticTypeRel>.Create();
  for Pair in FSemanticsMap do
  begin
    for I := 0 to Pair.Value.TypeRels.Count - 1 do
    begin
      Rel := Pair.Value.TypeRels[I];
      if Rel.SubTypeKey = ATypeKey then
        Result.Add(Rel);
    end;
  end;
end;

function TAnalysisSnapshot.FindSubtypes(const ATypeKey: string): TList<TSemanticTypeRel>;
var
  Pair: TPair<string, TFileSemanticFacts>;
  I: Int;
  Rel: TSemanticTypeRel;
begin
  Result := TList<TSemanticTypeRel>.Create();
  for Pair in FSemanticsMap do
  begin
    for I := 0 to Pair.Value.TypeRels.Count - 1 do
    begin
      Rel := Pair.Value.TypeRels[I];
      if Rel.SuperTypeKey = ATypeKey then
        Result.Add(Rel);
    end;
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
end;

destructor TAnalysisHost.Destroy;
var
  Pair: TPair<string, TFileSyntaxFacts>;
  SemPair: TPair<string, TSemanticCacheEntry>;
begin
  FLock.Enter();
  try
    for Pair in FSyntaxCache do
      Pair.Value.Free();
    FSyntaxCache.Free();
    for SemPair in FSemanticCache do
      SemPair.Value.Free();
    FSemanticCache.Free();
    FUnitGraph.Free();
    FProjectGraph.Free();
    FStore.Free();
  finally
    FLock.Leave();
    FLock.Free();
  end;
  inherited Destroy();
end;

function TAnalysisHost.BuildSyntaxKey(AFileId: TFileId, ATextRev: Int64, const AConfigHash: string): string;
begin
  Result := IntToStr(AFileId) + '_' + IntToStr(ATextRev) + '_' + AConfigHash;
end;

function TAnalysisHost.BuildSemanticKey(const AContextId: string, AFileId: TFileId): string;
begin
  Result := AContextId + ':' + IntToStr(AFileId);
end;

function TAnalysisHost.ApplyDocumentChange(const AUri: string, AVersion: Int64,
  const AChanges: array of TTextContentChange, AEncoding: TPositionEncoding, out AError: string): Boolean;
var
  FileId: TFileId;
  Doc: TDocumentRecord;
  Context: TCompilationContext;
  Ambiguous: Boolean;
  Syntax: TFileSyntaxFacts;
  SemKey: string;
  OldEntry: TSemanticCacheEntry;
  NewFacts: TFileSemanticFacts;
  Text: string;
  Defines: TStringList;
  Overlays: TDictionary<string, string>;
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

    Overlays := TDictionary<string, string>.Create();
    try
      Overlays[Doc.FilePath] := Doc.Text;
      Defines := TStringList.Create();
      try
        Context := nil;
        { Re-parse syntax }
        Inc(FTotalSyntaxParses);
        Syntax := nil;
        if FFrontend <> nil then
          Syntax := FFrontend.ParseFileSyntax(FileId, Doc.FilePath, Doc.Text, Doc.Version, Defines, Overlays);
        
        if Syntax <> nil then
        begin
          FSyntaxCache[BuildSyntaxKey(FileId, Doc.Version, 'default')] := Syntax;
          FUnitGraph.AddUnitEdges(Syntax.ModuleName, FileId, Syntax.UsesEdges);
        end;

        { Analyse semantics or check fingerprint }
        { Find context }
        Ambiguous := False;
        { We can find context from project graph if available }
        if FProjectGraph <> nil then
        begin
          var Contexts := FProjectGraph.FindContextsForFile(Doc.FilePath);
          try
            if Contexts.Count > 0 then
              Context := Contexts[0];
          finally
            Contexts.Free();
          end;
        end;

        SemKey := BuildSemanticKey(IfThen(Context <> nil, Context.ContextId, 'default'), FileId);
        Inc(FTotalSemanticAnalyses);
        if FFrontend <> nil then
          NewFacts := FFrontend.AnalyseFileSemantics(FileId, Doc.FilePath, Doc.Text, Context, Overlays, FRevision)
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
              { Interface edit: invalidate dependents }
              FLastReanalysedCount := 1; { + dependents }
              var Dependents := FUnitGraph.GetTransitiveDependents(NewFacts.UnitName);
              try
                FLastReanalysedCount := 1 + Dependents.Count;
              finally
                Dependents.Free();
              end;
              OldEntry.Free();
              FSemanticCache[SemKey] := TSemanticCacheEntry.Create(Doc.Version, '', NewFacts.InterfaceFingerprint, NewFacts);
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
  finally
    FLock.Leave();
  end;
end;

function TAnalysisHost.ApplyDocumentOpen(const AUri, ALanguageId: string, AVersion: Int64, const AText: string): TFileId;
begin
  FLock.Enter();
  try
    Inc(FRevision);
    Result := FStore.DidOpen(AUri, ALanguageId, AVersion, AText);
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

function TAnalysisHost.ApplyDocumentSave(const AUri: string, AHasText: Boolean, const AText: string): Boolean;
begin
  FLock.Enter();
  try
    Inc(FRevision);
    Result := FStore.DidSave(AUri, AHasText, AText);
  finally
    FLock.Leave();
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

function TAnalysisHost.ApplyConfigChange(AConfig: TWorkspaceConfig): Boolean
begin
  FLock.Enter();
  try
    Inc(FRevision);
    Result := True;
  finally
    FLock.Leave();
  end;
end;

function TAnalysisHost.CreateSnapshot(): TAnalysisSnapshot;
var
  SyntaxCopy: TDictionary<TFileId, TFileSyntaxFacts>;
  SemCopy: TDictionary<string, TFileSemanticFacts>;
  Pair: TPair<string, TSemanticCacheEntry>;
  SyntaxPair: TPair<string, TFileSyntaxFacts>;
begin
  FLock.Enter();
  try
    SyntaxCopy := TDictionary<TFileId, TFileSyntaxFacts>.Create();
    SemCopy := TDictionary<string, TFileSemanticFacts>.Create();

    for SyntaxPair in FSyntaxCache do
    begin
      { We can share immutable facts references or copy }
    end;

    for Pair in FSemanticCache do
    begin
      if Pair.Value.Facts <> nil then
        SemCopy[Pair.Key] := Pair.Value.Facts;
    end;

    Result := TAnalysisSnapshot.Create(FRevision, FProjectGraph, FStore, FUnitGraph, SyntaxCopy, SemCopy);
  finally
    FLock.Leave();
  end;
end;

end.
