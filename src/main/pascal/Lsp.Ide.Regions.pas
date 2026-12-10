{
  blaise-lsp - Syntax-only folding and selection ranges (card F7).

  Builds folding ranges and selection-range growth chains from the pinned
  snapshot's syntax facts (token stream plus comment/inactive trivia) with
  no dependency on semantic facts, the resolver or compiler lifetimes. A
  keyword-driven pairing pass matches block openers with their closers:
  only matched, multi-line pairs become folds, so truncated input yields
  no degenerate or inverted ranges. Comments group into comment folds,
  multi-line inactive-source trivia folds as regions, and multi-line uses
  clauses fold as imports. Selection growth starts at the token under the
  cursor and widens through every enclosing recorded span out to the file.

  The wire adapter (TRegionsHandler) negotiates only the position
  encoding: folding ranges always carry line and character offsets (a
  line-only client ignores the characters, per LSP 3.17) and selection
  ranges nest parent-first per input position.
}
unit Lsp.Ide.Regions;

interface

uses
  SysUtils, Classes, Generics.Collections,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Text, Lsp.Server, Lsp.Facts, Lsp.Analysis;

type
  { One foldable region in snapshot coordinates. StartLine/EndLine are
    0-based; Span is the opener-start to closer-end byte range used for
    character offsets under the negotiated encoding. }
  TRegionFold = record
    StartLine: Int;
    EndLine:   Int;
    Span:      TByteSpan;
    Kind:      TFoldKind;
  end;

{ All folds for the file: matched declarations, blocks, comments and
  inactive branches. Only multi-line ranges are returned; truncated
  input contributes only its completed pairs. Caller owns the list. }
function FindFolds(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  ACancel: TCancelToken = nil): TList<TRegionFold>;

{ Innermost-first growth chain for AOffset: the token under the cursor,
  then every enclosing recorded span smallest-first, ending with the
  whole file. Empty when the snapshot, syntax facts or text are missing.
  Caller owns the list. }
function FindSelectionRanges(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; ACancel: TCancelToken = nil): TList<TByteSpan>;

type
  { Wire adapter: advertises foldingRangeProvider and
    selectionRangeProvider and answers textDocument/foldingRange and
    textDocument/selectionRange from the pinned snapshot. The snapshot is
    assigned by the owner (tests or the coordinator wiring); a missing
    snapshot answers with an empty array so a request never blocks on
    analysis. }
  TRegionsHandler = class(ILspRequestHandler)
  private
    [Weak] FServer: TLspServer;
    [Weak] FSnapshot: TAnalysisSnapshot;
    function SnapshotFileIdForUri(const AUri: string): TFileId;
  public
    constructor Create(AServer: TLspServer);
    property Snapshot: TAnalysisSnapshot read FSnapshot write FSnapshot;
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
  end;

implementation

{ ------------------------------------------------------------------ }
{ Region builder: one keyword-driven pass over the syntax tokens      }
{ ------------------------------------------------------------------ }

type
  TBlockKind = (
    bkBegin, bkTry, bkCase, bkClass, bkRecord, bkObject, bkIntfBlock,
    bkRepeat, bkIntfSect, bkImpl, bkInit
  );

  TStackEntry = record
    Kind:       TBlockKind;
    TokIdx:     Int;
    RoutineIdx: Int; { pending-routine token linked as this body, else -1 }
  end;

  { A routine header awaiting its body. HasSemi marks the header
    terminator; InBody marks a following var/const/type section, after
    which only a body block or section can settle the header. }
  TPendingHeader = record
    TokIdx:  Int;
    SemiIdx: Int;
    HasSemi: Boolean;
    InBody:  Boolean;
  end;

  { Significant-token cursor over the snapshot token stream with a block
    stack, a pending-routine stack and the collected folds and spans. }
  TRegionBuilder = class
  private
    FTokens: TList<TSyntaxToken>;
    FTrivia: TList<TSyntaxTrivia>;
    FIndex:  TLineIndex;
    FCount:  Int;
    FDepth:  Int; { paren/bracket nesting for the header-semicolon rule }
    FStack:  array of TStackEntry;
    FPending: array of TPendingHeader;
    FFolds:  TList<TRegionFold>;
    FSpans:  TList<TByteSpan>;
    function TokUpper(AIdx: Int): string;
    function TokKind(AIdx: Int): TSyntaxTokenKind;
    function IsKw(AIdx: Int; const AWord: string): Boolean;
    function IsSym(AIdx: Int; const ASym: string): Boolean;
    function NextSignificant(AIdx: Int): Int;
    function PrevSignificant(AIdx: Int): Int;
    function StackTop: Int;
    procedure PushBlock(AKind: TBlockKind; ATokIdx: Int);
    function PopBlock: TStackEntry;
    procedure LinkPendingToTop;
    procedure LinkPendingToAsm(AAsmIdx: Int);
    procedure ClearPending;
    function Cancelled(ACancel: TCancelToken): Boolean;
    procedure AddFold(AStartOff, AEndOff: Int; AKind: TFoldKind);
    procedure AddSpan(AStartOff, AEndOff: Int);
    procedure EmitPair(ATop: TStackEntry; ACloserEnd: Int);
    procedure EmitHeader(AHeaderIdx, ASemiIdx: Int);
    procedure FlushUnclosed;
    procedure ScanUses(AUsesIdx: Int);
    procedure ScanComments;
    procedure CloseEnd(AEndIdx: Int);
  public
    constructor Create(ATokens: TList<TSyntaxToken>; ATrivia: TList<TSyntaxTrivia>;
      AIndex: TLineIndex; AFolds: TList<TRegionFold>; ASpans: TList<TByteSpan>);
    procedure Execute(ACancel: TCancelToken = nil);
  end;

