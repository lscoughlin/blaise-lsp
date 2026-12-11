{
  blaise-lsp - Client configuration model and parsing (card SV1).

  Pure parsing: no I/O and no server types beyond TWorkspaceConfig.
  Sections and shapes follow the S-D2 decision in lsp-updates.adoc:
    blaise.toolchain  -> [pasbuildPath, compilerPath]
    blaise.project    -> [profiles]   (one request item per folder, scopeUri)
  Push clients send the same two sub-objects under params.settings.blaise.
}
unit Lsp.Config;

interface

uses
  SysUtils, Classes, Generics.Collections,
  Json.Types,
  Lsp.Text, Lsp.Project;

const
  SectionToolchain = 'blaise.toolchain';
  SectionProject = 'blaise.project';
  KeyBlaise = 'blaise';
  KeyToolchain = 'toolchain';
  KeyProject = 'project';
  KeySection = 'section';
  KeyScopeUri = 'scopeUri';
  KeyPasBuildPath = 'pasbuildPath';
  KeyCompilerPath = 'compilerPath';
  KeyProfiles = 'profiles';
  DefaultPasBuildExecutable = 'pasbuild';

type
  { Parsed client configuration. Immutable after Parse; the caller frees it.
    FolderProfiles is keyed by the folder URI as sent by the client and owns
    its TStringList values (freed in Destroy). An empty profile list is not
    stored: a folder without an entry uses the global profiles. }
  TConfigSettings = class
  private
    FToolchainPasBuild: string;
    FToolchainCompiler: string;
    FFolderProfiles: TDictionary<string, TStringList>;
    FGlobalProfiles: TStringList;
  public
    constructor Create;
    destructor Destroy; override;

    { Not Equals: avoids TObject.Equals. Profile order matters. }
    function SameAs(Other: TConfigSettings): Boolean;

    property ToolchainPasBuild: string read FToolchainPasBuild write FToolchainPasBuild;
    property ToolchainCompiler: string read FToolchainCompiler write FToolchainCompiler;
    property FolderProfiles: TDictionary<string, TStringList> read FFolderProfiles;
    property GlobalProfiles: TStringList read FGlobalProfiles;
  end;

{ workspace/configuration request items: one toolchain item without scope,
  then one blaise.project item per folder URI, in the order given. The caller
  owns the returned array. }
function BuildConfigurationRequestItems(const AFolderUris: TStringList): TJSONArray;

{ Parses the response to the request above. The array must have exactly
  1 + folder count entries. A null entry means unset. On False, ASettings is
  nil and the previous configuration stays in force. }
function ParseConfigurationResponse(AResult: TJSONData; const AFolderUris: TStringList;
  out ASettings: TConfigSettings; out AError: string): Boolean;

{ Push form: params.settings.blaise.(toolchain,project). A missing blaise key
  yields empty defaults. }
function ParsePushedSettings(ASettings: TJSONData; out AParsed: TConfigSettings;
  out AError: string): Boolean;

{ Copies the toolchain, the global profiles and the per-folder profiles into
  AConfig. An empty pasbuildPath sets the default executable name. The client
  keys folder profiles by folder URI; they are stored under the folder's file
  path, which is what the project loader looks up. A folder with no profiles
  gets no entry (it uses the global list). Entries are only ever added, so
  pass a fresh TWorkspaceConfig to drop folders that were removed. }
procedure ApplyToWorkspaceConfig(ASettings: TConfigSettings; AConfig: TWorkspaceConfig);

implementation

{ ---------------------------------------------------------------------------
  Helpers
  --------------------------------------------------------------------------- }

{ Appends the trimmed, non-blank string entries of an optional profiles
  array to ATarget. An absent or null key is valid and adds nothing. A key
  of the wrong type is an error. Non-string entries are dropped. }
function ReadProfilesInto(AObj: TJSONObject; ATarget: TStringList;
  out AError: string): Boolean;
var
  Node: TJSONData;
  Arr: TJSONArray;
  I: Int;
  Item: string;
begin
  AError := '';
  Result := False;
  Node := AObj.Find(KeyProfiles);
  if (Node = nil) or (Node.JSONType = jtNull) then
  begin
    Result := True;
    Exit;
  end;
  if Node.JSONType <> jtArray then
  begin
    AError := 'profiles must be an array of strings';
    Exit;
  end;
  Arr := TJSONArray(Node);
  for I := 0 to Arr.Count - 1 do
  begin
    if Arr.Items[I].JSONType = jtString then
    begin
      Item := Trim(Arr.Items[I].AsString);
      if Item <> '' then
        ATarget.Add(Item);
    end;
  end;
  Result := True;
end;

