{
  blaise-lsp - Unit tests for Lsp.Project
  Covers PasBuild resolve JSON ingestion (single & aggregator), path order
  preservation, context selection & ambiguity, missing structured fields,
  stale graph retention, standalone contexts, manifest discovery, and
  filesystem watching with mtime fallback.
}
unit Lsp.Test.Project;

interface

uses
  blaise.testing,
  SysUtils, Classes, Generics.Collections,
  IO.Watch, IO.Files,
  Lsp.Project;

type
  TTestLspProject = class(TTestCase)
  private
    function MakeTempRoot(const ATag: string): string;
    procedure CleanTempRoot(const ARoot: string);
  published
    procedure TestParseSingleProjectFullStructured;
    procedure TestParseRealBlaiseOutputWithSpaces;
    procedure TestDeriveTargetOsCpuCanonicalAndLegacy;
    procedure TestParseAggregatorWithBuildOrderAndCompilerFilter;
    procedure TestSequentialParsesPreserveRootOrder;
    procedure TestBuildResolveArgsKeepsSpacedPathsSingle;
    procedure TestUnitPathOrderPreservationAndDistinctDirs;
    procedure TestSelectContextMainVsTestAndAmbiguity;
    procedure TestMissingStructuredFieldsReported;
    procedure TestParseResolveJsonErrors;
    procedure TestBuildResolveArgs;
    procedure TestCreateStandaloneContext;
    procedure TestLoadWorkspaceRetainsStaleGraphOnFailure;
    procedure TestFindContainingAndAggregatorProjectXml;
    procedure TestWorkspaceWatcherRescanFallback;
    procedure TestFolderProfilesOverrideGlobal;
    procedure TestFolderProfilesFallBackToGlobal;
    procedure TestFolderProfilesNormalisePaths;
    procedure TestLoadWorkspaceUsesPerFolderProfiles;
  end;

implementation

