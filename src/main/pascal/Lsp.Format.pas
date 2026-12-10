{
  blaise-lsp - Trivia-preserving Blaise source code formatter (card F13).

  Reindents code lines from the token stream, keeps the document line
  ending, trims trailing whitespace and honours the final-newline options.
  Only leading indentation moves: intra-line spacing and the spelling of
  every token are copied verbatim. Multi-line text blocks, comments and
  directives spanning lines, caller-supplied inactive ranges, and inline
  assembler bodies are copied byte-for-byte and never shift indentation.
}
unit Lsp.Format;

interface

uses
  SysUtils, Classes, Generics.Collections, StrUtils, Lsp.Types, Lsp.Text, uPasTokeniser;

type
  TFormatOptions = record
    TabSize: Int;
    InsertSpaces: Boolean;
    TrimTrailingWhitespace: Boolean;
    InsertFinalNewline: Boolean;
    TrimFinalNewlines: Boolean;
  end;

function DefaultFormatOptions: TFormatOptions;

{ True when AAfter carries exactly the significant tokens of ABefore in
  order with identical spelling. Whitespace and line endings may differ. }
function VerifyFormatPreserved(const ABefore, AAfter: string): Boolean;

function FormatDocument(const ASource: string; const AOpts: TFormatOptions): string;
function FormatDocumentProtected(const ASource: string; const AOpts: TFormatOptions;
  AProtected: TList<TByteSpan>): string;

function FormatDocumentEdits(AFileId: TFileId; const ASource: string;
  const AOpts: TFormatOptions): TList<TByteTextEdit>;
function FormatDocumentEditsProtected(AFileId: TFileId; const ASource: string;
  const AOpts: TFormatOptions; AProtected: TList<TByteSpan>): TList<TByteTextEdit>;
function FormatRangeEdits(AFileId: TFileId; const ASource: string;
  const ARange: TByteSpan; const AOpts: TFormatOptions): TList<TByteTextEdit>;
function FormatRangeEditsProtected(AFileId: TFileId; const ASource: string;
  const ARange: TByteSpan; const AOpts: TFormatOptions;
  AProtected: TList<TByteSpan>): TList<TByteTextEdit>;
function FormatOnTypeEdits(AFileId: TFileId; const ASource: string; AOffset: Int;
  const ATriggerChar: string; const AOpts: TFormatOptions): TList<TByteTextEdit>;
function FormatOnTypeEditsProtected(AFileId: TFileId; const ASource: string; AOffset: Int;
  const ATriggerChar: string; const AOpts: TFormatOptions;
  AProtected: TList<TByteSpan>): TList<TByteTextEdit>;

implementation

type
  TFormatTok = record
    Kind: TFpgPasTokenKind;
    Start: Int; { 0-based half-open byte offsets }
    TokEnd: Int;
    Text: string;
    Upper: string;
  end;

  TFormatWork = class
  private
    FSource: string;
    FOpts: TFormatOptions;
    FIndex: TLineIndex;
    FEnding: string;
    FToks: array of TFormatTok;
    FTokCount: Int;
    FLineCount: Int;
    FFirst: array of Int; { first significant token index per line, or -1 }
    FLocked: array of Boolean; { byte-verbatim lines }
    FKeepIndent: array of Boolean; { directive-first lines keep their indent }
    FIndent: array of string; { computed indent per line }
    FSpans: array of TByteSpan; { verbatim byte spans }
    FSpanCount: Int;
    procedure AddSpan(AStart, AEnd: Int);
    procedure Collect;
    function LineOf(AOffset: Int): Int;
    procedure LockSpanLines(AStart, AEnd: Int; AOnlyMulti: Boolean);
    procedure MarkProtected(AProtected: TList<TByteSpan>);
    procedure MarkAsm;
    function IndentStr(ALevel: Int): string;
    function ClassOpensBlock(const ASig: array of Int; ANext: Int): Boolean;
    function IsDisplayDedent(const ASig: array of Int): Boolean;
    procedure Analyse;
    function LineIsStrippableBlank(AIndex: Int): Boolean;
    function Render(ATouchTail: Boolean): string;
    function MinimalEdit(AFileId: TFileId; const AFormatted: string): TList<TByteTextEdit>;
    function WindowEdit(AFileId: TFileId; const AFormatted: string;
      AFirstLine, AEndLine: Int): TList<TByteTextEdit>;
  public
    constructor Create(const ASource: string; const AOpts: TFormatOptions;
      AProtected: TList<TByteSpan>);
    destructor Destroy; override;
  end;

