{
  blaise-lsp - Semantic tokens full, range and delta (card F8).

  Direct snapshot queries and stdio transcripts. A unit fixture binds
  declarations and references (overloads stay distinct through their own
  keys), leaves one name unresolved in damaged source, hides one region
  behind an inactive conditional and carries non-ASCII text in its
  header comment. The suite asserts bound classification, lexical
  fallback, legend intersection, negotiated encodings, delta edits
  against a fresh full response and the evicted-id full fallback. The
  resource file src/test/resources/tokens/tokdemo.pas mirrors the
  inline text below.
}
unit Lsp.Test.Tokens;

interface

uses
  SysUtils, Classes, Streams, Generics.Collections,
  blaise.testing,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Server, Lsp.Project,
  Lsp.Facts, Lsp.Analysis, Lsp.Ide.Tokens;

const
  TOK_TEXT =
    '{ Demo header café }'#10 +
    'unit TokDemo;'#10 +
    'interface'#10 +
    'const'#10 +
    '  Limit = 10;'#10 +
    'type'#10 +
    '  TPoint = record'#10 +
    '    X: Int;'#10 +
    '  end;'#10 +
    'var'#10 +
    '  Count: Int;'#10 +
    '  P: TPoint;'#10 +
    'procedure Format(Value: Int);'#10 +
    'implementation'#10 +
    'procedure Format(Value: Int);'#10 +
    'begin'#10 +
    '  Count := Count + Value;'#10 +
    '  P.X := 1;'#10 +
    '  Mystery := ''x'';'#10 +
    'end;'#10 +
    '{$IFDEF NEVER}'#10 +
    '  InactiveVar := 1;'#10 +
    '{$ENDIF}'#10 +
    'begin'#10 +
    '  Format(Count,'#10 +
    'end.'#10;

  TOK_URI = 'file:///tokdemo.pas';