const
  JSON_SINGLE_FULL =
    '{' +
    '  "project": {' +
    '    "name": "demo-app",' +
    '    "version": "1.2.0",' +
    '    "projectType": "application",' +
    '    "projectDir": "/ws/demo-app",' +
    '    "mainSource": "DemoMain.pas",' +
    '    "executableName": "demo-app"' +
    '  },' +
    '  "activeProfiles": ["debug"],' +
    '  "compiler": {' +
    '    "executable": "/opt/blaise/bin/blaise",' +
    '    "compilerName": "blaise",' +
    '    "toolchainRevision": "0.17.0-abc123",' +
    '    "target": "x86_64-linux",' +
    '    "targetOs": "linux",' +
    '    "targetCpu": "x86_64",' +
    '    "options": ["--debug", "--debug-opdf"],' +
    '    "commandLine": "DO NOT EXECUTE THIS SHELL LINE"' +
    '  },' +
    '  "defines": ["DEBUG", "LINUX"],' +
    '  "unitPaths": ["src/main/pascal", "../shared/src", "vendor/a", "target/units"],' +
    '  "includePaths": ["target", "src/main/include"],' +
    '  "dependencies": [' +
    '    {"name": "core-lib", "version": "1.0.0", "type": "local",' +
    '     "projectDir": "/ws/core-lib", "sourceDir": "/ws/core-lib/src/main/pascal",' +
    '     "unitDir": "/ws/core-lib/target/units"}' +
    '  ],' +
    '  "test": {' +
    '    "testSource": "TestRunner.pas",' +
    '    "unitPaths": ["src/test/pascal", "src/main/pascal", "../shared/src", "target/units"],' +
    '    "includePaths": ["target", "src/test/include"],' +
    '    "defines": ["DEBUG", "TESTING"],' +
    '    "compilerOptions": ["--debug"]' +
    '  },' +
    '  "directories": {' +
    '    "source": "src/main/pascal",' +
    '    "testSource": "src/test/pascal",' +
    '    "resources": "src/main/resources",' +
    '    "testResources": "src/test/resources"' +
    '  },' +
    '  "output": {' +
    '    "directory": "target",' +
    '    "unitDirectory": "target/units",' +
    '    "executable": "target/demo-app"' +
    '  }' +
    '}';

  JSON_SINGLE_INCOMPLETE =
    '{' +
    '  "project": {' +
    '    "name": "legacy-app",' +
    '    "projectType": "application",' +
    '    "projectDir": "/ws/legacy-app",' +
    '    "mainSource": "App.pas"' +
    '  },' +
    '  "compiler": {' +
    '    "executable": "/usr/local/bin/blaise",' +
    '    "compilerName": "blaise",' +
    '    "commandLine": "blaise App.pas -dDEBUG"' +
    '  },' +
    '  "defines": ["DEBUG"],' +
    '  "unitPaths": ["src/main/pascal", "target/units"],' +
    '  "includePaths": ["target"],' +
    '  "test": {' +
    '    "testSource": "TestRunner.pas"' +
    '  },' +
    '  "directories": {' +
    '    "source": "src/main/pascal",' +
    '    "testSource": "src/test/pascal",' +
    '    "resources": "src/main/resources",' +
    '    "testResources": "src/test/resources"' +
    '  },' +
    '  "output": {' +
    '    "directory": "target",' +
    '    "unitDirectory": "target/units"' +
    '  }' +
    '}';

  JSON_AGGREGATOR =
    '{' +
    '  "project": {' +
    '    "name": "multi-ws",' +
    '    "projectType": "pom",' +
    '    "projectDir": "/ws/multi"' +
    '  },' +
    '  "buildOrder": ["fpc-legacy", "lib-core", "app-cli"],' +
    '  "modules": [' +
    '    {' +
    '      "name": "fpc-legacy",' +
    '      "projectType": "library",' +
    '      "projectDir": "/ws/multi/fpc-legacy",' +
    '      "compiler": {' +
    '        "executable": "/usr/bin/fpc",' +
    '        "compilerName": "fpc",' +
    '        "target": "x86_64-linux",' +
    '        "options": []' +
    '      },' +
    '      "defines": [],' +
    '      "unitPaths": ["src/main/pascal"],' +
    '      "includePaths": [],' +
    '      "directories": {"source": "src/main/pascal", "testSource": "src/test/pascal"},' +
    '      "output": {"directory": "target", "unitDirectory": "target/units"}' +
    '    },' +
    '    {' +
    '      "name": "lib-core",' +
    '      "projectType": "library",' +
    '      "projectDir": "/ws/multi/lib-core",' +
    '      "compiler": {' +
    '        "executable": "/opt/blaise/blaise",' +
    '        "compilerName": "blaise",' +
    '        "targetOs": "linux",' +
    '        "targetCpu": "x86_64",' +
    '        "options": []' +
    '      },' +
    '      "defines": ["CORE"],' +
    '      "unitPaths": ["src/main/pascal", "../shared/units", "target/units"],' +
    '      "includePaths": ["target"],' +
    '      "directories": {' +
    '        "source": "src/main/pascal",' +
    '        "testSource": "src/test/pascal",' +
    '        "resources": "src/main/resources",' +
    '        "testResources": "src/test/resources"' +
    '      },' +
    '      "output": {"directory": "target", "unitDirectory": "target/units"}' +
    '    },' +
    '    {' +
    '      "name": "app-cli",' +
    '      "projectType": "application",' +
    '      "projectDir": "/ws/multi/app-cli",' +
    '      "mainSource": "CliMain.pas",' +
    '      "compiler": {' +
    '        "executable": "/opt/blaise/blaise",' +
    '        "compilerName": "blaise",' +
    '        "target": "aarch64-darwin",' +
    '        "options": ["--debug"]' +
    '      },' +
    '      "defines": ["DEBUG"],' +
    '      "unitPaths": ["src/main/pascal", "../shared/units", "../lib-core/target/units", "target/units"],' +
    '      "includePaths": ["target"],' +
    '      "dependencies": [{"name": "lib-core", "type": "local"}],' +
    '      "test": {' +
    '        "testSource": "CliTests.pas",' +
    '        "unitPaths": ["src/test/pascal", "src/main/pascal", "../lib-core/target/units"],' +
    '        "includePaths": ["target"],' +
    '        "defines": ["DEBUG", "UNITTEST"],' +
    '        "compilerOptions": ["--debug"]' +
    '      },' +
    '      "directories": {' +
    '        "source": "src/main/pascal",' +
    '        "testSource": "src/test/pascal",' +
    '        "resources": "src/main/resources",' +
    '        "testResources": "src/test/resources"' +
    '      },' +
    '      "output": {"directory": "target", "unitDirectory": "target/units"}' +
    '    }' +
    '  ]' +
    '}';

  JSON_PATH_ORDER =
    '{' +
    '  "project": {' +
    '    "name": "order-check",' +
    '    "projectType": "library",' +
    '    "projectDir": "/ws/proj"' +
    '  },' +
    '  "compiler": {' +
    '    "executable": "/bin/blaise",' +
    '    "compilerName": "blaise",' +
    '    "target": "x86_64-linux",' +
    '    "options": []' +
    '  },' +
    '  "defines": [],' +
    '  "unitPaths": ["z-first", "a-second", "../m-third", "b-fourth", "target/units"],' +
    '  "includePaths": ["inc-z", "inc-a"],' +
    '  "directories": {' +
    '    "source": "src/main/pascal",' +
    '    "testSource": "src/test/pascal",' +
    '    "resources": "src/main/resources",' +
    '    "testResources": "src/test/resources"' +
    '  },' +
    '  "output": {' +
    '    "directory": "target",' +
    '    "unitDirectory": "target/units"' +
    '  }' +
    '}';

  { Faithful replay of a real P1 resolver result: capitalized backend name,
    canonical os-cpu target, sorted defines, a projectDir containing a space,
    a display-only commandLine, and a distinct test unit output directory. }
  JSON_SPACED_REAL =
    '{' +
    '  "project": {' +
    '    "name": "space-app",' +
    '    "version": "2.0.0",' +
    '    "projectType": "application",' +
    '    "projectDir": "/tmp/phb/my app",' +
    '    "mainSource": "SpaceMain.pas",' +
    '    "executableName": "space-app"' +
    '  },' +
    '  "activeProfiles": ["debug"],' +
    '  "availableProfiles": ["debug"],' +
    '  "compiler": {' +
    '    "executable": "/opt/blaise/bin/blaise",' +
    '    "compilerName": "Blaise",' +
    '    "targetOs": "linux",' +
    '    "targetCpu": "x86_64",' +
    '    "target": "linux-x86_64",' +
    '    "options": ["--debug"],' +
    '    "commandLine": "DO NOT EXECUTE THIS SHELL LINE"' +
    '  },' +
    '  "defines": ["APPLE", "DEBUG", "ZEBRA"],' +
    '  "unitPaths": ["src/main/pascal", "target/units"],' +
    '  "includePaths": ["target"],' +
    '  "test": {' +
    '    "testSource": "SpaceTests.pas",' +
    '    "sourceDirectory": "src/test/pascal",' +
    '    "unitOutputDirectory": "target/test-units",' +
    '    "unitPaths": ["target/units", "src/main/pascal", "src/test/pascal"],' +
    '    "includePaths": ["target"],' +
    '    "defines": ["APPLE", "DEBUG", "ZEBRA"],' +
    '    "compilerOptions": ["--debug"]' +
    '  },' +
    '  "dependencies": [],' +
    '  "directories": {' +
    '    "source": "src/main/pascal",' +
    '    "testSource": "src/test/pascal",' +
    '    "resources": "src/main/resources",' +
    '    "testResources": "src/test/resources"' +
    '  },' +
    '  "output": {' +
    '    "directory": "target",' +
    '    "unitDirectory": "target/units",' +
    '    "executable": "target/space-app"' +
    '  }' +
    '}';

  { Minimal module carrying only a canonical os-cpu target: os/cpu must be
    derived while compiler.options is reported missing. }
  JSON_TARGET_ONLY_CANONICAL =
    '{' +
    '  "project": {"name": "tgt", "projectType": "library",' +
    '   "projectDir": "/ws/tgt"},' +
    '  "compiler": {"executable": "/bin/blaise", "compilerName": "blaise",' +
    '   "target": "linux-x86_64"},' +
    '  "defines": [],' +
    '  "unitPaths": ["src/main/pascal"],' +
    '  "includePaths": [],' +
    '  "directories": {"source": "src/main/pascal"},' +
    '  "output": {"directory": "target", "unitDirectory": "target/units"}' +
    '}';

  { Same shape with a legacy cpu-os target: derivation must tolerate it. }
  JSON_TARGET_ONLY_LEGACY =
    '{' +
    '  "project": {"name": "tgt", "projectType": "library",' +
    '   "projectDir": "/ws/tgt"},' +
    '  "compiler": {"executable": "/bin/blaise", "compilerName": "blaise",' +
    '   "target": "x86_64-linux"},' +
    '  "defines": [],' +
    '  "unitPaths": ["src/main/pascal"],' +
    '  "includePaths": [],' +
    '  "directories": {"source": "src/main/pascal"},' +
    '  "output": {"directory": "target", "unitDirectory": "target/units"}' +
    '}';