function DefaultFormatOptions: TFormatOptions;
begin
  Result.TabSize := 2;
  Result.InsertSpaces := True;
  Result.TrimTrailingWhitespace := True;
  Result.InsertFinalNewline := True;
  Result.TrimFinalNewlines := True;
end;

function IsSpaceByte(B: Int): Boolean;
begin
  Result := (B = 32) or (B = 9);
end;

function TrimRightSpaces(const S: string): string;
var
  E: Int;
begin
  E := Length(S);
  while (E > 0) and IsSpaceByte(OrdAt(S, E - 1)) do
    Dec(E);
  Result := Copy(S, 0, E);
end;

function IsBlankContent(const S: string): Boolean;
var
  I: Int;
begin
  for I := 0 to Length(S) - 1 do
  begin
    if not IsSpaceByte(OrdAt(S, I)) then
      Exit(False);
  end;
  Result := True;
end;

{ Token stream comparison ignoring only whitespace and line endings. }
function VerifyFormatPreserved(const ABefore, AAfter: string): Boolean;
var
  T1, T2: TFpgPascalTokeniser;
  K1, K2: TFpgPasToken;
begin
  Result := False;
  T1 := TFpgPascalTokeniser.Create();
  T2 := TFpgPascalTokeniser.Create();
  try
    T1.SetSource(ABefore);
    T2.SetSource(AAfter);
    while True do
    begin
      repeat
        K1 := T1.NextToken();
      until (K1.Kind = fptkEOF) or
        ((K1.Kind <> fptkWhitespace) and (K1.Kind <> fptkLineEnding));
      repeat
        K2 := T2.NextToken();
      until (K2.Kind = fptkEOF) or
        ((K2.Kind <> fptkWhitespace) and (K2.Kind <> fptkLineEnding));
      if K1.Kind <> K2.Kind then
        Exit;
      if K1.Kind = fptkEOF then
      begin
        Result := True;
        Exit;
      end;
      if T1.TokenText() <> T2.TokenText() then
        Exit;
    end;
  finally
    T1.Free();
    T2.Free();
  end;
end;

{ TFormatWork }

constructor TFormatWork.Create(const ASource: string;
  const AOpts: TFormatOptions; AProtected: TList<TByteSpan>);
begin
  inherited Create();
  FSource := ASource;
  FOpts := AOpts;
  FIndex := TLineIndex.Create(ASource);
  FEnding := FIndex.DetectLineEnding();
  FSpanCount := 0;
  SetLength(FSpans, 0);
  Collect();
  MarkProtected(AProtected);
  MarkAsm();
  Analyse();
end;

destructor TFormatWork.Destroy;
begin
  FIndex.Free();
  inherited Destroy();
end;

procedure TFormatWork.AddSpan(AStart, AEnd: Int);
begin
  if AEnd <= AStart then
    Exit;
  SetLength(FSpans, FSpanCount + 1);
  FSpans[FSpanCount].StartOffset := AStart;
  FSpans[FSpanCount].EndOffset := AEnd;
  Inc(FSpanCount);
end;

{ Single tokenizer pass filling the token array and the per-line first
  significant token index. Tokens keep 0-based half-open byte offsets. }
procedure TFormatWork.Collect;
var
  Tokenizer: TFpgPascalTokeniser;
  Tok: TFpgPasToken;
  Entry: TFormatTok;
  LineNo, I: Int;
  Li: TLineInfo;
  LineEnds: array of Int;
