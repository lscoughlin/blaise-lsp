{
  blaise-lsp - Tests for the client configuration model and parsing (card SV1).

  Pure parsing tests: request items, response and push shapes, the
  null/short/long/wrong-type rules, SameAs, and the apply step.
}
unit Lsp.Test.Config;

interface

uses
  SysUtils, Classes, Generics.Collections,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Project, Lsp.Config;

type
  TTestLspConfig = class(TTestCase)
  private
    function ParseJson(const AText: string): TJSONData;
    function MakeFolders(const AUris: array of string): TStringList;
    function ParseReply(const AReply: string; AFolders: TStringList;
      out ASettings: TConfigSettings; out AError: string): Boolean;
  published
    procedure TestRequestItemsNoFolders;
    procedure TestRequestItemsOneFolder;
    procedure TestRequestItemsTwoFolders;
    procedure TestResponseParsesFullShape;
    procedure TestResponseNullEntriesAreUnset;
    procedure TestResponseShortFails;
    procedure TestResponseLongFails;
    procedure TestResponseNonObjectEntryFails;
    procedure TestResponseWrongTypesFail;
    procedure TestResponseBlankAndNonStringProfilesDropped;
    procedure TestSameAsEqualSettings;
    procedure TestSameAsChangedProfileOrder;
    procedure TestPushPayloadParses;
    procedure TestPushPayloadWithoutBlaiseKeyDefaults;
    procedure TestPathWithUnicodeAndSpacesSurvives;
    procedure TestApplyEmptyPathRestoresDefault;
    procedure TestApplyFolderProfilesUseFilePaths;
  end;

implementation

function TTestLspConfig.ParseJson(const AText: string): TJSONData;
var
  Parser: TJSONParser;
begin
  Parser := TJSONParser.Create(AText);
  try
    Result := Parser.Parse();
  finally
    Parser.Free();
  end;
end;

function TTestLspConfig.MakeFolders(const AUris: array of string): TStringList;
var
  I: Int;
begin
  Result := TStringList.Create();
  for I := 0 to High(AUris) do
    Result.Add(AUris[I]);
end;

function TTestLspConfig.ParseReply(const AReply: string; AFolders: TStringList;
  out ASettings: TConfigSettings; out AError: string): Boolean;
var
  Reply: TJSONData;
begin
  Reply := ParseJson(AReply);
  try
    Result := ParseConfigurationResponse(Reply, AFolders, ASettings, AError);
  finally
    Reply.Free();
  end;
end;

procedure TTestLspConfig.TestRequestItemsNoFolders;
var
  Folders: TStringList;
  Items: TJSONArray;
begin
  Folders := TStringList.Create();
  try
    Items := BuildConfigurationRequestItems(Folders);
    try
      AssertEquals('toolchain item only',
        '[{"section":"blaise.toolchain"}]', Items.AsJSON());
    finally
      Items.Free();
    end;
  finally
    Folders.Free();
  end;
end;

procedure TTestLspConfig.TestRequestItemsOneFolder;
var
  Folders: TStringList;
  Items: TJSONArray;
begin
  Folders := MakeFolders(['file:///ws/a']);
  try
    Items := BuildConfigurationRequestItems(Folders);
    try
      AssertEquals('toolchain then one scoped project item',
        '[{"section":"blaise.toolchain"},' +
        '{"scopeUri":"file:///ws/a","section":"blaise.project"}]',
        Items.AsJSON());
    finally
      Items.Free();
    end;
  finally
    Folders.Free();
  end;
end;

procedure TTestLspConfig.TestRequestItemsTwoFolders;
var
  Folders: TStringList;
  Items: TJSONArray;
begin
  Folders := MakeFolders(['file:///ws/a', 'file:///ws/b']);
  try
    Items := BuildConfigurationRequestItems(Folders);
    try
      AssertEquals('toolchain then one scoped item per folder, in order',
        '[{"section":"blaise.toolchain"},' +
        '{"scopeUri":"file:///ws/a","section":"blaise.project"},' +
        '{"scopeUri":"file:///ws/b","section":"blaise.project"}]',
        Items.AsJSON());
    finally
      Items.Free();
    end;
  finally
    Folders.Free();
  end;