constructor TRegionBuilder.Create(ATokens: TList<TSyntaxToken>;
  ATrivia: TList<TSyntaxTrivia>; AIndex: TLineIndex;
  AFolds: TList<TRegionFold>; ASpans: TList<TByteSpan>);
begin
  inherited Create();
  FTokens := ATokens;
  FTrivia := ATrivia;
  FIndex := AIndex;
  if ATokens <> nil then
    FCount := ATokens.Count
  else
    FCount := 0;
  FDepth := 0;
  SetLength(FStack, 0);
  SetLength(FPending, 0);
  FFolds := AFolds;
  FSpans := ASpans;
end;

function TRegionBuilder.TokUpper(AIdx: Int): string;
begin
  if (AIdx >= 0) and (AIdx < FCount) then
    Result := UpperCase(FTokens[AIdx].Text)
  else
    Result := '';
end;

function TRegionBuilder.TokKind(AIdx: Int): TSyntaxTokenKind;
begin
  if (AIdx >= 0) and (AIdx < FCount) then
    Result := FTokens[AIdx].Kind
  else
    Result := stkEOF;
end;

function TRegionBuilder.IsKw(AIdx: Int; const AWord: string): Boolean;
var
  K: TSyntaxTokenKind;
begin
  { Reserved words never lex as plain identifiers, but 'initialization'
    and 'finalization' sit outside the lexer's keyword range and arrive
    as stkIdentifier from ConvertTokenKind, so both kinds match here. }
  K := TokKind(AIdx);
  Result := ((K = stkKeyword) or (K = stkIdentifier)) and (TokUpper(AIdx) = AWord);
end;

function TRegionBuilder.IsSym(AIdx: Int; const ASym: string): Boolean;
begin
  { Symbols arrive as operator or punctuation tokens; the text carries
    the spelling either way. }
  Result := ((TokKind(AIdx) = stkOperator) or (TokKind(AIdx) = stkPunctuation)) and
    (FTokens[AIdx].Text = ASym);
end;

function TRegionBuilder.NextSignificant(AIdx: Int): Int;
begin
  Result := AIdx + 1;
  { The syntax token stream carries no trivia, so the next token is the
    next significant one; the EOF token terminates the scan. }
  if Result >= FCount then
    Result := -1
  else if TokKind(Result) = stkEOF then
    Result := -1;
end;

function TRegionBuilder.PrevSignificant(AIdx: Int): Int;
begin
  Result := AIdx - 1;
  if Result < 0 then
    Result := -1;
end;

function TRegionBuilder.StackTop: Int;
begin
  Result := Length(FStack) - 1;
end;

function TRegionBuilder.Cancelled(ACancel: TCancelToken): Boolean;
begin
  Result := (ACancel <> nil) and ACancel.IsCancelled();
end;

procedure TRegionBuilder.PushBlock(AKind: TBlockKind; ATokIdx: Int);
var
  Entry: TStackEntry;
begin
  Entry.Kind := AKind;
  Entry.TokIdx := ATokIdx;
  Entry.RoutineIdx := -1;
  SetLength(FStack, Length(FStack) + 1);
  FStack[Length(FStack) - 1] := Entry;
  LinkPendingToTop();
end;

function TRegionBuilder.PopBlock: TStackEntry;
begin
  Result := FStack[Length(FStack) - 1];
  SetLength(FStack, Length(FStack) - 1);
end;

{ Links the innermost pending routine header to a freshly pushed body
  block: the body belongs to that header, so closing the block also
  closes the routine span. }
procedure TRegionBuilder.LinkPendingToTop;
var
  Top: Int;
begin
  Top := StackTop();
  if (Top < 0) or (Length(FPending) = 0) then
    Exit;
  FStack[Top].RoutineIdx := FPending[Length(FPending) - 1].TokIdx;
  SetLength(FPending, Length(FPending) - 1);
end;

{ An asm body arrives as one token: it links the pending header exactly
  like a pushed block, since asm only ever forms a routine body. }
procedure TRegionBuilder.LinkPendingToAsm(AAsmIdx: Int);
var
  HeaderIdx: Int;
begin
  if Length(FPending) = 0 then
    Exit;
  HeaderIdx := FPending[Length(FPending) - 1].TokIdx;
  SetLength(FPending, Length(FPending) - 1);
  AddSpan(FTokens[HeaderIdx].Span.StartOffset, FTokens[AAsmIdx].Span.EndOffset);
  AddFold(FTokens[HeaderIdx].Span.StartOffset, FTokens[AAsmIdx].Span.EndOffset, fkRegion);