function TTestLspProject.MakeTempRoot(const ATag: string): string;
var
  Base: string;
begin
  Base := NormalizeProjectPath(GetTempDir());
  Result := Base + '/blaise-lsp-project-test-' + ATag;
  if DirectoryExists(Result) then
    DeleteTree(Result);
  AssertTrue('create temp root ' + Result, ForceDirectories(Result));
end;

procedure TTestLspProject.CleanTempRoot(const ARoot: string);
begin
  if (ARoot <> '') and DirectoryExists(ARoot) then
    DeleteTree(ARoot);
end;

procedure TTestLspProject.TestParseSingleProjectFullStructured;
var
  Graph: TProjectGraph;
  Err: string;
  Ok: Boolean;
  MainCtx, TestCtx: TCompilationContext;
begin
  Graph := TProjectGraph.Create();
  Ok := TProjectLoader.ParseResolveJson(JSON_SINGLE_FULL, '/ws/demo-app', Graph, Err);

  AssertTrue('ParseResolveJson should succeed: ' + Err, Ok);
  AssertEquals('no error string', '', Err);
  AssertEquals('two contexts (main + test)', Int64(2), Int64(Graph.Contexts.Count));
  AssertEquals('buildOrder count', Int64(1), Int64(Graph.BuildOrder.Count));
  AssertEquals('buildOrder[0]', 'demo-app', Graph.BuildOrder[0]);

  MainCtx := Graph.FindContextById('demo-app:main');
  AssertNotNull('main context exists', MainCtx);
  AssertEquals('main kind', Int64(Ord(ckMain)), Int64(Ord(MainCtx.Kind)));
  AssertEquals('workspace root', '/ws/demo-app', MainCtx.WorkspaceRoot);
  AssertEquals('module name', 'demo-app', MainCtx.ModuleName);
  AssertEquals('project dir', '/ws/demo-app', MainCtx.ProjectDir);
  AssertEquals('project type', 'application', MainCtx.ProjectType);
  AssertEquals('compiler name', 'blaise', MainCtx.CompilerName);
  AssertEquals('compiler exe', '/opt/blaise/bin/blaise', MainCtx.CompilerExecutable);
  AssertEquals('toolchain rev', '0.17.0-abc123', MainCtx.ToolchainRevision);
  AssertEquals('target', 'x86_64-linux', MainCtx.Target);
  AssertEquals('targetOs', 'linux', MainCtx.TargetOs);
  AssertEquals('targetCpu', 'x86_64', MainCtx.TargetCpu);
  AssertEquals('mainSource resolved', '/ws/demo-app/src/main/pascal/DemoMain.pas', MainCtx.MainSource);
  AssertEquals('sourceDir', '/ws/demo-app/src/main/pascal', MainCtx.SourceDir);
  AssertEquals('testSourceDir', '/ws/demo-app/src/test/pascal', MainCtx.TestSourceDir);
  AssertEquals('resourcesDir', '/ws/demo-app/src/main/resources', MainCtx.ResourcesDir);
  AssertEquals('testResourcesDir', '/ws/demo-app/src/test/resources', MainCtx.TestResourcesDir);
  AssertEquals('outputDir', '/ws/demo-app/target', MainCtx.OutputDir);
  AssertEquals('unitOutputDir', '/ws/demo-app/target/units', MainCtx.UnitOutputDir);
  AssertEquals('main defines count', Int64(2), Int64(MainCtx.Defines.Count));
  AssertEquals('main define 0', 'DEBUG', MainCtx.Defines[0]);
  AssertEquals('main define 1', 'LINUX', MainCtx.Defines[1]);
  AssertEquals('main options count', Int64(2), Int64(MainCtx.CompilerOptions.Count));
  AssertEquals('main option 0', '--debug', MainCtx.CompilerOptions[0]);
  AssertEquals('main option 1', '--debug-opdf', MainCtx.CompilerOptions[1]);
  AssertEquals('main deps count', Int64(1), Int64(MainCtx.DependencyModules.Count));
  AssertEquals('main dep 0', 'core-lib', MainCtx.DependencyModules[0]);
  AssertTrue('main context is complete', MainCtx.IsComplete);
  AssertEquals('main missing inputs empty', Int64(0), Int64(MainCtx.MissingInputs.Count));

  TestCtx := Graph.FindContextById('demo-app:test');
  AssertNotNull('test context exists', TestCtx);
  AssertEquals('test kind', Int64(Ord(ckTest)), Int64(Ord(TestCtx.Kind)));
  AssertEquals('test mainSource resolved', '/ws/demo-app/src/test/pascal/TestRunner.pas', TestCtx.MainSource);
  AssertEquals('test unitPaths[0]', '/ws/demo-app/src/test/pascal', TestCtx.UnitPaths[0]);
  AssertEquals('test unitPaths[1]', '/ws/demo-app/src/main/pascal', TestCtx.UnitPaths[1]);
  AssertEquals('test unitPaths[2]', '/ws/shared/src', TestCtx.UnitPaths[2]);
  AssertEquals('test defines[1]', 'TESTING', TestCtx.Defines[1]);
  AssertEquals('test options[0]', '--debug', TestCtx.CompilerOptions[0]);
  AssertTrue('test context is complete', TestCtx.IsComplete);
  AssertEquals('test missing inputs empty', Int64(0), Int64(TestCtx.MissingInputs.Count));
end;

procedure TTestLspProject.TestParseRealBlaiseOutputWithSpaces;
var
  Graph: TProjectGraph;
  Err: string;
  MainCtx, TestCtx: TCompilationContext;