end;

procedure TTestLspConfig.TestResponseParsesFullShape;
var
  Folders: TStringList;
  Settings: TConfigSettings;
  Error: string;
  Profiles: TStringList;
  Found: Boolean;
  Ok: Boolean;
begin
  Folders := MakeFolders(['file:///ws/a']);
  try
    Ok := ParseReply(
      '[{"pasbuildPath":"/opt/pb","compilerPath":"/opt/blaise"},' +
      '{"profiles":["debug"," release "]}]', Folders, Settings, Error);
    AssertTrue('full response parses', Ok);
    try
      AssertEquals('pasbuild path', '/opt/pb', Settings.ToolchainPasBuild);
      AssertEquals('compiler path', '/opt/blaise', Settings.ToolchainCompiler);
      Profiles := nil;
      Found := Settings.FolderProfiles.TryGetValue('file:///ws/a', Profiles);
      AssertTrue('folder has profiles', Found);
      AssertEquals('two profiles', Int64(2), Int64(Profiles.Count));
      AssertEquals('first profile', 'debug', Profiles.Get(0));
      AssertEquals('second profile trimmed', 'release', Profiles.Get(1));
    finally
      Settings.Free();
    end;
  finally
    Folders.Free();
  end;
end;

procedure TTestLspConfig.TestResponseNullEntriesAreUnset;
var
  Folders: TStringList;
  Settings: TConfigSettings;
  Error: string;
  Ok: Boolean;
begin
  Folders := MakeFolders(['file:///ws/a', 'file:///ws/b']);
  try
    Ok := ParseReply('[null,null,null]', Folders, Settings, Error);
    AssertTrue('null entries are accepted', Ok);
    try
      AssertEquals('pasbuild unset', '', Settings.ToolchainPasBuild);
      AssertEquals('compiler unset', '', Settings.ToolchainCompiler);
      AssertEquals('no folder profiles', Int64(0), Int64(Settings.FolderProfiles.Count));
      AssertEquals('no global profiles', Int64(0), Int64(Settings.GlobalProfiles.Count));
    finally
      Settings.Free();
    end;
  finally
    Folders.Free();
  end;
end;

procedure TTestLspConfig.TestResponseShortFails;
var
  Folders: TStringList;
  Settings: TConfigSettings;
  Error: string;
  Ok: Boolean;
begin
  Folders := MakeFolders(['file:///ws/a', 'file:///ws/b']);
  try
    Ok := ParseReply('[{},{}]', Folders, Settings, Error);
    AssertFalse('one entry short is refused', Ok);
    AssertTrue('no settings returned', Settings = nil);
    AssertTrue('a reason is given', Error <> '');
  finally
    Folders.Free();
  end;
end;

procedure TTestLspConfig.TestResponseLongFails;
var
  Folders: TStringList;
  Settings: TConfigSettings;
  Error: string;
  Ok: Boolean;
begin
  Folders := TStringList.Create();
  try
    Ok := ParseReply('[{},{}]', Folders, Settings, Error);
    AssertFalse('one entry too many is refused', Ok);
    AssertTrue('no settings returned', Settings = nil);
  finally
    Folders.Free();
  end;
end;

procedure TTestLspConfig.TestResponseNonObjectEntryFails;
var
  Folders: TStringList;
  Settings: TConfigSettings;
  Error: string;
  Ok: Boolean;
begin
  Folders := MakeFolders(['file:///ws/a']);
  try
    Ok := ParseReply('[{}, "x"]', Folders, Settings, Error);
    AssertFalse('a string entry is refused without raising', Ok);
    AssertTrue('no settings returned', Settings = nil);
  finally
    Folders.Free();
  end;
end;

procedure TTestLspConfig.TestResponseWrongTypesFail;
var
  Folders: TStringList;
  Settings: TConfigSettings;
  Error: string;
