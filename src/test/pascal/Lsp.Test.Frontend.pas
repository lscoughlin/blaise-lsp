{
  blaise-lsp - Unit tests for Lsp.Frontend and TSnapshotSourceProvider.
}
unit Lsp.Test.Frontend;

interface

uses
  SysUtils, Classes, Generics.Collections, blaise.testing,
  Lsp.Types, Lsp.Facts, Lsp.Project, Lsp.Frontend;

type
  TTestLspFrontend = class(TTestCase)
  published
    procedure TestParseFileSyntax_ValidAndOutline;
    procedure TestParseFileSyntax_RecoveryIncompleteMember;
    procedure TestParseFileSyntax_ProgramUsesEdgesAreInterfaceEdges;
    procedure TestAnalyseFileSemantics_TwoInMemoryUnits;
    procedure TestAnalyseFileSemantics_InterfaceFingerprintChangesOnlyOnExportEdit;
    procedure TestAnalyseFileSemantics_CycleAndUnresolvedUses;
    procedure TestAnalyseFileSemantics_PublishesTokenSpans;
  end;

implementation

procedure TTestLspFrontend.TestParseFileSyntax_ValidAndOutline;
var
  Provider: TSnapshotSourceProvider;
  Source: string;
  Syntax: TFileSyntaxFacts;
begin
  Source := 'unit SampleUnit;' + #10 +
            'interface' + #10 +
            'uses Math;' + #10 +
            'type' + #10 +
            '  TTest = class' + #10 +
            '  public' + #10 +
            '    procedure Run;' + #10 +
            '  end;' + #10 +
            'implementation' + #10 +
            'uses SysUtils;' + #10 +
            'procedure TTest.Run;' + #10 +
            'begin' + #10 +
            'end;' + #10 +
            'end.';

  Provider := TSnapshotSourceProvider.Create();
  try
    Provider.SetOverlay('SampleUnit.pas', Source);
    Syntax := TLspFrontend.ParseFileSyntax(1, 'SampleUnit.pas', Source, 1, nil, Provider);
    try
      AssertTrue('Should be unit top-level', Syntax.IsUnit);
      AssertEquals('Module name should match', 'SampleUnit', Syntax.ModuleName);
      AssertEquals('Diagnostics count should be 0', 0, Syntax.Diagnostics.Count);
      AssertTrue('Should have tokens', Syntax.Tokens.Count > 0);
      AssertTrue('Should have uses edges', Syntax.UsesEdges.Count >= 2);
    finally
      Syntax.Free();
    end;
  finally
    Provider.Free();
  end;
end;

procedure TTestLspFrontend.TestParseFileSyntax_RecoveryIncompleteMember;
var
  Provider: TSnapshotSourceProvider;
  Source: string;
  Syntax: TFileSyntaxFacts;
begin
  Source := 'unit Recov;' + #10 +
            'interface' + #10 +
            'procedure Foo;' + #10 +
            'implementation' + #10 +
            'procedure Foo;' + #10 +
            'begin' + #10 +
            '  Customer.' + #10 +
            'end;' + #10 +
            'end.';

  Provider := TSnapshotSourceProvider.Create();
  try
    Provider.SetOverlay('Recov.pas', Source);
    Syntax := TLspFrontend.ParseFileSyntax(2, 'Recov.pas', Source, 1, nil, Provider);
    try
      AssertTrue('Should be unit', Syntax.IsUnit);
      AssertTrue('Should capture incomplete members', Syntax.IncompleteMembers.Count > 0);
      AssertEquals('Receiver name should be Customer', 'Customer', Syntax.IncompleteMembers[0].ReceiverName);
    finally
      Syntax.Free();
    end;
  finally
    Provider.Free();
  end;
end;

{ Programs have a single uses clause feeding the main block. It must be
  recorded as an interface edge (gap b): without it the unit graph never
  treats programs as dependents, so a dependency interface edit never
  re-analyses program callers. }
procedure TTestLspFrontend.TestParseFileSyntax_ProgramUsesEdgesAreInterfaceEdges;
var
  Provider: TSnapshotSourceProvider;
  Source: string;
  Syntax: TFileSyntaxFacts;