begin
  FTokCount := 0;
  SetLength(FToks, 0);
  Tokenizer := TFpgPascalTokeniser.Create();
  try
    Tokenizer.SetSource(FSource);
    while True do
    begin
      Tok := Tokenizer.NextToken();
      if Tok.Kind = fptkEOF then
        Break;
      Entry.Kind := Tok.Kind;
      Entry.Start := Tok.ByteStart;
      Entry.TokEnd := Tok.ByteEnd;
      Entry.Text := Tokenizer.TokenText();
      Entry.Upper := UpperCase(Entry.Text);
      SetLength(FToks, FTokCount + 1);
      FToks[FTokCount] := Entry;
      Inc(FTokCount);
    end;
  finally
    Tokenizer.Free();
  end;

  FLineCount := FIndex.LineCount();
  SetLength(FFirst, FLineCount);
  SetLength(FLocked, FLineCount);
  SetLength(FKeepIndent, FLineCount);
  SetLength(FIndent, FLineCount);
  for I := 0 to FLineCount - 1 do
  begin
    FFirst[I] := -1;
    FLocked[I] := False;
    FKeepIndent[I] := False;
    FIndent[I] := '';
  end;

  { Line end offsets (content end plus line ending) for the token to
    line assignment below. Both sequences are ordered: linear scan. }
  SetLength(LineEnds, FLineCount);
  for I := 0 to FLineCount - 1 do
  begin
    FIndex.GetLine(I, Li);
    LineEnds[I] := Li.ContentEndOffset + Li.LineEndLen;
  end;

  LineNo := 0;
  for I := 0 to FTokCount - 1 do
  begin
    while (LineNo < FLineCount - 1) and
      (FToks[I].Start >= LineEnds[LineNo]) do
      Inc(LineNo);
    if (FToks[I].Kind <> fptkWhitespace) and
      (FToks[I].Kind <> fptkLineEnding) then
    begin
      if FFirst[LineNo] < 0 then
        FFirst[LineNo] := I;
    end;
  end;

  { Only directive-FIRST lines keep their original indent; a trailing
    directive after code leaves the line to normal indentation. }
  for I := 0 to FLineCount - 1 do
  begin
    if (FFirst[I] >= 0) and (FToks[FFirst[I]].Kind = fptkDirective) then
      FKeepIndent[I] := True;
  end;
end;

{ Line containing AOffset, clamped to the file. Offsets at a line end
  belong to that line while a later line exists at the same offset. }
function TFormatWork.LineOf(AOffset: Int): Int;
var
  I: Int;
  Li: TLineInfo;
begin
  Result := FLineCount - 1;
  if Result < 0 then
    Exit(0);
  for I := 0 to FLineCount - 1 do
  begin
    FIndex.GetLine(I, Li);
    if AOffset < Li.ContentEndOffset + Li.LineEndLen then
      Exit(I);
  end;
end;

{ Locks every line touched by [AStart, AEnd). With AOnlyMulti a span
  contained in a single line stays formattable (single-line strings,
  text blocks and directives reindent safely); caller spans always lock. }
procedure TFormatWork.LockSpanLines(AStart, AEnd: Int; AOnlyMulti: Boolean);
var
  I, FirstLine, LastLine: Int;
  Li: TLineInfo;
  LineStart, LineEnd: Int;
begin
  if AEnd <= AStart then
    Exit;
  AddSpan(AStart, AEnd);
  FirstLine := -1;
  LastLine := -1;
  for I := 0 to FLineCount - 1 do
  begin
    FIndex.GetLine(I, Li);
    LineStart := Li.StartOffset;
    LineEnd := Li.ContentEndOffset + Li.LineEndLen;
    if (LineStart < AEnd) and (AStart < LineEnd) then
    begin
      if FirstLine < 0 then
        FirstLine := I;
      LastLine := I;
    end;
  end;
  if FirstLine < 0 then
    Exit;
  if AOnlyMulti and (FirstLine = LastLine) then
    Exit;
  for I := FirstLine to LastLine do
    FLocked[I] := True;
end;

procedure TFormatWork.MarkProtected(AProtected: TList<TByteSpan>);
var
  I: Int;
begin
  { Caller spans (inactive source from the snapshot trivia) lock every
    touched line: inactive keywords must never shift indentation. }
  if AProtected <> nil then
  begin
    for I := 0 to AProtected.Count - 1 do
      LockSpanLines(AProtected[I].StartOffset, AProtected[I].EndOffset, False);
  end;
  { Multi-line trivia tokens lock the lines they touch so text block
    values, comment art and multi-line directives survive byte-for-byte.
    Single-line trivia stays formattable. }
  for I := 0 to FTokCount - 1 do
  begin
    if (FToks[I].Kind = fptkTextBlock) or (FToks[I].Kind = fptkComment) or
      (FToks[I].Kind = fptkDirective) then
      LockSpanLines(FToks[I].Start, FToks[I].TokEnd, True);
  end;
end;

{ Inline assembler bodies are verbatim: every line strictly between the
  ASM line and its closing END line is locked. The ASM and END lines
  themselves still take part in indentation. An ASM on an already locked
  (for example inactive) line is ignored so it cannot lock live lines. }
procedure TFormatWork.MarkAsm;
var
  I, AsmLine, EndLine, EndTok, J: Int;