begin
  Folders := MakeFolders(['file:///ws/a']);
  try
    AssertFalse('numeric pasbuildPath refused',
      ParseReply('[{"pasbuildPath":5},{}]', Folders, Settings, Error));
    AssertTrue('no settings after numeric path', Settings = nil);

    AssertFalse('profiles that is not an array refused',
      ParseReply('[{},{"profiles":"debug"}]', Folders, Settings, Error));
    AssertTrue('no settings after string profiles', Settings = nil);

    AssertFalse('response that is not an array refused',
      ParseReply('{"pasbuildPath":"/pb"}', Folders, Settings, Error));
    AssertTrue('no settings after object reply', Settings = nil);
  finally
    Folders.Free();
  end;
end;

procedure TTestLspConfig.TestResponseBlankAndNonStringProfilesDropped;
var
  Folders: TStringList;
  Settings: TConfigSettings;
  Error: string;
  Profiles: TStringList;
  Ok: Boolean;
begin
  Folders := MakeFolders(['file:///ws/a']);
  try
    Ok := ParseReply('[{},{"profiles":["  ",3,"a",""," b "]}]',
      Folders, Settings, Error);
    AssertTrue('parses', Ok);
    try
      Profiles := nil;
      AssertTrue('folder has profiles',
        Settings.FolderProfiles.TryGetValue('file:///ws/a', Profiles));
      AssertEquals('blank, numeric and empty dropped', Int64(2), Int64(Profiles.Count));
      AssertEquals('order kept', 'a', Profiles.Get(0));
      AssertEquals('trimmed', 'b', Profiles.Get(1));
    finally
      Settings.Free();
    end;
  finally
    Folders.Free();
  end;
end;

procedure TTestLspConfig.TestSameAsEqualSettings;
var
  Folders: TStringList;
  First: TConfigSettings;
  Second: TConfigSettings;
  Error: string;
  Reply: string;
begin
  Folders := MakeFolders(['file:///ws/a']);
  try
    Reply := '[{"pasbuildPath":"/pb"},{"profiles":["debug","release"]}]';
    AssertTrue('first parses', ParseReply(Reply, Folders, First, Error));
    AssertTrue('second parses', ParseReply(Reply, Folders, Second, Error));
    try
      AssertTrue('identical settings are the same', First.SameAs(Second));
    finally
      First.Free();
      Second.Free();
    end;
  finally
    Folders.Free();
  end;
end;

procedure TTestLspConfig.TestSameAsChangedProfileOrder;
var
  Folders: TStringList;
  First: TConfigSettings;
  Second: TConfigSettings;
  Error: string;
begin
  Folders := MakeFolders(['file:///ws/a']);
  try
    AssertTrue('first parses', ParseReply('[{},{"profiles":["debug","release"]}]',
      Folders, First, Error));
    AssertTrue('second parses', ParseReply('[{},{"profiles":["release","debug"]}]',
      Folders, Second, Error));
    try
      AssertFalse('reordered profiles are a change', First.SameAs(Second));
    finally
      First.Free();
      Second.Free();
    end;
  finally
    Folders.Free();
  end;
end;

procedure TTestLspConfig.TestPushPayloadParses;
var
  Payload: TJSONData;
  Settings: TConfigSettings;
  Error: string;
  Ok: Boolean;
begin
  Payload := ParseJson(
    '{"blaise":{"toolchain":{"pasbuildPath":"/pb","compilerPath":"/c"},' +
    '"project":{"profiles":["debug"]}}}');
  try
    Ok := ParsePushedSettings(Payload, Settings, Error);
    AssertTrue('push payload parses', Ok);
    try
      AssertEquals('push pasbuild path', '/pb', Settings.ToolchainPasBuild);
      AssertEquals('push compiler path', '/c', Settings.ToolchainCompiler);
      AssertEquals('push global profiles', Int64(1), Int64(Settings.GlobalProfiles.Count));
      AssertEquals('push profile', 'debug', Settings.GlobalProfiles.Get(0));
      AssertEquals('push has no folder profiles', Int64(0), Int64(Settings.FolderProfiles.Count));
    finally
      Settings.Free();
    end;
  finally
    Payload.Free();
  end;