{ Reads the optional pasbuildPath and compilerPath fields of a toolchain
  object into ASettings. A null or absent entry is unset. }
function ReadToolchainInto(AEntry: TJSONData; ASettings: TConfigSettings;
  out AError: string): Boolean;
var
  Obj: TJSONObject;
  Node: TJSONData;
begin
  AError := '';
  Result := False;
  if (AEntry = nil) or (AEntry.JSONType = jtNull) then
  begin
    Result := True;
    Exit;
  end;
  if AEntry.JSONType <> jtObject then
  begin
    AError := 'toolchain settings must be an object';
    Exit;
  end;
  Obj := TJSONObject(AEntry);

  Node := Obj.Find(KeyPasBuildPath);
  if (Node <> nil) and (Node.JSONType <> jtNull) then
  begin
    if Node.JSONType <> jtString then
    begin
      AError := 'pasbuildPath must be a string';
      Exit;
    end;
    ASettings.ToolchainPasBuild := Node.AsString;
  end;

  Node := Obj.Find(KeyCompilerPath);
  if (Node <> nil) and (Node.JSONType <> jtNull) then
  begin
    if Node.JSONType <> jtString then
    begin
      AError := 'compilerPath must be a string';
      Exit;
    end;
    ASettings.ToolchainCompiler := Node.AsString;
  end;

  Result := True;
end;

function StringListsEqual(A, B: TStringList): Boolean;
var
  I: Int;
begin
  Result := False;
  if (A = nil) or (B = nil) then
    Exit;
  if A.Count <> B.Count then
    Exit;
  for I := 0 to A.Count - 1 do
  begin
    if A.Get(I) <> B.Get(I) then
      Exit;
  end;
  Result := True;
end;

{ ---------------------------------------------------------------------------
  TConfigSettings
  --------------------------------------------------------------------------- }

constructor TConfigSettings.Create;
begin
  inherited Create();
  FToolchainPasBuild := '';
  FToolchainCompiler := '';
  FFolderProfiles := TDictionary<string, TStringList>.Create();
  FGlobalProfiles := TStringList.Create();
end;

destructor TConfigSettings.Destroy;
var
  Owned: TList<TStringList>;
  L: TStringList;
begin
  Owned := FFolderProfiles.Values();
  try
    for L in Owned do
      L.Free();
  finally
    Owned.Free();
  end;
  FFolderProfiles.Free();
  FGlobalProfiles.Free();
  inherited Destroy();
end;

function TConfigSettings.SameAs(Other: TConfigSettings): Boolean;
var
  Keys: TList<string>;
  I: Int;
  Key: string;
  Theirs: TStringList;
  Mine: TStringList;
begin
  Result := False;
  if Other = nil then
    Exit;
  if FToolchainPasBuild <> Other.FToolchainPasBuild then
    Exit;
  if FToolchainCompiler <> Other.FToolchainCompiler then
    Exit;
  if not StringListsEqual(FGlobalProfiles, Other.FGlobalProfiles) then
    Exit;
  if FFolderProfiles.Count <> Other.FFolderProfiles.Count then
    Exit;

  Keys := FFolderProfiles.Keys();
  try
    for I := 0 to Keys.Count - 1 do
    begin
      Key := Keys.Get(I);
      Mine := nil;
      Theirs := nil;
      if not FFolderProfiles.TryGetValue(Key, Mine) then
        Exit;
      if not Other.FFolderProfiles.TryGetValue(Key, Theirs) then
        Exit;
      if not StringListsEqual(Mine, Theirs) then
        Exit;
    end;
    Result := True;
  finally
    Keys.Free();
  end;
end;

{ ---------------------------------------------------------------------------
  Request and response
  --------------------------------------------------------------------------- }

function BuildConfigurationRequestItems(const AFolderUris: TStringList): TJSONArray;
var
  Item: TJSONObject;
  I: Int;
begin
  Result := TJSONArray.Create();

  Item := TJSONObject.Create();
  Item.Add(KeySection, SectionToolchain);
  Result.Add(Item);

  for I := 0 to AFolderUris.Count - 1 do
  begin
    Item := TJSONObject.Create();
    Item.Add(KeyScopeUri, AFolderUris.Get(I));
    Item.Add(KeySection, SectionProject);
    Result.Add(Item);
  end;
end;

function ParseConfigurationResponse(AResult: TJSONData; const AFolderUris: TStringList;
  out ASettings: TConfigSettings; out AError: string): Boolean;
var
  Arr: TJSONArray;
  Entry: TJSONData;
  Settings: TConfigSettings;
  Profiles: TStringList;
  Uri: string;
  Old: TStringList;
  I: Int;