begin
  I := 0;
  while I < FTokCount do
  begin
    if (FToks[I].Kind = fptkKeyword) and (FToks[I].Upper = 'ASM') and
      not FLocked[LineOf(FToks[I].Start)] then
    begin
      AsmLine := LineOf(FToks[I].Start);
      EndLine := -1;
      EndTok := -1;
      J := I + 1;
      while J < FTokCount do
      begin
        if (FToks[J].Kind = fptkKeyword) and (FToks[J].Upper = 'END') and
          not FLocked[LineOf(FToks[J].Start)] then
        begin
          if LineOf(FToks[J].Start) > AsmLine then
          begin
            EndLine := LineOf(FToks[J].Start);
            EndTok := J;
          end
          else
            EndLine := AsmLine;
          Break;
        end;
        Inc(J);
      end;
      if EndLine < 0 then
        EndLine := FLineCount;
      AddSpan(FToks[I].Start, FToks[I].TokEnd);
      for J := AsmLine + 1 to EndLine - 1 do
        FLocked[J] := True;
      if EndTok > 0 then
      begin
        I := EndTok + 1;
        Continue;
      end;
      Break;
    end;
    Inc(I);
  end;
end;

function TFormatWork.IndentStr(ALevel: Int): string;
var
  I, N: Int;
  Sb: TStringBuilder;
begin
  if ALevel <= 0 then
    Exit('');
  N := FOpts.TabSize;
  if N <= 0 then
    N := 2;
  Sb := TStringBuilder.Create();
  try
    if FOpts.InsertSpaces then
    begin
      for I := 1 to ALevel * N do
        Sb.AppendByte(32);
    end
    else
    begin
      for I := 1 to ALevel do
        Sb.AppendByte(9);
    end;
    Result := Sb.ToString();
  finally
    Sb.Free();
  end;
end;

function IsSectionHeader(const AUpper: string): Boolean;
begin
  Result := (AUpper = 'TYPE') or (AUpper = 'VAR') or (AUpper = 'CONST') or
    (AUpper = 'THREADVAR') or (AUpper = 'RESOURCESTRING') or
    (AUpper = 'USES') or (AUpper = 'LABEL') or (AUpper = 'EXPORTS');
end;

function IsSectionEnder(const AUpper: string; ALevel: Int): Boolean;
begin
  if (AUpper = 'INTERFACE') or (AUpper = 'IMPLEMENTATION') or
    (AUpper = 'INITIALIZATION') or (AUpper = 'FINALIZATION') or
    (AUpper = 'BEGIN') then
    Exit(True);
  if ALevel = 0 then
  begin
    if (AUpper = 'PROCEDURE') or (AUpper = 'FUNCTION') or
      (AUpper = 'CONSTRUCTOR') or (AUpper = 'DESTRUCTOR') or
      (AUpper = 'OPERATOR') then
      Exit(True);
  end;
  Result := False;
end;

{ True when a CLASS or OBJECT keyword opens an indented block rather than
  prefixing a member (class procedure), a type operator (class of) or a
  class-side section (class var). ANext is the index into ASig. }
function TFormatWork.ClassOpensBlock(const ASig: array of Int; ANext: Int): Boolean;
var
  Nu: string;
begin
  Result := True;
  if ANext >= Length(ASig) then
    Exit;
  if FToks[ASig[ANext]].Kind <> fptkKeyword then
    Exit;
  Nu := FToks[ASig[ANext]].Upper;
  if (Nu = 'PROCEDURE') or (Nu = 'FUNCTION') or (Nu = 'CONSTRUCTOR') or
    (Nu = 'DESTRUCTOR') or (Nu = 'OPERATOR') or (Nu = 'OF') or
    (Nu = 'VAR') or (Nu = 'CONST') or (Nu = 'TYPE') or (Nu = 'PROPERTY') then
    Result := False;
end;

function TFormatWork.IsDisplayDedent(const ASig: array of Int): Boolean;
var
  Fu, Nu: string;
begin
  Result := False;
  if Length(ASig) = 0 then
    Exit;
  if (FToks[ASig[0]].Kind <> fptkKeyword) and
    (FToks[ASig[0]].Kind <> fptkIdentifier) then
    Exit;
  Fu := FToks[ASig[0]].Upper;
  if (Fu = 'END') or (Fu = 'UNTIL') or (Fu = 'ELSE') or (Fu = 'EXCEPT') or
    (Fu = 'FINALLY') then
    Exit(True);
  { Visibility specifiers arrive as identifiers and display one level
    above the members they introduce. }
  if (Fu = 'PRIVATE') or (Fu = 'PROTECTED') or (Fu = 'PUBLIC') or
    (Fu = 'PUBLISHED') then
    Exit(True);
  if (Fu = 'STRICT') and (Length(ASig) > 1) then
  begin
    Nu := FToks[ASig[1]].Upper;
    if (Nu = 'PRIVATE') or (Nu = 'PROTECTED') then
      Exit(True);
  end;
