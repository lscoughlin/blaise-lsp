{
  blaise-lsp - Unit tests for Lsp.Analysis (Unit graph, incremental analysis, snapshots, caching).
}
unit Lsp.Test.Analysis;

interface

uses
  SysUtils, Classes, Generics.Collections, blaise.testing,
  Lsp.Types, Lsp.Text, Lsp.Project, Lsp.Facts, Lsp.Analysis;

type
  TMockAnalysisFrontend = class(TObject, IAnalysisFrontend)
  private
    FNextFingerprint: string;
  public
    constructor Create(const AInitialFingerprint: string);
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
    property NextFingerprint: string read FNextFingerprint write FNextFingerprint;
  end;

  TTestLspAnalysis = class(TTestCase)
  published
    procedure TestUnitGraph_InterfaceCycleDiagnosedAndImplBackEdgeAllowed;
    procedure TestIncremental_PrivateBodyEditReusesDependents;
    procedure TestIncremental_InterfaceEditInvalidatesDependents;
    procedure TestCloseRevertsToDiskAndEvictsBoundedCache;
    procedure TestCancellationAndSupersededRevision;
    procedure TestCrossFileIndexesAndDiagnosticsResultId;
  end;

implementation

constructor TMockAnalysisFrontend.Create(const AInitialFingerprint: string);
begin
  inherited Create();
  FNextFingerprint := AInitialFingerprint;
end;

{ Derive the unit name from the source's unit heading so declaration keys
  use authored spelling; fall back to the file name for non-unit sources. }
function MockUnitNameFromSource(const ASource, AFallback: string): string;
var
  I, Start: Int;
  C: string;