type
  { Scripted frontend deriving fixed fact shapes from the open buffer
    text. Spans are computed from the same text the tests query, so
    every offset is exact. One name stays unresolved, one conditional
    region is reported inactive, and unknown type targets dangle on
    purpose so the kind fallback path is exercised. Real name
    resolution stays the compiler frontend's job. }
  TTokenScriptFrontend = class(TObject, IAnalysisFrontend)
  public
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
  end;

  TTestLspTokens = class(TTestCase)
  private
    function OpenHost(out Host: TAnalysisHost; out FileId: TFileId): TTokenScriptFrontend;
    function TokOffset(const AText, ASub: string; ANth: Int): Int;
    function FindToken(AList: TList<TTokenEntry>; AOffset: Int): Int;
    function HasTokenType(AList: TList<TTokenEntry>; AType: Int): Boolean;
    function CountTokenType(AList: TList<TTokenEntry>; AType: Int): Int;
    function JsonEscape(const S: string): string;
    function FrameMsg(const ABody: string): string;
    function ReadAllFrames(const AData: string): TStringList;
    procedure LineCharOfOffset(const AText: string; AOffset: Int; out ALine, AChar: Int);
    function DataValues(AResult: TJSONData): TList<Int64>;
    function DataArrayOf(AResult: TJSONData): TJSONArray;
    function ResultIdOf(AResult: TJSONData): string;
    function BuildFullParams(const AUri: string): TJSONObject;
    function BuildRangeParams(const AUri: string; ALine, AChar, AEndLine, AEndChar: Int): TJSONObject;
    function BuildDeltaParams(const AUri, APrevId: string): TJSONObject;
    procedure AssertDataEquals(const AMsg: string; AExpected, AActual: TJSONArray);
    function CopyData(AData: TJSONArray): TJSONArray;
    function PatchedDataForTest(APrev: TJSONArray; ADeltaRes: TJSONData): TJSONArray;
  published
    procedure TestBoundDeclsClassified;
    procedure TestBoundRefsClassified;
    procedure TestLexicalFallback;
    procedure TestRangeQuery;
    procedure TestLegendIntersection;
    procedure TestEncodingNegotiation;
    procedure TestHandlerFullDirect;
    procedure TestDeltaAgainstRetained;
    procedure TestEvictedIdYieldsFull;
    procedure TestTranscriptSupportedClient;
    procedure TestTranscriptReducedClient;
  end;

implementation

{ 0-based manual scan: Nth 1-based occurrence of N in H, or -1. }
function ScanFind(const H, N: string; ANth: Int): Int;
var
  I, J, Seen: Int;
  Match: Boolean;
begin
  Result := -1;
  if (Length(N) = 0) or (ANth <= 0) then
    Exit;
  Seen := 0;
  I := 0;
  while I + Length(N) <= Length(H) do
  begin
    Match := True;
    for J := 0 to Length(N) - 1 do
    begin
      if Copy(H, I + J, 1) <> Copy(N, J, 1) then
      begin
        Match := False;
        Break;
      end;
    end;
    if Match then
    begin
      Seen := Seen + 1;
      if Seen = ANth then
        Exit(I);
      I := I + Length(N);
    end
    else
      I := I + 1;
  end;
end;

function ScanContains(const H, N: string): Boolean;
begin
  Result := ScanFind(H, N, 1) >= 0;
end;

function MakeTokSpan(const AText, ASub: string; ANth: Int): TByteSpan;
var
  P: Int;
begin
  P := ScanFind(AText, ASub, ANth);
  Result := MakeByteSpan(P, P + Length(ASub));
end;

function IsTokKeyword(const AWord: string): Boolean;
begin
  Result := SameText(AWord, 'unit') or SameText(AWord, 'interface') or
    SameText(AWord, 'const') or SameText(AWord, 'type') or
    SameText(AWord, 'record') or SameText(AWord, 'var') or
    SameText(AWord, 'procedure') or SameText(AWord, 'implementation') or
    SameText(AWord, 'begin') or SameText(AWord, 'end');
end;

function IsWordChar(const Ch: string): Boolean;
begin
  Result := ((Ch >= 'a') and (Ch <= 'z')) or ((Ch >= 'A') and (Ch <= 'Z')) or
    (Ch = '_') or ((Ch >= '0') and (Ch <= '9'));
end;

function IsDigitChar(const Ch: string): Boolean;
begin
  Result := (Ch >= '0') and (Ch <= '9');
end;

procedure AddSynTok(AFacts: TFileSyntaxFacts; AKind: TSyntaxTokenKind;
  const AText: string; AStart, AEnd: Int);
var
  Tok: TSyntaxToken;
begin
  Tok.Kind := AKind;
  Tok.Text := Copy(AText, AStart, AEnd - AStart);
  Tok.RawText := Tok.Text;
  Tok.Span := MakeByteSpan(AStart, AEnd);
  Tok.Line := 0;
  Tok.Col := 0;
  Tok.FromEmbed := False;
  AFacts.Tokens.Add(Tok);
end;

procedure AddTrivia(AFacts: TFileSyntaxFacts; AKind: TSyntaxTriviaKind;
  const AText: string; AStart, AEnd: Int);
var
  Trv: TSyntaxTrivia;
begin
  Trv.Kind := AKind;
  Trv.Span := MakeByteSpan(AStart, AEnd);
  Trv.Line := 0;
  Trv.Col := 0;
  Trv.Text := Copy(AText, AStart, AEnd - AStart);
  AFacts.Trivia.Add(Trv);
end;

{ Minimal scanner for the fixed fixture: enough to shape syntax tokens
  and trivia (comments, directives, one inactive region) without
  reimplementing the real lexer. }
procedure ScanFixtureSyntax(const AText: string; AFacts: TFileSyntaxFacts);
var
  I, Len, Start: Int;
  Ch, Next: string;
  Word: string;
  InactiveStart, InactiveEnd: Int;
  DirIf, DirEndif: Int;
begin
  DirIf := ScanFind(AText, '{$IFDEF NEVER}', 1);
  DirEndif := ScanFind(AText, '{$ENDIF}', 1);
  if (DirIf >= 0) and (DirEndif > DirIf) then
  begin
    AddTrivia(AFacts, strkDirective, AText, DirIf, DirIf + Length('{$IFDEF NEVER}'));
    AddTrivia(AFacts, strkDirective, AText, DirEndif, DirEndif + Length('{$ENDIF}'));
    InactiveStart := DirIf + Length('{$IFDEF NEVER}');
    while (InactiveStart < Length(AText)) and (Copy(AText, InactiveStart, 1) <> #10) do
      InactiveStart := InactiveStart + 1;
    if Copy(AText, InactiveStart, 1) = #10 then
      InactiveStart := InactiveStart + 1;
    InactiveEnd := DirEndif;
    while (InactiveEnd > 0) and (Copy(AText, InactiveEnd - 1, 1) <> #10) do
      InactiveEnd := InactiveEnd - 1;
    if InactiveEnd > InactiveStart then
      AddTrivia(AFacts, strkInactiveSource, AText, InactiveStart, InactiveEnd);
  end
  else
  begin
    InactiveStart := -1;
    InactiveEnd := -1;
  end;
  Len := Length(AText);
  I := 0;
  while I < Len do
  begin
    if (InactiveStart >= 0) and (I >= InactiveStart) and (I < InactiveEnd) then
    begin
      I := InactiveEnd;
      Continue;
    end;
    Ch := Copy(AText, I, 1);
    if (DirIf >= 0) and (I = DirIf) then
    begin
      I := DirIf + Length('{$IFDEF NEVER}');
      Continue;
    end;
    if (DirEndif >= 0) and (I = DirEndif) then
    begin
      I := DirEndif + Length('{$ENDIF}');
      Continue;
    end;
    if (Ch = ' ') or (Ch = #9) or (Ch = #10) or (Ch = #13) then
    begin
      I := I + 1;
      Continue;
    end;
    if Ch = '{' then
    begin
      Start := I;
      I := I + 1;
      while (I < Len) and (Copy(AText, I, 1) <> '}') do
        I := I + 1;
      if I < Len then
        I := I + 1;
      AddTrivia(AFacts, strkComment, AText, Start, I);
      Continue;
    end;
    if (Ch = '''') then
    begin
      Start := I;
      I := I + 1;
      while (I < Len) and (Copy(AText, I, 1) <> '''') do
        I := I + 1;
      if I < Len then
        I := I + 1;
      AddSynTok(AFacts, stkString, AText, Start, I);
      Continue;
    end;
    if IsDigitChar(Ch) then
    begin
      Start := I;
      while (I < Len) and IsDigitChar(Copy(AText, I, 1)) do
        I := I + 1;
      AddSynTok(AFacts, stkNumber, AText, Start, I);
      Continue;
    end;
    if ((Ch >= 'a') and (Ch <= 'z')) or ((Ch >= 'A') and (Ch <= 'Z')) or (Ch = '_') then
    begin
      Start := I;
      while (I < Len) and IsWordChar(Copy(AText, I, 1)) do
        I := I + 1;
      Word := Copy(AText, Start, I - Start);
      if IsTokKeyword(Word) then
        AddSynTok(AFacts, stkKeyword, AText, Start, I)
      else
        AddSynTok(AFacts, stkIdentifier, AText, Start, I);
      Continue;
    end;
    Next := '';
    if I + 1 < Len then
      Next := Copy(AText, I, 2);
    if (Next = ':=') or (Next = '<>') or (Next = '<=') or (Next = '>=') then
    begin
      AddSynTok(AFacts, stkOperator, AText, I, I + 2);
      I := I + 2;
      Continue;
    end;
    if (Ch = ';') or (Ch = ':') or (Ch = ',') or (Ch = '.') or (Ch = '(') or (Ch = ')') then
      AddSynTok(AFacts, stkPunctuation, AText, I, I + 1)
    else
      AddSynTok(AFacts, stkOperator, AText, I, I + 1);
    I := I + 1;
  end;
end;

procedure AddTokDecl(AFacts: TFileSemanticFacts; const AKey, AName: string;
  AKind: TSemanticDeclKind; const ASpan: TByteSpan; const ADoc: string);
var
  D: TSemanticDecl;
begin
  D.DeclKey := AKey;
  D.FileId := AFacts.FileId;
  D.UnitName := AFacts.UnitName;
  D.OwnerName := '';
  D.Name := AName;
  D.Signature := '';
  D.TypeName := '';
  D.DocComment := ADoc;
  D.GenericOriginUnit := '';
  D.GenericOriginKey := '';
  D.Kind := AKind;
  D.Visibility := svPublic;
  D.IsInterfaceSection := True;
  D.IsStatic := False;
  D.IsVirtual := False;
  D.IsOverride := False;
  D.IsExternal := False;
  D.IsFromArtifactOnly := False;
  D.Span := ASpan;
  D.NameSpan := ASpan;
  D.Line := 1;
  D.Col := 1;
  D.ImplDeclKey := '';
  D.IntfDeclKey := '';
  AFacts.Decls.Add(D);
end;

procedure AddTokRef(AFacts: TFileSemanticFacts; const AName, ATarget: string;
  AKind: TSemanticRefKind; const ASpan: TByteSpan);
var
  R: TSemanticRef;
begin
  R.FileId := AFacts.FileId;
  R.UnitName := AFacts.UnitName;
  R.Name := AName;
  R.TargetDeclKey := ATarget;
  R.TargetUnit := '';
  R.TargetQualified := '';
  R.ExprTypeName := '';
  R.ChosenOverloadKey := '';
  R.Kind := AKind;
  R.Span := ASpan;
  R.Line := 1;
  R.Col := 1;
  R.IsVirtualCall := False;
  AFacts.Refs.Add(R);
end;

{ TTokenScriptFrontend }

function TTokenScriptFrontend.ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
  ATextRev: Int64; ADefines: TStringList;
  const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
begin
  Result := TFileSyntaxFacts.Create(AFileId, AFilePath, ATextRev);
  Result.IsUnit := True;
  Result.ModuleName := 'TokDemo';
  Result.ModuleNameSpan := MakeTokSpan(ASource, 'TokDemo', 1);
  ScanFixtureSyntax(ASource, Result);
end;

function TTokenScriptFrontend.AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
  AContext: TCompilationContext;
  const AOverlays: TDictionary<string, string>;
  ARev: Int64): TFileSemanticFacts;
var
  CtxId: string;
begin
  if AContext <> nil then
    CtxId := AContext.ContextId
  else
    CtxId := 'default';
  Result := TFileSemanticFacts.Create(AFileId, 'TokDemo', CtxId, ARev);
  Result.InterfaceFingerprint := 'tok-1';
  AddTokDecl(Result, 'TokDemo', 'TokDemo', sdkUnit, MakeTokSpan(ASource, 'TokDemo', 1), '');
  AddTokDecl(Result, 'TokDemo.Limit', 'Limit', sdkConst, MakeTokSpan(ASource, 'Limit', 1), '');
  AddTokDecl(Result, 'TokDemo.TPoint', 'TPoint', sdkRecord, MakeTokSpan(ASource, 'TPoint', 1), '');
  AddTokDecl(Result, 'TokDemo.TPoint.X', 'X', sdkField, MakeTokSpan(ASource, 'X', 1), '');
  AddTokDecl(Result, 'TokDemo.Count', 'Count', sdkGlobalVar, MakeTokSpan(ASource, 'Count', 1), '');
  AddTokDecl(Result, 'TokDemo.P', 'P', sdkGlobalVar, MakeTokSpan(ASource, 'P', 1), '');
  AddTokDecl(Result, 'TokDemo.Format$intf', 'Format', sdkProcedure, MakeTokSpan(ASource, 'Format', 1), '');
  AddTokDecl(Result, 'TokDemo.Format$impl', 'Format', sdkProcedure, MakeTokSpan(ASource, 'Format', 2), 'Formats a value.');
  AddTokDecl(Result, 'TokDemo.Format$impl.Value', 'Value', sdkParam, MakeTokSpan(ASource, 'Value', 2), '');
  AddTokRef(Result, 'Int', 'System.Int', srkTypeRef, MakeTokSpan(ASource, 'Int', 1));
  AddTokRef(Result, 'Int', 'System.Int', srkTypeRef, MakeTokSpan(ASource, 'Int', 2));
  AddTokRef(Result, 'Int', 'System.Int', srkTypeRef, MakeTokSpan(ASource, 'Int', 3));
  AddTokRef(Result, 'Int', 'System.Int', srkTypeRef, MakeTokSpan(ASource, 'Int', 4));
  AddTokRef(Result, 'TPoint', 'TokDemo.TPoint', srkTypeRef, MakeTokSpan(ASource, 'TPoint', 2));
  AddTokRef(Result, 'Count', 'TokDemo.Count', srkWrite, MakeTokSpan(ASource, 'Count', 2));
  AddTokRef(Result, 'Count', 'TokDemo.Count', srkRead, MakeTokSpan(ASource, 'Count', 3));
  AddTokRef(Result, 'Value', 'TokDemo.Format$impl.Value', srkRead, MakeTokSpan(ASource, 'Value', 3));
  AddTokRef(Result, 'P', 'TokDemo.P', srkRead, MakeTokSpan(ASource, 'P', 2));
  AddTokRef(Result, 'X', 'TokDemo.TPoint.X', srkWrite, MakeTokSpan(ASource, 'X', 2));
  AddTokRef(Result, 'Format', 'TokDemo.Format$impl', srkCall, MakeTokSpan(ASource, 'Format', 3));
  AddTokRef(Result, 'Count', 'TokDemo.Count', srkRead, MakeTokSpan(ASource, 'Count', 4));
  AddTokRef(Result, 'Mystery', '', srkUnresolved, MakeTokSpan(ASource, 'Mystery', 1));
  Result.ComputeInterfaceFingerprint();
end;

{ TTestLspTokens helpers }

function TTestLspTokens.OpenHost(out Host: TAnalysisHost; out FileId: TFileId): TTokenScriptFrontend;
begin
  Result := TTokenScriptFrontend.Create();
  Host := TAnalysisHost.Create(Result);
  FileId := Host.ApplyDocumentOpen(TOK_URI, 'blaise', 1, TOK_TEXT);
end;

function TTestLspTokens.TokOffset(const AText, ASub: string; ANth: Int): Int;
begin
  Result := ScanFind(AText, ASub, ANth);
end;

function TTestLspTokens.FindToken(AList: TList<TTokenEntry>; AOffset: Int): Int;
var
  I: Int;
  Best, Width: Int;
begin
  Result := -1;
  Best := -1;
  for I := 0 to AList.Count - 1 do
  begin
    if (AOffset >= AList[I].StartOff) and (AOffset < AList[I].EndOff) then
    begin
      Width := AList[I].EndOff - AList[I].StartOff;
      if (Result < 0) or (Width < Best) then
      begin
        Result := I;
        Best := Width;
      end;
    end;
  end;
end;

function TTestLspTokens.HasTokenType(AList: TList<TTokenEntry>; AType: Int): Boolean;
var
  I: Int;
begin
  for I := 0 to AList.Count - 1 do
  begin
    if AList[I].TypeIdx = AType then
      Exit(True);
  end;
  Result := False;
end;

function TTestLspTokens.CountTokenType(AList: TList<TTokenEntry>; AType: Int): Int;
var
  I: Int;
begin
  Result := 0;
  for I := 0 to AList.Count - 1 do
  begin
    if AList[I].TypeIdx = AType then
      Result := Result + 1;
  end;
end;

function TTestLspTokens.JsonEscape(const S: string): string;
var
  I: Int;
  Ch: string;
begin
  Result := '';
  for I := 0 to Length(S) - 1 do
  begin
    Ch := Copy(S, I, 1);
    if Ch = '\' then
      Result := Result + '\\'
    else if Ch = '"' then
      Result := Result + '\"'
    else if Ch = #10 then
      Result := Result + '\n'
    else if Ch = #13 then
      Result := Result + '\r'
    else if Ch = #9 then
      Result := Result + '\t'
    else
      Result := Result + Ch;
  end;
end;

function TTestLspTokens.FrameMsg(const ABody: string): string;
begin
  Result := 'Content-Length: ' + IntToStr(Length(ABody)) + #13#10#13#10 + ABody;
end;

function TTestLspTokens.ReadAllFrames(const AData: string): TStringList;
var
  Rest, LenStr, Body: string;
  I, Len: Int;
begin
  Result := TStringList.Create();
  Rest := AData;
  while Length(Rest) > 0 do
  begin
    if Copy(Rest, 0, 16) <> 'Content-Length: ' then
      Break;
    I := 16;
    LenStr := '';
    while (I < Length(Rest)) and (Copy(Rest, I, 1) <> #13) do
    begin
      LenStr := LenStr + Copy(Rest, I, 1);
      I := I + 1;
    end;
    Len := StrToIntDef(LenStr, -1);
    if Len < 0 then
      Break;
    I := I + 4;
    Body := Copy(Rest, I, Len);
    Result.Add(Body);
    Rest := Copy(Rest, I + Len, Length(Rest) - I - Len);
  end;
end;

procedure TTestLspTokens.LineCharOfOffset(const AText: string; AOffset: Int; out ALine, AChar: Int);
var
  I: Int;
begin
  ALine := 0;
  AChar := AOffset;
  for I := 0 to AOffset - 1 do
  begin
    if Copy(AText, I, 1) = #10 then
    begin
      ALine := ALine + 1;
      AChar := AOffset - I - 1;
    end;
  end;
end;

function TTestLspTokens.DataValues(AResult: TJSONData): TList<Int64>;
var
  Arr: TJSONArray;
  I: Int;
begin
  Result := TList<Int64>.Create();
  if (AResult = nil) or (AResult.JSONType <> jtObject) then
    Exit;
  Arr := TJSONArray(AResult.FindPath('data'));
  if (Arr = nil) or (Arr.JSONType <> jtArray) then
    Exit;
  for I := 0 to Arr.Count - 1 do
  begin
    if Arr.Items[I].JSONType = jtNumber then
      Result.Add(Arr.Items[I].AsInt64);
  end;
end;

function TTestLspTokens.DataArrayOf(AResult: TJSONData): TJSONArray;
begin
  Result := nil;
  if (AResult = nil) or (AResult.JSONType <> jtObject) then
    Exit;
  if AResult.FindPath('data') = nil then
    Exit;
  if AResult.FindPath('data').JSONType <> jtArray then
    Exit;
  Result := TJSONArray(AResult.FindPath('data'));
end;

function TTestLspTokens.ResultIdOf(AResult: TJSONData): string;
var
  Node: TJSONData;
begin
  Result := '';
  if (AResult = nil) or (AResult.JSONType <> jtObject) then
    Exit;
  Node := AResult.FindPath('resultId');
  if (Node <> nil) and (Node.JSONType = jtString) then
    Result := Node.AsString;
end;

function TTestLspTokens.BuildFullParams(const AUri: string): TJSONObject;
var
  TextDoc: TJSONObject;
begin
  Result := TJSONObject.Create();
  TextDoc := TJSONObject.Create();
  TextDoc.Add('uri', AUri);
  Result.Add('textDocument', TextDoc);
end;

function TTestLspTokens.BuildRangeParams(const AUri: string; ALine, AChar, AEndLine, AEndChar: Int): TJSONObject;
var
  TextDoc, PosObj, EndObj, RangeObj: TJSONObject;
begin
  Result := TJSONObject.Create();
  TextDoc := TJSONObject.Create();
  TextDoc.Add('uri', AUri);
  Result.Add('textDocument', TextDoc);
  PosObj := TJSONObject.Create();
  PosObj.Add('line', Int64(ALine));
  PosObj.Add('character', Int64(AChar));
  EndObj := TJSONObject.Create();
  EndObj.Add('line', Int64(AEndLine));
  EndObj.Add('character', Int64(AEndChar));
  RangeObj := TJSONObject.Create();
  RangeObj.Add('start', PosObj);
  RangeObj.Add('end', EndObj);
  Result.Add('range', RangeObj);
end;

function TTestLspTokens.BuildDeltaParams(const AUri, APrevId: string): TJSONObject;
var
  TextDoc: TJSONObject;
begin
  Result := TJSONObject.Create();
  TextDoc := TJSONObject.Create();
  TextDoc.Add('uri', AUri);
  Result.Add('textDocument', TextDoc);
  Result.Add('previousResultId', APrevId);
end;

procedure TTestLspTokens.AssertDataEquals(const AMsg: string; AExpected, AActual: TJSONArray);
var
  I: Int;
begin
  AssertTrue(AMsg + ' (both data arrays present)',
    (AExpected <> nil) and (AActual <> nil));
  AssertEquals(AMsg + ' (length)', Int64(AExpected.Count), Int64(AActual.Count));
  for I := 0 to AExpected.Count - 1 do
    AssertEquals(AMsg + ' (value)', AExpected.Items[I].AsInt64, AActual.Items[I].AsInt64);
end;

function TTestLspTokens.CopyData(AData: TJSONArray): TJSONArray;
var
  I: Int;
begin
  Result := TJSONArray.Create();
  if AData = nil then
    Exit;
  for I := 0 to AData.Count - 1 do
    Result.Add(AData.Items[I].AsInt64);
end;

function TTestLspTokens.PatchedDataForTest(APrev: TJSONArray; ADeltaRes: TJSONData): TJSONArray;
var
  Edits: TJSONArray;
  I, J, K, Start, DelCount: Int;
  EditObj, DataArr: TJSONData;
  Prev, Next: TList<Int64>;
begin
  Result := TJSONArray.Create();
  if (APrev = nil) or (ADeltaRes = nil) then
    Exit;
  Prev := TList<Int64>.Create();
  Next := TList<Int64>.Create();
  try
    for I := 0 to APrev.Count - 1 do
      Prev.Add(APrev.Items[I].AsInt64);
    Edits := TJSONArray(ADeltaRes.FindPath('edits'));
    if (Edits <> nil) and (Edits.JSONType = jtArray) then
    begin
      for I := 0 to Edits.Count - 1 do
      begin
        EditObj := Edits.Items[I];
        Start := Int(EditObj.FindPath('start').AsInt64);
        DelCount := Int(EditObj.FindPath('deleteCount').AsInt64);
        DataArr := EditObj.FindPath('data');
        Next.Clear();
        for K := 0 to Start - 1 do
          Next.Add(Prev[K]);
        if (DataArr <> nil) and (DataArr.JSONType = jtArray) then
        begin
          for J := 0 to TJSONArray(DataArr).Count - 1 do
            Next.Add(TJSONArray(DataArr).Items[J].AsInt64);
        end;
        for K := Start + DelCount to Prev.Count - 1 do
          Next.Add(Prev[K]);
        Prev.Clear();
        for K := 0 to Next.Count - 1 do
          Prev.Add(Next[K]);
      end;
    end;
    for K := 0 to Prev.Count - 1 do
      Result.Add(Prev[K]);
  finally
    Next.Free();
    Prev.Free();
  end;
end;

{ Published tests }

procedure TTestLspTokens.TestBoundDeclsClassified;
var
  Frontend: TTokenScriptFrontend;
  Host: TAnalysisHost;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Toks: TList<TTokenEntry>;
  Idx: Int;
begin
  Frontend := OpenHost(Host, FileId);
  try
    Snap := Host.CreateSnapshot();
    try
      Toks := CollectSemanticTokens(Snap, FileId, 0, -1);
      try
        AssertTrue('Tokens collected', Toks.Count > 0);
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, 'TokDemo', 1));
        AssertTrue('Unit name found', Idx >= 0);
        AssertEquals('Unit is a namespace', Int64(TT_NAMESPACE), Int64(Toks[Idx].TypeIdx));
        AssertTrue('Unit decl has declaration bit',
          (Toks[Idx].ModMask and (Int32(1) shl TM_DECLARATION)) <> 0);
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, 'Limit', 1));
        AssertTrue('Const found', Idx >= 0);
        AssertEquals('Const reads as variable', Int64(TT_VARIABLE), Int64(Toks[Idx].TypeIdx));
        AssertTrue('Const has readonly bit',
          (Toks[Idx].ModMask and (Int32(1) shl TM_READONLY)) <> 0);
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, 'TPoint', 1));
        AssertTrue('Record found', Idx >= 0);
        AssertEquals('Record reads as struct', Int64(TT_STRUCT), Int64(Toks[Idx].TypeIdx));
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, 'X', 1));
        AssertTrue('Field found', Idx >= 0);
        AssertEquals('Field reads as property', Int64(TT_PROPERTY), Int64(Toks[Idx].TypeIdx));
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, 'Format', 1));
        AssertTrue('Interface heading found', Idx >= 0);
        AssertEquals('Procedure reads as function', Int64(TT_FUNCTION), Int64(Toks[Idx].TypeIdx));
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, 'Format', 2));
        AssertTrue('Body heading found', Idx >= 0);
        AssertTrue('Documented body has documentation bit',
          (Toks[Idx].ModMask and (Int32(1) shl TM_DOCUMENTATION)) <> 0);
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, 'Value', 2));
        AssertTrue('Param found', Idx >= 0);
        AssertEquals('Param reads as parameter', Int64(TT_PARAMETER), Int64(Toks[Idx].TypeIdx));
      finally
        Toks.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspTokens.TestBoundRefsClassified;