end;

{ Walks every line once, tracking block level and section depth, and
  records the display indent. Locked lines contribute no state: inactive
  keywords and assembler mnemonics must never shift live indentation. }
procedure TFormatWork.Analyse;
var
  I, J, K, T, Level, Section, Disp: Int;
  Li: TLineInfo;
  LineEnd: Int;
  Sig: array of Int;
  SigCount: Int;
  Fu: string;
begin
  Level := 0;
  Section := 0;
  for I := 0 to FLineCount - 1 do
  begin
    if FLocked[I] then
      Continue;
    FIndex.GetLine(I, Li);
    LineEnd := Li.ContentEndOffset + Li.LineEndLen;
    SigCount := 0;
    SetLength(Sig, 0);
    if FFirst[I] >= 0 then
    begin
      J := FFirst[I];
      while (J < FTokCount) and (FToks[J].Start < LineEnd) do
      begin
        if (FToks[J].Kind <> fptkWhitespace) and
          (FToks[J].Kind <> fptkLineEnding) then
        begin
          SetLength(Sig, SigCount + 1);
          Sig[SigCount] := J;
          Inc(SigCount);
        end;
        Inc(J);
      end;
    end;
    if SigCount = 0 then
    begin
      { Blank lines render unindented, but on-type completion on a fresh
        line still needs the ambient indent level. }
      FIndent[I] := IndentStr(Level + Section);
      Continue;
    end;
    if FToks[Sig[0]].Kind <> fptkKeyword then
    begin
      { Identifiers and symbols carry no block structure. Visibility
        words still display-dedent; anything else keeps the level. }
      if IsDisplayDedent(Sig) then
      begin
        Disp := Level + Section - 1;
        if Disp < 0 then
          Disp := 0;
        FIndent[I] := IndentStr(Disp);
      end
      else
        FIndent[I] := IndentStr(Level + Section);
      Continue;
    end;
    Fu := FToks[Sig[0]].Upper;
    if IsSectionHeader(Fu) then
    begin
      FIndent[I] := IndentStr(Level);
      Section := 1;
    end
    else
    begin
      if IsSectionEnder(Fu, Level) then
        Section := 0;
      if IsDisplayDedent(Sig) then
      begin
        Disp := Level + Section - 1;
        if Disp < 0 then
          Disp := 0;
        FIndent[I] := IndentStr(Disp);
      end
      else
        FIndent[I] := IndentStr(Level + Section);
    end;
    for K := 0 to SigCount - 1 do
    begin
      T := Sig[K];
      if (FToks[T].Kind = fptkDirective) or (FToks[T].Kind = fptkComment) then
        Continue;
      if FToks[T].Kind <> fptkKeyword then
        Continue;
      Fu := FToks[T].Upper;
      if (Fu = 'BEGIN') or (Fu = 'TRY') or (Fu = 'CASE') or (Fu = 'REPEAT') or
        (Fu = 'ASM') or (Fu = 'RECORD') or (Fu = 'OBJECT') or
        (Fu = 'INITIALIZATION') or (Fu = 'FINALIZATION') then
        Inc(Level)
      else if Fu = 'CLASS' then
      begin
        if ClassOpensBlock(Sig, K + 1) then
          Inc(Level);
      end
      else if Fu = 'INTERFACE' then
      begin
        { A first-token INTERFACE is the unit header; a mid-line one
          opens a COM-style interface block. }
        if K > 0 then
          Inc(Level);
      end
      else if (Fu = 'END') or (Fu = 'UNTIL') then
      begin
        if Level > 0 then
          Dec(Level);
      end;
    end;
  end;
end;

function TFormatWork.LineIsStrippableBlank(AIndex: Int): Boolean;
var
  Li: TLineInfo;
  Content: string;
begin
  Result := False;
  if FLocked[AIndex] or FKeepIndent[AIndex] then
    Exit;
  if FFirst[AIndex] >= 0 then
    Exit;
  FIndex.GetLine(AIndex, Li);
  Content := Copy(FSource, Li.StartOffset, Li.ContentEndOffset - Li.StartOffset);
  Result := IsBlankContent(Content);
end;

{ Renders every line: locked lines byte-for-byte, blank lines emptied,
  other lines reindented with trailing whitespace trimmed and endings
  normalized. With ATouchTail trailing blank lines are stripped and the
  final newline is enforced; without it the line structure is preserved
  one to one so a range slice stays aligned. }