begin
  Graph := TProjectGraph.Create();
  AssertTrue('spaced real JSON parses: ' + Err,
    TProjectLoader.ParseResolveJson(JSON_SPACED_REAL, '/tmp/phb/my app', Graph, Err));
  AssertEquals('two contexts', Int64(2), Int64(Graph.Contexts.Count));

  MainCtx := Graph.FindContextById('space-app:main');
  AssertNotNull('main context exists', MainCtx);
  AssertEquals('capitalized backend accepted', 'Blaise', MainCtx.CompilerName);
  AssertEquals('canonical target kept', 'linux-x86_64', MainCtx.Target);
  AssertEquals('targetOs', 'linux', MainCtx.TargetOs);
  AssertEquals('targetCpu', 'x86_64', MainCtx.TargetCpu);
  AssertEquals('spaced mainSource stays one path',
    '/tmp/phb/my app/src/main/pascal/SpaceMain.pas', MainCtx.MainSource);
  AssertEquals('spaced unitPaths[0]',
    '/tmp/phb/my app/src/main/pascal', MainCtx.UnitPaths[0]);
  AssertEquals('spaced unitPaths[1]',
    '/tmp/phb/my app/target/units', MainCtx.UnitPaths[1]);
  AssertEquals('resolver define order preserved', 'APPLE', MainCtx.Defines[0]);
  AssertEquals('resolver define order preserved', 'DEBUG', MainCtx.Defines[1]);
  AssertEquals('resolver define order preserved', 'ZEBRA', MainCtx.Defines[2]);
  AssertEquals('commandLine never parsed into options',
    Int64(1), Int64(MainCtx.CompilerOptions.Count));
  AssertEquals('structured option kept', '--debug', MainCtx.CompilerOptions[0]);
  AssertTrue('main context is complete', MainCtx.IsComplete);

  TestCtx := Graph.FindContextById('space-app:test');
  AssertNotNull('test context exists', TestCtx);
  AssertEquals('spaced test runner',
    '/tmp/phb/my app/src/test/pascal/SpaceTests.pas', TestCtx.MainSource);
  AssertEquals('distinct test unit output dir',
    '/tmp/phb/my app/target/test-units', TestCtx.TestUnitOutputDir);
  AssertNotEquals('test and main compiled dirs stay distinct',
    MainCtx.UnitOutputDir, TestCtx.TestUnitOutputDir);
  AssertTrue('test context is complete', TestCtx.IsComplete);

  AssertTrue('output dir watched',
    Graph.WatchedPaths.IndexOf('/tmp/phb/my app/target') >= 0);
  AssertTrue('test units dir watched',
    Graph.WatchedPaths.IndexOf('/tmp/phb/my app/target/test-units') >= 0);
end;

procedure TTestLspProject.TestDeriveTargetOsCpuCanonicalAndLegacy;
var
  Graph: TProjectGraph;
  Err: string;
  Ctx: TCompilationContext;
begin
  Graph := TProjectGraph.Create();
  AssertTrue('canonical target-only parses',
    TProjectLoader.ParseResolveJson(JSON_TARGET_ONLY_CANONICAL, '/ws/tgt', Graph, Err));
  Ctx := Graph.FindContextById('tgt:main');
  AssertNotNull('canonical ctx exists', Ctx);
  AssertEquals('canonical os derived', 'linux', Ctx.TargetOs);
  AssertEquals('canonical cpu derived', 'x86_64', Ctx.TargetCpu);
  AssertTrue('canonical options still missing',
    Ctx.MissingInputs.IndexOf('compiler.options') >= 0);
  AssertTrue('canonical target not missing',
    Ctx.MissingInputs.IndexOf('compiler.target') < 0);

  Graph := TProjectGraph.Create();
  AssertTrue('legacy target-only parses',
    TProjectLoader.ParseResolveJson(JSON_TARGET_ONLY_LEGACY, '/ws/tgt', Graph, Err));
  Ctx := Graph.FindContextById('tgt:main');
  AssertNotNull('legacy ctx exists', Ctx);
  AssertEquals('legacy os tolerated', 'linux', Ctx.TargetOs);
  AssertEquals('legacy cpu tolerated', 'x86_64', Ctx.TargetCpu);
end;

procedure TTestLspProject.TestSequentialParsesPreserveRootOrder;
var
  Graph: TProjectGraph;
  Err: string;
begin
  Graph := TProjectGraph.Create();
  AssertTrue('parse aggregator',
    TProjectLoader.ParseResolveJson(JSON_AGGREGATOR, '/ws/multi', Graph, Err));
  AssertTrue('parse single into same graph',
    TProjectLoader.ParseResolveJson(JSON_SINGLE_FULL, '/ws/demo-app', Graph, Err));

  AssertEquals('contexts accumulate in resolve order',
    Int64(5), Int64(Graph.Contexts.Count));
  AssertEquals('first root first', 'lib-core:main', Graph.Contexts[0].ContextId);
  AssertEquals('second root second', 'app-cli:main', Graph.Contexts[1].ContextId);
  AssertEquals('second root test third', 'app-cli:test', Graph.Contexts[2].ContextId);
  AssertEquals('later resolve appended', 'demo-app:main', Graph.Contexts[3].ContextId);
  AssertEquals('later resolve test last', 'demo-app:test', Graph.Contexts[4].ContextId);

  AssertEquals('buildOrder accumulates', Int64(4), Int64(Graph.BuildOrder.Count));
  AssertEquals('buildOrder[0]', 'fpc-legacy', Graph.BuildOrder[0]);
  AssertEquals('buildOrder[1]', 'lib-core', Graph.BuildOrder[1]);
  AssertEquals('buildOrder[2]', 'app-cli', Graph.BuildOrder[2]);
  AssertEquals('buildOrder[3]', 'demo-app', Graph.BuildOrder[3]);
end;

procedure TTestLspProject.TestBuildResolveArgsKeepsSpacedPathsSingle;
var
  Cfg: TWorkspaceConfig;
  Args: TList<string>;
begin
  Cfg := TWorkspaceConfig.Create();
  Cfg.CompilerPath := '/opt/my tools/blaise';
  Cfg.SelectedModule := 'my mod';

  Args := TProjectLoader.BuildResolveArgs(Cfg, '');
  AssertEquals('spaced arg count', Int64(5), Int64(Args.Count));
  AssertEquals('arg 0', 'resolve', Args[0]);
  AssertEquals('arg 1', '--compiler', Args[1]);
  AssertEquals('spaced compiler stays one argv entry',
    '/opt/my tools/blaise', Args[2]);
  AssertEquals('arg 3', '-m', Args[3]);
  AssertEquals('spaced module stays one argv entry', 'my mod', Args[4]);
end;

procedure TTestLspProject.TestParseAggregatorWithBuildOrderAndCompilerFilter;
var
  Graph: TProjectGraph;
  Err: string;
  Ok: Boolean;
  LibCtx, AppMainCtx, AppTestCtx: TCompilationContext;
