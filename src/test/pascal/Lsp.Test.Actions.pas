{
  blaise-lsp - Code actions for unresolved names (card F12) unit tests.

  Covers the F12 row of the provider plan against a marker-driven mock
  frontend on top of the real analysis host: an unresolved name with a
  unique visible export proposes an implementation uses addition; resolve
  revalidates diagnostic, target, region and dependency revision and
  rejects competing exports and new interface cycles; applying the edit
  and reanalysing clears the diagnostic. The H4 race fixtures (pinned
  snapshot isolation, cancellation, superseded revisions) ride along in
  every query test.
}
unit Lsp.Test.Actions;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections, StrUtils,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Server, Lsp.Analysis, Lsp.Facts,
  Lsp.Project,
  Lsp.Ide.Actions, Lsp.Protocol.Actions;

const
  A12_LIBA_URI = 'file:///a12/liba.pas';
  A12_LIBB_URI = 'file:///a12/libb.pas';
  A12_APP_URI = 'file:///a12/app.pas';
  A12_APPUSES_URI = 'file:///a12/appuses.pas';
  A12_APPFIXED_URI = 'file:///a12/appfixed.pas';
  A12_APPR_URI = 'file:///a12/appr.pas';
  A12_APPD_URI = 'file:///a12/appd.pas';
  A12_PROG_URI = 'file:///a12/prog.pas';
  A12_CYCA_URI = 'file:///a12/cyca.pas';
  A12_CYCB_URI = 'file:///a12/cycb.pas';

  A12_LIBA_TEXT =
    'unit LibA;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'function Calc(X: Int): Int;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'function Calc(X: Int): Int;'#10 +
    'begin'#10 +
    '  Result := X * 2;'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  A12_LIBB_TEXT =
    'unit LibB;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'function Calc(X: Int): Int;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'function Calc(X: Int): Int;'#10 +
    'begin'#10 +
    '  Result := X + 1;'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  A12_APP_TEXT =
    'unit App;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'function Total(X: Int): Int;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'function Total(X: Int): Int;'#10 +
    'begin'#10 +
    '  Result := Calc(X); {UNRESOLVED:Calc:LibA}'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  A12_APPUSES_TEXT =
    'unit AppUses;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'function Total(X: Int): Int;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'uses Sys;'#10 +
    ''#10 +
    'function Total(X: Int): Int;'#10 +
    'begin'#10 +
    '  Result := Calc(X); {UNRESOLVED:Calc:LibA}'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  A12_APPFIXED_TEXT =
    'unit AppFixed;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'function Total(X: Int): Int;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'uses LibA;'#10 +
    ''#10 +
    'function Total(X: Int): Int;'#10 +
    'begin'#10 +
    '  Result := Calc(X); {UNRESOLVED:Calc:LibA!}'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  { Reference-only evidence: no diagnostic is emitted. }
  A12_APPR_TEXT =
    'unit AppR;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'function Total(X: Int): Int;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'function Total(X: Int): Int;'#10 +
    'begin'#10 +
    '  Result := Calc(X); {UNRESOLVED:Calc:LibA:REF}'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  { Diagnostic-only evidence: no unresolved ref is emitted. }
  A12_APPD_TEXT =
    'unit AppD;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'function Total(X: Int): Int;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'function Total(X: Int): Int;'#10 +
    'begin'#10 +
    '  Result := Calc(X); {UNRESOLVED:Calc:LibA:DIAG}'#10 +
    'end;'#10 +
    ''#10 +
    'end.'#10;

  A12_PROG_TEXT =
    'program Prog;'#10 +
    ''#10 +
    'function Total(X: Int): Int;'#10 +
    'begin'#10 +
    '  Result := Calc(X); {UNRESOLVED:Calc:LibA}'#10 +
    'end;'#10 +
    ''#10 +
    'begin'#10 +
    'end.'#10;

  A12_CYCA_TEXT =
    'unit CycA;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'uses CycB;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'end.'#10;

  A12_CYCB_TEXT =
    'unit CycB;'#10 +
    ''#10 +
    'interface'#10 +
    ''#10 +
    'uses CycA;'#10 +
    ''#10 +
    'implementation'#10 +
    ''#10 +
    'end.'#10;

type
  { Marker-driven frontend over the real host. Markers keep the fixture
    deterministic without a compiler: an UNRESOLVED marker plants an
    unresolved ref plus an E_SEMANTIC diagnostic with the compiler's
    uses-clause hint shape; a trailing ! forces emission even when the
    target is already used (so the leaf's already-used guard is
    exercised); :REF / :DIAG suffixes emit only that evidence kind.
    Interface exports are scanned from function/procedure headings, uses
    edges from uses clauses with the section read off the implementation
    keyword. Edge spans stay 0-0 and semantic spans 0-0 with 1-based
    Line/Col, exactly like the production frontend. }
  TMockActionsFrontend = class(TObject, IAnalysisFrontend)
  private
    FUnitSources: TDictionary<string, string>;
    FUnitFiles: TDictionary<string, TFileId>;
    FFingerprints: TDictionary<string, string>;
    FNextFingerprint: string;
    function UnitNameFromSource(const ASource, AFallback: string): string;
    procedure Tokenize(const ASource: string; ATokens: TList<TSyntaxToken>);
    procedure ScanUsesEdges(const ASource: string; ASyn: TFileSyntaxFacts);
    function UsesNames(const ASource: string): TStringList;
    procedure ScanExports(const ASource, AUnitName: string;
      ASem: TFileSemanticFacts; AFileId: TFileId);
    procedure ScanUnresolved(const ASource, AUnitName: string;
      ASem: TFileSemanticFacts; AFileId: TFileId);
  public
    constructor Create(const AInitialFingerprint: string);
    destructor Destroy; override;
    procedure SetUnitFingerprint(const AUnitName, AFingerprint: string);
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
    property NextFingerprint: string read FNextFingerprint write FNextFingerprint;
  end;

  TTestLspActions = class(TTestCase)
  private
    function FrameMsg(const ABody: string): string;
    function JsonEscape(const S: string): string;
    function ParseBody(const ABody: string): TJSONData;
    function ReadFrames(const AData: string): TStringList;
    function FindFrameById(AFrames: TStringList; AId: Int64): string;
    function A12Fixture(const AName: string): string;
    function OpenHost(AFrontend: TMockActionsFrontend): TAnalysisHost;
    function FileIdOf(ASnap: TAnalysisSnapshot; const AUri: string): TFileId;
    function CalcRangeOf(const AText: string): TByteSpan;
    function ImplKeywordEnd(const AText: string): Int;
    function LspRangeForCalc(const AText: string): TLspRange;
    function CodeActionParams(const AUri: string; const ARange: TLspRange;
      const AOnly: string): TJSONObject;
    function DidOpenFrame(const AUri, AText: string): string;
    function CodeActionFrame(AId: Int; const AUri: string;
      const ARange: TLspRange): string;
    procedure AssertSingleProposal(AActs: TList<TUsesAddAction>;
      const ATarget: string);
  published
    procedure TestUniqueExportProposesImplUses;
    procedure TestAppendsToExistingImplUses;
    procedure TestRefOnlyEvidenceProposes;
    procedure TestDiagOnlyEvidenceProposes;
    procedure TestCompetingExportsYieldNothing;
    procedure TestAlreadyUsedYieldsNothing;
    procedure TestProgramYieldsNothing;
    procedure TestUnknownFileYieldsNothing;
    procedure TestCancelledYieldsEmpty;
    procedure TestCycleChecks;
    procedure TestResolveRoundTripOk;
    procedure TestResolveRejectsFingerprintMove;
    procedure TestResolveRejectsCompetingExport;
    procedure TestResolveRejectsRegionMove;
    procedure TestResolveUnknownIsRejected;
    procedure TestApplyEditClearsDiagnostic;
    procedure TestHandlerCodeActionAndResolve;
    procedure TestHandlerReducedClientInlineEdit;
    procedure TestHandlerOnlyFilterAndErrors;
    procedure TestCapableTranscript;
    procedure TestReducedTranscript;
    procedure TestFixtureRoundTrip;
  end;

implementation