function TFormatWork.Render(ATouchTail: Boolean): string;
var
  Sb: TStringBuilder;
  I, EmitLast: Int;
  Li: TLineInfo;
  Content, Body, Ind: string;
  LeadEnd: Int;
  RawEnding: string;
begin
  EmitLast := FLineCount - 1;
  if ATouchTail and FOpts.TrimFinalNewlines then
  begin
    while (EmitLast > 0) and LineIsStrippableBlank(EmitLast) do
      Dec(EmitLast);
  end;
  Sb := TStringBuilder.Create();
  try
    for I := 0 to EmitLast do
    begin
      FIndex.GetLine(I, Li);
      RawEnding := Copy(FSource, Li.ContentEndOffset, Li.LineEndLen);
      if FLocked[I] then
      begin
        Sb.Append(Copy(FSource, Li.StartOffset,
          Li.ContentEndOffset - Li.StartOffset));
      end
      else
      begin
        Content := Copy(FSource, Li.StartOffset,
          Li.ContentEndOffset - Li.StartOffset);
        LeadEnd := 0;
        while (LeadEnd < Length(Content)) and
          IsSpaceByte(OrdAt(Content, LeadEnd)) do
          Inc(LeadEnd);
        Body := Copy(Content, LeadEnd, Length(Content) - LeadEnd);
        if FOpts.TrimTrailingWhitespace then
          Body := TrimRightSpaces(Body);
        if (FFirst[I] < 0) or (Body = '') then
          Ind := ''
        else if FKeepIndent[I] then
          Ind := Copy(Content, 0, LeadEnd)
        else
          Ind := FIndent[I];
        Sb.Append(Ind + Body);
      end;
      if I < EmitLast then
      begin
        if FLocked[I] then
          Sb.Append(RawEnding)
        else
          Sb.Append(FEnding);
      end
      else
      begin
        if ATouchTail then
        begin
          if FOpts.InsertFinalNewline then
            Sb.Append(FEnding);
        end
        else if Li.LineEndLen > 0 then
          Sb.Append(RawEnding);
      end;
    end;
    Result := Sb.ToString();
  finally
    Sb.Free();
  end;
end;

{ Single minimal edit covering the first to the last differing line.
  Returns an empty list when nothing changed. }
function TFormatWork.MinimalEdit(AFileId: TFileId;
  const AFormatted: string): TList<TByteTextEdit>;
var
  FmtIndex: TLineIndex;
  ON, FN, F, LO, LF, I: Int;
  OLi, FLi: TLineInfo;
  OLine, FLine: string;
  Edit: TByteTextEdit;
  Sb: TStringBuilder;
begin
  Result := TList<TByteTextEdit>.Create();
  FmtIndex := TLineIndex.Create(AFormatted);
  try
    ON := FLineCount;
    FN := FmtIndex.LineCount();
    F := 0;
    while (F < ON) and (F < FN) do
    begin
      FIndex.GetLine(F, OLi);
      FmtIndex.GetLine(F, FLi);
      OLine := Copy(FSource, OLi.StartOffset,
        (OLi.ContentEndOffset + OLi.LineEndLen) - OLi.StartOffset);
      FLine := Copy(AFormatted, FLi.StartOffset,
        (FLi.ContentEndOffset + FLi.LineEndLen) - FLi.StartOffset);
      if OLine <> FLine then
        Break;
      Inc(F);
    end;
    LO := ON - 1;
    LF := FN - 1;
    while (LO >= F) and (LF >= F) do
    begin
      FIndex.GetLine(LO, OLi);
      FmtIndex.GetLine(LF, FLi);
      OLine := Copy(FSource, OLi.StartOffset,
        (OLi.ContentEndOffset + OLi.LineEndLen) - OLi.StartOffset);
      FLine := Copy(AFormatted, FLi.StartOffset,
        (FLi.ContentEndOffset + FLi.LineEndLen) - FLi.StartOffset);
      if OLine <> FLine then
        Break;
      Dec(LO);
      Dec(LF);
    end;
    if (F > LO) and (F > LF) then
      Exit;
    Edit.FileId := AFileId;
    if F < ON then
    begin
      FIndex.GetLine(F, OLi);
      Edit.Span.StartOffset := OLi.StartOffset;
    end
    else
      Edit.Span.StartOffset := Length(FSource);
    if LO >= F then
    begin
      FIndex.GetLine(LO, OLi);
      Edit.Span.EndOffset := OLi.ContentEndOffset + OLi.LineEndLen;
    end
    else
      Edit.Span.EndOffset := Edit.Span.StartOffset;
    Sb := TStringBuilder.Create();
    try
      for I := F to LF do
      begin
        FmtIndex.GetLine(I, FLi);
        Sb.Append(Copy(AFormatted, FLi.StartOffset,
          (FLi.ContentEndOffset + FLi.LineEndLen) - FLi.StartOffset));
      end;
      Edit.NewText := Sb.ToString();
    finally
      Sb.Free();
    end;
    Result.Add(Edit);
  finally
    FmtIndex.Free();
  end;