end;

procedure TRegionBuilder.ClearPending;
begin
  SetLength(FPending, 0);
end;

{ Records a fold when it covers at least two 0-based lines. Line numbers
  come from byte offsets through the line index, so CRLF and Unicode
  text folds exactly like plain LF text. }
procedure TRegionBuilder.AddFold(AStartOff, AEndOff: Int; AKind: TFoldKind);
var
  Fold: TRegionFold;
  StartLine, EndLine: Int;
begin
  if (FFolds = nil) or (FIndex = nil) or (AEndOff <= AStartOff) then
    Exit;
  StartLine := FIndex.OffsetToPosition(AStartOff, peUtf8).Line;
  EndLine := FIndex.OffsetToPosition(AEndOff - 1, peUtf8).Line;
  if (EndLine <= StartLine) or (StartLine < 0) then
    Exit;
  if EndLine >= FIndex.LineCount() then
    Exit;
  Fold.StartLine := StartLine;
  Fold.EndLine := EndLine;
  Fold.Span := MakeByteSpan(AStartOff, AEndOff);
  Fold.Kind := AKind;
  FFolds.Add(Fold);
end;

procedure TRegionBuilder.AddSpan(AStartOff, AEndOff: Int);
begin
  if (FSpans = nil) or (AEndOff <= AStartOff) then
    Exit;
  FSpans.Add(MakeByteSpan(AStartOff, AEndOff));
end;

{ Closes one matched pair: the block span always feeds selection growth,
  the routine span re-opens when the block was a routine body, and folds
  are kept only when multi-line. }
procedure TRegionBuilder.EmitPair(ATop: TStackEntry; ACloserEnd: Int);
var
  OpenStart: Int;
begin
  OpenStart := FTokens[ATop.TokIdx].Span.StartOffset;
  AddSpan(OpenStart, ACloserEnd);
  AddFold(OpenStart, ACloserEnd, fkRegion);
  if ATop.RoutineIdx >= 0 then
  begin
    OpenStart := FTokens[ATop.RoutineIdx].Span.StartOffset;
    AddSpan(OpenStart, ACloserEnd);
    AddFold(OpenStart, ACloserEnd, fkRegion);
  end;
end;

{ A header terminated without a body still grows selections: the name
  widens to its declaration header. }
procedure TRegionBuilder.EmitHeader(AHeaderIdx, ASemiIdx: Int);
begin
  AddSpan(FTokens[AHeaderIdx].Span.StartOffset, FTokens[ASemiIdx].Span.EndOffset);
end;

{ Truncated input: unclosed blocks and headers contribute selection
  spans but never folds. }
procedure TRegionBuilder.FlushUnclosed;
var
  I, LastEnd: Int;
begin
  if FCount <= 0 then
    Exit;
  LastEnd := FTokens[FCount - 1].Span.EndOffset;
  if TokKind(FCount - 1) = stkEOF then
  begin
    if FCount >= 2 then
      LastEnd := FTokens[FCount - 2].Span.EndOffset
    else
      Exit;
  end;
  for I := 0 to Length(FStack) - 1 do
  begin
    AddSpan(FTokens[FStack[I].TokIdx].Span.StartOffset, LastEnd);
    if FStack[I].RoutineIdx >= 0 then
      AddSpan(FTokens[FStack[I].RoutineIdx].Span.StartOffset, LastEnd);
  end;
  for I := 0 to Length(FPending) - 1 do
    AddSpan(FTokens[FPending[I].TokIdx].Span.StartOffset, LastEnd);
end;

{ Scans a uses clause to its depth-0 terminator for the imports fold and
  the selection span. Strings are single tokens and comments are trivia,
  so a bare ';' scan cannot stop early; section keywords bound a
  truncated clause. }
procedure TRegionBuilder.ScanUses(AUsesIdx: Int);
var
  J: Int;
  Depth: Int;
  Terminator: Int;
  Stop: Boolean;
begin
  Terminator := -1;
  Depth := 0;
  J := AUsesIdx + 1;
  while (J >= 0) and (J < FCount) do
  begin
    if TokKind(J) = stkEOF then
      Break;
    if IsSym(J, '(') or IsSym(J, '[') then
      Inc(Depth)
    else if (IsSym(J, ')') or IsSym(J, ']')) and (Depth > 0) then
      Dec(Depth)
    else if Depth = 0 then
    begin
      { IsKw covers the identifier-classed section words too. }
      Stop := IsKw(J, 'INTERFACE') or IsKw(J, 'IMPLEMENTATION') or
        IsKw(J, 'INITIALIZATION') or IsKw(J, 'FINALIZATION') or
        IsKw(J, 'PROCEDURE') or IsKw(J, 'FUNCTION') or
        IsKw(J, 'CONSTRUCTOR') or IsKw(J, 'DESTRUCTOR') or
        IsKw(J, 'OPERATOR') or IsKw(J, 'BEGIN') or IsKw(J, 'END') or
        IsKw(J, 'TYPE') or IsKw(J, 'CONST') or IsKw(J, 'VAR') or
        IsKw(J, 'THREADVAR') or IsKw(J, 'LABEL');
      if Stop then
        Break;
    end;
    if (Depth = 0) and IsSym(J, ';') then
    begin
      Terminator := J;
      Break;
    end;
    J := J + 1;
  end;
  if Terminator >= 0 then
  begin
    AddSpan(FTokens[AUsesIdx].Span.StartOffset, FTokens[Terminator].Span.EndOffset);
    AddFold(FTokens[AUsesIdx].Span.StartOffset, FTokens[Terminator].Span.EndOffset, fkImports);
  end
  else if (J > AUsesIdx + 1) then
  begin
    { Truncated clause: still a selection span, never a fold. }
    AddSpan(FTokens[AUsesIdx].Span.StartOffset, FTokens[J - 1].Span.EndOffset);
  end;
