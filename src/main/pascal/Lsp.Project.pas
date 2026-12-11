{
  blaise-lsp - Language Server for Blaise (Object Pascal)
  Workspace discovery, PasBuild resolve ingestion, compilation contexts,
  and filesystem watching with mtime-based fallback.
}
unit Lsp.Project;

interface

uses
  SysUtils, StrUtils, Classes, Generics.Collections,
  Json.Types, Json.Parser,
  Xml.Types, Xml.Reader,
  IO.Process, IO.Watch;

type
  { Kind of compilation root represented by a TCompilationContext. }
  TContextKind = (
    ckMain,
    ckTest,
    ckStandalone
  );

  { Resolved compilation inputs for one workspace/module/root combination. }
  TCompilationContext = class
  private
    FContextId: string;
    FWorkspaceRoot: string;
    FModuleName: string;
    FProjectDir: string;
    FProjectType: string;
    FKind: TContextKind;
    FCompilerName: string;
    FCompilerExecutable: string;
    FToolchainRevision: string;
    FTargetOs: string;
    FTargetCpu: string;
    FTarget: string;
    FMainSource: string;
    FSourceDir: string;
    FTestSourceDir: string;
    FResourcesDir: string;
    FTestResourcesDir: string;
    FOutputDir: string;
    FUnitOutputDir: string;
    FTestUnitOutputDir: string;
    FDefines: TStringList;
    FCompilerOptions: TStringList;
    FUnitPaths: TStringList;
    FIncludePaths: TStringList;
    FDependencyModules: TStringList;
    FMissingInputs: TStringList;
    FIsStale: Boolean;
    FIsComplete: Boolean;
  public
    constructor Create;
    function Clone: TCompilationContext;

    property ContextId: string read FContextId write FContextId;
    property WorkspaceRoot: string read FWorkspaceRoot write FWorkspaceRoot;
    property ModuleName: string read FModuleName write FModuleName;
    property ProjectDir: string read FProjectDir write FProjectDir;
    property ProjectType: string read FProjectType write FProjectType;
    property Kind: TContextKind read FKind write FKind;
    property CompilerName: string read FCompilerName write FCompilerName;
    property CompilerExecutable: string read FCompilerExecutable write FCompilerExecutable;
    property ToolchainRevision: string read FToolchainRevision write FToolchainRevision;
    property TargetOs: string read FTargetOs write FTargetOs;
    property TargetCpu: string read FTargetCpu write FTargetCpu;
    property Target: string read FTarget write FTarget;
    property MainSource: string read FMainSource write FMainSource;
    property SourceDir: string read FSourceDir write FSourceDir;
    property TestSourceDir: string read FTestSourceDir write FTestSourceDir;
    property ResourcesDir: string read FResourcesDir write FResourcesDir;
    property TestResourcesDir: string read FTestResourcesDir write FTestResourcesDir;
    property OutputDir: string read FOutputDir write FOutputDir;
    property UnitOutputDir: string read FUnitOutputDir write FUnitOutputDir;
    property TestUnitOutputDir: string read FTestUnitOutputDir write FTestUnitOutputDir;
    property Defines: TStringList read FDefines;
    property CompilerOptions: TStringList read FCompilerOptions;
    property UnitPaths: TStringList read FUnitPaths;
    property IncludePaths: TStringList read FIncludePaths;
    property DependencyModules: TStringList read FDependencyModules;
    property MissingInputs: TStringList read FMissingInputs;
    property IsStale: Boolean read FIsStale write FIsStale;
    property IsComplete: Boolean read FIsComplete write FIsComplete;
  end;

  { Workspace-level settings supplied by the LSP client or CLI. }
  TWorkspaceConfig = class
  private
    FPasBuildExecutable: string;
    FCompilerPath: string;
    FProfiles: TStringList;
    FSelectedModule: string;
    FSelectedContextId: string;
    FLibraryPaths: TStringList;
    FFolderProfiles: TDictionary<string, TStringList>;
  public
    constructor Create;
    destructor Destroy; override;

    { Stores a copy of AProfiles for one workspace folder, keyed by its normalised path. }
    procedure SetFolderProfiles(const AFolderPath: string; AProfiles: TStringList);
    { The profiles stored for a folder, or nil when the folder has no entry. }
    function FindFolderProfiles(const AFolderPath: string): TStringList;

    property PasBuildExecutable: string read FPasBuildExecutable write FPasBuildExecutable;
    property CompilerPath: string read FCompilerPath write FCompilerPath;
    property Profiles: TStringList read FProfiles;
    property SelectedModule: string read FSelectedModule write FSelectedModule;
    property SelectedContextId: string read FSelectedContextId write FSelectedContextId;
    property LibraryPaths: TStringList read FLibraryPaths;
  end;

  { Immutable-style snapshot of all resolved compilation contexts in the workspace. }
  TProjectGraph = class
  private
    FRevision: Int64;
    FContexts: TList<TCompilationContext>;
    FBuildOrder: TStringList;
    FStale: Boolean;
    FLastError: string;
    FWatchedPaths: TStringList;
  public
    constructor Create;
    function FindContextById(const AContextId: string): TCompilationContext;
    function FindContextsForFile(const AFilePath: string): TList<TCompilationContext>;
    function SelectContextForFile(const AFilePath, APreferredContextId: string;
      out AAmbiguous: Boolean): TCompilationContext;
    function CloneAsStale(const AError: string): TProjectGraph;

    property Revision: Int64 read FRevision write FRevision;
    property Contexts: TList<TCompilationContext> read FContexts;
    property BuildOrder: TStringList read FBuildOrder;
    property Stale: Boolean read FStale write FStale;
    property LastError: string read FLastError write FLastError;
    property WatchedPaths: TStringList read FWatchedPaths;
  end;

  { Discovers project.xml manifests, runs pasbuild resolve, and parses its JSON. }
  TProjectLoader = class
  private
    static procedure AddUniqueString(AList: TStringList; const AValue: string);
    static function MakeUniqueContextId(AGraph: TProjectGraph;
      const ABaseId: string): string;
    static function ResolveSourceEntry(const AProjectDir, ASourceDir,
      ARawSourceDir, ARawFile: string): string;
    static procedure ParseModuleObject(AModObj: TJSONObject;
      const AWorkspaceRoot, ADefaultProjectDir: string;
      AOutGraph: TProjectGraph);
  public
    static function FindContainingProjectXml(const AStartPath: string): string;
    static function FindAggregatorProjectXml(const AModuleProjectXml: string): string;
    static function BuildResolveArgs(AConfig: TWorkspaceConfig;
      const AModule: string): TList<string>; overload;
    { Uses the folder's own profiles when AConfig has an entry for AFolderPath,
      else AConfig.Profiles.  An empty AFolderPath never matches an entry. }
    static function BuildResolveArgs(AConfig: TWorkspaceConfig;
      const AModule, AFolderPath: string): TList<string>; overload;
    static function ParseResolveJson(const AJsonText, AWorkspaceRoot: string;
      AOutGraph: TProjectGraph; out AError: string): Boolean;
    static function CreateStandaloneContext(const ADocPath: string;
      AConfig: TWorkspaceConfig): TCompilationContext;
    static function LoadWorkspace(const AWorkspaceFolders: TStringList;
      AConfig: TWorkspaceConfig; APreviousGraph: TProjectGraph): TProjectGraph;
  end;

  { Watches project manifests, source roots and artifacts via IO.Watch.TFileWatcher
    with a graceful FileAge-based RescanChangedPaths fallback. }
  TWorkspaceWatcher = class
  private
    FLock: TCriticalSection;
    FWatcher: TFileWatcher;
    FUseNativeWatch: Boolean;
    FTrackedPaths: TStringList;
    FMtimes: TDictionary<string, Int64>;
    function GetTrackedCount: Int;
  public
    constructor Create;
    destructor Destroy; override;
    function WatchPath(const APath: string): Boolean;
    procedure UnwatchPath(const APath: string);
    procedure SyncWatchedPaths(APaths: TStringList);
    function PollNativeChanges(ATimeoutMs: Int32): TList<TFileChange>;
    function RescanChangedPaths: TList<TFileChange>;
    function PollChanges(ATimeoutMs: Int32): TList<TFileChange>;

    property NativeWatchAvailable: Boolean read FUseNativeWatch;
    property TrackedCount: Int read GetTrackedCount;
  end;