end;

{ Minimal edit clipped to the formatted line window [AFirstLine, AEndLine).
  Counts are one to one here because range rendering never touches the
  tail, so window slices diff directly. }
function TFormatWork.WindowEdit(AFileId: TFileId; const AFormatted: string;
  AFirstLine, AEndLine: Int): TList<TByteTextEdit>;
var
  FmtIndex: TLineIndex;
  ON, FN, F, LO, LF, I: Int;
  OLi, FLi: TLineInfo;
  OLine, FLine: string;
  Edit: TByteTextEdit;
  Sb: TStringBuilder;
begin
  Result := TList<TByteTextEdit>.Create();
  FmtIndex := TLineIndex.Create(AFormatted);
  try
    ON := FLineCount;
    FN := FmtIndex.LineCount();
    if FN <> ON then
      Exit;
    if AFirstLine < 0 then
      AFirstLine := 0;
    if AEndLine > ON then
      AEndLine := ON;
    if AFirstLine >= AEndLine then
      Exit;
    F := AFirstLine;
    while F < AEndLine do
    begin
      FIndex.GetLine(F, OLi);
      FmtIndex.GetLine(F, FLi);
      OLine := Copy(FSource, OLi.StartOffset,
        (OLi.ContentEndOffset + OLi.LineEndLen) - OLi.StartOffset);
      FLine := Copy(AFormatted, FLi.StartOffset,
        (FLi.ContentEndOffset + FLi.LineEndLen) - FLi.StartOffset);
      if OLine <> FLine then
        Break;
      Inc(F);
    end;
    LO := AEndLine - 1;
    LF := AEndLine - 1;
    while (LO >= F) and (LF >= F) do
    begin
      FIndex.GetLine(LO, OLi);
      FmtIndex.GetLine(LF, FLi);
      OLine := Copy(FSource, OLi.StartOffset,
        (OLi.ContentEndOffset + OLi.LineEndLen) - OLi.StartOffset);
      FLine := Copy(AFormatted, FLi.StartOffset,
        (FLi.ContentEndOffset + FLi.LineEndLen) - FLi.StartOffset);
      if OLine <> FLine then
        Break;
      Dec(LO);
      Dec(LF);
    end;
    if (F > LO) and (F > LF) then
      Exit;
    Edit.FileId := AFileId;
    FIndex.GetLine(F, OLi);
    Edit.Span.StartOffset := OLi.StartOffset;
    FIndex.GetLine(LO, OLi);
    Edit.Span.EndOffset := OLi.ContentEndOffset + OLi.LineEndLen;
    Sb := TStringBuilder.Create();
    try
      for I := F to LF do
      begin
        FmtIndex.GetLine(I, FLi);
        Sb.Append(Copy(AFormatted, FLi.StartOffset,
          (FLi.ContentEndOffset + FLi.LineEndLen) - FLi.StartOffset));
      end;
      Edit.NewText := Sb.ToString();
    finally
      Sb.Free();
    end;
    Result.Add(Edit);
  finally
    FmtIndex.Free();
  end;
end;

function SpanStrictlyInside(const ASpan: TByteSpan; AOffset: Int): Boolean;
begin
  Result := (AOffset > ASpan.StartOffset) and (AOffset < ASpan.EndOffset);
end;

function FormatDocument(const ASource: string;
  const AOpts: TFormatOptions): string;
begin
  Result := FormatDocumentProtected(ASource, AOpts, nil);
end;

function FormatDocumentProtected(const ASource: string;
  const AOpts: TFormatOptions; AProtected: TList<TByteSpan>): string;
var
  W: TFormatWork;
begin
  W := TFormatWork.Create(ASource, AOpts, AProtected);
  try
    Result := W.Render(True);
  finally
    W.Free();
  end;
end;

function FormatDocumentEdits(AFileId: TFileId; const ASource: string;
  const AOpts: TFormatOptions): TList<TByteTextEdit>;
begin
  Result := FormatDocumentEditsProtected(AFileId, ASource, AOpts, nil);