end;

{ Groups comment trivia into comment folds: a lone multi-line comment
  folds on its own, and single-line comments on consecutive lines fold
  as one run. Inactive-source trivia folds as regions. }
procedure TRegionBuilder.ScanComments;
var
  I: Int;
  GroupStart, GroupEnd: Int;
  GroupStartLine, GroupEndLine: Int;
  StartLine, EndLine: Int;

  procedure FlushGroup;
  begin
    if GroupStart < 0 then
      Exit;
    if GroupEndLine > GroupStartLine then
    begin
      AddSpan(GroupStart, GroupEnd);
      AddFold(GroupStart, GroupEnd, fkComment);
    end;
    GroupStart := -1;
  end;

begin
  if (FTrivia = nil) or (FIndex = nil) then
    Exit;
  GroupStart := -1;
  GroupEnd := 0;
  GroupStartLine := 0;
  GroupEndLine := 0;
  for I := 0 to FTrivia.Count - 1 do
  begin
    if FTrivia[I].Kind = strkInactiveSource then
    begin
      FlushGroup();
      StartLine := FIndex.OffsetToPosition(FTrivia[I].Span.StartOffset, peUtf8).Line;
      if FTrivia[I].Span.EndOffset > FTrivia[I].Span.StartOffset then
        EndLine := FIndex.OffsetToPosition(FTrivia[I].Span.EndOffset - 1, peUtf8).Line
      else
        EndLine := StartLine;
      AddSpan(FTrivia[I].Span.StartOffset, FTrivia[I].Span.EndOffset);
      if EndLine > StartLine then
        AddFold(FTrivia[I].Span.StartOffset, FTrivia[I].Span.EndOffset, fkRegion);
    end
    else if FTrivia[I].Kind = strkComment then
    begin
      StartLine := FIndex.OffsetToPosition(FTrivia[I].Span.StartOffset, peUtf8).Line;
      if FTrivia[I].Span.EndOffset > FTrivia[I].Span.StartOffset then
        EndLine := FIndex.OffsetToPosition(FTrivia[I].Span.EndOffset - 1, peUtf8).Line
      else
        EndLine := StartLine;
      if (GroupStart >= 0) and (StartLine <= GroupEndLine + 1) then
      begin
        GroupEnd := FTrivia[I].Span.EndOffset;
        GroupEndLine := EndLine;
      end
      else
      begin
        FlushGroup();
        GroupStart := FTrivia[I].Span.StartOffset;
        GroupEnd := FTrivia[I].Span.EndOffset;
        GroupStartLine := StartLine;
        GroupEndLine := EndLine;
      end;
    end;
  end;
  FlushGroup();
end;

{ Closes whatever 'end' terminates: the innermost block opener, a second
  composite for variant-record cases, or the trailing unit section on
  the final 'end.'. Anything else is ignored so broken input stays safe. }
procedure TRegionBuilder.CloseEnd(AEndIdx: Int);
var
  Top, Next, AfterDot: Int;
  Entry: TStackEntry;
  CloserEnd: Int;
  IsFinal: Boolean;
begin
  Top := StackTop();
  if Top < 0 then
    Exit;
  Next := NextSignificant(AEndIdx);
  IsFinal := (Next >= 0) and IsSym(Next, '.') and (NextSignificant(Next) < 0);
  if (FStack[Top].Kind = bkBegin) or (FStack[Top].Kind = bkTry) or
    (FStack[Top].Kind = bkCase) or (FStack[Top].Kind = bkClass) or
    (FStack[Top].Kind = bkRecord) or (FStack[Top].Kind = bkObject) or
    (FStack[Top].Kind = bkIntfBlock) then
  begin
    Entry := PopBlock();
    CloserEnd := FTokens[AEndIdx].Span.EndOffset;
    EmitPair(Entry, CloserEnd);
    { A variant-record case is the last member: its 'end' also closes
      the composite it sits in directly. }
    if Entry.Kind = bkCase then
    begin
      Top := StackTop();
      if (Top >= 0) and ((FStack[Top].Kind = bkRecord) or
        (FStack[Top].Kind = bkObject) or (FStack[Top].Kind = bkClass)) then
      begin
        Entry := PopBlock();
        EmitPair(Entry, CloserEnd);
      end;
    end;
  end
  else if IsFinal and ((FStack[Top].Kind = bkIntfSect) or
    (FStack[Top].Kind = bkImpl) or (FStack[Top].Kind = bkInit)) then
  begin
    { The trailing section runs to the end of the buffer. }
    Entry := PopBlock();
    if FIndex <> nil then
      CloserEnd := Length(FIndex.Text)
    else
      CloserEnd := FTokens[AEndIdx].Span.EndOffset;
    AfterDot := Next;
    if (AfterDot >= 0) and (FTokens[AfterDot].Span.EndOffset > CloserEnd) then
      CloserEnd := FTokens[AfterDot].Span.EndOffset;
    EmitPair(Entry, CloserEnd);
  end;