function NormalizeProjectPath(const APath: string): string;
function ResolveProjectPath(const ABaseDir, APath: string): string;
function IsPathUnderDirectory(const AFilePath, ADirPath: string): Boolean;

implementation

{ ---------------------------------------------------------------------------
  Path normalization and matching helpers
  --------------------------------------------------------------------------- }

function IsAsciiDrivePrefix(const APath: string): Boolean;
var
  C: Int;
begin
  Result := False;
  if Length(APath) < 2 then
    Exit;
  C := OrdAt(APath, 0);
  if ((C >= Ord('A')) and (C <= Ord('Z'))) or
     ((C >= Ord('a')) and (C <= Ord('z'))) then
  begin
    if OrdAt(APath, 1) = Ord(':') then
      Result := True;
  end;
end;

function IsKnownTargetOs(const AToken: string): Boolean;
begin
  Result := SameText(AToken, 'linux') or SameText(AToken, 'darwin') or
    SameText(AToken, 'macos') or SameText(AToken, 'windows') or
    SameText(AToken, 'freebsd') or SameText(AToken, 'netbsd') or
    SameText(AToken, 'openbsd') or SameText(AToken, 'dragonfly') or
    SameText(AToken, 'solaris') or SameText(AToken, 'haiku') or
    SameText(AToken, 'android') or SameText(AToken, 'ios');
end;