begin
  Graph := TProjectGraph.Create();
  Ok := TProjectLoader.ParseResolveJson(JSON_AGGREGATOR, '/ws/multi', Graph, Err);

  AssertTrue('aggregator parse succeeds: ' + Err, Ok);
  AssertEquals('buildOrder length', Int64(3), Int64(Graph.BuildOrder.Count));
  AssertEquals('buildOrder[0]', 'fpc-legacy', Graph.BuildOrder[0]);
  AssertEquals('buildOrder[1]', 'lib-core', Graph.BuildOrder[1]);
  AssertEquals('buildOrder[2]', 'app-cli', Graph.BuildOrder[2]);

  { fpc-legacy must be filtered out; lib-core:main + app-cli:main + app-cli:test = 3 }
  AssertNull('fpc module filtered out', Graph.FindContextById('fpc-legacy:main'));
  AssertEquals('3 blaise contexts', Int64(3), Int64(Graph.Contexts.Count));

  LibCtx := Graph.FindContextById('lib-core:main');
  AssertNotNull('lib-core:main exists', LibCtx);
  AssertEquals('synthesized target from os+cpu', 'linux-x86_64', LibCtx.Target);
  AssertTrue('lib-core complete', LibCtx.IsComplete);

  AppMainCtx := Graph.FindContextById('app-cli:main');
  AssertNotNull('app-cli:main exists', AppMainCtx);
  AssertEquals('derived targetCpu from target', 'aarch64', AppMainCtx.TargetCpu);
  AssertEquals('derived targetOs from target', 'darwin', AppMainCtx.TargetOs);
  AssertEquals('app-cli dep', 'lib-core', AppMainCtx.DependencyModules[0]);
  AssertTrue('app-cli:main complete', AppMainCtx.IsComplete);

  AppTestCtx := Graph.FindContextById('app-cli:test');
  AssertNotNull('app-cli:test exists', AppTestCtx);
  AssertEquals('app-cli test runner', '/ws/multi/app-cli/src/test/pascal/CliTests.pas', AppTestCtx.MainSource);
  AssertTrue('app-cli:test complete', AppTestCtx.IsComplete);
end;

procedure TTestLspProject.TestUnitPathOrderPreservationAndDistinctDirs;
var
  Graph: TProjectGraph;
  Err: string;
  Ctx: TCompilationContext;
begin
  Graph := TProjectGraph.Create();
  AssertTrue('parse succeeds',
    TProjectLoader.ParseResolveJson(JSON_PATH_ORDER, '/ws/proj', Graph, Err));

  Ctx := Graph.FindContextById('order-check:main');
  AssertNotNull('context exists', Ctx);

  { Verify exact non-alphabetical order is preserved after resolving against projectDir }
  AssertEquals('unitPaths count', Int64(5), Int64(Ctx.UnitPaths.Count));
  AssertEquals('unitPaths[0]', '/ws/proj/z-first', Ctx.UnitPaths[0]);
  AssertEquals('unitPaths[1]', '/ws/proj/a-second', Ctx.UnitPaths[1]);
  AssertEquals('unitPaths[2]', '/ws/m-third', Ctx.UnitPaths[2]);
  AssertEquals('unitPaths[3]', '/ws/proj/b-fourth', Ctx.UnitPaths[3]);
  AssertEquals('unitPaths[4]', '/ws/proj/target/units', Ctx.UnitPaths[4]);

  AssertEquals('includePaths count', Int64(2), Int64(Ctx.IncludePaths.Count));
  AssertEquals('includePaths[0]', '/ws/proj/inc-z', Ctx.IncludePaths[0]);
  AssertEquals('includePaths[1]', '/ws/proj/inc-a', Ctx.IncludePaths[1]);

  { Verify source, test, resources and compiled-unit dirs stay distinct }
  AssertNotEquals('source vs testSource', Ctx.SourceDir, Ctx.TestSourceDir);
  AssertNotEquals('source vs resources', Ctx.SourceDir, Ctx.ResourcesDir);
  AssertNotEquals('resources vs testResources', Ctx.ResourcesDir, Ctx.TestResourcesDir);
  AssertNotEquals('source vs unitOutputDir', Ctx.SourceDir, Ctx.UnitOutputDir);
  AssertNotEquals('outputDir vs unitOutputDir', Ctx.OutputDir, Ctx.UnitOutputDir);
end;

procedure TTestLspProject.TestSelectContextMainVsTestAndAmbiguity;
var
  Graph: TProjectGraph;
  Err: string;
  Selected: TCompilationContext;
  Matches: TList<TCompilationContext>;
  Ambiguous: Boolean;
begin
  Graph := TProjectGraph.Create();
  AssertTrue('parse aggregator',
    TProjectLoader.ParseResolveJson(JSON_AGGREGATOR, '/ws/multi', Graph, Err));

  { Main source file inside app-cli/src/main/pascal belongs to both main & test
    candidates, but SelectContextForFile must cleanly pick app-cli:main. }
  Matches := Graph.FindContextsForFile('/ws/multi/app-cli/src/main/pascal/Helper.pas');
  AssertEquals('main file appears in 2 contexts', Int64(2), Int64(Matches.Count));

  Selected := Graph.SelectContextForFile(
    '/ws/multi/app-cli/src/main/pascal/Helper.pas', '', Ambiguous);
  AssertNotNull('selected main context', Selected);
  AssertEquals('main root preferred', 'app-cli:main', Selected.ContextId);
  AssertFalse('main root is unambiguous', Ambiguous);

  { Test source file inside app-cli/src/test/pascal must cleanly pick app-cli:test. }
  Selected := Graph.SelectContextForFile(
    '/ws/multi/app-cli/src/test/pascal/TestHelper.pas', '', Ambiguous);
  AssertNotNull('selected test context', Selected);
  AssertEquals('test root preferred', 'app-cli:test', Selected.ContextId);
  AssertFalse('test root is unambiguous', Ambiguous);

  { Explicit preferred context overrides default when viable (e.g. viewing main file
    through the test context). }
  Selected := Graph.SelectContextForFile(
    '/ws/multi/app-cli/src/main/pascal/Helper.pas', 'app-cli:test', Ambiguous);
  AssertNotNull('preferred context selected', Selected);
  AssertEquals('explicit preference wins', 'app-cli:test', Selected.ContextId);
  AssertFalse('explicit preference is unambiguous', Ambiguous);

  { Shared file outside both modules' SourceDirs, referenced via unitPaths by both
    lib-core:main and app-cli:main -> two viable contexts disagree -> ambiguous! }
  Selected := Graph.SelectContextForFile('/ws/multi/shared/units/SharedUtil.pas', '', Ambiguous);
  AssertNotNull('ambiguous still returns a deterministic candidate', Selected);
  AssertTrue('shared unit between two modules is ambiguous', Ambiguous);

  { Supplying explicit preferred context resolves the ambiguity. }
  Selected := Graph.SelectContextForFile(
    '/ws/multi/shared/units/SharedUtil.pas', 'app-cli:main', Ambiguous);
  AssertNotNull('preferred resolves ambiguity', Selected);
  AssertEquals('preferred module chosen', 'app-cli:main', Selected.ContextId);
  AssertFalse('explicit preference clears ambiguity', Ambiguous);

  { Unrelated file returns nil, not ambiguous. }
  Selected := Graph.SelectContextForFile('/other/place/Stranger.pas', '', Ambiguous);
  AssertNull('unrelated file has no context', Selected);
  AssertFalse('no context is not ambiguous', Ambiguous);