end;

function FormatDocumentEditsProtected(AFileId: TFileId; const ASource: string;
  const AOpts: TFormatOptions; AProtected: TList<TByteSpan>): TList<TByteTextEdit>;
var
  W: TFormatWork;
  Formatted: string;
begin
  W := TFormatWork.Create(ASource, AOpts, AProtected);
  try
    Formatted := W.Render(True);
    if Formatted = ASource then
    begin
      Result := TList<TByteTextEdit>.Create();
      Exit;
    end;
    Result := W.MinimalEdit(AFileId, Formatted);
  finally
    W.Free();
  end;
end;

function FormatRangeEdits(AFileId: TFileId; const ASource: string;
  const ARange: TByteSpan; const AOpts: TFormatOptions): TList<TByteTextEdit>;
begin
  Result := FormatRangeEditsProtected(AFileId, ASource, ARange, AOpts, nil);
end;

function FormatRangeEditsProtected(AFileId: TFileId; const ASource: string;
  const ARange: TByteSpan; const AOpts: TFormatOptions;
  AProtected: TList<TByteSpan>): TList<TByteTextEdit>;
var
  W: TFormatWork;
  Formatted: string;
  Start, Stop, W0, W1, I: Int;
begin
  Result := TList<TByteTextEdit>.Create();
  if Length(ASource) = 0 then
    Exit;
  Start := ARange.StartOffset;
  Stop := ARange.EndOffset;
  if Start < 0 then
    Start := 0;
  if Stop > Length(ASource) then
    Stop := Length(ASource);
  if Stop <= Start then
    Exit;
  W := TFormatWork.Create(ASource, AOpts, AProtected);
  try
    { Narrow edits never start or end inside protected bytes. }
    for I := 0 to W.FSpanCount - 1 do
    begin
      if SpanStrictlyInside(W.FSpans[I], Start) or
        SpanStrictlyInside(W.FSpans[I], Stop) then
        Exit;
    end;
    W0 := W.LineOf(Start);
    if Stop > Start then
      W1 := W.LineOf(Stop - 1) + 1
    else
      W1 := W0 + 1;
    if W1 > W.FLineCount then
      W1 := W.FLineCount;
    if W0 >= W1 then
      Exit;
    Formatted := W.Render(False);
    Result.Free();
    Result := W.WindowEdit(AFileId, Formatted, W0, W1);
  finally
    W.Free();
  end;
end;

function FormatOnTypeEdits(AFileId: TFileId; const ASource: string; AOffset: Int;
  const ATriggerChar: string; const AOpts: TFormatOptions): TList<TByteTextEdit>;
begin
  Result := FormatOnTypeEditsProtected(AFileId, ASource, AOffset,
    ATriggerChar, AOpts, nil);
end;

function FormatOnTypeEditsProtected(AFileId: TFileId; const ASource: string;
  AOffset: Int; const ATriggerChar: string; const AOpts: TFormatOptions;
  AProtected: TList<TByteSpan>): TList<TByteTextEdit>;
var
  W: TFormatWork;
  Trig: Int;
  Target, LeadEnd: Int;
  Li: TLineInfo;
  Current: string;
  Edit: TByteTextEdit;
begin
  Result := TList<TByteTextEdit>.Create();
  if Length(ATriggerChar) <> 1 then
    Exit;
  Trig := OrdAt(ATriggerChar, 0);
  if (Trig <> 59) and (Trig <> 10) then
    Exit;
  if (AOffset < 1) or (AOffset > Length(ASource)) then
    Exit;
  if OrdAt(ASource, AOffset - 1) <> Trig then
    Exit;
  W := TFormatWork.Create(ASource, AOpts, AProtected);
  try
    Target := W.LineOf(AOffset);
    if W.FLocked[Target] or W.FKeepIndent[Target] then
      Exit;
    W.FIndex.GetLine(Target, Li);
    LeadEnd := Li.StartOffset;
    while (LeadEnd < Li.ContentEndOffset) and
      IsSpaceByte(OrdAt(ASource, LeadEnd)) do
      Inc(LeadEnd);
    Current := Copy(ASource, Li.StartOffset, LeadEnd - Li.StartOffset);
    if Current = W.FIndent[Target] then
      Exit;
    Edit.FileId := AFileId;
    Edit.Span.StartOffset := Li.StartOffset;
    Edit.Span.EndOffset := LeadEnd;
    Edit.NewText := W.FIndent[Target];
    Result.Add(Edit);
  finally
    W.Free();
  end;
end;

end.