end;

procedure TRegionBuilder.Execute(ACancel: TCancelToken = nil);
var
  I, Top, Next, Prev: Int;
  Word: string;
  Entry: TStackEntry;
  IsClassRef, IsModifier: Boolean;
begin
  ScanComments();
  I := 0;
  while (I >= 0) and (I < FCount) do
  begin
    if Cancelled(ACancel) then
      Exit;
    if TokKind(I) = stkEOF then
      Break;
    if TokKind(I) = stkAsmBlock then
    begin
      AddSpan(FTokens[I].Span.StartOffset, FTokens[I].Span.EndOffset);
      AddFold(FTokens[I].Span.StartOffset, FTokens[I].Span.EndOffset, fkRegion);
      LinkPendingToAsm(I);
    end
    else if (TokKind(I) = stkKeyword) or (TokKind(I) = stkIdentifier) then
    begin
      { Identifiers reach this dispatch only for words the lexer classes
        outside its keyword range (initialization/finalization); every
        other reserved word arrives as stkKeyword. }
      Word := TokUpper(I);
      if Word = 'USES' then
        ScanUses(I)
      else if (Word = 'PROCEDURE') or (Word = 'FUNCTION') or
        (Word = 'CONSTRUCTOR') or (Word = 'DESTRUCTOR') or (Word = 'OPERATOR') then
      begin
        SetLength(FPending, Length(FPending) + 1);
        FPending[Length(FPending) - 1].TokIdx := I;
        FPending[Length(FPending) - 1].SemiIdx := -1;
        FPending[Length(FPending) - 1].HasSemi := False;
        FPending[Length(FPending) - 1].InBody := False;
      end
      else if (Word = 'VAR') or (Word = 'CONST') or (Word = 'TYPE') or
        (Word = 'THREADVAR') or (Word = 'LABEL') then
      begin
        { A declaration section after the header commits the innermost
          header to its body: later semicolons belong to declarations. }
        if Length(FPending) > 0 then
          FPending[Length(FPending) - 1].InBody := True;
      end
      else if Word = 'BEGIN' then
        PushBlock(bkBegin, I)
      else if Word = 'TRY' then
        PushBlock(bkTry, I)
      else if (Word = 'CASE') or (Word = 'RECORD') or (Word = 'OBJECT') or
        (Word = 'REPEAT') then
      begin
        if Word = 'CASE' then
          PushBlock(bkCase, I)
        else if Word = 'RECORD' then
          PushBlock(bkRecord, I)
        else if Word = 'OBJECT' then
          PushBlock(bkObject, I)
        else
          PushBlock(bkRepeat, I);
      end
      else if Word = 'CLASS' then
      begin
        { A composite 'class' follows '='; the 'class' in 'class of T'
          and in member modifiers ('class procedure', ...) opens none. }
        Next := NextSignificant(I);
        Prev := PrevSignificant(I);
        IsClassRef := (Next >= 0) and (TokUpper(Next) = 'OF');
        IsModifier := (Next >= 0) and ((TokUpper(Next) = 'PROCEDURE') or
          (TokUpper(Next) = 'FUNCTION') or (TokUpper(Next) = 'CONSTRUCTOR') or
          (TokUpper(Next) = 'DESTRUCTOR') or (TokUpper(Next) = 'OPERATOR') or
          (TokUpper(Next) = 'PROPERTY') or (TokUpper(Next) = 'VAR') or
          (TokUpper(Next) = 'CONST') or (TokUpper(Next) = 'TYPE')) and
          ((Prev < 0) or (FTokens[Prev].Text <> '='));
        if not IsClassRef and not IsModifier then
          PushBlock(bkClass, I);
      end
      else if Word = 'INTERFACE' then
      begin
        Prev := PrevSignificant(I);
        if (Prev >= 0) and (FTokens[Prev].Text = '=') then
          PushBlock(bkIntfBlock, I)
        else
        begin
          Top := StackTop();
          if (Top >= 0) and (FStack[Top].Kind = bkIntfSect) then
          begin
            Entry := PopBlock();
            EmitPair(Entry, FTokens[I].Span.StartOffset);
          end;
          PushBlock(bkIntfSect, I);
          ClearPending();
        end;
      end
      else if Word = 'IMPLEMENTATION' then
      begin
        Top := StackTop();
        if (Top >= 0) and ((FStack[Top].Kind = bkIntfSect) or
          (FStack[Top].Kind = bkImpl) or (FStack[Top].Kind = bkInit)) then
        begin
          Entry := PopBlock();
          EmitPair(Entry, FTokens[I].Span.StartOffset);
        end;
        ClearPending();
        PushBlock(bkImpl, I);
      end
      else if (Word = 'INITIALIZATION') or (Word = 'FINALIZATION') then
      begin
        Top := StackTop();
        if (Top >= 0) and ((FStack[Top].Kind = bkImpl) or (FStack[Top].Kind = bkInit)) then
        begin
          Entry := PopBlock();
          EmitPair(Entry, FTokens[I].Span.StartOffset);
        end;
        ClearPending();
        PushBlock(bkInit, I);
      end
      else if Word = 'END' then
        CloseEnd(I)
      else if Word = 'UNTIL' then
      begin
        Top := StackTop();
        if (Top >= 0) and (FStack[Top].Kind = bkRepeat) then
        begin
          Entry := PopBlock();
          EmitPair(Entry, FTokens[I].Span.EndOffset);
        end;
      end;
    end
    else if (TokKind(I) = stkOperator) or (TokKind(I) = stkPunctuation) then
    begin
      if IsSym(I, '(') or IsSym(I, '[') then
        FDepth := FDepth + 1
      else if (IsSym(I, ')') or IsSym(I, ']')) and (FDepth > 0) then
        FDepth := FDepth - 1
      else if IsSym(I, ';') and (Length(FPending) > 0) and (FDepth = 0) then
      begin
        { The first depth-0 ';' terminates the header and records its
          span; a second one pops a directive-style header
          ('forward', 'external', sibling headers), while headers with
          a declaration section behind them only settle on a body or
          section boundary. The depth guard keeps parameter lists out. }
        Top := Length(FPending) - 1;
        if not FPending[Top].HasSemi then
        begin
          FPending[Top].HasSemi := True;
          FPending[Top].SemiIdx := I;
          EmitHeader(FPending[Top].TokIdx, I);
        end
        else if not FPending[Top].InBody then
          SetLength(FPending, Length(FPending) - 1);
      end;
    end;
    I := I + 1;
  end;
  FlushUnclosed();