end;

procedure TTestLspProject.TestMissingStructuredFieldsReported;
var
  Graph: TProjectGraph;
  Err: string;
  MainCtx, TestCtx: TCompilationContext;
begin
  Graph := TProjectGraph.Create();
  AssertTrue('parse incomplete JSON succeeds',
    TProjectLoader.ParseResolveJson(JSON_SINGLE_INCOMPLETE, '/ws/legacy-app', Graph, Err));

  MainCtx := Graph.FindContextById('legacy-app:main');
  AssertNotNull('main ctx present', MainCtx);
  AssertFalse('main ctx incomplete without structured target/options', MainCtx.IsComplete);
  AssertTrue('reports missing compiler.target', MainCtx.MissingInputs.IndexOf('compiler.target') >= 0);
  AssertTrue('reports missing compiler.targetOs', MainCtx.MissingInputs.IndexOf('compiler.targetOs') >= 0);
  AssertTrue('reports missing compiler.targetCpu', MainCtx.MissingInputs.IndexOf('compiler.targetCpu') >= 0);
  AssertTrue('reports missing compiler.options', MainCtx.MissingInputs.IndexOf('compiler.options') >= 0);
  { Must NOT have parsed compiler.commandLine into CompilerOptions }
  AssertEquals('commandLine never parsed into options', Int64(0), Int64(MainCtx.CompilerOptions.Count));

  TestCtx := Graph.FindContextById('legacy-app:test');
  AssertNotNull('test ctx present', TestCtx);
  AssertFalse('test ctx incomplete without structured test fields', TestCtx.IsComplete);
  AssertTrue('reports missing test.unitPaths', TestCtx.MissingInputs.IndexOf('test.unitPaths') >= 0);
  AssertTrue('reports missing test.includePaths', TestCtx.MissingInputs.IndexOf('test.includePaths') >= 0);
  AssertTrue('reports missing test.defines', TestCtx.MissingInputs.IndexOf('test.defines') >= 0);
  AssertTrue('reports missing test.compilerOptions', TestCtx.MissingInputs.IndexOf('test.compilerOptions') >= 0);
  AssertEquals('legacy test unit output falls back to main units',
    MainCtx.UnitOutputDir, TestCtx.TestUnitOutputDir);
end;

procedure TTestLspProject.TestParseResolveJsonErrors;
var
  Graph: TProjectGraph;
  Err: string;
begin
  Graph := TProjectGraph.Create();
  AssertFalse('empty JSON fails',
    TProjectLoader.ParseResolveJson('', '/ws', Graph, Err));
  AssertTrue('empty error non-empty', Err <> '');

  AssertFalse('malformed JSON fails',
    TProjectLoader.ParseResolveJson('{bad json', '/ws', Graph, Err));
  AssertContains('error mentions JSON', 'JSON', Err);

  AssertFalse('array root fails',
    TProjectLoader.ParseResolveJson('[1, 2, 3]', '/ws', Graph, Err));
  AssertTrue('array root error non-empty', Err <> '');

  AssertFalse('object without project or modules fails',
    TProjectLoader.ParseResolveJson('{"foo": "bar"}', '/ws', Graph, Err));
  AssertTrue('missing sections error non-empty', Err <> '');
end;

procedure TTestLspProject.TestBuildResolveArgs;
var
  Cfg: TWorkspaceConfig;
  Args: TList<string>;
begin
  Cfg := TWorkspaceConfig.Create();
  AssertEquals('default pasbuild executable', 'pasbuild', Cfg.PasBuildExecutable);

  Args := TProjectLoader.BuildResolveArgs(Cfg, '');
  AssertEquals('default arg count', Int64(1), Int64(Args.Count));
  AssertEquals('arg 0 is resolve', 'resolve', Args[0]);

  Cfg.Profiles.Add('debug');
  Cfg.Profiles.Add('trace');
  Cfg.CompilerPath := '/opt/blaise/blaise';
  Cfg.SelectedModule := 'cfg-mod';

  Args := TProjectLoader.BuildResolveArgs(Cfg, '');
  AssertEquals('full arg count', Int64(7), Int64(Args.Count));
  AssertEquals('arg 0', 'resolve', Args[0]);
  AssertEquals('arg 1', '-p', Args[1]);
  AssertEquals('arg 2 comma-joined profiles', 'debug,trace', Args[2]);
  AssertEquals('arg 3', '--compiler', Args[3]);
  AssertEquals('arg 4', '/opt/blaise/blaise', Args[4]);
  AssertEquals('arg 5', '-m', Args[5]);
  AssertEquals('arg 6', 'cfg-mod', Args[6]);

  { Explicit module parameter overrides SelectedModule }
  Args := TProjectLoader.BuildResolveArgs(Cfg, 'explicit-mod');
  AssertEquals('explicit module arg', 'explicit-mod', Args[6]);
end;

procedure TTestLspProject.TestCreateStandaloneContext;
var
  Cfg: TWorkspaceConfig;
  Ctx: TCompilationContext;
begin
  Cfg := TWorkspaceConfig.Create();
  Cfg.CompilerPath := '/opt/blaise/blaise';
  Cfg.LibraryPaths.Add('/opt/blaise/stdlib/src/main/pascal');
  Cfg.LibraryPaths.Add('/opt/blaise/extra');

  Ctx := TProjectLoader.CreateStandaloneContext('/tmp/scratch/Hello.pas', Cfg);
  AssertNotNull('standalone ctx created', Ctx);
  AssertEquals('standalone kind', Int64(Ord(ckStandalone)), Int64(Ord(Ctx.Kind)));
  AssertEquals('standalone module name', 'Hello', Ctx.ModuleName);
  AssertEquals('standalone main source', '/tmp/scratch/Hello.pas', Ctx.MainSource);
  AssertEquals('standalone source dir', '/tmp/scratch', Ctx.SourceDir);
  AssertEquals('standalone compiler exe', '/opt/blaise/blaise', Ctx.CompilerExecutable);
  AssertEquals('standalone unit paths count', Int64(3), Int64(Ctx.UnitPaths.Count));
  AssertEquals('buffer dir first', '/tmp/scratch', Ctx.UnitPaths[0]);
  AssertEquals('lib path 1', '/opt/blaise/stdlib/src/main/pascal', Ctx.UnitPaths[1]);
  AssertEquals('lib path 2', '/opt/blaise/extra', Ctx.UnitPaths[2]);
  AssertTrue('standalone complete', Ctx.IsComplete);