var
  Frontend: TTokenScriptFrontend;
  Host: TAnalysisHost;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Toks: TList<TTokenEntry>;
  Idx: Int;
begin
  Frontend := OpenHost(Host, FileId);
  try
    Snap := Host.CreateSnapshot();
    try
      Toks := CollectSemanticTokens(Snap, FileId, 0, -1);
      try
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, 'Count', 2));
        AssertTrue('Write found', Idx >= 0);
        AssertEquals('Write reads as variable', Int64(TT_VARIABLE), Int64(Toks[Idx].TypeIdx));
        AssertTrue('Write has modification bit',
          (Toks[Idx].ModMask and (Int32(1) shl TM_MODIFICATION)) <> 0);
        AssertTrue('Write has no declaration bit',
          (Toks[Idx].ModMask and (Int32(1) shl TM_DECLARATION)) = 0);
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, 'Count', 3));
        AssertTrue('Read found', Idx >= 0);
        AssertTrue('Read has no modification bit',
          (Toks[Idx].ModMask and (Int32(1) shl TM_MODIFICATION)) = 0);
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, 'Format', 3));
        AssertTrue('Call found', Idx >= 0);
        AssertEquals('Call reads as function', Int64(TT_FUNCTION), Int64(Toks[Idx].TypeIdx));
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, 'TPoint', 2));
        AssertTrue('Type use found', Idx >= 0);
        AssertEquals('Type use follows its record', Int64(TT_STRUCT), Int64(Toks[Idx].TypeIdx));
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, 'Int', 1));
        AssertTrue('Dangling type target found', Idx >= 0);
        AssertEquals('Dangling type falls back by kind', Int64(TT_TYPE), Int64(Toks[Idx].TypeIdx));
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, 'X', 2));
        AssertTrue('Member write found', Idx >= 0);
        AssertEquals('Member write follows its field', Int64(TT_PROPERTY), Int64(Toks[Idx].TypeIdx));
        AssertTrue('Member write has modification bit',
          (Toks[Idx].ModMask and (Int32(1) shl TM_MODIFICATION)) <> 0);
      finally
        Toks.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspTokens.TestLexicalFallback;