end;

procedure SortFolds(AList: TList<TRegionFold>);
var
  I, J: Int;
  Cur: TRegionFold;
begin
  for I := 1 to AList.Count - 1 do
  begin
    Cur := AList[I];
    J := I - 1;
    while (J >= 0) and ((AList[J].StartLine > Cur.StartLine) or
      ((AList[J].StartLine = Cur.StartLine) and (AList[J].EndLine > Cur.EndLine))) do
    begin
      AList[J + 1] := AList[J];
      J := J - 1;
    end;
    AList[J + 1] := Cur;
  end;
end;

procedure SortSpansBySize(AList: TList<TByteSpan>);
var
  I, J: Int;
  Cur: TByteSpan;
  CurSize, JSize: Int;

  function SpanSize(const ASpan: TByteSpan): Int;
  begin
    Result := ASpan.EndOffset - ASpan.StartOffset;
  end;

begin
  for I := 1 to AList.Count - 1 do
  begin
    Cur := AList[I];
    CurSize := SpanSize(Cur);
    J := I - 1;
    while J >= 0 do
    begin
      JSize := SpanSize(AList[J]);
      if JSize <= CurSize then
        Break;
      AList[J + 1] := AList[J];
      J := J - 1;
    end;
    AList[J + 1] := Cur;
  end;
end;

function SameSpan(const A, B: TByteSpan): Boolean;
begin
  Result := (A.StartOffset = B.StartOffset) and (A.EndOffset = B.EndOffset);
end;

function FindFolds(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  ACancel: TCancelToken = nil): TList<TRegionFold>;
var
  Syntax: TFileSyntaxFacts;
  Index: TLineIndex;
  Builder: TRegionBuilder;
begin
  Result := TList<TRegionFold>.Create();
  if ASnapshot = nil then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  Syntax := ASnapshot.GetSyntax(AFileId, ACancel);
  if Syntax = nil then
    Exit;
  Index := ASnapshot.GetLineIndex(AFileId);
  if Index = nil then
    Exit;
  Builder := TRegionBuilder.Create(Syntax.Tokens, Syntax.Trivia, Index, Result, nil);
  try
    Builder.Execute(ACancel);
  finally
    Builder.Free();
  end;
  { A cancelled pass answers nothing rather than a prefix. }
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Result.Clear()
  else
    SortFolds(Result);
end;

function FindSelectionRanges(ASnapshot: TAnalysisSnapshot; AFileId: TFileId;
  AOffset: Int; ACancel: TCancelToken = nil): TList<TByteSpan>;
var
  Syntax: TFileSyntaxFacts;
  Index: TLineIndex;
  Builder: TRegionBuilder;
  Spans: TList<TByteSpan>;
  Text: string;
  TextLen: Int;
  I: Int;
  Tok: TSyntaxToken;

  function SpanContains(const ASpan: TByteSpan): Boolean;
  begin
    Result := (AOffset >= ASpan.StartOffset) and (AOffset < ASpan.EndOffset);
  end;