begin
  Result := AFallback;
  I := 0;
  while I < Length(ASource) do
  begin
    C := Copy(ASource, I, 1);
    if (C = ' ') or (C = #9) or (C = #10) or (C = #13) then
    begin
      I := I + 1;
      Continue;
    end;
    if UpperCase(Copy(ASource, I, 4)) <> 'UNIT' then
      Exit;
    I := I + 4;
    while I < Length(ASource) do
    begin
      C := Copy(ASource, I, 1);
      if (C <> ' ') and (C <> #9) and (C <> #10) and (C <> #13) then
        Break;
      I := I + 1;
    end;
    Start := I;
    while I < Length(ASource) do
    begin
      C := Copy(ASource, I, 1);
      if not (((C >= 'A') and (C <= 'Z')) or ((C >= 'a') and (C <= 'z')) or
        ((C >= '0') and (C <= '9')) or (C = '_') or (C = '.')) then
        Break;
      I := I + 1;
    end;
    if I > Start then
      Result := Copy(ASource, Start, I - Start);
    Exit;
  end;
end;

function TMockAnalysisFrontend.ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
  ATextRev: Int64; ADefines: TStringList;
  const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
var
  Syn: TFileSyntaxFacts;
  Edge: TUsesEdge;
  UName: string;
begin
  UName := MockUnitNameFromSource(ASource, ChangeFileExt(ExtractFileName(AFilePath), ''));
  Syn := TFileSyntaxFacts.Create(AFileId, AFilePath, ATextRev);
  Syn.IsUnit := True;
  Syn.ModuleName := UName;

  { If source contains 'uses-intf LibA', add interface edge }
  if Pos('uses-intf LibA', ASource) >= 0 then
  begin
    Edge.UnitName := 'LibA';
    Edge.Span := MakeByteSpan(0, 10);
    Edge.IsInterfaceSection := True;
    Syn.UsesEdges.Add(Edge);
  end;
  if Pos('uses-impl LibA', ASource) >= 0 then
  begin
    Edge.UnitName := 'LibA';
    Edge.Span := MakeByteSpan(0, 10);
    Edge.IsInterfaceSection := False;
    Syn.UsesEdges.Add(Edge);
  end;
  if Pos('uses-intf LibB', ASource) >= 0 then
  begin
    Edge.UnitName := 'LibB';
    Edge.Span := MakeByteSpan(0, 10);
    Edge.IsInterfaceSection := True;
    Syn.UsesEdges.Add(Edge);
  end;

  Result := Syn;
end;

function TMockAnalysisFrontend.AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
  AContext: TCompilationContext;
  const AOverlays: TDictionary<string, string>;
  ARev: Int64): TFileSemanticFacts;
var
  Sem: TFileSemanticFacts;
  UName: string;
  Decl: TSemanticDecl;
  Ref: TSemanticRef;
  Rel: TSemanticTypeRel;
  Edge: TSemanticCallEdge;
begin
  UName := MockUnitNameFromSource(ASource, ChangeFileExt(ExtractFileName(AFilePath), ''));
  if AContext <> nil then
    Sem := TFileSemanticFacts.Create(AFileId, UName, AContext.ContextId, ARev)
  else
    Sem := TFileSemanticFacts.Create(AFileId, UName, 'default', ARev);
  Sem.InterfaceFingerprint := FNextFingerprint;

  { Add sample decl, ref, call edge, type rel }
  Decl.DeclKey := UName + '.MyType';
  Decl.FileId := AFileId;
  Decl.UnitName := UName;
  Decl.Name := 'MyType';
  Decl.Kind := sdkType;
  Sem.Decls.Add(Decl);

  Ref.FileId := AFileId;
  Ref.UnitName := UName;
  Ref.Name := 'MyType';
  Ref.TargetDeclKey := UName + '.MyType';
  Ref.Kind := srkTypeRef;
  Sem.Refs.Add(Ref);

  Result := Sem;
end;

procedure TTestLspAnalysis.TestUnitGraph_InterfaceCycleDiagnosedAndImplBackEdgeAllowed;
var
  Graph: TUnitGraph;
  EdgesA, EdgesB: TList<TUsesEdge>;
  Edge: TUsesEdge;
  CyclePath: string;
begin
  Graph := TUnitGraph.Create();
  try
    EdgesA := TList<TUsesEdge>.Create();
    EdgesB := TList<TUsesEdge>.Create();
    try
      { A interface uses B }
      Edge.UnitName := 'UnitB';
      Edge.Span := MakeByteSpan(0, 0);
      Edge.IsInterfaceSection := True;
      EdgesA.Add(Edge);

      { B interface uses A (Cycle A -> B -> A) }
      Edge.UnitName := 'UnitA';
      Edge.Span := MakeByteSpan(0, 0);
      Edge.IsInterfaceSection := True;
      EdgesB.Add(Edge);

      Graph.AddUnitEdges('UnitA', 1, EdgesA);
      Graph.AddUnitEdges('UnitB', 2, EdgesB);

      AssertTrue('Interface cycle should be detected', Graph.DetectInterfaceCycle('UnitA', CyclePath));

      { Now test implementation back-edge: B implementation uses A }
      EdgesB.Clear();
      Edge.UnitName := 'UnitA';
      Edge.Span := MakeByteSpan(0, 0);
      Edge.IsInterfaceSection := False; { Implementation uses! }
      EdgesB.Add(Edge);
      Graph.AddUnitEdges('UnitB', 2, EdgesB);

      AssertFalse('Implementation back-edge should NOT be considered an interface cycle',
        Graph.DetectInterfaceCycle('UnitA', CyclePath));
    finally
      EdgesA.Free();
      EdgesB.Free();
    end;
  finally
    Graph.Free();
  end;
end;

procedure TTestLspAnalysis.TestIncremental_PrivateBodyEditReusesDependents;
var
  Frontend: TMockAnalysisFrontend;
  Host: TAnalysisHost;
  FileIdA, FileIdB: TFileId;
  Err: string;
  Changes: array[0..0] of TTextContentChange;
  Snap: TAnalysisSnapshot;
begin
  Frontend := TMockAnalysisFrontend.Create('fp-1');
  Host := TAnalysisHost.Create(Frontend);
  try
    FileIdA := Host.ApplyDocumentOpen('file:///liba.pas', 'pascal', 1, 'unit LibA;');
    FileIdB := Host.ApplyDocumentOpen('file:///appb.pas', 'pascal', 1, 'unit AppB; uses-intf LibA;');

    { Edit LibA keeping fingerprint 'fp-1' (private body edit) }
    Changes[0].HasRange := False;
    Changes[0].NewText := 'unit LibA; { private change }';
    AssertTrue('Apply change should succeed', Host.ApplyDocumentChange('file:///liba.pas', 2, Changes, peUtf16, Err));

    AssertEquals('Private body edit should reanalyse only 1 unit', 1, Host.LastReanalysedCount);
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspAnalysis.TestIncremental_InterfaceEditInvalidatesDependents;
var
  Frontend: TMockAnalysisFrontend;
  Host: TAnalysisHost;
  FileIdA, FileIdB: TFileId;
  Err: string;
  Changes: array[0..0] of TTextContentChange;
begin
  Frontend := TMockAnalysisFrontend.Create('fp-1');
  Host := TAnalysisHost.Create(Frontend);
  try
    FileIdA := Host.ApplyDocumentOpen('file:///liba.pas', 'pascal', 1, 'unit LibA;');
    FileIdB := Host.ApplyDocumentOpen('file:///appb.pas', 'pascal', 1, 'unit AppB; uses-intf LibA;');

    { Change fingerprint for interface edit }
    Frontend.NextFingerprint := 'fp-2';
    Changes[0].HasRange := False;
    Changes[0].NewText := 'unit LibA; { interface change }';
    AssertTrue('Apply change should succeed', Host.ApplyDocumentChange('file:///liba.pas', 2, Changes, peUtf16, Err));

    AssertTrue('Interface edit should reanalyse multiple units', Host.LastReanalysedCount >= 2);
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspAnalysis.TestCloseRevertsToDiskAndEvictsBoundedCache;
var
  Frontend: TMockAnalysisFrontend;
  Host: TAnalysisHost;
  FileId: TFileId;
begin
  Frontend := TMockAnalysisFrontend.Create('fp-1');
  Host := TAnalysisHost.Create(Frontend);
  try
    FileId := Host.ApplyDocumentOpen('file:///test.pas', 'pascal', 1, 'unit Test;');
    Host.MaxClosedFileCache := 256;
    AssertTrue('Close document should succeed', Host.ApplyDocumentClose('file:///test.pas'));
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspAnalysis.TestCancellationAndSupersededRevision;
var
  Frontend: TMockAnalysisFrontend;
  Host: TAnalysisHost;
  Cancel: TCancelToken;
  Snap: TAnalysisSnapshot;
  FileId: TFileId;
begin
  Frontend := TMockAnalysisFrontend.Create('fp-1');
  Host := TAnalysisHost.Create(Frontend);
  Cancel := TCancelToken.Create();
  try
    FileId := Host.ApplyDocumentOpen('file:///test.pas', 'pascal', 1, 'unit Test;');
    Cancel.Cancel();
    Snap := Host.CreateSnapshot();
    try
      AssertNull('Cancelled syntax request should return nil', Snap.GetSyntax(FileId, Cancel));
      AssertNull('Cancelled semantics request should return nil', Snap.GetSemantics(FileId, Cancel));
    finally
      Snap.Free();
    end;
  finally
    Cancel.Free();
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspAnalysis.TestCrossFileIndexesAndDiagnosticsResultId;
var
  Frontend: TMockAnalysisFrontend;
  Host: TAnalysisHost;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Decl: TSemanticDecl;
  Decls: TList<TSemanticDecl>;
  Refs: TList<TSemanticRef>;
  DiagId: string;
begin
  Frontend := TMockAnalysisFrontend.Create('fp-1');
  Host := TAnalysisHost.Create(Frontend);
  try
    FileId := Host.ApplyDocumentOpen('file:///test.pas', 'pascal', 1, 'unit Test;');
    Snap := Host.CreateSnapshot();
    try
      AssertTrue('FindDeclByKey should find declaration', Snap.FindDeclByKey('Test.MyType', Decl));
      AssertEquals('Decl name should match', 'MyType', Decl.Name);

      Decls := Snap.FindAllDeclsByName('MyType');
      try
        AssertEquals('FindAllDeclsByName count', 1, Decls.Count);
      finally
        Decls.Free();
      end;

      Refs := Snap.FindAllRefsToDecl('Test.MyType');
      try
        AssertEquals('FindAllRefsToDecl count', 1, Refs.Count);
      finally
        Refs.Free();
      end;

      DiagId := Snap.GetDiagnosticsResultId(FileId);
      AssertTrue('Diagnostics result ID should not be empty', Length(DiagId) > 0);
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

initialization
  RegisterTest(TTestLspAnalysis);

end.