function LF(const S: string): string;
begin
  Result := ReplaceAll(S, #13#10, #10);
end;

function TryReadFile(const APath: string; out AText: string): Boolean;
var
  F: TFileInputStream;
  R: TStreamReader;
begin
  try
    F := TFileInputStream.Create(APath);
    try
      R := TStreamReader.Create(F, False);
      try
        AText := R.ReadAll();
      finally
        R.Free();
      end;
    finally
      F.Free();
    end;
    Result := True;
  except
    on E: Exception do
      Result := False;
  end;
end;

function A12PosFrom(const ASub, S: string; AStart: Int): Int;
var
  I: Int;
begin
  Result := -1;
  if (ASub = '') or (AStart < 0) then
    Exit;
  for I := AStart to Length(S) - Length(ASub) do
    if Copy(S, I, Length(ASub)) = ASub then
      Exit(I);
end;

function A12IsIdentStart(const C: string): Boolean;
begin
  if C = '' then
    Exit(False);
  if C = '_' then
    Exit(True);
  if (CompareStr(C, 'a') >= 0) and (CompareStr(C, 'z') <= 0) then
    Exit(True);
  if (CompareStr(C, 'A') >= 0) and (CompareStr(C, 'Z') <= 0) then
    Exit(True);
  Result := CompareStr(C, #127) > 0;
end;

function A12IsIdentChar(const C: string): Boolean;
begin
  if A12IsIdentStart(C) then
    Exit(True);
  if (CompareStr(C, '0') >= 0) and (CompareStr(C, '9') <= 0) then
    Exit(True);
  Result := False;
end;

{ 1-based line and column of a 0-based byte offset (byte columns). }
procedure A12LineColOf(const S: string; AOff: Int; out ALine, ACol: Int);
var
  I: Int;
begin
  ALine := 1;
  ACol := 1;
  I := 0;
  while I < AOff do
  begin
    if Copy(S, I, 1) = #10 then
    begin
      ALine := ALine + 1;
      ACol := 1;
    end
    else
      ACol := ACol + 1;
    I := I + 1;
  end;
end;

{ TMockActionsFrontend }

constructor TMockActionsFrontend.Create(const AInitialFingerprint: string);
begin
  inherited Create();
  FUnitSources := TDictionary<string, string>.Create();
  FUnitFiles := TDictionary<string, TFileId>.Create();
  FFingerprints := TDictionary<string, string>.Create();
  FNextFingerprint := AInitialFingerprint;
end;

destructor TMockActionsFrontend.Destroy;
begin
  FFingerprints.Free();
  FUnitFiles.Free();
  FUnitSources.Free();
  inherited Destroy();
end;

procedure TMockActionsFrontend.SetUnitFingerprint(const AUnitName,
  AFingerprint: string);
begin
  FFingerprints[AUnitName] := AFingerprint;
end;

function TMockActionsFrontend.UnitNameFromSource(const ASource,
  AFallback: string): string;
var
  I, Start: Int;
  C, Word: string;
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
    Start := I;
    while (I < Length(ASource)) and A12IsIdentChar(Copy(ASource, I, 1)) do
      I := I + 1;
    if I <= Start then
      Exit;
    Word := Copy(ASource, Start, I - Start);
    if not SameText(Word, 'unit') and not SameText(Word, 'program') then
      Exit;
    while I < Length(ASource) do
    begin
      C := Copy(ASource, I, 1);
      if (C <> ' ') and (C <> #9) and (C <> #10) and (C <> #13) then
        Break;
      I := I + 1;
    end;
    Start := I;
    while (I < Length(ASource)) and (A12IsIdentChar(Copy(ASource, I, 1)) or
      (Copy(ASource, I, 1) = '.')) do
      I := I + 1;
    if I > Start then
      Result := Copy(ASource, Start, I - Start);
    Exit;
  end;
end;

procedure TMockActionsFrontend.Tokenize(const ASource: string;
  ATokens: TList<TSyntaxToken>);
var
  I, Start, K, Line, Col: Int;
  C: string;
  Tok: TSyntaxToken;
  Word: string;
begin
  I := 0;
  while I < Length(ASource) do
  begin
    C := Copy(ASource, I, 1);
    if (C = ' ') or (C = #9) or (C = #10) or (C = #13) then
    begin
      I := I + 1;
      Continue;
    end;
    if C = '{' then
    begin
      K := A12PosFrom('}', ASource, I + 1);
      if K < 0 then
        K := Length(ASource);
      I := K + 1;
      Continue;
    end;
    if (C = '(') and (Copy(ASource, I + 1, 1) = '*') then
    begin
      K := A12PosFrom('*)', ASource, I + 2);
      if K < 0 then
        K := Length(ASource);
      I := K + 2;
      Continue;
    end;
    if (C = '/') and (Copy(ASource, I + 1, 1) = '/') then
    begin
      K := A12PosFrom(#10, ASource, I + 2);
      if K < 0 then
        K := Length(ASource);
      I := K;
      Continue;
    end;
    if C = '''' then
    begin
      I := I + 1;
      while I < Length(ASource) do
      begin
        if Copy(ASource, I, 1) = '''' then
        begin
          if Copy(ASource, I + 1, 1) = '''' then
            I := I + 2
          else
          begin
            I := I + 1;
            Break;
          end;
        end
        else
          I := I + 1;
      end;
      Continue;
    end;
    if A12IsIdentStart(C) then
    begin
      Start := I;
      while (I < Length(ASource)) and
        A12IsIdentChar(Copy(ASource, I, 1)) do
        I := I + 1;
      Word := Copy(ASource, Start, I - Start);
      A12LineColOf(ASource, Start, Line, Col);
      Tok.Text := Word;
      Tok.RawText := Word;
      Tok.Span := MakeByteSpan(Start, I);
      Tok.Line := Line;
      Tok.Col := Col;
      Tok.FromEmbed := False;
      if SameText(Word, 'unit') or SameText(Word, 'interface') or
        SameText(Word, 'implementation') or SameText(Word, 'uses') or
        SameText(Word, 'function') or SameText(Word, 'procedure') then
        Tok.Kind := stkKeyword
      else
        Tok.Kind := stkIdentifier;
      ATokens.Add(Tok);
      Continue;
    end;
    A12LineColOf(ASource, I, Line, Col);
    Tok.Kind := stkPunctuation;
    Tok.Text := C;
    Tok.RawText := C;
    Tok.Span := MakeByteSpan(I, I + 1);
    Tok.Line := Line;
    Tok.Col := Col;
    Tok.FromEmbed := False;
    ATokens.Add(Tok);
    I := I + 1;
  end;
end;

procedure TMockActionsFrontend.ScanUsesEdges(const ASource: string;
  ASyn: TFileSyntaxFacts);
var
  Toks: TList<TSyntaxToken>;
  I, J, ImplIdx, After: Int;
  Edge: TUsesEdge;
begin
  Toks := TList<TSyntaxToken>.Create();
  try
    Tokenize(ASource, Toks);
    ImplIdx := -1;
    for I := 0 to Toks.Count - 1 do
      if (Toks[I].Kind = stkKeyword) and
        SameText(Toks[I].Text, 'implementation') then
      begin
        ImplIdx := I;
        Break;
      end;
    I := 0;
    while I < Toks.Count do
    begin
      if (Toks[I].Kind = stkKeyword) and SameText(Toks[I].Text, 'uses') then
      begin
        After := I + 1;
        J := After;
        while J < Toks.Count do
        begin
          if (Toks[J].Kind = stkPunctuation) and (Toks[J].Text = ';') then
          begin
            After := J + 1;
            Break;
          end;
          if Toks[J].Kind = stkIdentifier then
          begin
            Edge.UnitName := Toks[J].Text;
            Edge.Span := MakeByteSpan(0, 0);
            Edge.IsInterfaceSection := not ((ImplIdx >= 0) and (I > ImplIdx));
            ASyn.UsesEdges.Add(Edge);
          end
          else if Toks[J].Kind = stkKeyword then
          begin
            After := J;
            Break;
          end;
          J := J + 1;
          After := J;
        end;
        I := After;
        Continue;
      end;
      I := I + 1;
    end;
  finally
    Toks.Free();
  end;
end;

function TMockActionsFrontend.UsesNames(const ASource: string): TStringList;
var
  Toks: TList<TSyntaxToken>;
  I, J: Int;
begin
  Result := TStringList.Create();
  Toks := TList<TSyntaxToken>.Create();
  try
    Tokenize(ASource, Toks);
    I := 0;
    while I < Toks.Count do
    begin
      if (Toks[I].Kind = stkKeyword) and SameText(Toks[I].Text, 'uses') then
      begin
        J := I + 1;
        while J < Toks.Count do
        begin
          if (Toks[J].Kind = stkPunctuation) and (Toks[J].Text = ';') then
            Break;
          if Toks[J].Kind = stkIdentifier then
            Result.Add(Toks[J].Text)
          else if Toks[J].Kind = stkKeyword then
            Break;
          J := J + 1;
        end;
        I := J;
      end;
      I := I + 1;
    end;
  finally
    Toks.Free();
  end;
end;

procedure TMockActionsFrontend.ScanExports(const ASource, AUnitName: string;
  ASem: TFileSemanticFacts; AFileId: TFileId);
var
  Toks: TList<TSyntaxToken>;
  I, IntfIdx, EndIdx: Int;
  Decl: TSemanticDecl;
begin
  Toks := TList<TSyntaxToken>.Create();
  try
    Tokenize(ASource, Toks);
    IntfIdx := -1;
    EndIdx := Toks.Count;
    for I := 0 to Toks.Count - 1 do
      if Toks[I].Kind = stkKeyword then
      begin
        if SameText(Toks[I].Text, 'interface') and (IntfIdx < 0) then
          IntfIdx := I;
        if SameText(Toks[I].Text, 'implementation') then
        begin
          EndIdx := I;
          Break;
        end;
      end;
    if IntfIdx < 0 then
      Exit;
    for I := IntfIdx + 1 to EndIdx - 1 do
    begin
      if (Toks[I].Kind <> stkKeyword) or
        (not SameText(Toks[I].Text, 'function') and
         not SameText(Toks[I].Text, 'procedure')) then
        Continue;
      if (I + 1 >= EndIdx) or (Toks[I + 1].Kind <> stkIdentifier) then
        Continue;
      Decl.DeclKey := AUnitName + '.' + Toks[I + 1].Text;
      Decl.FileId := AFileId;
      Decl.UnitName := AUnitName;
      Decl.OwnerName := '';
      Decl.Name := Toks[I + 1].Text;
      Decl.Signature := '';
      Decl.TypeName := '';
      Decl.DocComment := '';
      Decl.GenericOriginUnit := '';
      Decl.GenericOriginKey := '';
      if SameText(Toks[I].Text, 'function') then
        Decl.Kind := sdkFunction
      else
        Decl.Kind := sdkProcedure;
      Decl.Visibility := svPublic;
      Decl.IsInterfaceSection := True;
      Decl.IsStatic := False;
      Decl.IsVirtual := False;
      Decl.IsOverride := False;
      Decl.IsExternal := False;
      Decl.IsFromArtifactOnly := False;
      Decl.Span := MakeByteSpan(0, 0);
      Decl.NameSpan := MakeByteSpan(0, 0);
      Decl.Line := Toks[I + 1].Line;
      Decl.Col := Toks[I + 1].Col;
      Decl.ImplDeclKey := '';
      Decl.IntfDeclKey := '';
      ASem.Decls.Add(Decl);
    end;
  finally
    Toks.Free();
  end;
end;

procedure TMockActionsFrontend.ScanUnresolved(const ASource, AUnitName: string;
  ASem: TFileSemanticFacts; AFileId: TFileId);
var
  P, Q, K, Found, NameLen, Line, Col: Int;
  Inner, Name, Target: string;
  Colon: Int;
  EmitRef, EmitDiag, Force: Boolean;
  Used: TStringList;
  I: Int;
  IsUsed: Boolean;
  Ref: TSemanticRef;
  Diag: TLspDiagnostic;
begin
  P := A12PosFrom('{UNRESOLVED:', ASource, 0);
  while P >= 0 do
  begin
    Q := A12PosFrom('}', ASource, P);
    if Q < 0 then
      Exit;
    Inner := Copy(ASource, P + 12, Q - P - 12);
    Colon := A12PosFrom(':', Inner, 0);
    if Colon < 0 then
    begin
      P := A12PosFrom('{UNRESOLVED:', ASource, P + 1);
      Continue;
    end;
    Name := Copy(Inner, 0, Colon);
    Target := Copy(Inner, Colon + 1, Length(Inner) - Colon - 1);
    Force := False;
    if (Length(Target) > 0) and
      (Copy(Target, Length(Target) - 1, 1) = '!') then
    begin
      Force := True;
      Target := Copy(Target, 0, Length(Target) - 1);
    end;
    EmitRef := True;
    EmitDiag := True;
    if SameText(Copy(Target, Length(Target) - 4, 5), ':REF') then
    begin
      Target := Copy(Target, 0, Length(Target) - 5);
      EmitDiag := False;
    end
    else if SameText(Copy(Target, Length(Target) - 5, 5), ':DIAG') then
    begin
      Target := Copy(Target, 0, Length(Target) - 6);
      EmitRef := False;
    end;
    NameLen := Length(Name);
    Found := -1;
    if (NameLen > 0) and (Target <> '') then
    begin
      K := P - NameLen;
      while K >= 0 do
      begin
        if Copy(ASource, K, NameLen) = Name then
        begin
          if ((K = 0) or not A12IsIdentChar(Copy(ASource, K - 1, 1))) and
            ((K + NameLen >= P) or
             not A12IsIdentChar(Copy(ASource, K + NameLen, 1))) then
          begin
            Found := K;
            Break;
          end;
        end;
        K := K - 1;
      end;
    end;
    if Found >= 0 then
    begin
      Used := UsesNames(ASource);
      try
        IsUsed := False;
        for I := 0 to Used.Count - 1 do
          if SameText(Used[I], Target) then
            IsUsed := True;
      finally
        Used.Free();
      end;
      if (not IsUsed) or Force then
      begin
        A12LineColOf(ASource, Found, Line, Col);
        if EmitRef then
        begin
          Ref.FileId := AFileId;
          Ref.UnitName := AUnitName;
          Ref.Name := Name;
          Ref.TargetDeclKey := '';
          Ref.TargetUnit := '';
          Ref.TargetQualified := '';
          Ref.ExprTypeName := '';
          Ref.ChosenOverloadKey := '';
          Ref.Kind := srkUnresolved;
          Ref.Span := MakeByteSpan(0, 0);
          Ref.Line := Line;
          Ref.Col := Col;
          Ref.IsVirtualCall := False;
          ASem.Refs.Add(Ref);
        end;
        if EmitDiag then
        begin
          Diag.FileId := AFileId;
          Diag.Span := MakeByteSpan(0, 0);
          Diag.Severity := 1;
          Diag.Code := 'E_SEMANTIC';
          Diag.Source := 'blaise';
          Diag.Message := 'Undeclared identifier ''' + Name + ''' (''' +
            Name + ''' is declared in unit ''' + Target +
            ''', which is not in the uses clause)';
          SetLength(Diag.Related, 0);
          ASem.Diagnostics.Add(Diag);
        end;
      end;
    end;
    P := A12PosFrom('{UNRESOLVED:', ASource, P + 1);
  end;
end;

function TMockActionsFrontend.ParseFileSyntax(AFileId: TFileId;
  const AFilePath, ASource: string; ATextRev: Int64; ADefines: TStringList;
  const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
var
  Syn: TFileSyntaxFacts;
  Head: string;
begin
  Syn := TFileSyntaxFacts.Create(AFileId, AFilePath, ATextRev);
  Head := UnitNameFromSource(ASource,
    ChangeFileExt(ExtractFileName(AFilePath), ''));
  Syn.ModuleName := Head;
  Syn.IsUnit := not SameText(Copy(Trim(ASource), 0, 7), 'program');
  FUnitSources[Syn.ModuleName] := ASource;
  FUnitFiles[Syn.ModuleName] := AFileId;
  Tokenize(ASource, Syn.Tokens);
  ScanUsesEdges(ASource, Syn);
  Result := Syn;
end;

function TMockActionsFrontend.AnalyseFileSemantics(AFileId: TFileId;
  const AFilePath, ASource: string; AContext: TCompilationContext;
  const AOverlays: TDictionary<string, string>;
  ARev: Int64): TFileSemanticFacts;
var
  Sem: TFileSemanticFacts;
  CtxId: string;
  UName, PinnedFp: string;
begin
  UName := UnitNameFromSource(ASource,
    ChangeFileExt(ExtractFileName(AFilePath), ''));
  FUnitSources[UName] := ASource;
  FUnitFiles[UName] := AFileId;
  if AContext <> nil then
    CtxId := AContext.ContextId
  else
    CtxId := 'default';
  Sem := TFileSemanticFacts.Create(AFileId, UName, CtxId, ARev);
  if not FFingerprints.TryGetValue(UName, PinnedFp) then
    PinnedFp := FNextFingerprint;
  Sem.InterfaceFingerprint := PinnedFp;
  ScanExports(ASource, UName, Sem, AFileId);
  ScanUnresolved(ASource, UName, Sem, AFileId);
  Result := Sem;
end;

{ Helpers }

function TTestLspActions.FrameMsg(const ABody: string): string;
begin
  Result := 'Content-Length: ' + IntToStr(Length(ABody)) + #13#10#13#10 + ABody;
end;

function TTestLspActions.JsonEscape(const S: string): string;
var
  I: Int;
  C: string;
begin
  Result := '';
  I := 0;
  while I < Length(S) do
  begin
    C := Copy(S, I, 1);
    if C = '\' then
      Result := Result + '\\'
    else if C = '"' then
      Result := Result + '\"'
    else if C = #10 then
      Result := Result + '\n'
    else if C = #13 then
      Result := Result + '\r'
    else if C = #9 then
      Result := Result + '\t'
    else
      Result := Result + C;
    I := I + 1;
  end;
end;

function TTestLspActions.ParseBody(const ABody: string): TJSONData;
var
  Parser: TJSONParser;
begin
  Parser := TJSONParser.Create(ABody);
  try
    Result := Parser.Parse();
  finally
    Parser.Free();
  end;
end;

function TTestLspActions.ReadFrames(const AData: string): TStringList;
var
  InStream: TMemoryInputStream;
  Reader: TLspFrameReader;
  Body: string;
  Status: TLspFrameStatus;
begin
  Result := TStringList.Create();
  InStream := TMemoryInputStream.Create(AData);
  try
    Reader := TLspFrameReader.Create(InStream);
    try
      while True do
      begin
        Status := Reader.ReadFrame(Body);
        if Status <> frOk then
          Break;
        Result.Add(Body);
      end;
    finally
      Reader.Free();
    end;
  finally
    InStream.Free();
  end;
end;

function TTestLspActions.FindFrameById(AFrames: TStringList;
  AId: Int64): string;
var
  I: Int;
  Msg: TJsonRpcMessage;
  Code: Int32;
  Err: string;
begin
  Result := '';
  for I := 0 to AFrames.Count - 1 do
  begin
    if not ParseJsonRpcMessage(AFrames[I], Msg, Code, Err) then
      Continue;
    try
      if ((Msg.Kind = jrkResponse) or (Msg.Kind = jrkErrorResponse)) and
        (Msg.Id.IntValue = AId) then
      begin
        Result := AFrames[I];
        Exit;
      end;
    finally
      if Msg.Params <> nil then
        Msg.Params.Free();
      if Msg.Result <> nil then
        Msg.Result.Free();
      if Msg.ErrorData <> nil then
        Msg.ErrorData.Free();
    end;
  end;
end;

function TTestLspActions.A12Fixture(const AName: string): string;
var
  Env: string;
begin
  Env := GetEnvironmentVariable('LSP_TEST_RESOURCES');
  if (Env <> '') and TryReadFile(Env + '/' + AName, Result) then
    Exit;
  if TryReadFile('src/test/resources/actions/' + AName, Result) then
    Exit;
  if TryReadFile('../src/test/resources/actions/' + AName, Result) then
    Exit;
  Result := '';
end;

function TTestLspActions.OpenHost(
  AFrontend: TMockActionsFrontend): TAnalysisHost;
begin
  Result := TAnalysisHost.Create(AFrontend);
end;

function TTestLspActions.FileIdOf(ASnap: TAnalysisSnapshot;
  const AUri: string): TFileId;
var
  Ids: TList<TFileId>;
  I: Int;
begin
  Result := 0;
  Ids := ASnap.GetAllFileIds();
  try
    for I := 0 to Ids.Count - 1 do
      if ASnap.GetFileUri(Ids[I]) = AUri then
        Exit(Ids[I]);
  finally
    Ids.Free();
  end;
end;

{ Byte span of the Calc(X) reference in a fixture text. }
function TTestLspActions.CalcRangeOf(const AText: string): TByteSpan;
var
  P: Int;
begin
  P := Pos('Calc(X)', AText);
  Result := MakeByteSpan(P, P + 4);
end;

function TTestLspActions.ImplKeywordEnd(const AText: string): Int;
begin
  Result := Pos('implementation', AText) + 14;
end;

procedure TTestLspActions.AssertSingleProposal(
  AActs: TList<TUsesAddAction>; const ATarget: string);
begin
  AssertNotNull('query yields proposals', AActs);
  AssertEquals('exactly one proposal', Int64(1), Int64(AActs.Count));
  AssertEquals('proposal targets the unique export', ATarget,
    AActs[0].TargetUnit);
  AssertEquals('proposal names the symbol', 'Calc', AActs[0].SymbolName);
end;

{ A unique visible export proposes a fresh uses line after the
  implementation keyword. }
procedure TTestLspActions.TestUniqueExportProposesImplUses;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppId: TFileId;
  R: TByteSpan;
  Acts: TList<TUsesAddAction>;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APP_URI);
      AssertTrue('App file id resolves', AppId > 0);
      R := CalcRangeOf(A12_APP_TEXT);
      AssertTrue('Calc reference found', R.StartOffset >= 0);
      Acts := CollectUsesAddActions(Snap, AppId, R, 'Calc', nil);
      try
        AssertSingleProposal(Acts, 'LibA');
        AssertEquals('insert anchors after implementation keyword',
          Int64(ImplKeywordEnd(A12_APP_TEXT)), Int64(Acts[0].EditOffset));
        AssertEquals('edit inserts a fresh uses line',
          #10 + 'uses LibA;', Acts[0].EditText);
        AssertEquals('title names target and symbol',
          'Add ''LibA'' to implementation uses (Calc)', Acts[0].Title);
        AssertEquals('kind is quickfix', 'quickfix', Acts[0].Kind);
        AssertEquals('evidence is the compiler diagnostic', 'E_SEMANTIC',
          Acts[0].DiagCode);
        AssertTrue('diagnostic carries the uses hint',
          Pos('uses clause', Acts[0].DiagMessage) >= 0);
        AssertFalse('production diagnostic carries no span',
          Acts[0].HasDiagSpan);
        AssertEquals('target fingerprint pinned', 'fp-1',
          Acts[0].TargetFingerprint);
        AssertTrue('snapshot revision recorded', Acts[0].SnapRevision > 0);
      finally
        Acts.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ With an existing implementation uses clause the edit appends to it. }
procedure TTestLspActions.TestAppendsToExistingImplUses;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppId: TFileId;
  R: TByteSpan;
  Acts: TList<TUsesAddAction>;
  Semi: Int;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APPUSES_URI, 'blaise', 1, A12_APPUSES_TEXT);
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APPUSES_URI);
      AssertTrue('AppUses file id resolves', AppId > 0);
      R := CalcRangeOf(A12_APPUSES_TEXT);
      AssertTrue('Calc reference found', R.StartOffset >= 0);
      Acts := CollectUsesAddActions(Snap, AppId, R, 'Calc', nil);
      try
        AssertSingleProposal(Acts, 'LibA');
        Semi := Pos('uses Sys;', A12_APPUSES_TEXT) + Length('uses Sys');
        AssertEquals('insert anchors before the clause terminator',
          Int64(Semi), Int64(Acts[0].EditOffset));
        AssertEquals('edit appends to the uses clause', ', LibA',
          Acts[0].EditText);
      finally
        Acts.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ An unresolved ref alone (no diagnostic) still proposes. }
procedure TTestLspActions.TestRefOnlyEvidenceProposes;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppId: TFileId;
  R: TByteSpan;
  Acts: TList<TUsesAddAction>;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APPR_URI, 'blaise', 1, A12_APPR_TEXT);
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APPR_URI);
      AssertTrue('AppR file id resolves', AppId > 0);
      R := CalcRangeOf(A12_APPR_TEXT);
      AssertTrue('Calc reference found', R.StartOffset >= 0);
      Acts := CollectUsesAddActions(Snap, AppId, R, 'Calc', nil);
      try
        AssertSingleProposal(Acts, 'LibA');
        AssertEquals('evidence falls back to the ref', 'unresolved-name',
          Acts[0].DiagCode);
        AssertTrue('ref evidence carries its span', Acts[0].HasDiagSpan);
        AssertEquals('ref span starts at the reference',
          Int64(R.StartOffset), Int64(Acts[0].DiagSpan.StartOffset));
        AssertEquals('ref span ends at the reference',
          Int64(R.EndOffset), Int64(Acts[0].DiagSpan.EndOffset));
      finally
        Acts.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ A positionless diagnostic alone (no ref) still proposes. }
procedure TTestLspActions.TestDiagOnlyEvidenceProposes;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppId: TFileId;
  R: TByteSpan;
  Acts: TList<TUsesAddAction>;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APPD_URI, 'blaise', 1, A12_APPD_TEXT);
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APPD_URI);
      AssertTrue('AppD file id resolves', AppId > 0);
      R := CalcRangeOf(A12_APPD_TEXT);
      AssertTrue('Calc reference found', R.StartOffset >= 0);
      Acts := CollectUsesAddActions(Snap, AppId, R, 'Calc', nil);
      try
        AssertSingleProposal(Acts, 'LibA');
        AssertEquals('evidence is the compiler diagnostic', 'E_SEMANTIC',
          Acts[0].DiagCode);
      finally
        Acts.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ Competing exporters yield no action: the leaf must not choose. }
procedure TTestLspActions.TestCompetingExportsYieldNothing;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppId: TFileId;
  R: TByteSpan;
  Acts: TList<TUsesAddAction>;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_LIBB_URI, 'blaise', 1, A12_LIBB_TEXT);
    Host.ApplyDocumentOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APP_URI);
      AssertTrue('App file id resolves', AppId > 0);
      R := CalcRangeOf(A12_APP_TEXT);
      Acts := CollectUsesAddActions(Snap, AppId, R, 'Calc', nil);
      try
        AssertNotNull('query answers', Acts);
        AssertEquals('competing exports propose nothing', Int64(0),
          Int64(Acts.Count));
      finally
        Acts.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ An already-used target yields no action even with forced evidence. }
procedure TTestLspActions.TestAlreadyUsedYieldsNothing;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppId: TFileId;
  R: TByteSpan;
  Acts: TList<TUsesAddAction>;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APPFIXED_URI, 'blaise', 1,
      A12_APPFIXED_TEXT);
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APPFIXED_URI);
      AssertTrue('AppFixed file id resolves', AppId > 0);
      R := CalcRangeOf(A12_APPFIXED_TEXT);
      AssertTrue('Calc reference found', R.StartOffset >= 0);
      Acts := CollectUsesAddActions(Snap, AppId, R, 'Calc', nil);
      try
        AssertNotNull('query answers', Acts);
        AssertEquals('an already-used target proposes nothing', Int64(0),
          Int64(Acts.Count));
      finally
        Acts.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ Programs have no implementation section: no implementation uses fix. }
procedure TTestLspActions.TestProgramYieldsNothing;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  ProgId: TFileId;
  R: TByteSpan;
  Acts: TList<TUsesAddAction>;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_PROG_URI, 'blaise', 1, A12_PROG_TEXT);
    Snap := Host.CreateSnapshot();
    try
      ProgId := FileIdOf(Snap, A12_PROG_URI);
      AssertTrue('Prog file id resolves', ProgId > 0);
      R := CalcRangeOf(A12_PROG_TEXT);
      AssertTrue('Calc reference found', R.StartOffset >= 0);
      Acts := CollectUsesAddActions(Snap, ProgId, R, 'Calc', nil);
      try
        AssertNotNull('query answers', Acts);
        AssertEquals('programs propose nothing', Int64(0),
          Int64(Acts.Count));
      finally
        Acts.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ Unknown files, empty ranges, empty symbols and a nil snapshot are
  silent, never invented. }
procedure TTestLspActions.TestUnknownFileYieldsNothing;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppId: TFileId;
  R: TByteSpan;
  Acts: TList<TUsesAddAction>;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APP_URI);
      R := CalcRangeOf(A12_APP_TEXT);
      Acts := CollectUsesAddActions(Snap, 999, R, 'Calc', nil);
      try
        AssertEquals('unknown file proposes nothing', Int64(0),
          Int64(Acts.Count));
      finally
        Acts.Free();
      end;
      Acts := CollectUsesAddActions(Snap, AppId, MakeByteSpan(0, 0),
        'Calc', nil);
      try
        AssertEquals('empty range proposes nothing', Int64(0),
          Int64(Acts.Count));
      finally
        Acts.Free();
      end;
      Acts := CollectUsesAddActions(Snap, AppId, R, '', nil);
      try
        AssertEquals('empty symbol proposes nothing', Int64(0),
          Int64(Acts.Count));
      finally
        Acts.Free();
      end;
      Acts := CollectUsesAddActions(nil, AppId, R, 'Calc', nil);
      try
        AssertEquals('nil snapshot proposes nothing', Int64(0),
          Int64(Acts.Count));
      finally
        Acts.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ A cancelled query stays silent. }
procedure TTestLspActions.TestCancelledYieldsEmpty;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppId: TFileId;
  R: TByteSpan;
  Acts: TList<TUsesAddAction>;
  Cancel: TCancelToken;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APP_URI);
      R := CalcRangeOf(A12_APP_TEXT);
      Cancel := TCancelToken.Create();
      try
        Cancel.Cancel();
        Acts := CollectUsesAddActions(Snap, AppId, R, 'Calc', Cancel);
        try
          AssertEquals('cancelled query proposes nothing', Int64(0),
            Int64(Acts.Count));
        finally
          Acts.Free();
        end;
      finally
        Cancel.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ The cycle guard rejects a self-import and an interface-section edge
  that would close a cycle, and stays quiet for the legal
  implementation back-edge the leaf proposes. }
procedure TTestLspActions.TestCycleChecks;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_CYCA_URI, 'blaise', 1, A12_CYCA_TEXT);
    Host.ApplyDocumentOpen(A12_CYCB_URI, 'blaise', 1, A12_CYCB_TEXT);
    Snap := Host.CreateSnapshot();
    try
      AssertTrue('self-import is a cycle',
        WouldCreateInterfaceCycle(Snap, 'CycA', 'CycA', False));
      AssertTrue('interface edge closing a cycle is rejected',
        WouldCreateInterfaceCycle(Snap, 'CycA', 'CycB', True));
      AssertFalse('implementation back-edge stays legal',
        WouldCreateInterfaceCycle(Snap, 'CycA', 'CycB', False));
      AssertFalse('unknown units close nothing',
        WouldCreateInterfaceCycle(Snap, 'Nope', 'LibA', True));
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ Resolve on an unchanged snapshot revalidates the stored proposal. }
procedure TTestLspActions.TestResolveRoundTripOk;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppId: TFileId;
  R: TByteSpan;
  Acts: TList<TUsesAddAction>;
  Stored, Fresh: TUsesAddAction;
  Status: TResolveActionStatus;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APP_URI);
      R := CalcRangeOf(A12_APP_TEXT);
      Acts := CollectUsesAddActions(Snap, AppId, R, 'Calc', nil);
      try
        AssertSingleProposal(Acts, 'LibA');
        Stored := Acts[0];
      finally
        Acts.Free();
      end;
      Status := TryResolveUsesAddAction(Snap, AppId, R, Stored, Fresh, nil);
      AssertTrue('resolve accepts the unchanged proposal',
        Status = rasOk);
      AssertTrue('revalidated proposal matches',
        SameUsesAddAction(Fresh, Stored));
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ A dependency interface change rejects the stored proposal. }
procedure TTestLspActions.TestResolveRejectsFingerprintMove;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppId: TFileId;
  R: TByteSpan;
  Acts: TList<TUsesAddAction>;
  Stored, Fresh: TUsesAddAction;
  Status: TResolveActionStatus;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APP_URI);
      R := CalcRangeOf(A12_APP_TEXT);
      Acts := CollectUsesAddActions(Snap, AppId, R, 'Calc', nil);
      try
        AssertSingleProposal(Acts, 'LibA');
        Stored := Acts[0];
      finally
        Acts.Free();
      end;
    finally
      Snap.Free();
    end;
    Frontend.SetUnitFingerprint('LibA', 'fp-2');
    Changes[0].HasRange := False;
    Changes[0].NewText := A12_LIBA_TEXT + '{ interface note }'#10;
    AssertTrue('LibA change applies',
      Host.ApplyDocumentChange(A12_LIBA_URI, 2, Changes, peUtf16, Err));
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APP_URI);
      Status := TryResolveUsesAddAction(Snap, AppId, R, Stored, Fresh, nil);
      AssertTrue('stale fingerprint rejects resolve', Status = rasStale);
      Acts := CollectUsesAddActions(Snap, AppId, R, 'Calc', nil);
      try
        AssertSingleProposal(Acts, 'LibA');
        AssertEquals('only the fingerprint moved', 'fp-2',
          Acts[0].TargetFingerprint);
      finally
        Acts.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ A second exporter appearing between query and resolve rejects. }
procedure TTestLspActions.TestResolveRejectsCompetingExport;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppId: TFileId;
  R: TByteSpan;
  Acts: TList<TUsesAddAction>;
  Stored, Fresh: TUsesAddAction;
  Status: TResolveActionStatus;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APP_URI);
      R := CalcRangeOf(A12_APP_TEXT);
      Acts := CollectUsesAddActions(Snap, AppId, R, 'Calc', nil);
      try
        AssertSingleProposal(Acts, 'LibA');
        Stored := Acts[0];
      finally
        Acts.Free();
      end;
    finally
      Snap.Free();
    end;
    Host.ApplyDocumentOpen(A12_LIBB_URI, 'blaise', 1, A12_LIBB_TEXT);
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APP_URI);
      Status := TryResolveUsesAddAction(Snap, AppId, R, Stored, Fresh, nil);
      AssertTrue('competing export rejects resolve', Status = rasStale);
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ Text drift that moves the insertion region rejects the proposal. }
procedure TTestLspActions.TestResolveRejectsRegionMove;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppId: TFileId;
  R, MovedR: TByteSpan;
  Acts: TList<TUsesAddAction>;
  Stored, Fresh: TUsesAddAction;
  Status: TResolveActionStatus;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APP_URI);
      R := CalcRangeOf(A12_APP_TEXT);
      Acts := CollectUsesAddActions(Snap, AppId, R, 'Calc', nil);
      try
        AssertSingleProposal(Acts, 'LibA');
        Stored := Acts[0];
      finally
        Acts.Free();
      end;
    finally
      Snap.Free();
    end;
    Changes[0].HasRange := False;
    Changes[0].NewText := '{ moved }'#10 + A12_APP_TEXT;
    AssertTrue('App change applies',
      Host.ApplyDocumentChange(A12_APP_URI, 2, Changes, peUtf16, Err));
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APP_URI);
      Status := TryResolveUsesAddAction(Snap, AppId, R, Stored, Fresh, nil);
      AssertTrue('moved region rejects resolve', Status = rasStale);
      MovedR := MakeByteSpan(R.StartOffset + 10, R.EndOffset + 10);
      Acts := CollectUsesAddActions(Snap, AppId, MovedR, 'Calc', nil);
      try
        AssertSingleProposal(Acts, 'LibA');
        AssertTrue('the region genuinely moved',
          Acts[0].EditOffset <> Stored.EditOffset);
      finally
        Acts.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ Malformed stored proposals are unknown, never stale. }
procedure TTestLspActions.TestResolveUnknownIsRejected;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppId: TFileId;
  R: TByteSpan;
  Stored, Fresh: TUsesAddAction;
  Status: TResolveActionStatus;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APP_URI);
      R := CalcRangeOf(A12_APP_TEXT);
      Stored.Title := '';
      Stored.Kind := '';
      Stored.TargetUnit := '';
      Stored.SymbolName := '';
      Stored.DiagCode := '';
      Stored.DiagMessage := '';
      Stored.DiagSpan := MakeByteSpan(0, 0);
      Stored.HasDiagSpan := False;
      Stored.EditOffset := 0;
      Stored.EditText := '';
      Stored.TargetContextId := '';
      Stored.TargetFingerprint := '';
      Stored.SnapRevision := 0;
      Status := TryResolveUsesAddAction(Snap, AppId, R, Stored, Fresh, nil);
      AssertTrue('empty proposal is unknown', Status = rasUnknown);
      Status := TryResolveUsesAddAction(nil, AppId, R, Stored, Fresh, nil);
      AssertTrue('nil snapshot is unknown', Status = rasUnknown);
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ Applying the proposed edit and reanalysing clears the diagnostic. }
procedure TTestLspActions.TestApplyEditClearsDiagnostic;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  AppId: TFileId;
  R: TByteSpan;
  Acts: TList<TUsesAddAction>;
  Edit: TUsesAddAction;
  NewText: string;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
  All: TList<TFileSemanticFacts>;
  I: Int;
  AppDiags: Int;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APP_URI);
      R := CalcRangeOf(A12_APP_TEXT);
      Acts := CollectUsesAddActions(Snap, AppId, R, 'Calc', nil);
      try
        AssertSingleProposal(Acts, 'LibA');
        Edit := Acts[0];
      finally
        Acts.Free();
      end;
    finally
      Snap.Free();
    end;
    NewText := Copy(A12_APP_TEXT, 0, Edit.EditOffset) + Edit.EditText +
      Copy(A12_APP_TEXT, Edit.EditOffset,
        Length(A12_APP_TEXT) - Edit.EditOffset);
    Changes[0].HasRange := False;
    Changes[0].NewText := NewText;
    AssertTrue('uses addition applies',
      Host.ApplyDocumentChange(A12_APP_URI, 2, Changes, peUtf16, Err));
    Snap := Host.CreateSnapshot();
    try
      AppId := FileIdOf(Snap, A12_APP_URI);
      R := CalcRangeOf(NewText);
      Acts := CollectUsesAddActions(Snap, AppId, R, 'Calc', nil);
      try
        AssertEquals('fixed file proposes nothing', Int64(0),
          Int64(Acts.Count));
      finally
        Acts.Free();
      end;
      AppDiags := 0;
      All := Snap.GetAllSemantics();
      try
        for I := 0 to All.Count - 1 do
          if All[I].FileId = AppId then
            AppDiags := AppDiags + All[I].Diagnostics.Count;
      finally
        All.Free();
      end;
      AssertEquals('the diagnostic cleared', Int64(0), Int64(AppDiags));
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ LSP range of the Calc(X) reference in a fixture text, 0-based. }
function TTestLspActions.LspRangeForCalc(const AText: string): TLspRange;
var
  P, Line, Col: Int;
begin
  P := Pos('Calc(X)', AText);
  A12LineColOf(AText, P, Line, Col);
  Result := MakeLspRange(MakeLspPosition(Line - 1, Col - 1),
    MakeLspPosition(Line - 1, Col - 1 + 4));
end;

function TTestLspActions.CodeActionParams(const AUri: string;
  const ARange: TLspRange; const AOnly: string): TJSONObject;
var
  TextDoc, RangeObj, StartObj, EndObj, CtxObj: TJSONObject;
  OnlyArr: TJSONArray;
begin
  Result := TJSONObject.Create();
  TextDoc := TJSONObject.Create();
  TextDoc.Add('uri', AUri);
  Result.Add('textDocument', TextDoc);
  RangeObj := TJSONObject.Create();
  StartObj := TJSONObject.Create();
  StartObj.Add('line', Int64(ARange.StartPos.Line));
  StartObj.Add('character', Int64(ARange.StartPos.Character));
  RangeObj.Add('start', StartObj);
  EndObj := TJSONObject.Create();
  EndObj.Add('line', Int64(ARange.EndPos.Line));
  EndObj.Add('character', Int64(ARange.EndPos.Character));
  RangeObj.Add('end', EndObj);
  Result.Add('range', RangeObj);
  CtxObj := TJSONObject.Create();
  CtxObj.Add('diagnostics', TJSONArray.Create());
  if AOnly <> '' then
  begin
    OnlyArr := TJSONArray.Create();
    OnlyArr.Add(AOnly);
    CtxObj.Add('only', OnlyArr);
  end;
  Result.Add('context', CtxObj);
end;

{ A resolving client gets the edit lazily through codeAction/resolve. }
procedure TTestLspActions.TestHandlerCodeActionAndResolve;
var
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TActionsHandler;
  HandlerIntf: ILspRequestHandler;
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  SnapProv: TActionsSnapshotProvider;
  Params, ResolveParams, DataObj: TJSONObject;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  Arr: TJSONArray;
  Item0, Node: TJSONData;
  ReqRange, Cursor: TLspRange;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
    Snap := Host.CreateSnapshot();
    SnapProv := function: TAnalysisSnapshot
    begin
      Result := Snap;
    end;
    InStream := TMemoryInputStream.Create('');
    OutStream := TMemoryOutputStream.Create();
    try
      Server := TLspServer.Create(InStream, OutStream, nil);
      try
        Server.Documents.DidOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
        Server.Documents.DidOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
        Handler := TActionsHandler.Create(Server, SnapProv);
        HandlerIntf := Handler;
        Server.Handler := HandlerIntf;
        Server.ClientCaps.SupportsCodeActionResolve := True;
        Server.ClientCaps.SupportsVersionedDocumentChanges := True;
        Server.ClientCaps.PositionEncoding := peUtf8;
        ReqRange := LspRangeForCalc(A12_APP_TEXT);
        Params := CodeActionParams(A12_APP_URI, ReqRange, 'quickfix');
        try
          AssertTrue('codeAction handled',
            Handler.HandleRequest('textDocument/codeAction', Params, nil,
            Res, ErrCode, ErrMsg));
          try
            AssertEquals('codeAction has no error', Int64(0),
              Int64(ErrCode));
            AssertTrue('result is an array',
              (Res <> nil) and (Res.JSONType = jtArray));
            Arr := TJSONArray(Res);
            AssertEquals('one action proposed', Int64(1),
              Int64(Arr.Count));
            Item0 := Arr.Items[0];
            AssertEquals('action title',
              'Add ''LibA'' to implementation uses (Calc)',
              Item0.FindPath('title').AsString);
            AssertEquals('action kind', 'quickfix',
              Item0.FindPath('kind').AsString);
            AssertTrue('resolving client gets no inline edit',
              Item0.FindPath('edit') = nil);
            Node := Item0.FindPath('data.target');
            AssertTrue('data carries the target',
              (Node <> nil) and (Node.AsString = 'LibA'));
            Node := Item0.FindPath('diagnostics');
            AssertTrue('action carries its diagnostic',
              (Node <> nil) and (Node.JSONType = jtArray) and
              (TJSONArray(Node).Count = 1));
            DataObj := TJSONObject.Create();
            DataObj.Add('kind',
              Item0.FindPath('data.kind').AsString);
            DataObj.Add('target',
              Item0.FindPath('data.target').AsString);
            DataObj.Add('symbol',
              Item0.FindPath('data.symbol').AsString);
            DataObj.Add('uri',
              Item0.FindPath('data.uri').AsString);
            DataObj.Add('rangeStart',
              Int64(Item0.FindPath('data.rangeStart').AsInt64));
            DataObj.Add('rangeEnd',
              Int64(Item0.FindPath('data.rangeEnd').AsInt64));
            DataObj.Add('editOffset',
              Int64(Item0.FindPath('data.editOffset').AsInt64));
            DataObj.Add('editText',
              Item0.FindPath('data.editText').AsString);
            DataObj.Add('diagCode',
              Item0.FindPath('data.diagCode').AsString);
            DataObj.Add('diagStart',
              Int64(Item0.FindPath('data.diagStart').AsInt64));
            DataObj.Add('diagEnd',
              Int64(Item0.FindPath('data.diagEnd').AsInt64));
            DataObj.Add('hasDiagSpan',
              Item0.FindPath('data.hasDiagSpan').AsBoolean);
            DataObj.Add('fingerprint',
              Item0.FindPath('data.fingerprint').AsString);
            DataObj.Add('contextId',
              Item0.FindPath('data.contextId').AsString);
          finally
            Res.Free();
          end;
        finally
          Params.Free();
        end;
        { A cursor inside the identifier expands to the same action. }
        Cursor := MakeLspRange(
          MakeLspPosition(ReqRange.StartPos.Line,
            ReqRange.StartPos.Character + 2),
          MakeLspPosition(ReqRange.StartPos.Line,
            ReqRange.StartPos.Character + 2));
        Params := CodeActionParams(A12_APP_URI, Cursor, '');
        try
          AssertTrue('cursor codeAction handled',
            Handler.HandleRequest('textDocument/codeAction', Params, nil,
            Res, ErrCode, ErrMsg));
          try
            AssertEquals('cursor codeAction has no error', Int64(0),
              Int64(ErrCode));
            AssertEquals('cursor proposes one action', Int64(1),
              Int64(TJSONArray(Res).Count));
          finally
            Res.Free();
          end;
        finally
          Params.Free();
        end;
        ResolveParams := TJSONObject.Create();
        ResolveParams.Add('data', DataObj);
        try
          AssertTrue('resolve handled',
            Handler.HandleRequest('codeAction/resolve', ResolveParams,
            nil, Res, ErrCode, ErrMsg));
          try
            AssertEquals('resolve has no error', Int64(0),
              Int64(ErrCode));
            AssertEquals('resolved title',
              'Add ''LibA'' to implementation uses (Calc)',
              Res.FindPath('title').AsString);
            AssertTrue('resolve fills the edit',
              Res.FindPath('edit') <> nil);
            AssertEquals('resolved edit targets the file', A12_APP_URI,
              Res.FindPath(
                'edit.documentChanges[0].textDocument.uri').AsString);
            AssertEquals('resolved edit carries the version', Int64(1),
              Int64(Res.FindPath(
                'edit.documentChanges[0].textDocument.version').AsInt64));
            AssertEquals('resolved edit inserts the uses line',
              #10 + 'uses LibA;',
              Res.FindPath(
                'edit.documentChanges[0].edits[0].newText').AsString);
          finally
            Res.Free();
          end;
        finally
          ResolveParams.Free();
        end;
        AssertTrue('unknown methods are not ours',
          not Handler.HandleRequest('textDocument/hover', nil, nil, Res,
          ErrCode, ErrMsg));
      finally
        Server.Free();
      end;
    finally
      OutStream.Free();
      InStream.Free();
    end;
    Snap.Free();
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ A client without resolve support gets the edit inline as a changes
  map, with no versioned documentChanges. }
procedure TTestLspActions.TestHandlerReducedClientInlineEdit;
var
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TActionsHandler;
  HandlerIntf: ILspRequestHandler;
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  SnapProv: TActionsSnapshotProvider;
  Params: TJSONObject;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  Node: TJSONData;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
    Snap := Host.CreateSnapshot();
    SnapProv := function: TAnalysisSnapshot
    begin
      Result := Snap;
    end;
    InStream := TMemoryInputStream.Create('');
    OutStream := TMemoryOutputStream.Create();
    try
      Server := TLspServer.Create(InStream, OutStream, nil);
      try
        Server.Documents.DidOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
        Server.Documents.DidOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
        Handler := TActionsHandler.Create(Server, SnapProv);
        HandlerIntf := Handler;
        Server.Handler := HandlerIntf;
        Params := CodeActionParams(A12_APP_URI,
          LspRangeForCalc(A12_APP_TEXT), 'quickfix');
        try
          AssertTrue('codeAction handled',
            Handler.HandleRequest('textDocument/codeAction', Params, nil,
            Res, ErrCode, ErrMsg));
          try
            AssertEquals('codeAction has no error', Int64(0),
              Int64(ErrCode));
            AssertEquals('one action proposed', Int64(1),
              Int64(TJSONArray(Res).Count));
            Node := TJSONArray(Res).Items[0];
            AssertTrue('reduced client gets the edit inline',
              Node.FindPath('edit') <> nil);
            AssertTrue('reduced edit is a changes map',
              Node.FindPath('edit.changes') <> nil);
            AssertTrue('no versioned documentChanges',
              Node.FindPath('edit.documentChanges') = nil);
            Node := TJSONObject(Node.FindPath('edit.changes')).Find(
              A12_APP_URI);
            AssertTrue('changes target the file',
              (Node <> nil) and (Node.JSONType = jtArray) and
              (TJSONArray(Node).Count = 1));
            AssertEquals('inline edit inserts the uses line',
              #10 + 'uses LibA;',
              TJSONArray(Node).Items[0].FindPath('newText').AsString);
          finally
            Res.Free();
          end;
        finally
          Params.Free();
        end;
      finally
        Server.Free();
      end;
    finally
      OutStream.Free();
      InStream.Free();
    end;
    Snap.Free();
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ The `only` filter, malformed input and stale resolve data. }
procedure TTestLspActions.TestHandlerOnlyFilterAndErrors;
var
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TActionsHandler;
  HandlerIntf: ILspRequestHandler;
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  SnapProv: TActionsSnapshotProvider;
  Params, DataObj: TJSONObject;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
    Snap := Host.CreateSnapshot();
    SnapProv := function: TAnalysisSnapshot
    begin
      Result := Snap;
    end;
    InStream := TMemoryInputStream.Create('');
    OutStream := TMemoryOutputStream.Create();
    try
      Server := TLspServer.Create(InStream, OutStream, nil);
      try
        Server.Documents.DidOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
        Server.Documents.DidOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
        Handler := TActionsHandler.Create(Server, SnapProv);
        HandlerIntf := Handler;
        Server.Handler := HandlerIntf;
        Params := CodeActionParams(A12_APP_URI,
          LspRangeForCalc(A12_APP_TEXT), 'source.organizeImports');
        try
          AssertTrue('filtered codeAction handled',
            Handler.HandleRequest('textDocument/codeAction', Params, nil,
            Res, ErrCode, ErrMsg));
          try
            AssertEquals('filtered codeAction has no error', Int64(0),
              Int64(ErrCode));
            AssertEquals('unwanted kinds yield nothing', Int64(0),
              Int64(TJSONArray(Res).Count));
          finally
            Res.Free();
          end;
        finally
          Params.Free();
        end;
        Params := TJSONObject.Create();
        try
          AssertTrue('missing uri reported',
            Handler.HandleRequest('textDocument/codeAction', Params, nil,
            Res, ErrCode, ErrMsg));
          AssertEquals('missing uri is invalid params',
            Int64(LSP_ERR_INVALID_PARAMS), Int64(ErrCode));
        finally
          Params.Free();
        end;
        Params := TJSONObject.Create();
        try
          AssertTrue('missing data reported',
            Handler.HandleRequest('codeAction/resolve', Params, nil, Res,
            ErrCode, ErrMsg));
          AssertEquals('missing data is invalid params',
            Int64(LSP_ERR_INVALID_PARAMS), Int64(ErrCode));
        finally
          Params.Free();
        end;
        DataObj := TJSONObject.Create();
        DataObj.Add('kind', 'nope');
        Params := TJSONObject.Create();
        Params.Add('data', DataObj);
        try
          AssertTrue('foreign data reported',
            Handler.HandleRequest('codeAction/resolve', Params, nil, Res,
            ErrCode, ErrMsg));
          AssertEquals('foreign data is invalid params',
            Int64(LSP_ERR_INVALID_PARAMS), Int64(ErrCode));
        finally
          Params.Free();
        end;
      finally
        Server.Free();
      end;
    finally
      OutStream.Free();
      InStream.Free();
    end;
    Snap.Free();
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

function TTestLspActions.DidOpenFrame(const AUri, AText: string): string;
begin
  Result := FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen",' +
    '"params":{"textDocument":{"uri":"' + AUri + '","languageId":' +
    '"blaise","version":1,"text":"' + JsonEscape(AText) + '"}}}');
end;

function TTestLspActions.CodeActionFrame(AId: Int; const AUri: string;
  const ARange: TLspRange): string;
begin
  Result := FrameMsg('{"jsonrpc":"2.0","id":' + IntToStr(AId) +
    ',"method":"textDocument/codeAction","params":{"textDocument":' +
    '{"uri":"' + AUri + '"},"range":{"start":{"line":' +
    IntToStr(ARange.StartPos.Line) + ',"character":' +
    IntToStr(ARange.StartPos.Character) + '},"end":{"line":' +
    IntToStr(ARange.EndPos.Line) + ',"character":' +
    IntToStr(ARange.EndPos.Character) + '}},"context":{"diagnostics":[],' +
    '"only":["quickfix"]}}}');
end;

{ Transcript with a resolving, versioned, utf-8 client: the list carries
  data without an edit, and resolve fills versioned documentChanges. }
procedure TTestLspActions.TestCapableTranscript;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  SnapProv: TActionsSnapshotProvider;
  Server: TLspServer;
  Handler: TActionsHandler;
  HandlerIntf: ILspRequestHandler;
  ProviderIntf: TActionsSnapshotProvider;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  InputData: string;
  Frames: TStringList;
  Body: string;
  Node, Item: TJSONData;
  ExitCode: Int32;
  ReqRange: TLspRange;
  SavedTarget, SavedSymbol, SavedUri, SavedEditText, SavedDiagCode,
    SavedFingerprint, SavedContextId: string;
  SavedRangeStart, SavedRangeEnd, SavedEditOffset, SavedDiagStart,
    SavedDiagEnd: Int;
  SavedHasDiag: Boolean;
  ResolveBody: string;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
    Snap := Host.CreateSnapshot();
    SnapProv := function: TAnalysisSnapshot
    begin
      Result := Snap;
    end;
    ProviderIntf := SnapProv;
    ReqRange := LspRangeForCalc(A12_APP_TEXT);
    InputData :=
      FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{' +
      '"rootUri":"file:///a12","capabilities":{"general":{' +
      '"positionEncodings":["utf-8"]},"textDocument":{"codeAction":{' +
      '"resolveSupport":{}}},"workspace":{"workspaceEdit":{' +
      '"documentChanges":true}}}}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
      DidOpenFrame(A12_LIBA_URI, A12_LIBA_TEXT) +
      DidOpenFrame(A12_APP_URI, A12_APP_TEXT) +
      CodeActionFrame(2, A12_APP_URI, ReqRange) +
      FrameMsg('{"jsonrpc":"2.0","id":3,"method":"shutdown",' +
      '"params":null}') +
      FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');
    InStream := TMemoryInputStream.Create(InputData);
    OutStream := TMemoryOutputStream.Create();
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := TActionsHandler.Create(Server, ProviderIntf);
      HandlerIntf := Handler;
      Server.Handler := HandlerIntf;
      ExitCode := Server.Run();
      Frames := ReadFrames(OutStream.ToString());
      try
        AssertEquals('init + codeAction + shutdown', Int64(3),
          Int64(Frames.Count));
        Body := FindFrameById(Frames, 1);
        AssertTrue('initialize response present', Body <> '');
        Node := ParseBody(Body);
        try
          AssertNotNull('codeActionProvider advertised',
            Node.FindPath('result.capabilities.codeActionProvider'));
          AssertTrue('resolve advertised',
            Node.FindPath(
              'result.capabilities.codeActionProvider.resolveProvider').AsBoolean);
        finally
          Node.Free();
        end;
        Body := FindFrameById(Frames, 2);
        AssertTrue('codeAction response present', Body <> '');
        Node := ParseBody(Body);
        try
          AssertEquals('one action proposed', Int64(1),
            Int64(TJSONArray(Node.FindPath('result')).Count));
          Item := TJSONArray(Node.FindPath('result')).Items[0];
          AssertTrue('resolving client gets no inline edit',
            Item.FindPath('edit') = nil);
          SavedTarget := Item.FindPath('data.target').AsString;
          SavedSymbol := Item.FindPath('data.symbol').AsString;
          SavedUri := Item.FindPath('data.uri').AsString;
          SavedEditText := Item.FindPath('data.editText').AsString;
          SavedDiagCode := Item.FindPath('data.diagCode').AsString;
          SavedFingerprint := Item.FindPath('data.fingerprint').AsString;
          SavedContextId := Item.FindPath('data.contextId').AsString;
          SavedRangeStart := Int(Item.FindPath('data.rangeStart').AsInt64);
          SavedRangeEnd := Int(Item.FindPath('data.rangeEnd').AsInt64);
          SavedEditOffset := Int(Item.FindPath('data.editOffset').AsInt64);
          SavedDiagStart := Int(Item.FindPath('data.diagStart').AsInt64);
          SavedDiagEnd := Int(Item.FindPath('data.diagEnd').AsInt64);
          SavedHasDiag := Item.FindPath('data.hasDiagSpan').AsBoolean;
          AssertEquals('transcript proposes LibA', 'LibA', SavedTarget);
        finally
          Node.Free();
        end;
      finally
        Frames.Free();
      end;
    finally
      Server.Free();
    end;
    { Second pass resolves the saved data object through the server. }
    ResolveBody := '{"kind":"uses-add","target":"' + SavedTarget +
      '","symbol":"' + SavedSymbol + '","uri":"' + SavedUri +
      '","rangeStart":' + IntToStr(SavedRangeStart) + ',"rangeEnd":' +
      IntToStr(SavedRangeEnd) + ',"editOffset":' +
      IntToStr(SavedEditOffset) + ',"editText":"' +
      JsonEscape(SavedEditText) + '","diagCode":"' + SavedDiagCode +
      '","diagStart":' + IntToStr(SavedDiagStart) + ',"diagEnd":' +
      IntToStr(SavedDiagEnd) + ',"hasDiagSpan":';
    if SavedHasDiag then
      ResolveBody := ResolveBody + 'true'
    else
      ResolveBody := ResolveBody + 'false';
    ResolveBody := ResolveBody + ',"fingerprint":"' + SavedFingerprint +
      '","contextId":"' + SavedContextId + '"}';
    InputData :=
      FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{' +
      '"rootUri":"file:///a12","capabilities":{"general":{' +
      '"positionEncodings":["utf-8"]},"textDocument":{"codeAction":{' +
      '"resolveSupport":{}}},"workspace":{"workspaceEdit":{' +
      '"documentChanges":true}}}}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
      DidOpenFrame(A12_LIBA_URI, A12_LIBA_TEXT) +
      DidOpenFrame(A12_APP_URI, A12_APP_TEXT) +
      FrameMsg('{"jsonrpc":"2.0","id":2,"method":"codeAction/resolve",' +
      '"params":{"data":' + ResolveBody + '}}') +
      FrameMsg('{"jsonrpc":"2.0","id":3,"method":"shutdown",' +
      '"params":null}') +
      FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');
    InStream := TMemoryInputStream.Create(InputData);
    OutStream := TMemoryOutputStream.Create();
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := TActionsHandler.Create(Server, ProviderIntf);
      HandlerIntf := Handler;
      Server.Handler := HandlerIntf;
      ExitCode := Server.Run();
      AssertEquals('resolve shutdown exit code', Int64(0),
        Int64(ExitCode));
      Frames := ReadFrames(OutStream.ToString());
      try
        AssertEquals('init + resolve + shutdown', Int64(3),
          Int64(Frames.Count));
        Body := FindFrameById(Frames, 2);
        AssertTrue('resolve response present', Body <> '');
        Node := ParseBody(Body);
        try
          AssertEquals('resolved title',
            'Add ''LibA'' to implementation uses (Calc)',
            Node.FindPath('result.title').AsString);
          Item := Node.FindPath('result.edit.documentChanges');
          AssertTrue('resolve fills versioned edits',
            (Item <> nil) and (Item.JSONType = jtArray) and
            (TJSONArray(Item).Count = 1));
          AssertEquals('resolved edit targets the file', A12_APP_URI,
            TJSONArray(Item).Items[0].FindPath(
            'textDocument.uri').AsString);
          AssertEquals('resolved edit carries the version', Int64(1),
            Int64(TJSONArray(Item).Items[0].FindPath(
            'textDocument.version').AsInt64));
          AssertEquals('resolved edit inserts the uses line',
            #10 + 'uses LibA;',
            TJSONArray(Item).Items[0].FindPath(
            'edits[0].newText').AsString);
        finally
          Node.Free();
        end;
      finally
        Frames.Free();
      end;
    finally
      Server.Free();
    end;
    Snap.Free();
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ Transcript with a reduced client: no resolve support and no versioned
  edits, so the list carries the edit inline as a changes map. }
procedure TTestLspActions.TestReducedTranscript;
var
  Frontend: TMockActionsFrontend;
  Host: TAnalysisHost;
  Snap: TAnalysisSnapshot;
  SnapProv: TActionsSnapshotProvider;
  ProviderIntf: TActionsSnapshotProvider;
  Server: TLspServer;
  Handler: TActionsHandler;
  HandlerIntf: ILspRequestHandler;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  InputData: string;
  Frames: TStringList;
  Body: string;
  Node, Item: TJSONData;
  ExitCode: Int32;
  ReqRange: TLspRange;
begin
  Frontend := TMockActionsFrontend.Create('fp-1');
  Host := OpenHost(Frontend);
  try
    Host.ApplyDocumentOpen(A12_LIBA_URI, 'blaise', 1, A12_LIBA_TEXT);
    Host.ApplyDocumentOpen(A12_APP_URI, 'blaise', 1, A12_APP_TEXT);
    Snap := Host.CreateSnapshot();
    SnapProv := function: TAnalysisSnapshot
    begin
      Result := Snap;
    end;
    ProviderIntf := SnapProv;
    ReqRange := LspRangeForCalc(A12_APP_TEXT);
    InputData :=
      FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{' +
      '"rootUri":"file:///a12","capabilities":{}}}') +
      FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
      DidOpenFrame(A12_LIBA_URI, A12_LIBA_TEXT) +
      DidOpenFrame(A12_APP_URI, A12_APP_TEXT) +
      CodeActionFrame(2, A12_APP_URI, ReqRange) +
      FrameMsg('{"jsonrpc":"2.0","id":3,"method":"shutdown",' +
      '"params":null}') +
      FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');
    InStream := TMemoryInputStream.Create(InputData);
    OutStream := TMemoryOutputStream.Create();
    Server := TLspServer.Create(InStream, OutStream, nil);
    try
      Handler := TActionsHandler.Create(Server, ProviderIntf);
      HandlerIntf := Handler;
      Server.Handler := HandlerIntf;
      ExitCode := Server.Run();
      Frames := ReadFrames(OutStream.ToString());
      try
        AssertEquals('init + codeAction + shutdown', Int64(3),
          Int64(Frames.Count));
        AssertEquals('clean shutdown exit code', Int64(0),
          Int64(ExitCode));
        Body := FindFrameById(Frames, 2);
        AssertTrue('codeAction response present', Body <> '');
        Node := ParseBody(Body);
        try
          Item := TJSONArray(Node.FindPath('result')).Items[0];
          AssertTrue('reduced client gets the edit inline',
            Item.FindPath('edit') <> nil);
          AssertTrue('no versioned documentChanges',
            Item.FindPath('edit.documentChanges') = nil);
          Item := TJSONObject(Item.FindPath('edit.changes')).Find(
            A12_APP_URI);
          AssertTrue('changes target the file',
            (Item <> nil) and (Item.JSONType = jtArray) and
            (TJSONArray(Item).Count = 1));
          AssertEquals('inline edit inserts the uses line',
            #10 + 'uses LibA;',
            TJSONArray(Item).Items[0].FindPath('newText').AsString);
        finally
          Node.Free();
        end;
      finally
        Frames.Free();
      end;
    finally
      Server.Free();
    end;
    Snap.Free();
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

{ Fixture files on disk match the inline constants byte for byte. }
procedure TTestLspActions.TestFixtureRoundTrip;
var
  LibA, LibB, App, AppUses, AppFixed: string;
begin
  LibA := LF(A12Fixture('liba.pas'));
  LibB := LF(A12Fixture('libb.pas'));
  App := LF(A12Fixture('app.pas'));
  AppUses := LF(A12Fixture('appuses.pas'));
  AppFixed := LF(A12Fixture('appfixed.pas'));
  AssertTrue('liba fixture reads', LibA <> '');
  AssertTrue('libb fixture reads', LibB <> '');
  AssertTrue('app fixture reads', App <> '');
  AssertTrue('appuses fixture reads', AppUses <> '');
  AssertTrue('appfixed fixture reads', AppFixed <> '');
  AssertEquals('liba matches', A12_LIBA_TEXT, LibA);
  AssertEquals('libb matches', A12_LIBB_TEXT, LibB);
  AssertEquals('app matches', A12_APP_TEXT, App);
  AssertEquals('appuses matches', A12_APPUSES_TEXT, AppUses);
  AssertEquals('appfixed matches', A12_APPFIXED_TEXT, AppFixed);
  AssertTrue('app marks the unresolved name',
    Pos('{UNRESOLVED:Calc:LibA}', App) >= 0);
  AssertTrue('appfixed forces the already-used guard',
    Pos('{UNRESOLVED:Calc:LibA!}', AppFixed) >= 0);
end;

initialization
  RegisterTest(TTestLspActions);

end.