begin
  Result := TList<TByteSpan>.Create();
  if ASnapshot = nil then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;
  Syntax := ASnapshot.GetSyntax(AFileId, ACancel);
  if Syntax = nil then
    Exit;
  Index := ASnapshot.GetLineIndex(AFileId);
  if Index = nil then
    Exit;
  Spans := TList<TByteSpan>.Create();
  try
    Builder := TRegionBuilder.Create(Syntax.Tokens, Syntax.Trivia, Index, nil, Spans);
    try
      Builder.Execute(ACancel);
    finally
      Builder.Free();
    end;
    if (ACancel <> nil) and ACancel.IsCancelled() then
      Exit;
    { The token under the cursor starts the chain. }
    for I := 0 to Syntax.Tokens.Count - 1 do
    begin
      Tok := Syntax.Tokens[I];
      if Tok.Kind = stkEOF then
        Break;
      if (AOffset >= Tok.Span.StartOffset) and (AOffset < Tok.Span.EndOffset) then
      begin
        Result.Add(Tok.Span);
        Break;
      end;
      if Tok.Span.StartOffset > AOffset then
        Break;
    end;
    { Enclosing recorded spans, smallest first, without duplicates. }
    SortSpansBySize(Spans);
    for I := 0 to Spans.Count - 1 do
    begin
      if not SpanContains(Spans[I]) then
        Continue;
      if (Result.Count > 0) and SameSpan(Result[Result.Count - 1], Spans[I]) then
        Continue;
      Result.Add(Spans[I]);
    end;
    { The whole file is the outermost range. }
    if ASnapshot.GetFileText(AFileId, Text) then
    begin
      TextLen := Length(Text);
      if TextLen > 0 then
      begin
        if (Result.Count = 0) or not SameSpan(Result[Result.Count - 1], MakeByteSpan(0, TextLen)) then
          Result.Add(MakeByteSpan(0, TextLen));
      end;
    end;
  finally
    Spans.Free();
  end;
end;

{ ------------------------------------------------------------------ }
{ Wire adapter                                                       }
{ ------------------------------------------------------------------ }

constructor TRegionsHandler.Create(AServer: TLspServer);
begin
  inherited Create();
  FServer := AServer;
  FSnapshot := nil;
end;

function TRegionsHandler.SnapshotFileIdForUri(const AUri: string): TFileId;
var
  Ids: TList<TFileId>;
  I: Int;
begin
  Result := 0;
  if FSnapshot = nil then
    Exit;
  { The handler bridges the server document store and the pinned analysis
    snapshot by URI so the two stores never need shared file IDs. }
  Ids := FSnapshot.GetAllFileIds();
  try
    for I := 0 to Ids.Count - 1 do
    begin
      if FSnapshot.GetFileUri(Ids[I]) = AUri then
        Exit(Ids[I]);
    end;
  finally
    Ids.Free();
  end;
end;

procedure TRegionsHandler.PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
begin
  { Ranges carry line and character offsets; a line-only client ignores
    the characters, per LSP 3.17. No per-client shape is negotiated. }
  ACapsObj.Add('foldingRangeProvider', True);
  ACapsObj.Add('selectionRangeProvider', True);
end;

function EncodeLspRange(AIndex: TLineIndex; const ASpan: TByteSpan; AEnc: TPositionEncoding): TJSONObject;
var
  R: TLspRange;
  StartObj, EndObj: TJSONObject;
begin
  if AIndex <> nil then
    R := AIndex.ByteSpanToRange(ASpan, AEnc)
  else
  begin
    R.StartPos := MakeLspPosition(0, 0);
    R.EndPos := MakeLspPosition(0, 0);
  end;
  Result := TJSONObject.Create();
  StartObj := TJSONObject.Create();
  StartObj.Add('line', Int64(R.StartPos.Line));
  StartObj.Add('character', Int64(R.StartPos.Character));
  Result.Add('start', StartObj);
  EndObj := TJSONObject.Create();
  EndObj.Add('line', Int64(R.EndPos.Line));
  EndObj.Add('character', Int64(R.EndPos.Character));
  Result.Add('end', EndObj);
end;