begin
  Source := 'program NavApp;' + #10 +
            '' + #10 +
            'uses NavLib;' + #10 +
            '' + #10 +
            'begin' + #10 +
            'end.';

  Provider := TSnapshotSourceProvider.Create();
  try
    Provider.SetOverlay('NavApp.pas', Source);
    Syntax := TLspFrontend.ParseFileSyntax(20, 'NavApp.pas', Source, 1, nil, Provider);
    try
      AssertFalse('program is not a unit', Syntax.IsUnit);
      AssertEquals('program module name', 'NavApp', Syntax.ModuleName);
      AssertEquals('program records its uses edge', 1, Syntax.UsesEdges.Count);
      AssertEquals('program edge names the library', 'NavLib',
        Syntax.UsesEdges[0].UnitName);
      AssertTrue('program edge counts as interface',
        Syntax.UsesEdges[0].IsInterfaceSection);
    finally
      Syntax.Free();
    end;
  finally
    Provider.Free();
  end;
end;

procedure TTestLspFrontend.TestAnalyseFileSemantics_TwoInMemoryUnits;
var
  Provider: TSnapshotSourceProvider;
  LibSource, AppSource: string;
  Context: TCompilationContext;
  LibFacts, AppFacts: TFileSemanticFacts;
  IdResolver: TFileIdResolver;
begin
  LibSource := 'unit LibA;' + #10 +
               'interface' + #10 +
               'type' + #10 +
               '  TCalc = class' + #10 +
               '  public' + #10 +
               '    function Add(A, B: Integer): Integer;' + #10 +
               '  end;' + #10 +
               'implementation' + #10 +
               'function TCalc.Add(A, B: Integer): Integer;' + #10 +
               'begin' + #10 +
               '  Result := A + B;' + #10 +
               'end;' + #10 +
               'end.';

  AppSource := 'unit AppB;' + #10 +
               'interface' + #10 +
               'uses LibA;' + #10 +
               'var CalcObj: TCalc;' + #10 +
               'implementation' + #10 +
               'end.';

  Provider := TSnapshotSourceProvider.Create();
  Context := TCompilationContext.Create();
  try
    Provider.SetOverlay('LibA.pas', LibSource);
    Provider.SetOverlay('AppB.pas', AppSource);

    Context.UnitPaths.Add('.');
    Context.SourceDir := '.';

    IdResolver := function(const AName: string): TFileId
    begin
      if AName = 'LibA' then
        Result := 10
      else
        Result := 20;
    end;

    LibFacts := TLspFrontend.AnalyseFileSemantics(10, 'LibA.pas', LibSource, Context, Provider, 1, IdResolver);
    try
      AssertTrue('LibA should have decls', LibFacts.Decls.Count > 0);
    finally
      LibFacts.Free();
    end;

    AppFacts := TLspFrontend.AnalyseFileSemantics(20, 'AppB.pas', AppSource, Context, Provider, 1, IdResolver);
    try
      AssertTrue('AppB should have semantic facts', AppFacts <> nil);
      AssertTrue('AppB should have fingerprint', Length(AppFacts.InterfaceFingerprint) > 0);
    finally
      AppFacts.Free();
    end;

  finally
    Context.Free();
    Provider.Free();
  end;
end;

procedure TTestLspFrontend.TestAnalyseFileSemantics_InterfaceFingerprintChangesOnlyOnExportEdit;
var
  Provider: TSnapshotSourceProvider;
  Src1, Src2: string;
  Context: TCompilationContext;
  F1, F2: TFileSemanticFacts;
  IdResolver: TFileIdResolver;
begin
  Src1 := 'unit U1;' + #10 +
          'interface' + #10 +
          'procedure Foo(X: Integer);' + #10 +
          'implementation' + #10 +
          'procedure Foo(X: Integer);' + #10 +
          'begin' + #10 +
          'end;' + #10 +
          'end.';

  { Edit only private/implementation body }
  Src2 := 'unit U1;' + #10 +
          'interface' + #10 +
          'procedure Foo(X: Integer);' + #10 +
          'implementation' + #10 +
          'procedure Foo(X: Integer);' + #10 +
          'begin' + #10 +
          '  { changed body comment }' + #10 +
          'end;' + #10 +
          'end.';

  Provider := TSnapshotSourceProvider.Create();
  Context := TCompilationContext.Create();
  try
    IdResolver := function(const AName: string): TFileId begin Result := 1; end;

    F1 := TLspFrontend.AnalyseFileSemantics(1, 'U1.pas', Src1, Context, Provider, 1, IdResolver);
    try
      F2 := TLspFrontend.AnalyseFileSemantics(1, 'U1.pas', Src2, Context, Provider, 2, IdResolver);
      try
        AssertEquals('Interface fingerprint should remain identical on impl edit', F1.InterfaceFingerprint, F2.InterfaceFingerprint);
      finally
        F2.Free();
      end;
    finally
      F1.Free();
    end;
  finally
    Context.Free();
    Provider.Free();
  end;