var
  Frontend: TTokenScriptFrontend;
  Host: TAnalysisHost;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Toks: TList<TTokenEntry>;
  Idx: Int;
begin
  Frontend := OpenHost(Host, FileId);
  try
    Snap := Host.CreateSnapshot();
    try
      Toks := CollectSemanticTokens(Snap, FileId, 0, -1);
      try
        AssertTrue('Keyword tokens present', HasTokenType(Toks, TT_KEYWORD));
        AssertTrue('Number tokens present', HasTokenType(Toks, TT_NUMBER));
        AssertTrue('String tokens present', HasTokenType(Toks, TT_STRING));
        AssertTrue('Operator tokens present', HasTokenType(Toks, TT_OPERATOR));
        AssertTrue('Comment tokens present', HasTokenType(Toks, TT_COMMENT));
        AssertTrue('Macro tokens present', HasTokenType(Toks, TT_MACRO));
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, 'Mystery', 1));
        AssertTrue('Unresolved name still tokenized', Idx >= 0);
        AssertEquals('Unresolved name falls back to variable',
          Int64(TT_VARIABLE), Int64(Toks[Idx].TypeIdx));
        AssertTrue('Fallback carries no declaration bit',
          (Toks[Idx].ModMask and (Int32(1) shl TM_DECLARATION)) = 0);
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, 'Value', 1));
        AssertTrue('Unbound interface param tokenized', Idx >= 0);
        AssertEquals('Unbound param falls back to variable',
          Int64(TT_VARIABLE), Int64(Toks[Idx].TypeIdx));
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, 'InactiveVar', 1));
        AssertTrue('Inactive source tokenized', Idx >= 0);
        AssertEquals('Inactive source reads as comment',
          Int64(TT_COMMENT), Int64(Toks[Idx].TypeIdx));
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, '10', 1));
        AssertTrue('Number token found', Idx >= 0);
        AssertEquals('Number classified', Int64(TT_NUMBER), Int64(Toks[Idx].TypeIdx));
        Idx := FindToken(Toks, TokOffset(TOK_TEXT, '''x''', 1));
        AssertTrue('String token found', Idx >= 0);
        AssertEquals('String classified', Int64(TT_STRING), Int64(Toks[Idx].TypeIdx));
      finally
        Toks.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspTokens.TestRangeQuery;