end;

procedure TTestLspProject.TestLoadWorkspaceRetainsStaleGraphOnFailure;
var
  TmpRoot, ProjXml, Err: string;
  PrevGraph, NextGraph: TProjectGraph;
  Folders: TStringList;
  Cfg: TWorkspaceConfig;
begin
  TmpRoot := MakeTempRoot('stale');
  try
    ProjXml := TmpRoot + '/project.xml';
    WriteFile(ProjXml, '<project><name>demo-app</name></project>');

    PrevGraph := TProjectGraph.Create();
    PrevGraph.Revision := 7;
    AssertTrue('seed previous graph',
      TProjectLoader.ParseResolveJson(JSON_SINGLE_FULL, TmpRoot, PrevGraph, Err));

    Folders := TStringList.Create();
    Folders.Add(TmpRoot);

    Cfg := TWorkspaceConfig.Create();
    Cfg.PasBuildExecutable := TmpRoot + '/nonexistent-pasbuild-binary';

    NextGraph := TProjectLoader.LoadWorkspace(Folders, Cfg, PrevGraph);
    AssertNotNull('returns retained graph', NextGraph);
    AssertTrue('retained graph marked stale', NextGraph.Stale);
    AssertTrue('retained graph records last error', NextGraph.LastError <> '');
    AssertEquals('retained revision preserved', Int64(7), NextGraph.Revision);
    AssertEquals('retained contexts count', Int64(2), Int64(NextGraph.Contexts.Count));
    AssertTrue('retained context 0 marked stale', NextGraph.Contexts[0].IsStale);
    AssertTrue('retained context 1 marked stale', NextGraph.Contexts[1].IsStale);
    { Previous snapshot must remain unmutated }
    AssertFalse('previous graph remains non-stale', PrevGraph.Stale);
    AssertFalse('previous context 0 remains non-stale', PrevGraph.Contexts[0].IsStale);
  finally
    CleanTempRoot(TmpRoot);
  end;
end;

procedure TTestLspProject.TestFindContainingAndAggregatorProjectXml;
var
  TmpRoot, AggXml, ModDir, ModXml, ModSrcDir, ModFile: string;
  UnrelatedDir, UnrelatedXml, UnrelatedSrc, UnrelatedFile: string;
  FoundXml, FoundAgg: string;
begin
  TmpRoot := MakeTempRoot('discovery');
  try
    { Aggregator declares "sub/mod-a", does NOT declare "sub/unrelated". }
    AggXml := TmpRoot + '/project.xml';
    WriteFile(AggXml,
      '<?xml version="1.0" encoding="UTF-8"?>' + LineEnding +
      '<project>' + LineEnding +
      '  <name>root-agg</name>' + LineEnding +
      '  <build><packaging>pom</packaging></build>' + LineEnding +
      '  <modules>' + LineEnding +
      '    <module activeByDefault="false">sub/mod-a</module>' + LineEnding +
      '  </modules>' + LineEnding +
      '</project>');

    ModDir := TmpRoot + '/sub/mod-a';
    ModSrcDir := ModDir + '/src/main/pascal';
    AssertTrue('mkdir mod-a', ForceDirectories(ModSrcDir));
    ModXml := ModDir + '/project.xml';
    ModFile := ModSrcDir + '/UnitA.pas';
    WriteFile(ModXml, '<project><name>mod-a</name></project>');
    WriteFile(ModFile, 'unit UnitA; interface implementation end.');

    UnrelatedDir := TmpRoot + '/sub/unrelated';
    UnrelatedSrc := UnrelatedDir + '/src/main/pascal';
    AssertTrue('mkdir unrelated', ForceDirectories(UnrelatedSrc));
    UnrelatedXml := UnrelatedDir + '/project.xml';
    UnrelatedFile := UnrelatedSrc + '/UnitU.pas';
    WriteFile(UnrelatedXml, '<project><name>unrelated</name></project>');
    WriteFile(UnrelatedFile, 'unit UnitU; interface implementation end.');

    { Containing project.xml found from deep source file }
    FoundXml := TProjectLoader.FindContainingProjectXml(ModFile);
    AssertEquals('found module project.xml', NormalizeProjectPath(ModXml), FoundXml);

    { Aggregator found because root declares sub/mod-a in <modules> }
    FoundAgg := TProjectLoader.FindAggregatorProjectXml(FoundXml);
    AssertEquals('found parent aggregator', NormalizeProjectPath(AggXml), FoundAgg);

    { Nested unrelated project finds its own project.xml and NO aggregator }
    FoundXml := TProjectLoader.FindContainingProjectXml(UnrelatedFile);
    AssertEquals('found unrelated project.xml', NormalizeProjectPath(UnrelatedXml), FoundXml);
    FoundAgg := TProjectLoader.FindAggregatorProjectXml(FoundXml);
    AssertEquals('unrelated nested project has no aggregator', '', FoundAgg);
  finally
    CleanTempRoot(TmpRoot);
  end;
end;

procedure TTestLspProject.TestWorkspaceWatcherRescanFallback;
var
  TmpRoot, FileA: string;
  Watcher: TWorkspaceWatcher;
  Changes: TList<TFileChange>;
  OrigMs: Int64;
begin
  TmpRoot := MakeTempRoot('watcher');
  try
    FileA := NormalizeProjectPath(TmpRoot + '/watched.pas');
    WriteFile(FileA, 'unit Watched; interface implementation end.');

    Watcher := TWorkspaceWatcher.Create();
    AssertTrue('WatchPath succeeds', Watcher.WatchPath(FileA));
    AssertEquals('tracked count is 1', Int64(1), Int64(Watcher.TrackedCount));

    { No change yet }
    Changes := Watcher.RescanChangedPaths();
    AssertEquals('no changes initially', Int64(0), Int64(Changes.Count));

    { Advance mtime by 5 seconds deterministically (FileAge has 1s resolution) }
    OrigMs := GetModifiedMillis(FileA);
    SetModifiedMillis(FileA, OrigMs + 5000);

    Changes := Watcher.RescanChangedPaths();
    AssertEquals('detects mtime change', Int64(1), Int64(Changes.Count));
    AssertEquals('changed path matches', FileA, Changes[0].Path);
    AssertEquals('change kind is fcChanged', Int64(Ord(fcChanged)), Int64(Ord(Changes[0].Kind)));

    { Second rescan without further change is empty }
    Changes := Watcher.RescanChangedPaths();
    AssertEquals('clean after rescan', Int64(0), Int64(Changes.Count));

    { Delete file -> fcDeleted }
    DeleteFile(FileA);
    Changes := Watcher.RescanChangedPaths();
    AssertEquals('detects deletion', Int64(1), Int64(Changes.Count));
    AssertEquals('deleted kind is fcDeleted', Int64(Ord(fcDeleted)), Int64(Ord(Changes[0].Kind)));

    { Recreate file -> fcChanged }
    WriteFile(FileA, 'unit Watched2; interface implementation end.');
    Changes := Watcher.RescanChangedPaths();
    AssertEquals('detects recreation', Int64(1), Int64(Changes.Count));
    AssertEquals('recreated kind is fcChanged', Int64(Ord(fcChanged)), Int64(Ord(Changes[0].Kind)));

    Watcher.UnwatchPath(FileA);
    AssertEquals('tracked count after unwatch', Int64(0), Int64(Watcher.TrackedCount));
  finally
    CleanTempRoot(TmpRoot);
  end;