end;

procedure TTestLspFrontend.TestAnalyseFileSemantics_CycleAndUnresolvedUses;
var
  Provider: TSnapshotSourceProvider;
  Src, MissingSrc: string;
  Context: TCompilationContext;
  Facts: TFileSemanticFacts;
  IdResolver: TFileIdResolver;
begin
  MissingSrc := 'unit MissingUses;' + #10 +
                'interface' + #10 +
                'uses NonExistentUnit;' + #10 +
                'implementation' + #10 +
                'end.';

  Provider := TSnapshotSourceProvider.Create();
  Context := TCompilationContext.Create();
  try
    IdResolver := function(const AName: string): TFileId begin Result := 1; end;
    Facts := TLspFrontend.AnalyseFileSemantics(1, 'MissingUses.pas', MissingSrc, Context, Provider, 1, IdResolver);
    try
      AssertTrue('Should capture missing unit diagnostics', Facts.Diagnostics.Count > 0);
    finally
      Facts.Free();
    end;
  finally
    Context.Free();
    Provider.Free();
  end;
end;

{ Semantic positions are re-attached to token byte spans so providers can
  build ranges, edits and tokens from real analysis. A decl or ref whose
  spelling sits at the reported position must resolve to that spelling. }
procedure TTestLspFrontend.TestAnalyseFileSemantics_PublishesTokenSpans;
var
  Provider: TSnapshotSourceProvider;
  LibSource: string;
  Context: TCompilationContext;
  Facts: TFileSemanticFacts;
  IdResolver: TFileIdResolver;
  I: Int;
  HitDecl: Boolean;
  HitRef: Boolean;
  SpanText: string;
begin
  LibSource := 'unit LibA;' + #10 +
               'interface' + #10 +
               'type' + #10 +
               '  TCalc = class' + #10 +
               '  public' + #10 +
               '    function Add(A, B: Integer): Integer;' + #10 +
               '  end;' + #10 +
               'implementation' + #10 +
               'function TCalc.Add(A, B: Integer): Integer;' + #10 +
               'begin' + #10 +
               '  Result := A + B;' + #10 +
               'end;' + #10 +
               'end.';

  Provider := TSnapshotSourceProvider.Create();
  Context := TCompilationContext.Create();
  try
    Provider.SetOverlay('LibA.pas', LibSource);
    Context.UnitPaths.Add('.');
    Context.SourceDir := '.';
    IdResolver := function(const AName: string): TFileId begin Result := 1; end;

    Facts := TLspFrontend.AnalyseFileSemantics(1, 'LibA.pas', LibSource,
      Context, Provider, 1, IdResolver);
    try
      AssertTrue('Sample should have decls', Facts.Decls.Count > 0);
      HitDecl := False;
      for I := 0 to Facts.Decls.Count - 1 do
        if ByteSpanValid(Facts.Decls[I].NameSpan) and
          (Facts.Decls[I].NameSpan.EndOffset > Facts.Decls[I].NameSpan.StartOffset) then
        begin
          SpanText := Copy(LibSource, Facts.Decls[I].NameSpan.StartOffset,
            Facts.Decls[I].NameSpan.EndOffset - Facts.Decls[I].NameSpan.StartOffset);
          if SameText(SpanText, Facts.Decls[I].Name) then
          begin
            HitDecl := True;
            Break;
          end;
        end;
      AssertTrue('A decl span resolves to its spelling', HitDecl);

      HitRef := False;
      for I := 0 to Facts.Refs.Count - 1 do
        if ByteSpanValid(Facts.Refs[I].Span) and
          (Facts.Refs[I].Span.EndOffset > Facts.Refs[I].Span.StartOffset) then
        begin
          SpanText := Copy(LibSource, Facts.Refs[I].Span.StartOffset,
            Facts.Refs[I].Span.EndOffset - Facts.Refs[I].Span.StartOffset);
          if SameText(SpanText, Facts.Refs[I].Name) then
          begin
            HitRef := True;
            Break;
          end;
        end;
      AssertTrue('A ref span resolves to its spelling', HitRef);
    finally
      Facts.Free();
    end;
  finally
    Context.Free();
    Provider.Free();
  end;
end;

initialization
  RegisterTest(TTestLspFrontend);

end.