var
  Frontend: TTokenScriptFrontend;
  Host: TAnalysisHost;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Full, Ranged: TList<TTokenEntry>;
  LineStart, LineEnd: Int;
  I: Int;
begin
  Frontend := OpenHost(Host, FileId);
  try
    Snap := Host.CreateSnapshot();
    try
      { The Count assignment line only: Count, Count and Value uses. }
      LineStart := TokOffset(TOK_TEXT, '  Count := Count + Value;', 1);
      LineEnd := LineStart + Length('  Count := Count + Value;');
      Ranged := CollectSemanticTokens(Snap, FileId, LineStart, LineEnd);
      try
        AssertTrue('Range is nonempty', Ranged.Count > 0);
        for I := 0 to Ranged.Count - 1 do
        begin
          AssertTrue('Token starts inside the range', Ranged[I].StartOff >= LineStart);
          AssertTrue('Token ends inside the range', Ranged[I].EndOff <= LineEnd);
        end;
        AssertTrue('Write use in range', HasTokenType(Ranged, TT_VARIABLE));
        AssertTrue('No comment leaks into the range', not HasTokenType(Ranged, TT_COMMENT));
      finally
        Ranged.Free();
      end;
      Full := CollectSemanticTokens(Snap, FileId, 0, -1);
      try
        AssertTrue('Full query is wider than the range',
          Full.Count > 3);
        Ranged := CollectSemanticTokens(Snap, FileId, 0, 0);
        try
          AssertEquals('Empty range yields nothing', Int64(0), Int64(Ranged.Count));
        finally
          Ranged.Free();
        end;
      finally
        Full.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspTokens.TestLegendIntersection;
var
  Frontend: TTokenScriptFrontend;
  Host: TAnalysisHost;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Toks: TList<TTokenEntry>;
  Index: TLineIndex;
  FullTypes, FullMods, SmallTypes, SmallMods: TStringList;
  FullData, SmallData: TJSONArray;
  I, EffIdx: Int;
  Text: string;
begin
  Frontend := OpenHost(Host, FileId);
  try
    Snap := Host.CreateSnapshot();
    try
      AssertTrue('Snapshot has text', Snap.GetFileText(FileId, Text));
      Index := TLineIndex.Create(Text);
      FullTypes := TStringList.Create();
      FullMods := TStringList.Create();
      SmallTypes := TStringList.Create();
      SmallMods := TStringList.Create();
      try
        EffectiveLegend(nil, FullTypes, FullMods);
        AssertEquals('Full legend carries every type', Int64(TT_COUNT), Int64(FullTypes.Count));
        AssertEquals('Full legend carries every modifier', Int64(TM_COUNT), Int64(FullMods.Count));
        SmallTypes.Add('namespace');
        SmallTypes.Add('function');
        SmallTypes.Add('variable');
        SmallTypes.Add('keyword');
        SmallMods.Add('declaration');
        Toks := CollectSemanticTokens(Snap, FileId, 0, -1);
        try
          FullData := EncodeTokenData(Toks, Index, peUtf16, FullTypes, FullMods);
          try
            SmallData := EncodeTokenData(Toks, Index, peUtf16, SmallTypes, SmallMods);
            try
              AssertTrue('Reduced legend drops tokens',
                (SmallData.Count div 5) < (FullData.Count div 5));
              for I := 0 to SmallData.Count div 5 - 1 do
              begin
                EffIdx := Int(SmallData.Items[I * 5 + 3].AsInt64);
                AssertTrue('Type index inside the reduced legend',
                  (EffIdx >= 0) and (EffIdx < SmallTypes.Count));
                AssertTrue('Only the declaration modifier survives',
                  SmallData.Items[I * 5 + 4].AsInt64 <= Int64(1));
              end;
              AssertTrue('Comments vanish under the reduced legend',
                (SmallData.Count div 5) + CountTokenType(Toks, TT_COMMENT) <= (FullData.Count div 5));
            finally
              SmallData.Free();
            end;
          finally
            FullData.Free();
          end;
        finally
          Toks.Free();
        end;
      finally
        SmallMods.Free();
        SmallTypes.Free();
        FullMods.Free();
        FullTypes.Free();
        Index.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspTokens.TestEncodingNegotiation;
var
  Frontend: TTokenScriptFrontend;
  Host: TAnalysisHost;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  Toks: TList<TTokenEntry>;
  Index: TLineIndex;
  Types, Mods: TStringList;
  Utf8Data, Utf16Data: TJSONArray;
  Idx, I: Int;
  Utf8Len, Utf16Len: Int64;
  Text: string;