end;

procedure TTestLspProject.TestFolderProfilesOverrideGlobal;
var
  Cfg: TWorkspaceConfig;
  Own: TStringList;
  Args: TList<string>;
begin
  Cfg := TWorkspaceConfig.Create();
  Cfg.Profiles.Add('global');
  Own := TStringList.Create();
  Own.Add('local-a');
  Own.Add('local-b');
  Cfg.SetFolderProfiles('/ws/app', Own);

  Args := TProjectLoader.BuildResolveArgs(Cfg, '', '/ws/app');
  AssertEquals('folder arg count', Int64(3), Int64(Args.Count));
  AssertEquals('folder arg 0 is resolve', 'resolve', Args[0]);
  AssertEquals('folder arg 1', '-p', Args[1]);
  AssertEquals('folder profiles replace global', 'local-a,local-b', Args[2]);

  { The two-argument form keeps using the global list. }
  Args := TProjectLoader.BuildResolveArgs(Cfg, '');
  AssertEquals('global arg count', Int64(3), Int64(Args.Count));
  AssertEquals('global profiles unchanged', 'global', Args[2]);
end;

procedure TTestLspProject.TestFolderProfilesFallBackToGlobal;
var
  Cfg: TWorkspaceConfig;
  Args: TList<string>;
begin
  Cfg := TWorkspaceConfig.Create();
  Cfg.Profiles.Add('global');

  Args := TProjectLoader.BuildResolveArgs(Cfg, '', '/ws/other');
  AssertEquals('unknown folder arg count', Int64(3), Int64(Args.Count));
  AssertEquals('unknown folder uses global', 'global', Args[2]);

  { An entry with no profiles replaces the global list with nothing, so no -p. }
  Cfg.SetFolderProfiles('/ws/bare', nil);
  Args := TProjectLoader.BuildResolveArgs(Cfg, '', '/ws/bare');
  AssertEquals('empty folder entry passes no -p', Int64(1), Int64(Args.Count));
  AssertEquals('empty folder entry arg 0', 'resolve', Args[0]);
end;

procedure TTestLspProject.TestFolderProfilesNormalisePaths;
var
  Cfg: TWorkspaceConfig;
  Own, Found: TStringList;
begin
  Cfg := TWorkspaceConfig.Create();
  Own := TStringList.Create();
  Own.Add('local');
  Cfg.SetFolderProfiles('/ws/x/../app/', Own);
  { The stored copy must not follow later changes to the caller's list. }
  Own.Clear();

  Found := Cfg.FindFolderProfiles('/ws/app');
  AssertNotNull('normalised lookup finds the entry', Found);
  AssertEquals('stored copy has one profile', Int64(1), Int64(Found.Count));
  AssertEquals('stored copy keeps the profile', 'local', Found[0]);
  AssertTrue('other folder has no entry', Cfg.FindFolderProfiles('/ws/other') = nil);
  AssertTrue('empty path has no entry', Cfg.FindFolderProfiles('') = nil);
end;

procedure TTestLspProject.TestLoadWorkspaceUsesPerFolderProfiles;
var
  TmpRoot, FolderA, FolderB, ScriptPath, LogPath, JsonPath, Script: string;
  Folders, Own, Lines: TStringList;
  Cfg: TWorkspaceConfig;
  Graph: TProjectGraph;
begin
  { The fake pasbuild is a POSIX shell script. }
  if DirectorySeparator = '\' then
    Ignore('fake pasbuild is a POSIX shell script');

  TmpRoot := MakeTempRoot('folder-profiles');
  try
    { The second folder's path contains a space. }
    FolderA := TmpRoot + '/alpha';
    FolderB := TmpRoot + '/folder with space/beta';
    AssertTrue('create folder alpha', ForceDirectories(FolderA));
    AssertTrue('create folder beta', ForceDirectories(FolderB));
    WriteFile(FolderA + '/project.xml', '<project><name>alpha</name></project>');
    WriteFile(FolderB + '/project.xml', '<project><name>beta</name></project>');

    { The fake records its working directory and argv, then prints a resolve result. }
    LogPath := TmpRoot + '/argv.log';
    JsonPath := TmpRoot + '/resolve.json';
    WriteFile(JsonPath, JSON_SINGLE_FULL);
    ScriptPath := TmpRoot + '/fake-pasbuild';
    Script := '#!/bin/sh' + #10 +
      'echo "$(pwd)|$*" >> ''' + LogPath + '''' + #10 +
      'cat ''' + JsonPath + '''' + #10;
    WriteFile(ScriptPath, Script);
    SetPermissions(ScriptPath, $1ED);

    Folders := TStringList.Create();
    Folders.Add(FolderA);
    Folders.Add(FolderB);

    Own := TStringList.Create();
    Own.Add('beta');
    Cfg := TWorkspaceConfig.Create();
    Cfg.PasBuildExecutable := ScriptPath;
    Cfg.Profiles.Add('global');
    Cfg.SetFolderProfiles(FolderB, Own);

    Graph := TProjectLoader.LoadWorkspace(Folders, Cfg, nil);
    AssertFalse('fake resolve succeeded: ' + Graph.LastError, Graph.Stale);

    Lines := TStringList.Create();
    Lines.LoadFromFile(LogPath);
    AssertEquals('one resolve per folder', Int64(2), Int64(Lines.Count));
    AssertTrue('alpha resolved with global profiles',
      Pos('alpha|resolve -p global', Lines[0]) > 0);
    AssertTrue('beta resolved with its own profiles',
      Pos('folder with space/beta|resolve -p beta', Lines[1]) > 0);
  finally
    CleanTempRoot(TmpRoot);
  end;
end;

initialization
  RegisterTest(TTestLspProject);

end.