function IsAbsolutePath(const APath: string): Boolean;
begin
  Result := False;
  if Length(APath) = 0 then
    Exit;
  if (OrdAt(APath, 0) = Ord('/')) or (OrdAt(APath, 0) = Ord('\')) then
  begin
    Result := True;
    Exit;
  end;
  if IsAsciiDrivePrefix(APath) and (Length(APath) >= 3) and
     ((OrdAt(APath, 2) = Ord('/')) or (OrdAt(APath, 2) = Ord('\'))) then
    Result := True;
end;

function NormalizeProjectPath(const APath: string): string;
var
  S, Prefix, Seg: string;
  IsAbs: Boolean;
  Parts: TList<string>;
  Stack: TList<string>;
  I: Int;
begin
  S := Trim(APath);
  if S = '' then
  begin
    Result := '';
    Exit;
  end;

  S := ReplaceAll(S, '\', '/');
  Prefix := '';
  IsAbs := False;

  if IsAsciiDrivePrefix(S) then
  begin
    Prefix := Copy(S, 0, 2);
    S := Copy(S, 2, Length(S) - 2);
    if (Length(S) > 0) and (OrdAt(S, 0) = Ord('/')) then
    begin
      IsAbs := True;
      S := Copy(S, 1, Length(S) - 1);
    end;
  end
  else if (Length(S) > 0) and (OrdAt(S, 0) = Ord('/')) then
  begin
    IsAbs := True;
    S := Copy(S, 1, Length(S) - 1);
  end;

  Parts := SplitChar(S, Ord('/'));
  Stack := TList<string>.Create();
  for I := 0 to Parts.Count - 1 do
  begin
    Seg := Parts[I];
    if (Seg = '') or (Seg = '.') then
      Continue;
    if Seg = '..' then
    begin
      if (Stack.Count > 0) and (Stack[Stack.Count - 1] <> '..') then
        Stack.Delete(Stack.Count - 1)
      else if not IsAbs then
        Stack.Add('..');
    end
    else
      Stack.Add(Seg);
  end;

  if IsAbs then
  begin
    if Stack.Count = 0 then
      Result := Prefix + '/'
    else
      Result := Prefix + '/' + JoinList(Stack, '/');
  end
  else
  begin
    if Stack.Count = 0 then
    begin
      if Prefix <> '' then
        Result := Prefix + '.'
      else
        Result := '.';
    end
    else
      Result := Prefix + JoinList(Stack, '/');
  end;
end;

function ResolveProjectPath(const ABaseDir, APath: string): string;
var
  P, B: string;
begin
  P := Trim(APath);
  if P = '' then
  begin
    Result := '';
    Exit;
  end;
  if IsAbsolutePath(P) then
  begin
    Result := NormalizeProjectPath(P);
    Exit;
  end;
  B := Trim(ABaseDir);
  if B = '' then
  begin
    Result := NormalizeProjectPath(P);
    Exit;
  end;
  Result := NormalizeProjectPath(B + '/' + P);
end;

function ParentDirectory(const ADir: string): string;
var
  Norm: string;
  I, LastSlash: Int;
begin
  Norm := NormalizeProjectPath(ADir);
  if (Norm = '') or (Norm = '/') or (Norm = '.') then
  begin
    Result := '';
    Exit;
  end;

  LastSlash := -1;
  I := Length(Norm) - 1;
  while I >= 0 do
  begin
    if OrdAt(Norm, I) = Ord('/') then
    begin
      LastSlash := I;
      Break;
    end;
    I := I - 1;
  end;

  if LastSlash < 0 then
    Result := ''
  else if LastSlash = 0 then
    Result := '/'
  else if (LastSlash = 2) and IsAsciiDrivePrefix(Norm) then
    Result := Copy(Norm, 0, 3)
  else
    Result := Copy(Norm, 0, LastSlash);
end;

function IsPathUnderDirectory(const AFilePath, ADirPath: string): Boolean;
var
  F, D: string;
begin
  F := NormalizeProjectPath(AFilePath);
  D := NormalizeProjectPath(ADirPath);
  if (F = '') or (D = '') then
  begin
    Result := False;
    Exit;
  end;
  if SameFileName(F, D) then
  begin
    Result := True;
    Exit;
  end;
  if D = '/' then
  begin
    Result := (Length(F) > 0) and (OrdAt(F, 0) = Ord('/'));
    Exit;
  end;
  if Length(F) <= Length(D) then
  begin
    Result := False;
    Exit;
  end;
  if OrdAt(F, Length(D)) <> Ord('/') then
  begin
    Result := False;
    Exit;
  end;
  Result := SameFileName(Copy(F, 0, Length(D)), D);
end;

{ ---------------------------------------------------------------------------
  Safe JSON reading helpers
  --------------------------------------------------------------------------- }

function JsonGetString(AObj: TJSONObject; const AKey: string;
  const ADefault: string = ''): string;
var
  Node: TJSONData;
begin
  Result := ADefault;
  if AObj = nil then
    Exit;
  Node := AObj.Find(AKey);
  if (Node <> nil) and (Node.JSONType = jtString) then
    Result := Node.AsString;
end;

function JsonGetObject(AObj: TJSONObject; const AKey: string): TJSONObject;
var
  Node: TJSONData;
begin
  Result := nil;
  if AObj = nil then
    Exit;
  Node := AObj.Find(AKey);
  if (Node <> nil) and (Node.JSONType = jtObject) then
    Result := TJSONObject(Node);
end;

function JsonGetArray(AObj: TJSONObject; const AKey: string): TJSONArray;
var
  Node: TJSONData;
begin
  Result := nil;
  if AObj = nil then
    Exit;
  Node := AObj.Find(AKey);
  if (Node <> nil) and (Node.JSONType = jtArray) then
    Result := TJSONArray(Node);
end;

procedure JsonCopyStringArray(AArr: TJSONArray; ADest: TStringList;
  const ABaseDir: string; AResolvePaths: Boolean);
var
  I: Int;
  Item: TJSONData;
  Val: string;
begin
  if (AArr = nil) or (ADest = nil) then
    Exit;
  for I := 0 to AArr.Count - 1 do
  begin
    Item := AArr.Items[I];
    if (Item <> nil) and (Item.JSONType = jtString) then
    begin
      Val := Trim(Item.AsString);
      if Val <> '' then
      begin
        if AResolvePaths then
          Val := ResolveProjectPath(ABaseDir, Val);
        if Val <> '' then
          ADest.Add(Val);
      end;
    end;
  end;
end;

{ ---------------------------------------------------------------------------
  TCompilationContext
  --------------------------------------------------------------------------- }

constructor TCompilationContext.Create;
begin
  inherited Create();
  FKind := ckMain;
  FDefines := TStringList.Create();
  FCompilerOptions := TStringList.Create();
  FUnitPaths := TStringList.Create();
  FIncludePaths := TStringList.Create();
  FDependencyModules := TStringList.Create();
  FMissingInputs := TStringList.Create();
  FIsStale := False;
  FIsComplete := False;
end;

function TCompilationContext.Clone: TCompilationContext;
begin
  Result := TCompilationContext.Create();
  Result.FContextId := FContextId;
  Result.FWorkspaceRoot := FWorkspaceRoot;
  Result.FModuleName := FModuleName;
  Result.FProjectDir := FProjectDir;
  Result.FProjectType := FProjectType;
  Result.FKind := FKind;
  Result.FCompilerName := FCompilerName;
  Result.FCompilerExecutable := FCompilerExecutable;
  Result.FToolchainRevision := FToolchainRevision;
  Result.FTargetOs := FTargetOs;
  Result.FTargetCpu := FTargetCpu;
  Result.FTarget := FTarget;
  Result.FMainSource := FMainSource;
  Result.FSourceDir := FSourceDir;
  Result.FTestSourceDir := FTestSourceDir;
  Result.FResourcesDir := FResourcesDir;
  Result.FTestResourcesDir := FTestResourcesDir;
  Result.FOutputDir := FOutputDir;
  Result.FUnitOutputDir := FUnitOutputDir;
  Result.FTestUnitOutputDir := FTestUnitOutputDir;
  Result.FDefines.AddStrings(FDefines);
  Result.FCompilerOptions.AddStrings(FCompilerOptions);
  Result.FUnitPaths.AddStrings(FUnitPaths);
  Result.FIncludePaths.AddStrings(FIncludePaths);
  Result.FDependencyModules.AddStrings(FDependencyModules);
  Result.FMissingInputs.AddStrings(FMissingInputs);
  Result.FIsStale := FIsStale;
  Result.FIsComplete := FIsComplete;
end;

{ ---------------------------------------------------------------------------
  TWorkspaceConfig
  --------------------------------------------------------------------------- }

{ The key a folder's profiles are stored under: the same normalisation
  LoadWorkspace applies to a workspace folder. }
function FolderProfileKey(const AFolderPath: string): string;
var
  Folder: string;
begin
  Folder := Trim(AFolderPath);
  if Folder = '' then
  begin
    Result := '';
    Exit;
  end;
  if not IsAbsolutePath(Folder) then
    Folder := ExpandFileName(Folder);
  Result := NormalizeProjectPath(Folder);
end;

constructor TWorkspaceConfig.Create;
begin
  inherited Create();
  FPasBuildExecutable := 'pasbuild';
  FCompilerPath := '';
  FProfiles := TStringList.Create();
  FSelectedModule := '';
  FSelectedContextId := '';
  FLibraryPaths := TStringList.Create();
  FFolderProfiles := TDictionary<string, TStringList>.Create();
end;

destructor TWorkspaceConfig.Destroy;
var
  OwnedLists: TList<TStringList>;
  L: TStringList;
begin
  { The stored lists are private copies made by SetFolderProfiles. }
  OwnedLists := FFolderProfiles.Values();
  try
    for L in OwnedLists do
      L.Free();
  finally
    OwnedLists.Free();
  end;
  FFolderProfiles.Free();
  inherited Destroy();
end;

procedure TWorkspaceConfig.SetFolderProfiles(const AFolderPath: string;
  AProfiles: TStringList);
var
  Key: string;
  Copy: TStringList;
begin
  Key := FolderProfileKey(AFolderPath);
  if Key = '' then
    Exit;
  Copy := TStringList.Create();
  if Assigned(AProfiles) then
    Copy.AddStrings(AProfiles);
  FFolderProfiles[Key] := Copy;
end;

function TWorkspaceConfig.FindFolderProfiles(const AFolderPath: string): TStringList;
var
  Key: string;
  Found: TStringList;
begin
  Result := nil;
  Key := FolderProfileKey(AFolderPath);
  if Key = '' then
    Exit;
  if FFolderProfiles.TryGetValue(Key, Found) then
    Result := Found;
end;

{ ---------------------------------------------------------------------------
  TProjectGraph
  --------------------------------------------------------------------------- }

constructor TProjectGraph.Create;
begin
  inherited Create();
  FRevision := 0;
  FContexts := TList<TCompilationContext>.Create();
  FBuildOrder := TStringList.Create();
  FStale := False;
  FLastError := '';
  FWatchedPaths := TStringList.Create();
end;

function TProjectGraph.FindContextById(const AContextId: string): TCompilationContext;
var
  I: Int;
begin
  Result := nil;
  if AContextId = '' then
    Exit;
  for I := 0 to FContexts.Count - 1 do
  begin
    if FContexts[I].ContextId = AContextId then
    begin
      Result := FContexts[I];
      Exit;
    end;
  end;
end;

{ Score how closely ACtx owns ANormFile.
  0 = not a candidate
  2 = matched via UnitPaths or IncludePaths (search path / dependency)
  4 = under the context's primary owning root (SourceDir/ResourcesDir for ckMain,
      TestSourceDir/TestResourcesDir for ckTest, SourceDir/ProjectDir for ckStandalone)
  5 = exact match to ACtx.MainSource }
procedure ScoreContextForFile(ACtx: TCompilationContext; const ANormFile: string;
  out ATier: Int; out AMatchDepth: Int);
var
  I: Int;
  DirNorm: string;
  InTestRoot: Boolean;
begin
  ATier := 0;
  AMatchDepth := 0;
  if (ACtx = nil) or (ANormFile = '') then
    Exit;

  { Tier 5: exact match to main / test entry source }
  if (ACtx.MainSource <> '') and
     SameFileName(ANormFile, NormalizeProjectPath(ACtx.MainSource)) then
  begin
    ATier := 5;
    AMatchDepth := Length(ANormFile);
    Exit;
  end;

  { Tier 4: owning root matching the context kind }
  if ACtx.Kind = ckTest then
  begin
    if (ACtx.TestSourceDir <> '') and
       IsPathUnderDirectory(ANormFile, ACtx.TestSourceDir) then
    begin
      ATier := 4;
      AMatchDepth := Length(NormalizeProjectPath(ACtx.TestSourceDir));
      Exit;
    end;
    if (ACtx.TestResourcesDir <> '') and
       IsPathUnderDirectory(ANormFile, ACtx.TestResourcesDir) then
    begin
      ATier := 4;
      AMatchDepth := Length(NormalizeProjectPath(ACtx.TestResourcesDir));
      Exit;
    end;
  end
  else if ACtx.Kind = ckMain then
  begin
    InTestRoot :=
      ((ACtx.TestSourceDir <> '') and IsPathUnderDirectory(ANormFile, ACtx.TestSourceDir)) or
      ((ACtx.TestResourcesDir <> '') and IsPathUnderDirectory(ANormFile, ACtx.TestResourcesDir));
    if not InTestRoot then
    begin
      if (ACtx.SourceDir <> '') and IsPathUnderDirectory(ANormFile, ACtx.SourceDir) then
      begin
        ATier := 4;
        AMatchDepth := Length(NormalizeProjectPath(ACtx.SourceDir));
        Exit;
      end;
      if (ACtx.ResourcesDir <> '') and IsPathUnderDirectory(ANormFile, ACtx.ResourcesDir) then
      begin
        ATier := 4;
        AMatchDepth := Length(NormalizeProjectPath(ACtx.ResourcesDir));
        Exit;
      end;
    end;
  end
  else if ACtx.Kind = ckStandalone then
  begin
    if (ACtx.SourceDir <> '') and IsPathUnderDirectory(ANormFile, ACtx.SourceDir) then
    begin
      ATier := 4;
      AMatchDepth := Length(NormalizeProjectPath(ACtx.SourceDir));
      Exit;
    end;
    if (ACtx.ProjectDir <> '') and IsPathUnderDirectory(ANormFile, ACtx.ProjectDir) then
    begin
      ATier := 4;
      AMatchDepth := Length(NormalizeProjectPath(ACtx.ProjectDir));
      Exit;
    end;
  end;

  { Tier 2: search-path membership (UnitPaths and IncludePaths) }
  for I := 0 to ACtx.UnitPaths.Count - 1 do
  begin
    DirNorm := NormalizeProjectPath(ACtx.UnitPaths[I]);
    if (DirNorm <> '') and IsPathUnderDirectory(ANormFile, DirNorm) then
    begin
      if (ATier < 2) or (Length(DirNorm) > AMatchDepth) then
      begin
        ATier := 2;
        AMatchDepth := Length(DirNorm);
      end;
    end;
  end;

  for I := 0 to ACtx.IncludePaths.Count - 1 do
  begin
    DirNorm := NormalizeProjectPath(ACtx.IncludePaths[I]);
    if (DirNorm <> '') and IsPathUnderDirectory(ANormFile, DirNorm) then
    begin
      if (ATier < 2) or (Length(DirNorm) > AMatchDepth) then
      begin
        ATier := 2;
        AMatchDepth := Length(DirNorm);
      end;
    end;
  end;
end;

function TProjectGraph.FindContextsForFile(const AFilePath: string): TList<TCompilationContext>;
var
  NormFile: string;
  I, Tier, Depth: Int;
begin
  Result := TList<TCompilationContext>.Create();
  NormFile := NormalizeProjectPath(AFilePath);
  if NormFile = '' then
    Exit;

  for I := 0 to FContexts.Count - 1 do
  begin
    ScoreContextForFile(FContexts[I], NormFile, Tier, Depth);
    if Tier > 0 then
      Result.Add(FContexts[I]);
  end;
end;

function TProjectGraph.SelectContextForFile(const AFilePath,
  APreferredContextId: string; out AAmbiguous: Boolean): TCompilationContext;
var
  NormFile: string;
  Candidates: TList<TCompilationContext>;
  I, Tier, Depth: Int;
  BestTier, BestDepth, BestCount: Int;
  BestCtx, Ctx: TCompilationContext;
begin
  Result := nil;
  AAmbiguous := False;
  NormFile := NormalizeProjectPath(AFilePath);
  if NormFile = '' then
    Exit;

  Candidates := FindContextsForFile(NormFile);
  if Candidates.Count = 0 then
    Exit;

  { 1. Explicit preferred context wins whenever it is viable for this file. }
  if APreferredContextId <> '' then
  begin
    for I := 0 to Candidates.Count - 1 do
    begin
      if Candidates[I].ContextId = APreferredContextId then
      begin
        Result := Candidates[I];
        AAmbiguous := False;
        Exit;
      end;
    end;
  end;

  { 2. Rank viable contexts by owning-root specificity (main vs test root,
       then deepest matching root directory). A tie at the top signals ambiguity. }
  BestTier := -1;
  BestDepth := -1;
  BestCount := 0;
  BestCtx := nil;

  for I := 0 to Candidates.Count - 1 do
  begin
    Ctx := Candidates[I];
    ScoreContextForFile(Ctx, NormFile, Tier, Depth);
    if (Tier > BestTier) or ((Tier = BestTier) and (Depth > BestDepth)) then
    begin
      BestTier := Tier;
      BestDepth := Depth;
      BestCtx := Ctx;
      BestCount := 1;
    end
    else if (Tier = BestTier) and (Depth = BestDepth) then
    begin
      BestCount := BestCount + 1;
    end;
  end;

  Result := BestCtx;
  AAmbiguous := BestCount > 1;
end;

function TProjectGraph.CloneAsStale(const AError: string): TProjectGraph;
var
  I: Int;
  ClonedCtx: TCompilationContext;
begin
  Result := TProjectGraph.Create();
  Result.FRevision := FRevision;
  Result.FStale := True;
  Result.FLastError := AError;
  Result.FBuildOrder.AddStrings(FBuildOrder);
  Result.FWatchedPaths.AddStrings(FWatchedPaths);
  for I := 0 to FContexts.Count - 1 do
  begin
    ClonedCtx := FContexts[I].Clone();
    ClonedCtx.IsStale := True;
    Result.FContexts.Add(ClonedCtx);
  end;
end;

{ ---------------------------------------------------------------------------
  TProjectLoader
  --------------------------------------------------------------------------- }

static procedure TProjectLoader.AddUniqueString(AList: TStringList;
  const AValue: string);
var
  I: Int;
begin
  if (AList = nil) or (AValue = '') then
    Exit;
  for I := 0 to AList.Count - 1 do
    if SameFileName(AList[I], AValue) then
      Exit;
  AList.Add(AValue);
end;

static function TProjectLoader.MakeUniqueContextId(AGraph: TProjectGraph;
  const ABaseId: string): string;
var
  Candidate: string;
  Suffix: Int;
begin
  Candidate := ABaseId;
  Suffix := 2;
  while (AGraph <> nil) and (AGraph.FindContextById(Candidate) <> nil) do
  begin
    Candidate := ABaseId + '#' + IntToStr(Suffix);
    Suffix := Suffix + 1;
  end;
  Result := Candidate;
end;

static function TProjectLoader.ResolveSourceEntry(const AProjectDir, ASourceDir,
  ARawSourceDir, ARawFile: string): string;
var
  NormFile, NormRawDir: string;
begin
  if Trim(ARawFile) = '' then
  begin
    Result := '';
    Exit;
  end;
  if IsAbsolutePath(ARawFile) then
  begin
    Result := NormalizeProjectPath(ARawFile);
    Exit;
  end;
  NormFile := NormalizeProjectPath(ARawFile);
  NormRawDir := NormalizeProjectPath(ARawSourceDir);
  if (NormRawDir <> '') and (NormRawDir <> '.') and
     StartsStr(NormRawDir + '/', NormFile) then
  begin
    Result := ResolveProjectPath(AProjectDir, NormFile);
    Exit;
  end;
  if ASourceDir <> '' then
    Result := ResolveProjectPath(ASourceDir, NormFile)
  else
    Result := ResolveProjectPath(AProjectDir, NormFile);
end;

static function TProjectLoader.FindContainingProjectXml(
  const AStartPath: string): string;
var
  P, Dir, Parent, Candidate: string;
begin
  Result := '';
  P := Trim(AStartPath);
  if P = '' then
    Exit;

  if not IsAbsolutePath(P) then
    P := ExpandFileName(P);
  P := NormalizeProjectPath(P);

  if DirectoryExists(P) then
    Dir := P
  else if FileExists(P) then
    Dir := ParentDirectory(P)
  else
  begin
    { Path does not exist on disk yet: if it looks like a file name, start from
      its parent directory; otherwise walk up from the path itself. }
    if ExtractFileExt(P) <> '' then
      Dir := ParentDirectory(P)
    else
      Dir := P;
  end;

  while Dir <> '' do
  begin
    Candidate := ResolveProjectPath(Dir, 'project.xml');
    if FileExists(Candidate) then
    begin
      Result := Candidate;
      Exit;
    end;
    Parent := ParentDirectory(Dir);
    if (Parent = '') or SameFileName(Parent, Dir) then
      Break;
    Dir := Parent;
  end;
end;

function AggregatorDeclaresModule(const ACandidateXml, ATargetModuleDir: string): Boolean;
var
  XmlText: string;
  Doc: TXMLDocument;
  ModulesElem, ModElem: TXMLElement;
  ModList: TList<TXMLElement>;
  CandidateDir, RelModPath, DeclaredDir: string;
  I: Int;
begin
  Result := False;
  if not FileExists(ACandidateXml) then
    Exit;
  CandidateDir := ParentDirectory(ACandidateXml);
  try
    XmlText := ReadFile(ACandidateXml);
    if Trim(XmlText) = '' then
      Exit;
    Doc := GetXML(XmlText);
    if (Doc = nil) or (Doc.Root = nil) then
      Exit;
    ModulesElem := Doc.Root.Find('modules');
    if ModulesElem = nil then
      Exit;
    ModList := ModulesElem.Elements('module');
    for I := 0 to ModList.Count - 1 do
    begin
      ModElem := ModList[I];
      RelModPath := Trim(ModElem.Text);
      if RelModPath <> '' then
      begin
        DeclaredDir := ResolveProjectPath(CandidateDir, RelModPath);
        if SameFileName(DeclaredDir, ATargetModuleDir) then
        begin
          Result := True;
          Exit;
        end;
      end;
    end;
  except
    on E: Exception do
      Result := False;
  end;
end;

static function TProjectLoader.FindAggregatorProjectXml(
  const AModuleProjectXml: string): string;
var
  ModXml, TargetDir, AncestorDir, Parent, CandidateXml: string;
begin
  Result := '';
  ModXml := Trim(AModuleProjectXml);
  if ModXml = '' then
    Exit;
  if not IsAbsolutePath(ModXml) then
    ModXml := ExpandFileName(ModXml);
  ModXml := NormalizeProjectPath(ModXml);
  if not FileExists(ModXml) then
    Exit;

  TargetDir := ParentDirectory(ModXml);
  AncestorDir := ParentDirectory(TargetDir);

  while AncestorDir <> '' do
  begin
    CandidateXml := ResolveProjectPath(AncestorDir, 'project.xml');
    if FileExists(CandidateXml) then
    begin
      if AggregatorDeclaresModule(CandidateXml, TargetDir) then
      begin
        Result := CandidateXml;
        { Keep walking upward in case a grandparent aggregates this aggregator. }
        TargetDir := AncestorDir;
      end;
    end;
    Parent := ParentDirectory(AncestorDir);
    if (Parent = '') or SameFileName(Parent, AncestorDir) then
      Break;
    AncestorDir := Parent;
  end;
end;

static function TProjectLoader.BuildResolveArgs(AConfig: TWorkspaceConfig;
  const AModule: string): TList<string>;
begin
  Result := BuildResolveArgs(AConfig, AModule, '');
end;

static function TProjectLoader.BuildResolveArgs(AConfig: TWorkspaceConfig;
  const AModule, AFolderPath: string): TList<string>;
var
  ProfileSource: TStringList;
  ProfileList: TList<string>;
  I: Int;
  P, EffectiveModule: string;
begin
  Result := TList<string>.Create();
  Result.Add('resolve');

  if Assigned(AConfig) then
  begin
    ProfileSource := AConfig.FindFolderProfiles(AFolderPath);
    if ProfileSource = nil then
      ProfileSource := AConfig.Profiles;

    if Assigned(ProfileSource) and (ProfileSource.Count > 0) then
    begin
      ProfileList := TList<string>.Create();
      for I := 0 to ProfileSource.Count - 1 do
      begin
        P := Trim(ProfileSource[I]);
        if P <> '' then
          ProfileList.Add(P);
      end;
      if ProfileList.Count > 0 then
      begin
        Result.Add('-p');
        Result.Add(JoinList(ProfileList, ','));
      end;
    end;

    if Trim(AConfig.CompilerPath) <> '' then
    begin
      Result.Add('--compiler');
      Result.Add(Trim(AConfig.CompilerPath));
    end;
  end;

  EffectiveModule := Trim(AModule);
  if (EffectiveModule = '') and Assigned(AConfig) then
    EffectiveModule := Trim(AConfig.SelectedModule);

  if EffectiveModule <> '' then
  begin
    Result.Add('-m');
    Result.Add(EffectiveModule);
  end;
end;

static procedure TProjectLoader.ParseModuleObject(AModObj: TJSONObject;
  const AWorkspaceRoot, ADefaultProjectDir: string;
  AOutGraph: TProjectGraph);
var
  ProjObj, CompilerObj, DirsObj, OutObj, TestObj, DepObj: TJSONObject;
  DefinesArr, UnitPathsArr, IncPathsArr, OptsArr, DepsArr: TJSONArray;
  TestUnitPathsArr, TestIncPathsArr, TestDefinesArr, TestOptsArr: TJSONArray;
  ModuleName, SafeModName, ProjectType, RawProjectDir, ProjectDir: string;
  RawMainSource, CompilerName, CompilerExec, ToolchainRev: string;
  Target, TargetOs, TargetCpu: string;
  RawSrcDir, RawTestSrcDir, RawResDir, RawTestResDir: string;
  SourceDir, TestSourceDir, ResourcesDir, TestResourcesDir: string;
  OutputDir, UnitOutputDir, RawTestSource, DepName, DepPath: string;
  TestUnitOutDir: string;
  TargetLeft, TargetRight: string;
  DashPos, I: Int;
  MainCtx, TestCtx: TCompilationContext;
  DepModules: TStringList;
  EffectiveWsRoot: string;
begin
  if (AModObj = nil) or (AOutGraph = nil) then
    Exit;

  TestUnitOutDir := '';

  ProjObj := JsonGetObject(AModObj, 'project');
  if ProjObj <> nil then
  begin
    ModuleName := JsonGetString(ProjObj, 'name');
    ProjectType := JsonGetString(ProjObj, 'projectType');
    RawProjectDir := JsonGetString(ProjObj, 'projectDir');
    RawMainSource := JsonGetString(ProjObj, 'mainSource');
  end
  else
  begin
    ModuleName := JsonGetString(AModObj, 'name');
    ProjectType := JsonGetString(AModObj, 'projectType');
    RawProjectDir := JsonGetString(AModObj, 'projectDir');
    RawMainSource := JsonGetString(AModObj, 'mainSource');
  end;

  if RawProjectDir = '' then
    RawProjectDir := ADefaultProjectDir;
  ProjectDir := NormalizeProjectPath(RawProjectDir);

  if AWorkspaceRoot <> '' then
    EffectiveWsRoot := NormalizeProjectPath(AWorkspaceRoot)
  else
    EffectiveWsRoot := ProjectDir;

  if SameText(ProjectType, 'pom') then
    Exit;

  CompilerObj := JsonGetObject(AModObj, 'compiler');
  if CompilerObj = nil then
    Exit;

  CompilerName := JsonGetString(CompilerObj, 'compilerName');
  { Filter strictly to Blaise projects using backend compiler identity. }
  if not SameText(CompilerName, 'blaise') then
    Exit;

  CompilerExec := JsonGetString(CompilerObj, 'executable');
  ToolchainRev := JsonGetString(CompilerObj, 'toolchainRevision');
  if ToolchainRev = '' then
    ToolchainRev := JsonGetString(CompilerObj, 'version');
  if ToolchainRev = '' then
    ToolchainRev := JsonGetString(CompilerObj, 'revision');

  Target := JsonGetString(CompilerObj, 'target');
  TargetOs := JsonGetString(CompilerObj, 'targetOs');
  TargetCpu := JsonGetString(CompilerObj, 'targetCpu');

  if (Target = '') and (TargetCpu <> '') and (TargetOs <> '') then
    Target := TargetOs + '-' + TargetCpu
  else if (Target <> '') and ((TargetCpu = '') or (TargetOs = '')) then
  begin
    { The resolver emits the canonical os-cpu form ('linux-x86_64'); older
      results may carry cpu-os ('x86_64-linux'). Match the known-OS segment
      and default to the canonical order when neither side is recognized. }
    DashPos := Pos('-', Target);
    if (DashPos > 0) and (DashPos < Length(Target) - 1) then
    begin
      TargetLeft := Copy(Target, 0, DashPos);
      TargetRight := Copy(Target, DashPos + 1, Length(Target) - DashPos - 1);
      if IsKnownTargetOs(TargetLeft) or not IsKnownTargetOs(TargetRight) then
      begin
        if TargetOs = '' then
          TargetOs := TargetLeft;
        if TargetCpu = '' then
          TargetCpu := TargetRight;
      end
      else
      begin
        if TargetCpu = '' then
          TargetCpu := TargetLeft;
        if TargetOs = '' then
          TargetOs := TargetRight;
      end;
    end;
  end;

  OptsArr := JsonGetArray(CompilerObj, 'options');
  if OptsArr = nil then
    OptsArr := JsonGetArray(CompilerObj, 'compilerOptions');
  if OptsArr = nil then
    OptsArr := JsonGetArray(AModObj, 'compilerOptions');

  DirsObj := JsonGetObject(AModObj, 'directories');
  RawSrcDir := JsonGetString(DirsObj, 'source');
  RawTestSrcDir := JsonGetString(DirsObj, 'testSource');
  RawResDir := JsonGetString(DirsObj, 'resources');
  RawTestResDir := JsonGetString(DirsObj, 'testResources');

  SourceDir := ResolveProjectPath(ProjectDir, RawSrcDir);
  TestSourceDir := ResolveProjectPath(ProjectDir, RawTestSrcDir);
  ResourcesDir := ResolveProjectPath(ProjectDir, RawResDir);
  TestResourcesDir := ResolveProjectPath(ProjectDir, RawTestResDir);

  OutObj := JsonGetObject(AModObj, 'output');
  OutputDir := ResolveProjectPath(ProjectDir, JsonGetString(OutObj, 'directory'));
  UnitOutputDir := ResolveProjectPath(ProjectDir, JsonGetString(OutObj, 'unitDirectory'));

  DefinesArr := JsonGetArray(AModObj, 'defines');
  UnitPathsArr := JsonGetArray(AModObj, 'unitPaths');
  IncPathsArr := JsonGetArray(AModObj, 'includePaths');

  DepModules := TStringList.Create();
  DepsArr := JsonGetArray(AModObj, 'dependencies');
  if DepsArr <> nil then
  begin
    for I := 0 to DepsArr.Count - 1 do
    begin
      if (DepsArr.Items[I] <> nil) and (DepsArr.Items[I].JSONType = jtObject) then
      begin
        DepObj := TJSONObject(DepsArr.Items[I]);
        DepName := JsonGetString(DepObj, 'name');
        if DepName <> '' then
          DepModules.Add(DepName);
        DepPath := ResolveProjectPath(ProjectDir, JsonGetString(DepObj, 'unitDir'));
        AddUniqueString(AOutGraph.WatchedPaths, DepPath);
        DepPath := ResolveProjectPath(ProjectDir, JsonGetString(DepObj, 'sourceDir'));
        AddUniqueString(AOutGraph.WatchedPaths, DepPath);
      end;
    end;
  end;

  SafeModName := Trim(ModuleName);
  if SafeModName = '' then
    SafeModName := 'default';

  { ---- Main compilation context ---- }
  MainCtx := TCompilationContext.Create();
  MainCtx.ContextId := MakeUniqueContextId(AOutGraph, SafeModName + ':main');
  MainCtx.WorkspaceRoot := EffectiveWsRoot;
  MainCtx.ModuleName := ModuleName;
  MainCtx.ProjectDir := ProjectDir;
  MainCtx.ProjectType := ProjectType;
  MainCtx.Kind := ckMain;
  MainCtx.CompilerName := CompilerName;
  MainCtx.CompilerExecutable := CompilerExec;
  MainCtx.ToolchainRevision := ToolchainRev;
  MainCtx.TargetOs := TargetOs;
  MainCtx.TargetCpu := TargetCpu;
  MainCtx.Target := Target;
  MainCtx.MainSource := ResolveSourceEntry(ProjectDir, SourceDir, RawSrcDir, RawMainSource);
  MainCtx.SourceDir := SourceDir;
  MainCtx.TestSourceDir := TestSourceDir;
  MainCtx.ResourcesDir := ResourcesDir;
  MainCtx.TestResourcesDir := TestResourcesDir;
  MainCtx.OutputDir := OutputDir;
  MainCtx.UnitOutputDir := UnitOutputDir;

  JsonCopyStringArray(DefinesArr, MainCtx.Defines, '', False);
  JsonCopyStringArray(OptsArr, MainCtx.CompilerOptions, '', False);
  JsonCopyStringArray(UnitPathsArr, MainCtx.UnitPaths, ProjectDir, True);
  JsonCopyStringArray(IncPathsArr, MainCtx.IncludePaths, ProjectDir, True);
  MainCtx.DependencyModules.AddStrings(DepModules);

  { Report missing structured resolver inputs (never execute commandLine). }
  if CompilerExec = '' then
    MainCtx.MissingInputs.Add('compiler.executable');
  if Target = '' then
    MainCtx.MissingInputs.Add('compiler.target');
  if TargetOs = '' then
    MainCtx.MissingInputs.Add('compiler.targetOs');
  if TargetCpu = '' then
    MainCtx.MissingInputs.Add('compiler.targetCpu');
  if OptsArr = nil then
    MainCtx.MissingInputs.Add('compiler.options');
  if SameText(ProjectType, 'application') and (MainCtx.MainSource = '') then
    MainCtx.MissingInputs.Add('project.mainSource');
  MainCtx.IsComplete := (MainCtx.MissingInputs.Count = 0);

  AOutGraph.Contexts.Add(MainCtx);

  { ---- Separate Test compilation context ---- }
  TestObj := JsonGetObject(AModObj, 'test');
  if TestObj <> nil then
  begin
    RawTestSource := JsonGetString(TestObj, 'testSource');
    TestUnitPathsArr := JsonGetArray(TestObj, 'unitPaths');
    TestIncPathsArr := JsonGetArray(TestObj, 'includePaths');
    TestDefinesArr := JsonGetArray(TestObj, 'defines');
    TestOptsArr := JsonGetArray(TestObj, 'compilerOptions');
    if TestOptsArr = nil then
      TestOptsArr := JsonGetArray(TestObj, 'options');

    if (RawTestSource <> '') or (TestUnitPathsArr <> nil) or
       (TestIncPathsArr <> nil) or (TestDefinesArr <> nil) or
       (TestOptsArr <> nil) then
    begin
      TestCtx := TCompilationContext.Create();
      TestCtx.ContextId := MakeUniqueContextId(AOutGraph, SafeModName + ':test');
      TestCtx.WorkspaceRoot := EffectiveWsRoot;
      TestCtx.ModuleName := ModuleName;
      TestCtx.ProjectDir := ProjectDir;
      TestCtx.ProjectType := ProjectType;
      TestCtx.Kind := ckTest;
      TestCtx.CompilerName := CompilerName;
      TestCtx.CompilerExecutable := CompilerExec;
      TestCtx.ToolchainRevision := ToolchainRev;
      TestCtx.TargetOs := TargetOs;
      TestCtx.TargetCpu := TargetCpu;
      TestCtx.Target := Target;
      TestCtx.MainSource := ResolveSourceEntry(ProjectDir, TestSourceDir,
        RawTestSrcDir, RawTestSource);
      TestCtx.SourceDir := SourceDir;
      TestCtx.TestSourceDir := TestSourceDir;
      TestCtx.ResourcesDir := ResourcesDir;
      TestCtx.TestResourcesDir := TestResourcesDir;
      TestCtx.OutputDir := OutputDir;
      TestCtx.UnitOutputDir := UnitOutputDir;
      TestCtx.TestUnitOutputDir := ResolveProjectPath(ProjectDir,
        JsonGetString(TestObj, 'unitOutputDirectory'));
      if TestCtx.TestUnitOutputDir = '' then
        TestCtx.TestUnitOutputDir := UnitOutputDir;
      TestUnitOutDir := TestCtx.TestUnitOutputDir;
      TestCtx.DependencyModules.AddStrings(DepModules);

      if CompilerExec = '' then
        TestCtx.MissingInputs.Add('compiler.executable');
      if Target = '' then
        TestCtx.MissingInputs.Add('compiler.target');
      if TargetOs = '' then
        TestCtx.MissingInputs.Add('compiler.targetOs');
      if TargetCpu = '' then
        TestCtx.MissingInputs.Add('compiler.targetCpu');
      if TestCtx.MainSource = '' then
        TestCtx.MissingInputs.Add('test.testSource');

      if TestUnitPathsArr <> nil then
        JsonCopyStringArray(TestUnitPathsArr, TestCtx.UnitPaths, ProjectDir, True)
      else
      begin
        TestCtx.MissingInputs.Add('test.unitPaths');
        if TestSourceDir <> '' then
          AddUniqueString(TestCtx.UnitPaths, TestSourceDir);
        for I := 0 to MainCtx.UnitPaths.Count - 1 do
          AddUniqueString(TestCtx.UnitPaths, MainCtx.UnitPaths[I]);
      end;

      if TestIncPathsArr <> nil then
        JsonCopyStringArray(TestIncPathsArr, TestCtx.IncludePaths, ProjectDir, True)
      else
      begin
        TestCtx.MissingInputs.Add('test.includePaths');
        TestCtx.IncludePaths.AddStrings(MainCtx.IncludePaths);
      end;

      if TestDefinesArr <> nil then
        JsonCopyStringArray(TestDefinesArr, TestCtx.Defines, '', False)
      else
      begin
        TestCtx.MissingInputs.Add('test.defines');
        TestCtx.Defines.AddStrings(MainCtx.Defines);
      end;

      if TestOptsArr <> nil then
        JsonCopyStringArray(TestOptsArr, TestCtx.CompilerOptions, '', False)
      else
      begin
        TestCtx.MissingInputs.Add('test.compilerOptions');
        TestCtx.CompilerOptions.AddStrings(MainCtx.CompilerOptions);
      end;

      TestCtx.IsComplete := (TestCtx.MissingInputs.Count = 0);
      AOutGraph.Contexts.Add(TestCtx);
    end;
  end;

  { Register watched paths for manifest, roots, resources and build artifacts. }
  if ProjectDir <> '' then
    AddUniqueString(AOutGraph.WatchedPaths, ResolveProjectPath(ProjectDir, 'project.xml'));
  AddUniqueString(AOutGraph.WatchedPaths, SourceDir);
  AddUniqueString(AOutGraph.WatchedPaths, TestSourceDir);
  AddUniqueString(AOutGraph.WatchedPaths, ResourcesDir);
  AddUniqueString(AOutGraph.WatchedPaths, TestResourcesDir);
  AddUniqueString(AOutGraph.WatchedPaths, OutputDir);
  AddUniqueString(AOutGraph.WatchedPaths, UnitOutputDir);
  AddUniqueString(AOutGraph.WatchedPaths, TestUnitOutDir);
end;

static function TProjectLoader.ParseResolveJson(const AJsonText,
  AWorkspaceRoot: string; AOutGraph: TProjectGraph;
  out AError: string): Boolean;
var
  Parser: TJSONParser;
  RootData: TJSONData;
  RootObj, ProjObj, ModObj: TJSONObject;
  ModulesArr, BuildOrderArr: TJSONArray;
  RootProjectDir, EffectiveWsRoot, ModName: string;
  I, CtxCountBefore: Int;
begin
  Result := False;
  AError := '';

  if AOutGraph = nil then
  begin
    AError := 'Output project graph is nil';
    Exit;
  end;

  if Trim(AJsonText) = '' then
  begin
    AError := 'Empty pasbuild resolve output';
    Exit;
  end;

  RootData := nil;
  try
    Parser := TJSONParser.Create(AJsonText);
    RootData := Parser.Parse();
  except
    on E: Exception do
    begin
      AError := 'Invalid resolve JSON: ' + E.Message;
      Exit;
    end;
  end;

  if (RootData = nil) or (RootData.JSONType <> jtObject) then
  begin
    AError := 'Resolve JSON root must be an object';
    Exit;
  end;

  RootObj := TJSONObject(RootData);
  ProjObj := JsonGetObject(RootObj, 'project');
  RootProjectDir := NormalizeProjectPath(JsonGetString(ProjObj, 'projectDir'));

  if AWorkspaceRoot <> '' then
    EffectiveWsRoot := NormalizeProjectPath(AWorkspaceRoot)
  else
    EffectiveWsRoot := RootProjectDir;

  if RootProjectDir <> '' then
    AddUniqueString(AOutGraph.WatchedPaths,
      ResolveProjectPath(RootProjectDir, 'project.xml'));

  ModulesArr := JsonGetArray(RootObj, 'modules');
  if ModulesArr <> nil then
  begin
    { Multi-module aggregator JSON }
    BuildOrderArr := JsonGetArray(RootObj, 'buildOrder');
    if BuildOrderArr <> nil then
    begin
      for I := 0 to BuildOrderArr.Count - 1 do
      begin
        if (BuildOrderArr.Items[I] <> nil) and
           (BuildOrderArr.Items[I].JSONType = jtString) then
        begin
          ModName := Trim(BuildOrderArr.Items[I].AsString);
          if ModName <> '' then
            AddUniqueString(AOutGraph.BuildOrder, ModName);
        end;
      end;
    end;

    for I := 0 to ModulesArr.Count - 1 do
    begin
      if (ModulesArr.Items[I] <> nil) and
         (ModulesArr.Items[I].JSONType = jtObject) then
      begin
        ModObj := TJSONObject(ModulesArr.Items[I]);
        ParseModuleObject(ModObj, EffectiveWsRoot, RootProjectDir, AOutGraph);
      end;
    end;

    Result := True;
    Exit;
  end;

  if ProjObj = nil then
  begin
    AError := 'Resolve JSON missing both "project" and "modules" sections';
    Exit;
  end;

  { Single-project JSON }
  CtxCountBefore := AOutGraph.Contexts.Count;
  ParseModuleObject(RootObj, EffectiveWsRoot, RootProjectDir, AOutGraph);
  if AOutGraph.Contexts.Count > CtxCountBefore then
  begin
    ModName := Trim(JsonGetString(ProjObj, 'name'));
    if ModName <> '' then
      AddUniqueString(AOutGraph.BuildOrder, ModName);
  end;

  Result := True;
end;

static function TProjectLoader.CreateStandaloneContext(const ADocPath: string;
  AConfig: TWorkspaceConfig): TCompilationContext;
var
  NormPath, Dir, FileName, BaseName, LibPath: string;
  I: Int;
begin
  Result := TCompilationContext.Create();
  Result.Kind := ckStandalone;
  Result.ProjectType := 'standalone';
  Result.CompilerName := 'blaise';

  NormPath := NormalizeProjectPath(ADocPath);
  if NormPath <> '' then
  begin
    if DirectoryExists(NormPath) then
    begin
      Dir := NormPath;
      Result.MainSource := '';
      Result.ModuleName := ExtractFileName(NormPath);
    end
    else
    begin
      Dir := ParentDirectory(NormPath);
      Result.MainSource := NormPath;
      FileName := ExtractFileName(NormPath);
      BaseName := ChangeFileExt(FileName, '');
      Result.ModuleName := BaseName;
    end;
  end
  else
  begin
    Dir := '';
    Result.MainSource := '';
  end;

  if Result.ModuleName = '' then
    Result.ModuleName := 'standalone';

  if NormPath <> '' then
    Result.ContextId := 'standalone:' + NormPath
  else
    Result.ContextId := 'standalone:untitled';

  Result.WorkspaceRoot := Dir;
  Result.ProjectDir := Dir;
  Result.SourceDir := Dir;

  if Dir <> '' then
    AddUniqueString(Result.UnitPaths, Dir);

  if Assigned(AConfig) then
  begin
    Result.CompilerExecutable := Trim(AConfig.CompilerPath);
    if Assigned(AConfig.LibraryPaths) then
    begin
      for I := 0 to AConfig.LibraryPaths.Count - 1 do
      begin
        LibPath := NormalizeProjectPath(AConfig.LibraryPaths[I]);
        if LibPath <> '' then
          AddUniqueString(Result.UnitPaths, LibPath);
      end;
    end;
  end;

  if Dir = '' then
  begin
    Result.MissingInputs.Add('standalone.documentPath');
    Result.IsComplete := False;
  end
  else
    Result.IsComplete := True;
end;

static function TProjectLoader.LoadWorkspace(
  const AWorkspaceFolders: TStringList; AConfig: TWorkspaceConfig;
  APreviousGraph: TProjectGraph): TProjectGraph;
var
  NewGraph: TProjectGraph;
  ResolveDirs, ResolveWsRoots: TStringList;
  I, J: Int;
  Folder, NormFolder, ProjXml, AggXml, ResolveXml, ResolveDir: string;
  Exe, StdOut, StdErr, ParseErr, CombinedErr: string;
  Args: TList<string>;
  Proc: TSubprocess;
  ExitCode: Int32;
  HadFailure, AlreadyQueued: Boolean;
begin
  NewGraph := TProjectGraph.Create();
  if Assigned(APreviousGraph) then
    NewGraph.Revision := APreviousGraph.Revision + 1
  else
    NewGraph.Revision := 1;

  if (AWorkspaceFolders = nil) or (AWorkspaceFolders.Count = 0) then
  begin
    Result := NewGraph;
    Exit;
  end;

  ResolveDirs := TStringList.Create();
  ResolveWsRoots := TStringList.Create();

  for I := 0 to AWorkspaceFolders.Count - 1 do
  begin
    Folder := Trim(AWorkspaceFolders[I]);
    if Folder = '' then
      Continue;
    if not IsAbsolutePath(Folder) then
      Folder := ExpandFileName(Folder);
    NormFolder := NormalizeProjectPath(Folder);

    ProjXml := FindContainingProjectXml(NormFolder);
    if ProjXml = '' then
      Continue;

    AggXml := FindAggregatorProjectXml(ProjXml);
    if AggXml <> '' then
      ResolveXml := AggXml
    else
      ResolveXml := ProjXml;

    ResolveDir := ParentDirectory(ResolveXml);
    if ResolveDir = '' then
      Continue;

    AlreadyQueued := False;
    for J := 0 to ResolveDirs.Count - 1 do
    begin
      if SameFileName(ResolveDirs[J], ResolveDir) then
      begin
        AlreadyQueued := True;
        Break;
      end;
    end;
    if not AlreadyQueued then
    begin
      ResolveDirs.Add(ResolveDir);
      ResolveWsRoots.Add(NormFolder);
    end;
  end;

  Exe := 'pasbuild';
  if Assigned(AConfig) and (Trim(AConfig.PasBuildExecutable) <> '') then
    Exe := Trim(AConfig.PasBuildExecutable);

  HadFailure := False;
  CombinedErr := '';

  for I := 0 to ResolveDirs.Count - 1 do
  begin
    ResolveDir := ResolveDirs[I];
    NormFolder := ResolveWsRoots[I];
    Args := BuildResolveArgs(AConfig, '', NormFolder);

    StdOut := '';
    StdErr := '';
    ExitCode := -1;

    try
      Proc := TSubprocess.Create(Exe);
      for J := 0 to Args.Count - 1 do
        Proc.Args.Add(Args[J]);
      Proc.WorkingDirectory := ResolveDir;
      Proc.Start();
      Proc.CloseInput();
      Proc.ReadToEnd(StdOut, StdErr);
      ExitCode := Proc.WaitForExit();
    except
      on E: Exception do
      begin
        HadFailure := True;
        if CombinedErr <> '' then
          CombinedErr := CombinedErr + '; ';
        CombinedErr := CombinedErr + 'Failed to run "' + Exe + '" in ' +
          ResolveDir + ': ' + E.Message;
        Continue;
      end;
    end;

    if ExitCode <> 0 then
    begin
      HadFailure := True;
      if CombinedErr <> '' then
        CombinedErr := CombinedErr + '; ';
      CombinedErr := CombinedErr + 'pasbuild resolve exited with code ' +
        IntToStr(ExitCode) + ' in ' + ResolveDir;
      if Trim(StdErr) <> '' then
        CombinedErr := CombinedErr + ': ' + Trim(StdErr);
      Continue;
    end;

    if not ParseResolveJson(StdOut, NormFolder, NewGraph, ParseErr) then
    begin
      HadFailure := True;
      if CombinedErr <> '' then
        CombinedErr := CombinedErr + '; ';
      CombinedErr := CombinedErr + ParseErr;
    end;
  end;

  if HadFailure then
  begin
    if Assigned(APreviousGraph) then
      Result := APreviousGraph.CloneAsStale(CombinedErr)
    else
    begin
      NewGraph.Stale := True;
      NewGraph.LastError := CombinedErr;
      Result := NewGraph;
    end;
    Exit;
  end;

  NewGraph.Stale := False;
  NewGraph.LastError := '';
  Result := NewGraph;
end;

{ ---------------------------------------------------------------------------
  TWorkspaceWatcher
  --------------------------------------------------------------------------- }

constructor TWorkspaceWatcher.Create;
begin
  inherited Create();
  FLock := TCriticalSection.Create();
  FTrackedPaths := TStringList.Create();
  FMtimes := TDictionary<string, Int64>.Create();
  FWatcher := nil;
  FUseNativeWatch := False;
  try
    FWatcher := TFileWatcher.Create();
    FUseNativeWatch := True;
  except
    on E: Exception do
    begin
      FWatcher := nil;
      FUseNativeWatch := False;
    end;
  end;
end;

destructor TWorkspaceWatcher.Destroy;
begin
  FWatcher := nil;
  inherited Destroy();
end;

function TWorkspaceWatcher.GetTrackedCount: Int;
begin
  FLock.Enter();
  try
    Result := FTrackedPaths.Count;
  finally
    FLock.Leave();
  end;
end;

function TWorkspaceWatcher.WatchPath(const APath: string): Boolean;
var
  Norm: string;
  Age: Int64;
begin
  Norm := NormalizeProjectPath(APath);
  if Norm = '' then
  begin
    Result := False;
    Exit;
  end;

  FLock.Enter();
  try
    if not FMtimes.ContainsKey(Norm) then
    begin
      Age := FileAge(Norm);
      FMtimes.SetItem(Norm, Age);
      FTrackedPaths.Add(Norm);
    end;
    if FUseNativeWatch and Assigned(FWatcher) then
    begin
      if not FWatcher.Watching(Norm) then
        FWatcher.Watch(Norm);
    end;
    Result := True;
  finally
    FLock.Leave();
  end;
end;

procedure TWorkspaceWatcher.UnwatchPath(const APath: string);
var
  Norm: string;
  I: Int;
begin
  Norm := NormalizeProjectPath(APath);
  if Norm = '' then
    Exit;

  FLock.Enter();
  try
    if FUseNativeWatch and Assigned(FWatcher) then
      FWatcher.Unwatch(Norm);
    if FMtimes.ContainsKey(Norm) then
      FMtimes.Remove(Norm);
    for I := FTrackedPaths.Count - 1 downto 0 do
    begin
      if SameFileName(FTrackedPaths[I], Norm) then
        FTrackedPaths.Delete(I);
    end;
  finally
    FLock.Leave();
  end;
end;

procedure TWorkspaceWatcher.SyncWatchedPaths(APaths: TStringList);
var
  Desired: TSet<string>;
  ToRemove: TList<string>;
  I: Int;
  Norm: string;
begin
  Desired := TSet<string>.Create();
  if Assigned(APaths) then
  begin
    for I := 0 to APaths.Count - 1 do
    begin
      Norm := NormalizeProjectPath(APaths[I]);
      if Norm <> '' then
        Desired.Include(Norm);
    end;
  end;

  FLock.Enter();
  try
    ToRemove := TList<string>.Create();
    for I := 0 to FTrackedPaths.Count - 1 do
    begin
      if not Desired.Contains(FTrackedPaths[I]) then
        ToRemove.Add(FTrackedPaths[I]);
    end;
    for I := 0 to ToRemove.Count - 1 do
    begin
      Norm := ToRemove[I];
      if FUseNativeWatch and Assigned(FWatcher) then
        FWatcher.Unwatch(Norm);
      if FMtimes.ContainsKey(Norm) then
        FMtimes.Remove(Norm);
    end;
    for I := FTrackedPaths.Count - 1 downto 0 do
    begin
      if not Desired.Contains(FTrackedPaths[I]) then
        FTrackedPaths.Delete(I);
    end;
  finally
    FLock.Leave();
  end;

  if Assigned(APaths) then
  begin
    for I := 0 to APaths.Count - 1 do
      WatchPath(APaths[I]);
  end;
end;

function TWorkspaceWatcher.PollNativeChanges(ATimeoutMs: Int32): TList<TFileChange>;
var
  I: Int;
  Change: TFileChange;
  CurrAge: Int64;
begin
  if (not FUseNativeWatch) or (FWatcher = nil) then
  begin
    Result := TList<TFileChange>.Create();
    Exit;
  end;

  Result := FWatcher.Wait(ATimeoutMs);

  FLock.Enter();
  try
    for I := 0 to Result.Count - 1 do
    begin
      Change := Result[I];
      CurrAge := FileAge(Change.Path);
      if FMtimes.ContainsKey(Change.Path) then
        FMtimes.SetItem(Change.Path, CurrAge);
      { Re-attach watch if a file was atomically replaced (rename over target). }
      if (Change.Kind = fcDeleted) and (CurrAge <> -1) then
        FWatcher.Watch(Change.Path);
    end;
  finally
    FLock.Leave();
  end;
end;

function TWorkspaceWatcher.RescanChangedPaths: TList<TFileChange>;
var
  I: Int;
  Path: string;
  PrevAge, CurrAge: Int64;
  Change: TFileChange;
begin
  Result := TList<TFileChange>.Create();

  FLock.Enter();
  try
    for I := 0 to FTrackedPaths.Count - 1 do
    begin
      Path := FTrackedPaths[I];
      PrevAge := -1;
      if not FMtimes.TryGetValue(Path, PrevAge) then
        PrevAge := -1;
      CurrAge := FileAge(Path);
      if CurrAge <> PrevAge then
      begin
        FMtimes.SetItem(Path, CurrAge);
        Change.Path := Path;
        if CurrAge = -1 then
          Change.Kind := fcDeleted
        else
        begin
          Change.Kind := fcChanged;
          if FUseNativeWatch and Assigned(FWatcher) and
             (not FWatcher.Watching(Path)) then
            FWatcher.Watch(Path);
        end;
        Result.Add(Change);
      end;
    end;
  finally
    FLock.Leave();
  end;
end;

function TWorkspaceWatcher.PollChanges(ATimeoutMs: Int32): TList<TFileChange>;
begin
  if FUseNativeWatch and Assigned(FWatcher) then
    Result := PollNativeChanges(ATimeoutMs)
  else
    Result := RescanChangedPaths();
end;

end.