begin
  Frontend := OpenHost(Host, FileId);
  try
    Snap := Host.CreateSnapshot();
    try
      AssertTrue('Snapshot has text', Snap.GetFileText(FileId, Text));
      Index := TLineIndex.Create(Text);
      Types := TStringList.Create();
      Mods := TStringList.Create();
      try
        EffectiveLegend(nil, Types, Mods);
        Toks := CollectSemanticTokens(Snap, FileId, 0, -1);
        try
          Idx := FindToken(Toks, TokOffset(TOK_TEXT, 'caf', 1));
          AssertTrue('Header comment found', Idx >= 0);
          AssertEquals('Header is a comment', Int64(TT_COMMENT), Int64(Toks[Idx].TypeIdx));
          Utf8Data := EncodeTokenData(Toks, Index, peUtf8, Types, Mods);
          try
            Utf16Data := EncodeTokenData(Toks, Index, peUtf16, Types, Mods);
            try
              AssertEquals('Same token count in both encodings',
                Int64(Utf8Data.Count), Int64(Utf16Data.Count));
              Utf8Len := -1;
              Utf16Len := -1;
              for I := 0 to Utf8Data.Count div 5 - 1 do
              begin
                if Utf16Data.Items[I * 5 + 3].AsInt64 = Int64(TT_COMMENT) then
                begin
                  if (Utf8Data.Items[I * 5].AsInt64 = 0) and (Utf8Data.Items[I * 5 + 1].AsInt64 = 0) then
                  begin
                    Utf8Len := Utf8Data.Items[I * 5 + 2].AsInt64;
                    Utf16Len := Utf16Data.Items[I * 5 + 2].AsInt64;
                  end;
                end;
              end;
              AssertTrue('First-line comment measured', (Utf8Len > 0) and (Utf16Len > 0));
              AssertEquals('UTF-8 is one byte longer around e-acute',
                Utf8Len, Utf16Len + 1);
            finally
              Utf16Data.Free();
            end;
          finally
            Utf8Data.Free();
          end;
        finally
          Toks.Free();
        end;
      finally
        Mods.Free();
        Types.Free();
        Index.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspTokens.TestHandlerFullDirect;
var
  Frontend: TTokenScriptFrontend;
  Host: TAnalysisHost;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TTokensHandler;
  HandlerIntf: ILspRequestHandler;
  Params: TJSONObject;
  CapsObj: TJSONObject;
  ClientCaps: TClientCapabilities;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  LineNum, CharNum: Int;
  Vals: TList<Int64>;
  I: Int;