function TRegionsHandler.HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
var
  IsFold, IsSel: Boolean;
  Uri: string;
  TextDoc, PosNode, PosArr, LineNode, CharNode: TJSONData;
  UriNode: TJSONData;
  ServerFileId, SnapFileId: TFileId;
  Doc: TDocumentRecord;
  Enc: TPositionEncoding;
  Idx: TLineIndex;
  Arr: TJSONArray;
  I, K: Int;
  Folds: TList<TRegionFold>;
  FoldObj, RangeObj: TJSONObject;
  R: TLspRange;
  Chain: TList<TByteSpan>;
  Node, SelObj: TJSONObject;
  LspPos: TLspPosition;
  Offset: Int;
  Count: Int;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  Result := False;
  IsFold := AMethod = 'textDocument/foldingRange';
  IsSel := AMethod = 'textDocument/selectionRange';
  if not (IsFold or IsSel) then
    Exit;
  { Cancellation is reported by the dispatcher; without a server or a
    snapshot there are no facts to read, so answer with an empty array. }
  Arr := TJSONArray.Create();
  AResult := Arr;
  AErrCode := 0;
  AErrMsg := '';
  Result := True;
  if (FServer = nil) or (FSnapshot = nil) then
    Exit;
  if (ACancel <> nil) and ACancel.IsCancelled() then
    Exit;

  Uri := '';
  if (AParams <> nil) and (AParams.JSONType = jtObject) then
  begin
    TextDoc := AParams.FindPath('textDocument');
    if (TextDoc <> nil) and (TextDoc.JSONType = jtObject) then
    begin
      UriNode := TextDoc.FindPath('uri');
      if (UriNode <> nil) and (UriNode.JSONType = jtString) then
        Uri := UriNode.AsString;
    end;
  end;
  if Uri = '' then
    Exit;
  ServerFileId := FServer.Documents.FindByUri(Uri);
  if ServerFileId <= 0 then
    Exit;
  Doc := FServer.Documents.GetDocument(ServerFileId);
  if (Doc = nil) or (Doc.SyncBroken) then
    Exit;
  Enc := FServer.ClientCaps.PositionEncoding;
  SnapFileId := SnapshotFileIdForUri(Uri);
  if SnapFileId <= 0 then
    Exit;

  if IsFold then
  begin
    Folds := FindFolds(FSnapshot, SnapFileId, ACancel);
    try
      Idx := FSnapshot.GetLineIndex(SnapFileId);
      for I := 0 to Folds.Count - 1 do
      begin
        if (ACancel <> nil) and ACancel.IsCancelled() then
          Break;
        if Idx <> nil then
          R := Idx.ByteSpanToRange(Folds[I].Span, Enc)
        else
        begin
          R.StartPos := MakeLspPosition(0, 0);
          R.EndPos := MakeLspPosition(0, 0);
        end;
        FoldObj := TJSONObject.Create();
        FoldObj.Add('startLine', Int64(Folds[I].StartLine));
        FoldObj.Add('endLine', Int64(Folds[I].EndLine));
        FoldObj.Add('startCharacter', Int64(R.StartPos.Character));
        FoldObj.Add('endCharacter', Int64(R.EndPos.Character));
        if Folds[I].Kind = fkComment then
          FoldObj.Add('kind', 'comment')
        else if Folds[I].Kind = fkImports then
          FoldObj.Add('kind', 'imports');
        Arr.Add(FoldObj);
      end;
    finally
      Folds.Free();
    end;
  end
  else
  begin
    { One response entry per input position; a lone 'position' is
      accepted as a single-element request. }
    Count := 0;
    PosArr := nil;
    if (AParams <> nil) and (AParams.JSONType = jtObject) then
    begin
      PosNode := AParams.FindPath('positions');
      if (PosNode <> nil) and (PosNode.JSONType = jtArray) then
      begin
        PosArr := PosNode;
        Count := TJSONArray(PosArr).Count;
      end
      else
      begin
        PosNode := AParams.FindPath('position');
        if (PosNode <> nil) and (PosNode.JSONType = jtObject) then
          Count := 1;
      end;
    end;
    Idx := FSnapshot.GetLineIndex(SnapFileId);
    for I := 0 to Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Break;
      if PosArr <> nil then
        PosNode := TJSONArray(PosArr).Items[I]
      else
        PosNode := AParams.FindPath('position');
      LspPos := MakeLspPosition(0, 0);
      if (PosNode <> nil) and (PosNode.JSONType = jtObject) then
      begin
        LineNode := PosNode.FindPath('line');
        CharNode := PosNode.FindPath('character');
        if (LineNode <> nil) and (LineNode.JSONType = jtNumber) then
          LspPos.Line := Int(LineNode.AsInt64);
        if (CharNode <> nil) and (CharNode.JSONType = jtNumber) then
          LspPos.Character := Int(CharNode.AsInt64);
      end;
      Offset := 0;
      if not Doc.LineIndex.PositionToOffset(LspPos, Enc, Offset) then
        Offset := 0;
      Chain := FindSelectionRanges(FSnapshot, SnapFileId, Offset, ACancel);
      try
        Node := nil;
        for K := Chain.Count - 1 downto 0 do
        begin
          SelObj := TJSONObject.Create();
          RangeObj := EncodeLspRange(Idx, Chain[K], Enc);
          SelObj.Add('range', RangeObj);
          if Node <> nil then
            SelObj.Add('parent', Node);
          Node := SelObj;
        end;
        if Node = nil then
        begin
          Node := TJSONObject.Create();
          Node.Add('range', EncodeLspRange(Idx, MakeByteSpan(0, 0), Enc));
        end;
        Arr.Add(Node);
      finally
        Chain.Free();
      end;
    end;
  end;
end;

procedure TRegionsHandler.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
begin
  { Regions are computed on demand from the pinned snapshot; no cached
    per-file state is retained here, so overlay edits need no eager work.
    A fresh snapshot from the host picks up the new facts. }
end;

procedure TRegionsHandler.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
end;

procedure TRegionsHandler.OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
begin
end;

end.