end;

procedure TTestLspConfig.TestPushPayloadWithoutBlaiseKeyDefaults;
var
  Payload: TJSONData;
  Settings: TConfigSettings;
  Error: string;
  Ok: Boolean;
begin
  Payload := ParseJson('{"other":1}');
  try
    Ok := ParsePushedSettings(Payload, Settings, Error);
    AssertTrue('no blaise key is not an error', Ok);
    try
      AssertEquals('pasbuild empty', '', Settings.ToolchainPasBuild);
      AssertEquals('compiler empty', '', Settings.ToolchainCompiler);
      AssertEquals('no global profiles', Int64(0), Int64(Settings.GlobalProfiles.Count));
    finally
      Settings.Free();
    end;
  finally
    Payload.Free();
  end;
end;

procedure TTestLspConfig.TestPathWithUnicodeAndSpacesSurvives;
var
  Folders: TStringList;
  Settings: TConfigSettings;
  Error: string;
  Ok: Boolean;
begin
  Folders := TStringList.Create();
  try
    Ok := ParseReply(
      '[{"pasbuildPath":"/Users/Zoë/Dév Tools/pasbuild","compilerPath":"/tmp/my blaise"}]',
      Folders, Settings, Error);
    AssertTrue('parses', Ok);
    try
      AssertEquals('pasbuild path intact', '/Users/Zoë/Dév Tools/pasbuild',
        Settings.ToolchainPasBuild);
      AssertEquals('compiler path intact', '/tmp/my blaise', Settings.ToolchainCompiler);
    finally
      Settings.Free();
    end;
  finally
    Folders.Free();
  end;
end;

procedure TTestLspConfig.TestApplyEmptyPathRestoresDefault;
var
  Folders: TStringList;
  Settings: TConfigSettings;
  Config: TWorkspaceConfig;
  Error: string;
  Ok: Boolean;
begin
  Folders := TStringList.Create();
  Config := TWorkspaceConfig.Create();
  try
    Config.PasBuildExecutable := '/old';
    Ok := ParseReply('[{"pasbuildPath":"","compilerPath":"/c"}]', Folders, Settings, Error);
    AssertTrue('parses', Ok);
    try
      ApplyToWorkspaceConfig(Settings, Config);
      AssertEquals('empty path means the default executable', 'pasbuild',
        Config.PasBuildExecutable);
      AssertEquals('compiler path applied', '/c', Config.CompilerPath);
    finally
      Settings.Free();
    end;
  finally
    Config.Free();
    Folders.Free();
  end;
end;

procedure TTestLspConfig.TestApplyFolderProfilesUseFilePaths;
var
  Folders: TStringList;
  Settings: TConfigSettings;
  Config: TWorkspaceConfig;
  Found: TStringList;
  Error: string;
  Ok: Boolean;
begin
  Folders := TStringList.Create();
  Config := TWorkspaceConfig.Create();
  try
    Folders.Add('file:///ws/with%20space/a');
    Folders.Add('file:///ws/b');
    Folders.Add('file:///ws/c');
    Ok := ParseReply('[{},{"profiles":["debug","x"]},{"profiles":[]},null]',
      Folders, Settings, Error);
    AssertTrue('parses: ' + Error, Ok);
    try
      ApplyToWorkspaceConfig(Settings, Config);
    finally
      Settings.Free();
    end;
    Found := Config.FindFolderProfiles('/ws/with space/a');
    AssertNotNull('URI key converted to the file path (decoded)', Found);
    AssertEquals('two profiles kept in order', 'debug,x', Found.Get(0) + ',' + Found.Get(1));
    AssertTrue('folder with empty profiles has no entry',
      Config.FindFolderProfiles('/ws/b') = nil);
    AssertTrue('folder with null entry has no entry',
      Config.FindFolderProfiles('/ws/c') = nil);
    AssertEquals('global profiles untouched', Int64(0), Int64(Config.Profiles.Count));
  finally
    Config.Free();
    Folders.Free();
  end;
end;

initialization
  RegisterTest(TTestLspConfig);

end.