begin
  Frontend := OpenHost(Host, FileId);
  try
    Snap := Host.CreateSnapshot();
    try
      InStream := TMemoryInputStream.Create('');
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TTokensHandler.Create(Server);
          HandlerIntf := Handler;
          Server.Handler := HandlerIntf;
          Handler.Snapshot := Snap;
          Server.Documents.DidOpen(TOK_URI, 'blaise', 1, TOK_TEXT);

          CapsObj := TJSONObject.Create();
          try
            ClientCaps := TClientCapabilities.Create();
            try
              Handler.PopulateServerCapabilities(ClientCaps, CapsObj);
              AssertTrue('semanticTokensProvider advertised',
                CapsObj.FindPath('semanticTokensProvider') <> nil);
              AssertTrue('Legend advertised',
                CapsObj.FindPath('semanticTokensProvider').FindPath('legend') <> nil);
              AssertTrue('Range support advertised',
                CapsObj.FindPath('semanticTokensProvider').FindPath('range') <> nil);
              AssertTrue('Full/delta support advertised',
                CapsObj.FindPath('semanticTokensProvider').FindPath('full') <> nil);
            finally
              ClientCaps.Free();
            end;
          finally
            CapsObj.Free();
          end;

          Params := BuildFullParams(TOK_URI);
          try
            AssertTrue('full handled',
              Handler.HandleRequest('textDocument/semanticTokens/full', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertTrue('Result id issued', ResultIdOf(Res) <> '');
              AssertTrue('Result retained', Handler.IsRetained(ResultIdOf(Res)));
              Vals := DataValues(Res);
              try
                AssertTrue('Data nonempty', Vals.Count > 0);
                AssertEquals('Five ints per token', Int64(0), Int64(Vals.Count mod 5));
              finally
                Vals.Free();
              end;
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          LineCharOfOffset(TOK_TEXT, TokOffset(TOK_TEXT, 'Limit', 1), LineNum, CharNum);
          Params := BuildRangeParams(TOK_URI, LineNum, 0, LineNum + 1, 0);
          try
            AssertTrue('range handled',
              Handler.HandleRequest('textDocument/semanticTokens/range', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              Vals := DataValues(Res);
              try
                AssertEquals('Range holds the const line tokens', Int64(20), Int64(Vals.Count));
                AssertEquals('First token on the const line',
                  Int64(LineNum), Int64(Vals[0]));
                for I := 1 to Vals.Count div 5 - 1 do
                  AssertEquals('Later tokens stay on the const line',
                    Int64(0), Int64(Vals[I * 5]));
              finally
                Vals.Free();
              end;
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          Params := TJSONObject.Create();
          try
            AssertTrue('Unknown method declined',
              not Handler.HandleRequest('textDocument/hover', Params, nil, Res, ErrCode, ErrMsg));
            if Res <> nil then
              Res.Free();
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
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspTokens.TestDeltaAgainstRetained;
var
  Frontend: TTokenScriptFrontend;
  Host: TAnalysisHost;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  EditedText: string;
  Changes: array[0..0] of TTextContentChange;
  Err: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TTokensHandler;
  HandlerIntf: ILspRequestHandler;
  Params: TJSONObject;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  R1: string;
  D1, D2, Patched: TJSONArray;
begin
  Frontend := OpenHost(Host, FileId);
  try
    Snap := Host.CreateSnapshot();
    try
      InStream := TMemoryInputStream.Create('');
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TTokensHandler.Create(Server);
          HandlerIntf := Handler;
          Server.Handler := HandlerIntf;
          Handler.Snapshot := Snap;
          Server.Documents.DidOpen(TOK_URI, 'blaise', 1, TOK_TEXT);

          Params := BuildFullParams(TOK_URI);
          try
            AssertTrue('first full handled',
              Handler.HandleRequest('textDocument/semanticTokens/full', Params, nil, Res, ErrCode, ErrMsg));
            try
              R1 := ResultIdOf(Res);
              AssertTrue('First result id issued', R1 <> '');
              D1 := CopyData(DataArrayOf(Res));
              AssertTrue('First data present', (D1 <> nil) and (D1.Count > 0));
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          EditedText := TOK_TEXT + '  Extra := 2;'#10;
          Changes[0].HasRange := False;
          Changes[0].NewText := EditedText;
          AssertTrue('Edit applies', Host.ApplyDocumentChange(TOK_URI, 2, Changes, peUtf16, Err));
          Snap.Free();
          Snap := Host.CreateSnapshot();
          Handler.Snapshot := Snap;

          Params := BuildDeltaParams(TOK_URI, R1);
          try
            AssertTrue('delta handled',
              Handler.HandleRequest('textDocument/semanticTokens/full/delta', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertTrue('Delta carries edits, not data',
                (Res.FindPath('edits') <> nil) and (Res.FindPath('data') = nil));
              AssertTrue('Delta retains its own id', Handler.IsRetained(ResultIdOf(Res)));
              Patched := PatchedDataForTest(D1, Res);
              AssertTrue('Edits are nonempty', Patched.Count > 0);
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          Params := BuildFullParams(TOK_URI);
          try
            AssertTrue('second full handled',
              Handler.HandleRequest('textDocument/semanticTokens/full', Params, nil, Res, ErrCode, ErrMsg));
            try
              D2 := DataArrayOf(Res);
              AssertDataEquals('Delta plus edits equals a fresh full', D2, Patched);
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;
          Patched.Free();
          D1.Free();

          Params := BuildDeltaParams(TOK_URI, 'tok-9999');
          try
            AssertTrue('unknown id handled',
              Handler.HandleRequest('textDocument/semanticTokens/full/delta', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertTrue('Unknown id yields a full response', DataArrayOf(Res) <> nil);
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
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspTokens.TestEvictedIdYieldsFull;
var
  Frontend: TTokenScriptFrontend;
  Host: TAnalysisHost;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TTokensHandler;
  HandlerIntf: ILspRequestHandler;
  Params: TJSONObject;
  Res: TJSONData;
  ErrCode: Int32;
  ErrMsg: string;
  RA, RB: string;
begin
  Frontend := OpenHost(Host, FileId);
  try
    Snap := Host.CreateSnapshot();
    try
      InStream := TMemoryInputStream.Create('');
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TTokensHandler.Create(Server);
          HandlerIntf := Handler;
          Server.Handler := HandlerIntf;
          Handler.Snapshot := Snap;
          Handler.MaxRetained := 1;
          Server.Documents.DidOpen(TOK_URI, 'blaise', 1, TOK_TEXT);

          Params := BuildFullParams(TOK_URI);
          try
            AssertTrue('first full handled',
              Handler.HandleRequest('textDocument/semanticTokens/full', Params, nil, Res, ErrCode, ErrMsg));
            RA := ResultIdOf(Res);
            Res.Free();
          finally
            Params.Free();
          end;
          Params := BuildFullParams(TOK_URI);
          try
            AssertTrue('second full handled',
              Handler.HandleRequest('textDocument/semanticTokens/full', Params, nil, Res, ErrCode, ErrMsg));
            RB := ResultIdOf(Res);
            Res.Free();
          finally
            Params.Free();
          end;
          AssertTrue('Two ids issued', (RA <> '') and (RB <> '') and (RA <> RB));
          AssertTrue('First id evicted', not Handler.IsRetained(RA));
          AssertTrue('Second id retained', Handler.IsRetained(RB));

          Params := BuildDeltaParams(TOK_URI, RB);
          try
            AssertTrue('live delta handled',
              Handler.HandleRequest('textDocument/semanticTokens/full/delta', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertTrue('Live id still yields edits', Res.FindPath('edits') <> nil);
            finally
              Res.Free();
            end;
          finally
            Params.Free();
          end;

          Params := BuildDeltaParams(TOK_URI, RA);
          try
            AssertTrue('evicted delta handled',
              Handler.HandleRequest('textDocument/semanticTokens/full/delta', Params, nil, Res, ErrCode, ErrMsg));
            try
              AssertEquals('No error', Int64(0), Int64(ErrCode));
              AssertTrue('Evicted id yields a full response', DataArrayOf(Res) <> nil);
              AssertTrue('No edits on the fallback', Res.FindPath('edits') = nil);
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
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspTokens.TestTranscriptSupportedClient;
var
  Frontend: TTokenScriptFrontend;
  Host: TAnalysisHost;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TTokensHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I, J: Int;
  LineNum, CharNum: Int;
  R1: string;
  D1, Expect, Patched: TJSONArray;
  Toks: TList<TTokenEntry>;
  Index: TLineIndex;
  Types, Mods: TStringList;
  Text: string;
  LegNode: TJSONData;
  TypeArr: TJSONArray;
  HasComment: Boolean;
  FoundInit, FoundFull, FoundRange, FoundDelta, FoundFallback: Boolean;
begin
  Frontend := OpenHost(Host, FileId);
  try
    Snap := Host.CreateSnapshot();
    try
      LineCharOfOffset(TOK_TEXT, TokOffset(TOK_TEXT, 'Limit', 1), LineNum, CharNum);
      InputData :=
        FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"general":{"positionEncodings":["utf-8"]},' +
        '"textDocument":{"semanticTokens":{"tokenTypes":["namespace","type","class","enum","interface","struct","typeParameter",' +
        '"parameter","variable","property","enumMember","event","function","method","macro","keyword","modifier","comment",' +
        '"string","number","regexp","operator","decorator"],"tokenModifiers":["declaration","definition","readonly","static",' +
        '"deprecated","abstract","async","modification","documentation","defaultLibrary"]}}}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + TOK_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(TOK_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/semanticTokens/full","params":{"textDocument":{"uri":"' + TOK_URI + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":3,"method":"textDocument/semanticTokens/range","params":{"textDocument":{"uri":"' + TOK_URI + '"},"range":{"start":{"line":' + IntToStr(LineNum) + ',"character":0},"end":{"line":' + IntToStr(LineNum + 1) + ',"character":0}}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":4,"method":"textDocument/semanticTokens/full/delta","params":{"textDocument":{"uri":"' + TOK_URI + '"},"previousResultId":"tok-1"}}') +
        FrameMsg('{"jsonrpc":"2.0","id":5,"method":"textDocument/semanticTokens/full/delta","params":{"textDocument":{"uri":"' + TOK_URI + '"},"previousResultId":"tok-stale"}}') +
        FrameMsg('{"jsonrpc":"2.0","id":6,"method":"shutdown","params":null}') +
        FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

      { The handler issues tok-1, tok-2, ... in request order: the full
        answer to id 2 carries tok-1, the range answer to id 3 carries
        tok-2, so the delta at id 4 names tok-1 explicitly. }
      InStream := TMemoryInputStream.Create(InputData);
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TTokensHandler.Create(Server);
          HandlerIntf := Handler;
          Server.Handler := HandlerIntf;
          Handler.Snapshot := Snap;
          ExitCode := Server.Run();
          AssertEquals('Clean exit after shutdown', Int64(0), Int64(ExitCode));
        finally
          Server.Free();
        end;
        Frames := ReadAllFrames(OutStream.ToString());
        try
          FoundInit := False;
          FoundFull := False;
          FoundRange := False;
          FoundDelta := False;
          FoundFallback := False;
          R1 := '';
          D1 := nil;
          for I := 0 to Frames.Count - 1 do
          begin
            if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
              Continue;
            try
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(1)) then
              begin
                AssertTrue('Init carries a result', Msg.Result <> nil);
                LegNode := Msg.Result.FindPath('capabilities');
                if LegNode <> nil then
                  LegNode := LegNode.FindPath('semanticTokensProvider');
                if LegNode <> nil then
                  LegNode := LegNode.FindPath('legend');
                AssertTrue('Init carries a legend', LegNode <> nil);
                HasComment := False;
                if LegNode <> nil then
                begin
                  TypeArr := TJSONArray(LegNode.FindPath('tokenTypes'));
                  if (TypeArr <> nil) and (TypeArr.JSONType = jtArray) then
                  begin
                    for J := 0 to TypeArr.Count - 1 do
                    begin
                      if (TypeArr.Items[J].JSONType = jtString) and (TypeArr.Items[J].AsString = 'comment') then
                        HasComment := True;
                    end;
                  end;
                end;
                AssertTrue('Full legend advertises comments', HasComment);
                Msg.Result.Free();
                Msg.Result := nil;
                FoundInit := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
              begin
                AssertTrue('Full response carries a result', Msg.Result <> nil);
                R1 := ResultIdOf(Msg.Result);
                AssertEquals('First id is tok-1', 'tok-1', R1);
                D1 := CopyData(DataArrayOf(Msg.Result));
                AssertTrue('Full data nonempty', D1.Count > 0);
                Msg.Result.Free();
                Msg.Result := nil;
                FoundFull := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(3)) then
              begin
                AssertTrue('Range response carries a result', Msg.Result <> nil);
                Expect := CopyData(DataArrayOf(Msg.Result));
                try
                  AssertEquals('Range data holds the const line', Int64(20), Int64(Expect.Count));
                finally
                  Expect.Free();
                end;
                Msg.Result.Free();
                Msg.Result := nil;
                FoundRange := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(4)) then
              begin
                AssertTrue('Delta response carries a result', Msg.Result <> nil);
                AssertTrue('Delta carries edits', Msg.Result.FindPath('edits') <> nil);
                Patched := PatchedDataForTest(D1, Msg.Result);
                try
                  AssertDataEquals('Unchanged delta replays the full data', D1, Patched);
                finally
                  Patched.Free();
                end;
                Msg.Result.Free();
                Msg.Result := nil;
                FoundDelta := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(5)) then
              begin
                AssertTrue('Fallback response carries a result', Msg.Result <> nil);
                AssertTrue('Stale id yields a full response', DataArrayOf(Msg.Result) <> nil);
                AssertTrue('No edits on the fallback', Msg.Result.FindPath('edits') = nil);
                Msg.Result.Free();
                Msg.Result := nil;
                FoundFallback := True;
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
          AssertTrue('Init response observed', FoundInit);
          AssertTrue('Full response observed', FoundFull);
          AssertTrue('Range response observed', FoundRange);
          AssertTrue('Delta response observed', FoundDelta);
          AssertTrue('Fallback response observed', FoundFallback);
          AssertTrue('Result id captured', R1 <> '');
          AssertTrue('Full data captured', (D1 <> nil) and (D1.Count > 0));
          AssertTrue('Snapshot has text', Snap.GetFileText(FileId, Text));
          Index := TLineIndex.Create(Text);
          Types := TStringList.Create();
          Mods := TStringList.Create();
          try
            EffectiveLegend(nil, Types, Mods);
            Toks := CollectSemanticTokens(Snap, FileId, 0, -1);
            try
              Expect := EncodeTokenData(Toks, Index, peUtf8, Types, Mods);
              try
                AssertDataEquals('Transcript full equals a direct query', Expect, D1);
              finally
                Expect.Free();
              end;
            finally
              Toks.Free();
            end;
          finally
            Mods.Free();
            Types.Free();
            Index.Free();
          end;
          D1.Free();
        finally
          Frames.Free();
        end;
      finally
        OutStream.Free();
        InStream.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

procedure TTestLspTokens.TestTranscriptReducedClient;
var
  Frontend: TTokenScriptFrontend;
  Host: TAnalysisHost;
  FileId: TFileId;
  Snap: TAnalysisSnapshot;
  InputData: string;
  InStream: TMemoryInputStream;
  OutStream: TMemoryOutputStream;
  Server: TLspServer;
  Handler: TTokensHandler;
  HandlerIntf: ILspRequestHandler;
  Frames: TStringList;
  Msg: TJsonRpcMessage;
  ErrCode: Int32;
  ErrMsg: string;
  ExitCode: Int32;
  I, J: Int;
  D, Expect, FullExpect: TJSONArray;
  Toks: TList<TTokenEntry>;
  Index: TLineIndex;
  Types, Mods, FullTypes, FullMods: TStringList;
  Caps: TClientCapabilities;
  Text: string;
  LegNode: TJSONData;
  TypeArr: TJSONArray;
  HasComment, HasKeyword: Boolean;
  FoundInit, FoundFull: Boolean;
begin
  Frontend := OpenHost(Host, FileId);
  try
    Snap := Host.CreateSnapshot();
    try
      InputData :=
        FrameMsg('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{' +
        '"textDocument":{"semanticTokens":{"tokenTypes":["namespace","function","method","variable","keyword"],' +
        '"tokenModifiers":["declaration"]}}}}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"initialized","params":{}}') +
        FrameMsg('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"' + TOK_URI + '","languageId":"blaise","version":1,"text":"' + JsonEscape(TOK_TEXT) + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":2,"method":"textDocument/semanticTokens/full","params":{"textDocument":{"uri":"' + TOK_URI + '"}}}') +
        FrameMsg('{"jsonrpc":"2.0","id":3,"method":"shutdown","params":null}') +
        FrameMsg('{"jsonrpc":"2.0","method":"exit","params":null}');

      InStream := TMemoryInputStream.Create(InputData);
      OutStream := TMemoryOutputStream.Create();
      try
        Server := TLspServer.Create(InStream, OutStream, nil);
        try
          Handler := TTokensHandler.Create(Server);
          HandlerIntf := Handler;
          Server.Handler := HandlerIntf;
          Handler.Snapshot := Snap;
          ExitCode := Server.Run();
          AssertEquals('Clean exit after shutdown', Int64(0), Int64(ExitCode));
        finally
          Server.Free();
        end;
        Frames := ReadAllFrames(OutStream.ToString());
        try
          FoundInit := False;
          FoundFull := False;
          D := nil;
          for I := 0 to Frames.Count - 1 do
          begin
            if not ParseJsonRpcMessage(Frames[I], Msg, ErrCode, ErrMsg) then
              Continue;
            try
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(1)) then
              begin
                AssertTrue('Init carries a result', Msg.Result <> nil);
                LegNode := Msg.Result.FindPath('capabilities');
                if LegNode <> nil then
                  LegNode := LegNode.FindPath('semanticTokensProvider');
                if LegNode <> nil then
                  LegNode := LegNode.FindPath('legend');
                AssertTrue('Init carries a legend', LegNode <> nil);
                HasComment := False;
                HasKeyword := False;
                if LegNode <> nil then
                begin
                  TypeArr := TJSONArray(LegNode.FindPath('tokenTypes'));
                  if (TypeArr <> nil) and (TypeArr.JSONType = jtArray) then
                  begin
                    AssertEquals('Legend intersected to five types', Int64(5), Int64(TypeArr.Count));
                    for J := 0 to TypeArr.Count - 1 do
                    begin
                      if (TypeArr.Items[J].JSONType = jtString) and (TypeArr.Items[J].AsString = 'comment') then
                        HasComment := True;
                      if (TypeArr.Items[J].JSONType = jtString) and (TypeArr.Items[J].AsString = 'keyword') then
                        HasKeyword := True;
                    end;
                  end;
                end;
                AssertTrue('Reduced legend drops comments', not HasComment);
                AssertTrue('Reduced legend keeps keywords', HasKeyword);
                Msg.Result.Free();
                Msg.Result := nil;
                FoundInit := True;
              end;
              if (Msg.Kind = jrkResponse) and JsonRpcIdEquals(Msg.Id, MakeIntId(2)) then
              begin
                AssertTrue('Full response carries a result', Msg.Result <> nil);
                D := CopyData(DataArrayOf(Msg.Result));
                AssertTrue('Reduced data nonempty', D.Count > 0);
                Msg.Result.Free();
                Msg.Result := nil;
                FoundFull := True;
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
          AssertTrue('Init response observed', FoundInit);
          AssertTrue('Full response observed', FoundFull);
          AssertTrue('Reduced data captured', (D <> nil) and (D.Count > 0));
          AssertTrue('Snapshot has text', Snap.GetFileText(FileId, Text));
          Index := TLineIndex.Create(Text);
          Types := TStringList.Create();
          Mods := TStringList.Create();
          FullTypes := TStringList.Create();
          FullMods := TStringList.Create();
          Caps := TClientCapabilities.Create();
          try
            { Mirror the reduced client exactly so the effective legend
              keeps server order, as the handler computes it. }
            Caps.SemanticTokenTypes.Add('namespace');
            Caps.SemanticTokenTypes.Add('function');
            Caps.SemanticTokenTypes.Add('method');
            Caps.SemanticTokenTypes.Add('variable');
            Caps.SemanticTokenTypes.Add('keyword');
            Caps.SemanticTokenModifiers.Add('declaration');
            EffectiveLegend(Caps, Types, Mods);
            AssertEquals('Reduced legend has five types', Int64(5), Int64(Types.Count));
            EffectiveLegend(nil, FullTypes, FullMods);
            Toks := CollectSemanticTokens(Snap, FileId, 0, -1);
            try
              Expect := EncodeTokenData(Toks, Index, peUtf16, Types, Mods);
              try
                AssertDataEquals('Transcript matches the intersected legend', Expect, D);
              finally
                Expect.Free();
              end;
              FullExpect := EncodeTokenData(Toks, Index, peUtf16, FullTypes, FullMods);
              try
                AssertTrue('Reduced data is shorter than full data', D.Count < FullExpect.Count);
              finally
                FullExpect.Free();
              end;
            finally
              Toks.Free();
            end;
          finally
            Caps.Free();
            FullMods.Free();
            FullTypes.Free();
            Mods.Free();
            Types.Free();
            Index.Free();
          end;
          D.Free();
        finally
          Frames.Free();
        end;
      finally
        OutStream.Free();
        InStream.Free();
      end;
    finally
      Snap.Free();
    end;
  finally
    Host.Free();
    Frontend.Free();
  end;
end;

initialization
  RegisterTest(TTestLspTokens);

end.