begin
  ASettings := nil;
  AError := '';
  Result := False;

  if (AResult = nil) or (AResult.JSONType <> jtArray) then
  begin
    AError := 'workspace/configuration response is not an array';
    Exit;
  end;
  Arr := TJSONArray(AResult);
  if Arr.Count <> AFolderUris.Count + 1 then
  begin
    AError := 'workspace/configuration response has ' + IntToStr(Arr.Count) +
      ' entries, expected ' + IntToStr(AFolderUris.Count + 1);
    Exit;
  end;

  Settings := TConfigSettings.Create();

  if not ReadToolchainInto(Arr.Items[0], Settings, AError) then
  begin
    Settings.Free();
    Exit;
  end;

  for I := 0 to AFolderUris.Count - 1 do
  begin
    Entry := Arr.Items[I + 1];
    if (Entry = nil) or (Entry.JSONType = jtNull) then
      Continue;
    if Entry.JSONType <> jtObject then
    begin
      AError := 'blaise.project settings must be an object';
      Settings.Free();
      Exit;
    end;

    Profiles := TStringList.Create();
    if not ReadProfilesInto(TJSONObject(Entry), Profiles, AError) then
    begin
      Profiles.Free();
      Settings.Free();
      Exit;
    end;

    Uri := AFolderUris.Get(I);
    if Profiles.Count = 0 then
    begin
      Profiles.Free();
      Continue;
    end;

    { A repeated folder URI replaces the earlier entry. }
    Old := nil;
    if Settings.FolderProfiles.TryGetValue(Uri, Old) then
      Old.Free();
    Settings.FolderProfiles.SetItem(Uri, Profiles);
  end;

  ASettings := Settings;
  Result := True;
end;

function ParsePushedSettings(ASettings: TJSONData; out AParsed: TConfigSettings;
  out AError: string): Boolean;
var
  Settings: TConfigSettings;
  BlaiseNode: TJSONData;
  ProjectNode: TJSONData;
begin
  AParsed := nil;
  AError := '';
  Result := False;

  Settings := TConfigSettings.Create();

  if (ASettings = nil) or (ASettings.JSONType = jtNull) then
  begin
    AParsed := Settings;
    Result := True;
    Exit;
  end;
  if ASettings.JSONType <> jtObject then
  begin
    AError := 'settings must be an object';
    Settings.Free();
    Exit;
  end;

  BlaiseNode := TJSONObject(ASettings).Find(KeyBlaise);
  if (BlaiseNode = nil) or (BlaiseNode.JSONType = jtNull) then
  begin
    AParsed := Settings;
    Result := True;
    Exit;
  end;
  if BlaiseNode.JSONType <> jtObject then
  begin
    AError := 'settings.blaise must be an object';
    Settings.Free();
    Exit;
  end;

  if not ReadToolchainInto(TJSONObject(BlaiseNode).Find(KeyToolchain), Settings, AError) then
  begin
    Settings.Free();
    Exit;
  end;

  ProjectNode := TJSONObject(BlaiseNode).Find(KeyProject);
  if (ProjectNode <> nil) and (ProjectNode.JSONType <> jtNull) then
  begin
    if ProjectNode.JSONType <> jtObject then
    begin
      AError := 'settings.blaise.project must be an object';
      Settings.Free();
      Exit;
    end;
    if not ReadProfilesInto(TJSONObject(ProjectNode), Settings.GlobalProfiles, AError) then
    begin
      Settings.Free();
      Exit;
    end;
  end;

  AParsed := Settings;
  Result := True;
end;

procedure ApplyToWorkspaceConfig(ASettings: TConfigSettings; AConfig: TWorkspaceConfig);
var
  I: Int;
  Keys: TList<string>;
  Key, FolderPath: string;
  Profiles: TStringList;
begin
  if ASettings.ToolchainPasBuild = '' then
    AConfig.PasBuildExecutable := DefaultPasBuildExecutable
  else
    AConfig.PasBuildExecutable := ASettings.ToolchainPasBuild;
  AConfig.CompilerPath := ASettings.ToolchainCompiler;

  AConfig.Profiles.Clear();
  for I := 0 to ASettings.GlobalProfiles.Count - 1 do
    AConfig.Profiles.Add(ASettings.GlobalProfiles.Get(I));

  Keys := ASettings.FolderProfiles.Keys();
  try
    for I := 0 to Keys.Count - 1 do
    begin
      Key := Keys.Get(I);
      Profiles := nil;
      if (ASettings.FolderProfiles.TryGetValue(Key, Profiles)) and
         (Profiles <> nil) and (Profiles.Count > 0) and
         UriToFilePath(Key, FolderPath) then
        AConfig.SetFolderProfiles(FolderPath, Profiles);
    end;
  finally
    Keys.Free();
  end;
end;

end.
