{
  blaise-lsp - Compiler frontend adapter, ISourceProvider, and immutable fact extraction.
}
unit Lsp.Frontend;

interface

uses
  SysUtils, Classes, contnrs, Generics.Collections, StrUtils,
  Lsp.Types, Lsp.Facts, Lsp.Project, Lsp.Text,
  uLexer, uParser, uAST, uUnitLoader, uSemantic, uToolingFacts,
  uToolingLoader,
  uSymbolTable, uUnitInterface, uUnitInterfaceIO, Streams;

type
  { FileId resolver function type }
  TFileIdResolver = reference to function(const APath: string): TFileId;

  { Snapshot-backed ISourceProvider fallback to disk via exact byte reading. }
  TSnapshotSourceProvider = class(TObject, ISourceProvider)
  private
    FOoverlays: TDictionary<string, string>;
  public
    constructor Create;
    destructor Destroy; override;
    procedure SetOverlay(const APath, AContent: string);
    procedure RemoveOverlay(const APath: string);
    procedure Clear;
    function SourceExists(const APath: string): Boolean;
    function ReadSource(const APath: string; out AContent: string): Boolean;
  end;

  { Frontend adapter for parsing and semantic analysis. }
  TLspFrontend = class
  private
    FLock: TCriticalSection;
  private static var
    FInstance: TLspFrontend;
  private
    static function GetInstance: TLspFrontend;
  public
    constructor Create;
    destructor Destroy; override;

    static function ConvertTokenKind(AKind: TTokenKind): TSyntaxTokenKind;
    static function ConvertTriviaKind(AKind: TLexTriviaKind): TSyntaxTriviaKind;
    static function ConvertDeclKind(AKind: TToolingDeclKind): TSemanticDeclKind;
    static function ConvertVisibility(AVis: TMemberVisibility): TSemanticVisibility;
    static function ConvertRefKind(AKind: TToolingRefKind): TSemanticRefKind;

    function DoParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList; AProvider: ISourceProvider): TFileSyntaxFacts;

    function DoAnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext; AProvider: ISourceProvider; ARev: Int64;
      AFileIdResolver: TFileIdResolver): TFileSemanticFacts;

    function DoLoadArtifactInterface(const AObjectPath: string; ARev: Int64;
      AFileId: TFileId; AFileIdResolver: TFileIdResolver): TFileSemanticFacts;

    { Static facades protected by monitor / lock }
    static function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList; AProvider: ISourceProvider): TFileSyntaxFacts;

    static function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext; AProvider: ISourceProvider; ARev: Int64;
      AFileIdResolver: TFileIdResolver): TFileSemanticFacts;

    static function LoadArtifactInterface(const AObjectPath: string; ARev: Int64;
      AFileId: TFileId; AFileIdResolver: TFileIdResolver): TFileSemanticFacts;
  end;

implementation

{ Token-start span bridge.

  The semantic tooling layer records 1-based (Line, Col) positions that share
  the syntax token coordinate system (the inspector matches them directly),
  but no byte spans. Providers need spans for ranges, edits and tokens, so
  the mapper re-attaches them here from a dedicated lexer pass over the root
  source: a semantic position that starts exactly where a token starts adopts
  that token's byte span. Positions with no token start keep a zero span,
  which is today's behaviour, so the bridge can only add facts. }

type
  { One lexed token start on a source line. }
  TLineToken = record
    Col: Int;
    Span: TByteSpan;
    Text: string;
  end;
  TLineTokenList = TList<TLineToken>;
  TLineTokenMap = TDictionary<Int, TLineTokenList>;

procedure FreeLineTokenMap(AMap: TLineTokenMap);
var
  Keys: TList<Int>;
  Key: Int;
begin
  if AMap = nil then
    Exit;
  Keys := AMap.Keys();
  try
    for Key in Keys do
      AMap[Key].Free();
  finally
    Keys.Free();
  end;
  AMap.Free();
end;

{ Collects per-line token starts from a dedicated lexer pass. Semantic
  positions share this coordinate system, but declaration positions mark the
  declaration line rather than the name, so both exact (line, col) and
  line-plus-spelling lookups are needed. }
procedure CollectLineTokens(const ASource, AFilePath: string;
  ADefines: TStringList; AProvider: ISourceProvider;
  AMap: TLineTokenMap);
var
  TokLexer: TLexer;
  LTok: TToken;
  Line: TLineTokenList;
  Tok: TLineToken;
begin
  TokLexer := TLexer.Create(ASource, AFilePath);
  try
    TokLexer.ToolingMode := True;
    TokLexer.SourceProvider := AProvider;
    if ADefines <> nil then
      TokLexer.ApplyDefines(ADefines);
    try
      repeat
        LTok := TokLexer.Next();
        if (LTok.Line >= 1) and (LTok.Col >= 1) and
          (LTok.ByteEnd > LTok.ByteStart) then
        begin
          if not AMap.TryGetValue(LTok.Line, Line) then
          begin
            Line := TLineTokenList.Create();
            AMap.Add(LTok.Line, Line);
          end;
          Tok.Col := LTok.Col;
          Tok.Span := MakeByteSpan(LTok.ByteStart, LTok.ByteEnd);
          Tok.Text := LTok.Value;
          Line.Add(Tok);
        end;
      until LTok.Kind = tkEOF;
    except
      { A lexer failure on broken input leaves whatever was collected;
        facts without a token keep zero spans. }
    end;
  finally
    TokLexer.Free();
  end;
end;

{ True when a token on ALine starts at ACol with spelling AName
  (empty AName matches any token, used for diagnostics). }
function FindTokenSpan(AMap: TLineTokenMap;
  ALine, ACol: Int; const AName: string; out ASpan: TByteSpan): Boolean;
var
  Line: TLineTokenList;
  I: Int;
begin
  Result := False;
  ASpan := MakeByteSpan(0, 0);
  if (AMap = nil) or (ALine < 1) or (ACol < 1) then
    Exit;
  if not AMap.TryGetValue(ALine, Line) then
    Exit;
  for I := 0 to Line.Count - 1 do
    if (Line[I].Col = ACol) and
      ((AName = '') or SameText(Line[I].Text, AName)) then
    begin
      ASpan := Line[I].Span;
      Exit(True);
    end;
end;

{ True when a token on ALine spells AName: the declaration-name lookup.
  Declaration positions mark the declaration line, so the first same-line
  token with the declared spelling wins. }
function FindDeclSpan(AMap: TLineTokenMap;
  ALine: Int; const AName: string; out ASpan: TByteSpan): Boolean;
var
  Line: TLineTokenList;
  I: Int;
begin
  Result := False;
  ASpan := MakeByteSpan(0, 0);
  if (AMap = nil) or (ALine < 1) or (AName = '') then
    Exit;
  if not AMap.TryGetValue(ALine, Line) then
    Exit;
  for I := 0 to Line.Count - 1 do
    if SameText(Line[I].Text, AName) then
    begin
      ASpan := Line[I].Span;
      Exit(True);
    end;
end;

{ TSnapshotSourceProvider }

constructor TSnapshotSourceProvider.Create;
begin
  inherited Create();
  FOoverlays := TDictionary<string, string>.Create();
end;

destructor TSnapshotSourceProvider.Destroy;
begin
  FOoverlays.Free();
  inherited Destroy();
end;

procedure TSnapshotSourceProvider.SetOverlay(const APath, AContent: string);
var
  Norm: string;
begin
  Norm := CanonicalizePath(APath);
  FOoverlays[Norm] := AContent;
  FOoverlays[APath] := AContent;
end;

procedure TSnapshotSourceProvider.RemoveOverlay(const APath: string);
var
  Norm: string;
begin
  Norm := CanonicalizePath(APath);
  FOoverlays.Remove(Norm);
  FOoverlays.Remove(APath);
end;

procedure TSnapshotSourceProvider.Clear;
begin
  FOoverlays.Clear();
end;

function TSnapshotSourceProvider.SourceExists(const APath: string): Boolean;
var
  Norm: string;
begin
  Norm := CanonicalizePath(APath);
  if FOoverlays.ContainsKey(Norm) or FOoverlays.ContainsKey(APath) then
  begin
    Result := True;
    Exit;
  end;
  Result := FileExists(APath);
end;

function TSnapshotSourceProvider.ReadSource(const APath: string; out AContent: string): Boolean;
var
  Norm: string;
  Stream: TFileInputStream;
  Buf: array[0..4095] of Byte;
  BytesRead: Int;
  SB: TStringBuilder;
  I: Int;
begin
  Norm := CanonicalizePath(APath);
  if FOoverlays.ContainsKey(Norm) then
  begin
    AContent := FOoverlays[Norm];
    Result := True;
    Exit;
  end;
  if FOoverlays.ContainsKey(APath) then
  begin
    AContent := FOoverlays[APath];
    Result := True;
    Exit;
  end;

  if not FileExists(APath) then
  begin
    AContent := '';
    Result := False;
    Exit;
  end;

  try
    Stream := TFileInputStream.Create(APath);
    try
      SB := TStringBuilder.Create();
      try
        while True do
        begin
          BytesRead := Stream.Read(@Buf[0], Length(Buf));
          if BytesRead <= 0 then
            Break;
          for I := 0 to BytesRead - 1 do
            SB.AppendByte(Buf[I]);
        end;
        AContent := SB.ToString();
      finally
        SB.Free();
      end;
      Result := True;
    finally
      Stream.Free();
    end;
  except
    AContent := '';
    Result := False;
  end;
end;

{ TLspFrontend }

constructor TLspFrontend.Create;
begin
  inherited Create();
  FLock := TCriticalSection.Create();
end;

destructor TLspFrontend.Destroy;
begin
  FLock.Free();
  inherited Destroy();
end;

static function TLspFrontend.GetInstance: TLspFrontend;
begin
  if FInstance = nil then
    FInstance := TLspFrontend.Create();
  Result := FInstance;
end;

static function TLspFrontend.ConvertTokenKind(AKind: TTokenKind): TSyntaxTokenKind;
begin
  case AKind of
    tkProgram..tkDestructor: Result := stkKeyword;
    tkIdent: Result := stkIdentifier;
    tkIntLit, tkFloatLit: Result := stkNumber;
    tkStringLit: Result := stkString;
    tkPlus..tkArrow: Result := stkOperator;
    tkColon..tkAt: Result := stkPunctuation;
    tkAsmBlock: Result := stkAsmBlock;
    tkEOF: Result := stkEOF;
  else
    Result := stkIdentifier;
  end;
end;

static function TLspFrontend.ConvertTriviaKind(AKind: TLexTriviaKind): TSyntaxTriviaKind;
begin
  case AKind of
    ltkWhitespace: Result := strkWhitespace;
    ltkLineEnding: Result := strkLineEnding;
    ltkComment: Result := strkComment;
    ltkDirective: Result := strkDirective;
    ltkInactiveSource: Result := strkInactiveSource;
  else
    Result := strkComment;
  end;
end;

static function TLspFrontend.ConvertDeclKind(AKind: TToolingDeclKind): TSemanticDeclKind;
begin
  case AKind of
    tdkUnit: Result := sdkUnit;
    tdkProgram: Result := sdkProgram;
    tdkType: Result := sdkType;
    tdkClass: Result := sdkClass;
    tdkRecord: Result := sdkRecord;
    tdkInterface: Result := sdkInterface;
    tdkEnum: Result := sdkEnum;
    tdkEnumMember: Result := sdkEnumMember;
    tdkField: Result := sdkField;
    tdkProperty: Result := sdkProperty;
    tdkMethod: Result := sdkMethod;
    tdkConstructor: Result := sdkConstructor;
    tdkDestructor: Result := sdkDestructor;
    tdkOperator: Result := sdkOperator;
    tdkProcedure: Result := sdkProcedure;
    tdkFunction: Result := sdkFunction;
    tdkParam: Result := sdkParam;
    tdkLocalVar: Result := sdkLocalVar;
    tdkGlobalVar: Result := sdkGlobalVar;
    tdkThreadVar: Result := sdkThreadVar;
    tdkConst: Result := sdkConst;
  else
    Result := sdkType;
  end;
end;

static function TLspFrontend.ConvertVisibility(AVis: TMemberVisibility): TSemanticVisibility;
begin
  case AVis of
    mvPublic: Result := svPublic;
    mvPrivate: Result := svPrivate;
    mvProtected: Result := svProtected;
    mvPublished: Result := svPublished;
    mvStrictPrivate: Result := svStrictPrivate;
    mvStrictProtected: Result := svStrictProtected;
  else
    Result := svPublic;
  end;
end;

static function TLspFrontend.ConvertRefKind(AKind: TToolingRefKind): TSemanticRefKind;
begin
  case AKind of
    trkRead: Result := srkRead;
    trkWrite: Result := srkWrite;
    trkCall: Result := srkCall;
    trkTypeRef: Result := srkTypeRef;
    trkMemberAccess: Result := srkMemberAccess;
    trkUnitRef: Result := srkUnitRef;
    trkUnresolved: Result := srkUnresolved;
    trkAmbiguous: Result := srkAmbiguous;
  else
    Result := srkRead;
  end;
end;

{ Incomplete member sites: the tooling parser marks an unfinished `Receiver.`
  as TErrorExpr with IsIncompleteMember and keeps the receiver expression.
  This walker finds those nodes. Statements or expressions of an unfamiliar
  shape are skipped, so coverage grows with the shapes below. }
procedure CollectIncompleteFromExpr(AExpr: TASTExpr; AOut: TList<TIncompleteMemberSite>); forward;
procedure CollectIncompleteFromStmt(AStmt: TASTStmt; AOut: TList<TIncompleteMemberSite>); forward;
procedure CollectIncompleteFromStmtList(AStmts: TObjectList; AOut: TList<TIncompleteMemberSite>); forward;
procedure CollectIncompleteFromBlock(ABlock: TBlock; AOut: TList<TIncompleteMemberSite>); forward;

procedure NoteIncompleteMember(AErr: TErrorExpr; AOut: TList<TIncompleteMemberSite>);
var
  Site: TIncompleteMemberSite;
  Recv: TASTExpr;
begin
  Site.DotSpan := MakeByteSpan(AErr.StartOffset, AErr.EndOffset);
  Site.ReceiverName := '';
  Site.ReceiverSpan := MakeByteSpan(0, 0);
  Recv := AErr.ReceiverExpr;
  if Recv <> nil then
  begin
    if Recv is TIdentExpr then
      Site.ReceiverName := TIdentExpr(Recv).Name
    else if Recv is TFieldAccessExpr then
    begin
      if TFieldAccessExpr(Recv).FieldName <> '' then
        Site.ReceiverName := TFieldAccessExpr(Recv).FieldName
      else
        Site.ReceiverName := TFieldAccessExpr(Recv).RecordName;
    end
    else if Recv is TMethodCallExpr then
      Site.ReceiverName := TMethodCallExpr(Recv).Name
    else if Recv is TFuncCallExpr then
      Site.ReceiverName := TFuncCallExpr(Recv).Name;
    Site.ReceiverSpan := MakeByteSpan(Recv.StartOffset, Recv.EndOffset);
  end;
  AOut.Add(Site);
end;

procedure CollectIncompleteFromExprList(AExprs: TObjectList; AOut: TList<TIncompleteMemberSite>);
var
  I: Int;
begin
  if AExprs = nil then
    Exit;
  for I := 0 to AExprs.Count - 1 do
    CollectIncompleteFromExpr(TASTExpr(AExprs.Items[I]), AOut);
end;

procedure CollectIncompleteFromExpr(AExpr: TASTExpr; AOut: TList<TIncompleteMemberSite>);
begin
  if AExpr = nil then
    Exit;
  if (AExpr is TErrorExpr) and TErrorExpr(AExpr).IsIncompleteMember then
  begin
    NoteIncompleteMember(TErrorExpr(AExpr), AOut);
    Exit;
  end;
  if AExpr is TBinaryExpr then
  begin
    CollectIncompleteFromExpr(TBinaryExpr(AExpr).Left, AOut);
    CollectIncompleteFromExpr(TBinaryExpr(AExpr).Right, AOut);
  end
  else if AExpr is TNotExpr then
    CollectIncompleteFromExpr(TNotExpr(AExpr).Expr, AOut)
  else if AExpr is TNegExpr then
  begin
    CollectIncompleteFromExpr(TNegExpr(AExpr).Expr, AOut);
    CollectIncompleteFromExpr(TNegExpr(AExpr).LoweredCall, AOut);
  end
  else if AExpr is TFuncCallExpr then
    CollectIncompleteFromExprList(TFuncCallExpr(AExpr).Args, AOut)
  else if AExpr is TMethodCallExpr then
  begin
    CollectIncompleteFromExpr(TMethodCallExpr(AExpr).ObjExpr, AOut);
    CollectIncompleteFromExprList(TMethodCallExpr(AExpr).Args, AOut);
  end
  else if AExpr is TIndirectFuncCallExpr then
  begin
    CollectIncompleteFromExpr(TIndirectFuncCallExpr(AExpr).CalleeExpr, AOut);
    CollectIncompleteFromExprList(TIndirectFuncCallExpr(AExpr).Args, AOut);
  end
  else if AExpr is TFieldAccessExpr then
    CollectIncompleteFromExpr(TFieldAccessExpr(AExpr).Base, AOut)
  else if AExpr is TIsExpr then
    CollectIncompleteFromExpr(TIsExpr(AExpr).Obj, AOut)
  else if AExpr is TAsExpr then
    CollectIncompleteFromExpr(TAsExpr(AExpr).Obj, AOut)
  else if AExpr is TDerefExpr then
    CollectIncompleteFromExpr(TDerefExpr(AExpr).Expr, AOut)
  else if AExpr is TAddrOfExpr then
    CollectIncompleteFromExpr(TAddrOfExpr(AExpr).Expr, AOut)
  else if AExpr is TAnonMethodExpr then
  begin
    if (TAnonMethodExpr(AExpr).Decl <> nil) and (TAnonMethodExpr(AExpr).Decl.Body <> nil) then
      CollectIncompleteFromBlock(TAnonMethodExpr(AExpr).Decl.Body, AOut);
  end;
end;

procedure CollectIncompleteFromStmtList(AStmts: TObjectList; AOut: TList<TIncompleteMemberSite>);
var
  I: Int;
begin
  if AStmts = nil then
    Exit;
  for I := 0 to AStmts.Count - 1 do
    CollectIncompleteFromStmt(TASTStmt(AStmts.Items[I]), AOut);
end;

procedure CollectIncompleteFromCompound(ACompound: TCompoundStmt; AOut: TList<TIncompleteMemberSite>);
begin
  if ACompound <> nil then
    CollectIncompleteFromStmtList(ACompound.Stmts, AOut);
end;

procedure CollectIncompleteFromStmt(AStmt: TASTStmt; AOut: TList<TIncompleteMemberSite>);
var
  I: Int;
  Branch: TCaseBranch;
  Handler: TExceptHandlerClause;
begin
  if AStmt = nil then
    Exit;
  if AStmt is TCompoundStmt then
    CollectIncompleteFromCompound(TCompoundStmt(AStmt), AOut)
  else if AStmt is TAssignment then
    CollectIncompleteFromExpr(TAssignment(AStmt).Expr, AOut)
  else if AStmt is TExprCallStmt then
    CollectIncompleteFromExpr(TExprCallStmt(AStmt).Call, AOut)
  else if AStmt is TProcCall then
    CollectIncompleteFromExprList(TProcCall(AStmt).Args, AOut)
  else if AStmt is TMethodCallStmt then
  begin
    CollectIncompleteFromExpr(TMethodCallStmt(AStmt).ObjExpr, AOut);
    CollectIncompleteFromExprList(TMethodCallStmt(AStmt).Args, AOut);
  end
  else if AStmt is TInheritedCallStmt then
    CollectIncompleteFromExprList(TInheritedCallStmt(AStmt).Args, AOut)
  else if AStmt is TIfStmt then
  begin
    CollectIncompleteFromExpr(TIfStmt(AStmt).Condition, AOut);
    CollectIncompleteFromStmt(TIfStmt(AStmt).ThenStmt, AOut);
    CollectIncompleteFromStmt(TIfStmt(AStmt).ElseStmt, AOut);
  end
  else if AStmt is TWhileStmt then
  begin
    CollectIncompleteFromExpr(TWhileStmt(AStmt).Condition, AOut);
    CollectIncompleteFromStmt(TWhileStmt(AStmt).Body, AOut);
  end
  else if AStmt is TRepeatStmt then
  begin
    CollectIncompleteFromCompound(TRepeatStmt(AStmt).Body, AOut);
    CollectIncompleteFromExpr(TRepeatStmt(AStmt).Condition, AOut);
  end
  else if AStmt is TForStmt then
  begin
    CollectIncompleteFromExpr(TForStmt(AStmt).StartExpr, AOut);
    CollectIncompleteFromExpr(TForStmt(AStmt).EndExpr, AOut);
    CollectIncompleteFromStmt(TForStmt(AStmt).Body, AOut);
  end
  else if AStmt is TForInStmt then
  begin
    CollectIncompleteFromExpr(TForInStmt(AStmt).CollExpr, AOut);
    CollectIncompleteFromStmt(TForInStmt(AStmt).Body, AOut);
  end
  else if AStmt is TTryFinallyStmt then
  begin
    CollectIncompleteFromCompound(TTryFinallyStmt(AStmt).TryBody, AOut);
    CollectIncompleteFromCompound(TTryFinallyStmt(AStmt).FinallyBody, AOut);
  end
  else if AStmt is TTryExceptStmt then
  begin
    CollectIncompleteFromCompound(TTryExceptStmt(AStmt).TryBody, AOut);
    for I := 0 to TTryExceptStmt(AStmt).Handlers.Count - 1 do
    begin
      Handler := TExceptHandlerClause(TTryExceptStmt(AStmt).Handlers.Items[I]);
      CollectIncompleteFromCompound(Handler.Body, AOut);
    end;
    CollectIncompleteFromCompound(TTryExceptStmt(AStmt).ElseBody, AOut);
    CollectIncompleteFromCompound(TTryExceptStmt(AStmt).ExceptBody, AOut);
  end
  else if AStmt is TCaseStmt then
  begin
    CollectIncompleteFromExpr(TCaseStmt(AStmt).Selector, AOut);
    for I := 0 to TCaseStmt(AStmt).Branches.Count - 1 do
    begin
      Branch := TCaseBranch(TCaseStmt(AStmt).Branches.Items[I]);
      CollectIncompleteFromExprList(Branch.Values, AOut);
      CollectIncompleteFromStmt(Branch.Stmt, AOut);
    end;
    CollectIncompleteFromStmt(TCaseStmt(AStmt).ElseStmt, AOut);
  end
  else if AStmt is TExitStmt then
  begin
    CollectIncompleteFromExpr(TExitStmt(AStmt).Value, AOut);
    CollectIncompleteFromStmt(TExitStmt(AStmt).ResultAssign, AOut);
  end
  else if AStmt is TRaiseStmt then
    CollectIncompleteFromExpr(TRaiseStmt(AStmt).Expr, AOut)
  else if AStmt is TVarDeclStmt then
  begin
    CollectIncompleteFromExpr(TVarDeclStmt(AStmt).InitExpr, AOut);
    CollectIncompleteFromStmt(TVarDeclStmt(AStmt).InitAssign, AOut);
  end
  else if AStmt is TFieldAssignment then
  begin
    CollectIncompleteFromExpr(TFieldAssignment(AStmt).ObjExpr, AOut);
    CollectIncompleteFromExpr(TFieldAssignment(AStmt).Expr, AOut);
  end
  else if AStmt is TPointerWriteStmt then
  begin
    CollectIncompleteFromExpr(TPointerWriteStmt(AStmt).PtrExpr, AOut);
    CollectIncompleteFromExpr(TPointerWriteStmt(AStmt).ValExpr, AOut);
  end
  else if AStmt is TStaticSubscriptAssign then
  begin
    CollectIncompleteFromExpr(TStaticSubscriptAssign(AStmt).BaseExpr, AOut);
    CollectIncompleteFromExpr(TStaticSubscriptAssign(AStmt).IndexExpr, AOut);
    CollectIncompleteFromExpr(TStaticSubscriptAssign(AStmt).ValueExpr, AOut);
  end
  else if AStmt is TErrorStmt then
    CollectIncompleteFromExpr(TErrorStmt(AStmt).PartialExpr, AOut);
end;

procedure CollectIncompleteFromBlock(ABlock: TBlock; AOut: TList<TIncompleteMemberSite>);
var
  I: Int;
  M: TMethodDecl;
begin
  if ABlock = nil then
    Exit;
  for I := 0 to ABlock.ProcDecls.Count - 1 do
  begin
    M := TMethodDecl(ABlock.ProcDecls.Items[I]);
    CollectIncompleteFromBlock(M.Body, AOut);
  end;
  CollectIncompleteFromStmtList(ABlock.Stmts, AOut);
end;

procedure CollectIncompleteMembers(AUnit: TUnit; AProg: TProgram; AOut: TList<TIncompleteMemberSite>);
begin
  if AUnit <> nil then
  begin
    CollectIncompleteFromBlock(AUnit.IntfBlock, AOut);
    CollectIncompleteFromBlock(AUnit.ImplBlock, AOut);
  end
  else if AProg <> nil then
    CollectIncompleteFromBlock(AProg.Block, AOut);
end;

function TLspFrontend.DoParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
  ATextRev: Int64; ADefines: TStringList; AProvider: ISourceProvider): TFileSyntaxFacts;
var
  Lexer: TLexer;
  TokLexer: TLexer;
  Parser: TParser;
  UnitObj: TUnit;
  ProgObj: TProgram;
  IsUnitTop: Boolean;
  I: Int;
  Tok: TSyntaxToken;
  Trv: TSyntaxTrivia;
  LTok: TToken;
  LTrv: TLexTrivia;
  UEdge: TUsesEdge;
  Diag: TLspDiagnostic;
  RawDiag: TToolingDiagnostic;
  RawParseDiag: TParserDiagnostic;
begin
  FLock.Enter();
  try
    Result := TFileSyntaxFacts.Create(AFileId, AFilePath, ATextRev);

    Lexer := TLexer.Create(ASource, AFilePath);
    Lexer.ToolingMode := True;
    Lexer.SourceProvider := AProvider;
    if ADefines <> nil then
      Lexer.ApplyDefines(ADefines);

    { Pass 1: collect the token stream with a dedicated lexer, since the
      parser consumes its own lexer as it goes (BlaiseGuard pattern). }
    TokLexer := TLexer.Create(ASource, AFilePath);
    TokLexer.ToolingMode := True;
    TokLexer.SourceProvider := AProvider;
    if ADefines <> nil then
      TokLexer.ApplyDefines(ADefines);
    try
      repeat
        LTok := TokLexer.Next();
        Tok.Kind := ConvertTokenKind(LTok.Kind);
        Tok.Text := LTok.Value;
        Tok.RawText := LTok.RawText;
        Tok.Span.StartOffset := LTok.ByteStart;
        Tok.Span.EndOffset := LTok.ByteEnd;
        Tok.Line := LTok.Line;
        Tok.Col := LTok.Col;
        Tok.FromEmbed := False;
        Result.Tokens.Add(Tok);
      until LTok.Kind = tkEOF;
    finally
      TokLexer.Free();
    end;

    Parser := TParser.Create(Lexer);
    Parser.ToolingMode := True;

    UnitObj := nil;
    ProgObj := nil;
    try
      IsUnitTop := Parser.IsUnitTopLevel();
      Result.IsUnit := IsUnitTop;

      if IsUnitTop then
        UnitObj := Parser.ParseUnitTooling()
      else
        ProgObj := Parser.ParseTooling();

      for I := 0 to Lexer.Trivia.Count - 1 do
      begin
        LTrv := Lexer.Trivia[I];
        Trv.Kind := ConvertTriviaKind(LTrv.Kind);
        Trv.Span.StartOffset := LTrv.ByteStart;
        Trv.Span.EndOffset := LTrv.ByteEnd;
        Trv.Line := LTrv.Line;
        Trv.Col := LTrv.Col;
        Trv.Text := LTrv.Text;
        Result.Trivia.Add(Trv);
      end;

      for I := 0 to Parser.Diagnostics.Count - 1 do
      begin
        RawParseDiag := Parser.Diagnostics[I];
        Diag.FileId := AFileId;
        Diag.Message := RawParseDiag.Message;
        Diag.Severity := 1;
        Diag.Span := MakeByteSpan(RawParseDiag.StartOffset, RawParseDiag.EndOffset);
        Diag.Code := RawParseDiag.Code;
        Diag.Source := 'blaise';
        Result.Diagnostics.Add(Diag);
      end;

      if IsUnitTop and (UnitObj <> nil) then
      begin
        Result.ModuleName := UnitObj.Name;
        Result.ModuleNameSpan := MakeByteSpan(UnitObj.NameStart, UnitObj.NameEnd);
      end
      else if not IsUnitTop and (ProgObj <> nil) then
      begin
        Result.ModuleName := ProgObj.Name;
        Result.ModuleNameSpan := MakeByteSpan(ProgObj.NameStart, ProgObj.NameEnd);
      end;

      { Uses edges from the parsed unit's name lists. Per-use source spans
        are not exposed by the parser, so edges carry an empty span; the
        names and section match the batch unit loader. }
      if IsUnitTop and (UnitObj <> nil) then
      begin
        for I := 0 to UnitObj.UsedUnits.Count - 1 do
        begin
          UEdge.UnitName := UnitObj.UsedUnits[I];
          UEdge.Span := MakeByteSpan(0, 0);
          UEdge.IsInterfaceSection := True;
          Result.UsesEdges.Add(UEdge);
        end;
        for I := 0 to UnitObj.ImplUsedUnits.Count - 1 do
        begin
          UEdge.UnitName := UnitObj.ImplUsedUnits[I];
          UEdge.Span := MakeByteSpan(0, 0);
          UEdge.IsInterfaceSection := False;
          Result.UsesEdges.Add(UEdge);
        end;
      end
      else if (not IsUnitTop) and (ProgObj <> nil) then
      begin
        { Programs have a single uses clause feeding the main block. Record
          it as interface edges so the unit graph treats program callers
          as dependents: without this a dependency interface edit never
          re-analyses programs, leaving stale caller diagnostics,
          hover and definition behind. }
        for I := 0 to ProgObj.UsedUnits.Count - 1 do
        begin
          UEdge.UnitName := ProgObj.UsedUnits[I];
          UEdge.Span := MakeByteSpan(0, 0);
          UEdge.IsInterfaceSection := True;
          Result.UsesEdges.Add(UEdge);
        end;
      end;

      { Outline, folds and node spans are derived by the IDE layer from
        tokens (see Lsp.Ide.Outline), not by the parser. }
      CollectIncompleteMembers(UnitObj, ProgObj, Result.IncompleteMembers);

    finally
      if UnitObj <> nil then
        UnitObj.Free();
      if ProgObj <> nil then
        ProgObj.Free();
      Parser.Free();
      Lexer.Free();
    end;
  finally
    FLock.Leave();
  end;
end;

function TLspFrontend.DoAnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
  AContext: TCompilationContext; AProvider: ISourceProvider; ARev: Int64;
  AFileIdResolver: TFileIdResolver): TFileSemanticFacts;
var
  Lexer: TLexer;
  Parser: TParser;
  UnitObj: TUnit;
  ProgObj: TProgram;
  IsUnitTop: Boolean;
  Loader: TUnitLoader;
  Semantic: TSemanticAnalyser;
  ToolingFacts: TToolingFacts;
  I: Int;
  Decl: TSemanticDecl;
  Ref: TSemanticRef;
  TRel: TSemanticTypeRel;
  CEdge: TSemanticCallEdge;
  Diag: TLspDiagnostic;
  Hint: TMissingUnitFixHint;
  RawDecl: TToolingDecl;
  RawRef: TToolingRef;
  RawTRel: TToolingTypeRel;
  RawCEdge: TToolingCallEdge;
  RawDiag: TToolingDiagnostic;
  SearchPaths: TStringList;
  CtxId: string;
  UnitNm: string;
  Deps: TObjectList;
  TokenStarts: TLineTokenMap;
  FoundSpan: TByteSpan;
begin
  FLock.Enter();
  try
    Deps := nil;
    if AContext <> nil then
      CtxId := AContext.ContextId
    else
      CtxId := '';
    UnitNm := UpperCase(ChangeFileExt(ExtractFileName(AFilePath), ''));
    Result := TFileSemanticFacts.Create(AFileId, UnitNm, CtxId, ARev);

    Lexer := TLexer.Create(ASource, AFilePath);
    Lexer.ToolingMode := True;
    Lexer.SourceProvider := AProvider;
    if (AContext <> nil) and (AContext.Defines <> nil) then
      Lexer.ApplyDefines(AContext.Defines);

    Parser := TParser.Create(Lexer);
    Parser.ToolingMode := True;

    UnitObj := nil;
    ProgObj := nil;
    Loader := nil;
    Semantic := nil;
    ToolingFacts := nil;
    SearchPaths := nil;

    try
      IsUnitTop := Parser.IsUnitTopLevel();
      if IsUnitTop then
        UnitObj := Parser.ParseUnitTooling()
      else
        ProgObj := Parser.ParseTooling();

      SearchPaths := TStringList.Create();
      if AContext <> nil then
      begin
        if AContext.UnitPaths <> nil then
          SearchPaths.AddStrings(AContext.UnitPaths);
        if AContext.SourceDir <> '' then
          SearchPaths.Add(AContext.SourceDir);
        if AContext.TestSourceDir <> '' then
          SearchPaths.Add(AContext.TestSourceDir);
      end;
      { Standalone buffers outside any project context: fall back to the
        analysed file's own directory so sibling units resolve through disk
        or the open-buffer overlays. }
      if (AFilePath <> '') and
        (SearchPaths.IndexOf(ExtractFileDir(AFilePath)) < 0) then
        SearchPaths.Add(ExtractFileDir(AFilePath));

      if AContext <> nil then
        Loader := TUnitLoader.Create(SearchPaths, AContext.Defines)
      else
        Loader := TUnitLoader.Create(SearchPaths, nil);
      Loader.SourceProvider := AProvider;
      Deps := nil;
      try
        if IsUnitTop and (UnitObj <> nil) and
          ((UnitObj.UsedUnits.Count > 0) or (UnitObj.ImplUsedUnits.Count > 0)) then
          Deps := Loader.LoadAllForRoot(UnitObj)
        else if (not IsUnitTop) and (ProgObj <> nil) and (ProgObj.UsedUnits.Count > 0) then
          Deps := Loader.LoadAll(ProgObj.UsedUnits);
      except
        on E: ECircularDependency do
        begin
          Diag.FileId := AFileId;
          Diag.Message := 'Circular dependency detected: ' + E.Message;
          Diag.Severity := 1;
          Diag.Span := MakeByteSpan(0, 0);
          Diag.Code := 'circular-dependency';
          Diag.Source := 'blaise';
          Result.Diagnostics.Add(Diag);
        end;
        on E: EUnitNotFound do
        begin
          Diag.FileId := AFileId;
          Diag.Message := 'Unit not found: ' + E.Message;
          Diag.Severity := 1;
          Diag.Span := MakeByteSpan(0, 0);
          Diag.Code := 'unit-not-found';
          Diag.Source := 'blaise';
          Result.Diagnostics.Add(Diag);
        end;
      end;

      ToolingFacts := TToolingFacts.Create();
      Semantic := TSemanticAnalyser.Create();
      Semantic.ToolingFacts := ToolingFacts;
      Semantic.ToolingMode := True;
      Semantic.ToolingFileName := AFilePath;

      try
        { Analyse dependencies first so their interface symbols are visible
          to the root, mirroring the batch driver. Collected facts are value
          records, so dependency ASTs can be released afterwards. }
        if Deps <> nil then
        begin
          for I := 0 to Deps.Count - 1 do
          begin
            try
              Semantic.AnalyseUnitForExport(TUnit(Deps.Items[I]));
            except
              on E: ESemanticError do
              begin
                Diag.FileId := AFileId;
                Diag.Message := 'Semantic analysis error: ' + E.Message;
                Diag.Severity := 1;
                Diag.Span := MakeByteSpan(0, 0);
                Diag.Code := 'semantic-error';
                Diag.Source := 'blaise';
                Result.Diagnostics.Add(Diag);
              end;
            end;
          end;
        end;
        Semantic.AnalyseTooling(ProgObj, UnitObj);
      except
        on E: Exception do
        begin
          Diag.FileId := AFileId;
          Diag.Message := 'Semantic analysis error: ' + E.Message;
          Diag.Severity := 1;
          Diag.Span := MakeByteSpan(0, 0);
          Diag.Code := 'semantic-error';
          Diag.Source := 'blaise';
          Result.Diagnostics.Add(Diag);
        end;
      end;

      { Re-attach byte spans to semantic facts from the token starts.
        Facts whose position matches no token keep zero spans. }
      TokenStarts := TLineTokenMap.Create();
      try
        if AContext <> nil then
          CollectLineTokens(ASource, AFilePath, AContext.Defines, AProvider,
            TokenStarts)
        else
          CollectLineTokens(ASource, AFilePath, nil, AProvider,
            TokenStarts);

      for I := 0 to ToolingFacts.Decls.Count - 1 do
      begin
        RawDecl := ToolingFacts.Decls[I];
        Decl.DeclKey := RawDecl.DeclKey;
        if SameText(RawDecl.FileName, AFilePath) or (RawDecl.FileName = '') then
          Decl.FileId := AFileId
        else if AFileIdResolver <> nil then
          Decl.FileId := AFileIdResolver(RawDecl.FileName)
        else
          Decl.FileId := AFileId;
        Decl.UnitName := RawDecl.UnitName;
        Decl.OwnerName := RawDecl.OwnerName;
        Decl.Name := RawDecl.Name;
        Decl.Signature := RawDecl.Signature;
        Decl.TypeName := RawDecl.TypeName;
        Decl.DocComment := '';
        Decl.GenericOriginUnit := RawDecl.GenericOriginUnit;
        Decl.GenericOriginKey := RawDecl.GenericOriginKey;
        Decl.Kind := ConvertDeclKind(RawDecl.Kind);
        Decl.Visibility := ConvertVisibility(RawDecl.Visibility);
        Decl.IsInterfaceSection := RawDecl.IsInterfaceSection;
        Decl.IsStatic := RawDecl.IsStatic;
        Decl.IsVirtual := RawDecl.IsVirtual;
        Decl.IsOverride := RawDecl.IsOverride;
        Decl.IsExternal := RawDecl.IsExternal;
        Decl.IsFromArtifactOnly := False;
        Decl.Span := MakeByteSpan(0, 0);
        Decl.NameSpan := MakeByteSpan(0, 0);
        if FindDeclSpan(TokenStarts, RawDecl.Line,
          RawDecl.Name, FoundSpan) then
        begin
          Decl.NameSpan := FoundSpan;
          { Routine extents are not name spans: scope visibility and rank
            test containment against the routine body, which the tooling
            facts do not publish yet (AST nodes carry NameStart/NameEnd;
            wiring them through is compiler-side follow-up). Publishing a
            name span as the routine extent would wrongly hide its locals,
            so routine spans stay zero — the pre-bridge behaviour. }
          case RawDecl.Kind of
            tdkProcedure, tdkFunction, tdkMethod, tdkConstructor,
            tdkDestructor, tdkOperator:
              ;
          else
            Decl.Span := FoundSpan;
          end;
        end;
        Decl.Line := RawDecl.Line;
        Decl.Col := RawDecl.Col;
        Decl.ImplDeclKey := RawDecl.ImplDeclKey;
        Decl.IntfDeclKey := RawDecl.IntfDeclKey;
        Result.Decls.Add(Decl);
      end;

      for I := 0 to ToolingFacts.Refs.Count - 1 do
      begin
        RawRef := ToolingFacts.Refs[I];
        if SameText(RawRef.FileName, AFilePath) or (RawRef.FileName = '') then
          Ref.FileId := AFileId
        else if AFileIdResolver <> nil then
          Ref.FileId := AFileIdResolver(RawRef.FileName)
        else
          Ref.FileId := AFileId;
        Ref.UnitName := RawRef.UnitName;
        Ref.Name := RawRef.Name;
        Ref.TargetDeclKey := RawRef.TargetDeclKey;
        Ref.TargetUnit := RawRef.TargetUnit;
        Ref.TargetQualified := RawRef.TargetQualified;
        Ref.ExprTypeName := RawRef.ExprTypeName;
        Ref.ChosenOverloadKey := RawRef.ChosenOverloadKey;
        Ref.Kind := ConvertRefKind(RawRef.Kind);
        Ref.Span := MakeByteSpan(0, 0);
        if FindTokenSpan(TokenStarts, RawRef.Line, RawRef.Col,
          RawRef.Name, FoundSpan) then
          Ref.Span := FoundSpan;
        Ref.Line := RawRef.Line;
        Ref.Col := RawRef.Col;
        Ref.IsVirtualCall := RawRef.IsVirtualCall;
        Result.Refs.Add(Ref);
      end;

      for I := 0 to ToolingFacts.TypeRels.Count - 1 do
      begin
        RawTRel := ToolingFacts.TypeRels[I];
        TRel.SubTypeKey := RawTRel.SubTypeKey;
        TRel.SuperTypeKey := RawTRel.SuperTypeKey;
        TRel.SubName := RawTRel.SubName;
        TRel.SuperName := RawTRel.SuperName;
        TRel.UnitName := RawTRel.UnitName;
        TRel.IsInterfaceImpl := RawTRel.IsInterfaceImpl;
        Result.TypeRels.Add(TRel);
      end;

      for I := 0 to ToolingFacts.CallEdges.Count - 1 do
      begin
        RawCEdge := ToolingFacts.CallEdges[I];
        CEdge.CallerDeclKey := RawCEdge.CallerDeclKey;
        CEdge.CalleeDeclKey := RawCEdge.CalleeDeclKey;
        CEdge.FileId := AFileId;
        CEdge.UnitName := RawCEdge.UnitName;
        CEdge.Span := MakeByteSpan(0, 0);
        CEdge.Line := RawCEdge.Line;
        CEdge.Col := RawCEdge.Col;
        CEdge.IsVirtual := RawCEdge.IsVirtual;
        Result.CallEdges.Add(CEdge);
      end;

      for I := 0 to ToolingFacts.Diagnostics.Count - 1 do
      begin
        RawDiag := ToolingFacts.Diagnostics[I];
        Diag.FileId := AFileId;
        Diag.Message := RawDiag.Message;
        if RawDiag.Severity = tdsError then
          Diag.Severity := 1
        else if RawDiag.Severity = tdsWarning then
          Diag.Severity := 2
        else
          Diag.Severity := 3;
        Diag.Span := MakeByteSpan(0, 0);
        if FindTokenSpan(TokenStarts, RawDiag.Line, RawDiag.Col,
          '', FoundSpan) then
          Diag.Span := FoundSpan;
        Diag.Code := RawDiag.Code;
        Result.Diagnostics.Add(Diag);
      end;

      finally
        FreeLineTokenMap(TokenStarts);
      end;

      Result.ComputeInterfaceFingerprint();

    finally
      if SearchPaths <> nil then
        SearchPaths.Free();
      if ToolingFacts <> nil then
        ToolingFacts.Free();
      if Semantic <> nil then
        Semantic.Free();
      if Deps <> nil then
        Deps.Free();
      if Loader <> nil then
        Loader.Free();
      if UnitObj <> nil then
        UnitObj.Free();
      if ProgObj <> nil then
        ProgObj.Free();
      Parser.Free();
      Lexer.Free();
    end;
  finally
    FLock.Leave();
  end;
end;

function TLspFrontend.DoLoadArtifactInterface(const AObjectPath: string; ARev: Int64;
  AFileId: TFileId; AFileIdResolver: TFileIdResolver): TFileSemanticFacts;
var
  UFace: TUnitInterface;
  ToolingFacts: TToolingFacts;
  I: Int;
  RawDecl: TToolingDecl;
  Decl: TSemanticDecl;
  UnitNm: string;
begin
  FLock.Enter();
  try
    UnitNm := UpperCase(ChangeFileExt(ExtractFileName(AObjectPath), ''));
    Result := TFileSemanticFacts.Create(AFileId, UnitNm, '', ARev);
    Result.IsFromArtifactOnly := True;
    UFace := TryReadIfaceFile(AObjectPath);
    if UFace = nil then
      Exit;
    try
      ToolingFacts := TToolingFacts.Create();
      try
        IfaceSignaturesToFacts(UFace, ToolingFacts);
        for I := 0 to ToolingFacts.Decls.Count - 1 do
        begin
          RawDecl := ToolingFacts.Decls[I];
          Decl.DeclKey := RawDecl.DeclKey;
          Decl.FileId := AFileId;
          Decl.UnitName := RawDecl.UnitName;
          Decl.OwnerName := RawDecl.OwnerName;
          Decl.Name := RawDecl.Name;
          Decl.Signature := RawDecl.Signature;
          Decl.TypeName := RawDecl.TypeName;
          Decl.DocComment := '';
          Decl.GenericOriginUnit := RawDecl.GenericOriginUnit;
          Decl.GenericOriginKey := RawDecl.GenericOriginKey;
          Decl.Kind := ConvertDeclKind(RawDecl.Kind);
          Decl.Visibility := ConvertVisibility(RawDecl.Visibility);
          Decl.IsInterfaceSection := True;
          Decl.IsStatic := RawDecl.IsStatic;
          Decl.IsVirtual := RawDecl.IsVirtual;
          Decl.IsOverride := RawDecl.IsOverride;
          Decl.IsExternal := RawDecl.IsExternal;
          Decl.IsFromArtifactOnly := True;
          Decl.Span := MakeByteSpan(0, 0);
          Decl.NameSpan := MakeByteSpan(0, 0);
          Decl.Line := RawDecl.Line;
          Decl.Col := RawDecl.Col;
          Decl.ImplDeclKey := RawDecl.ImplDeclKey;
          Decl.IntfDeclKey := RawDecl.IntfDeclKey;
          Result.Decls.Add(Decl);
        end;
      finally
        ToolingFacts.Free();
      end;
    finally
      UFace.Free();
    end;

    Result.ComputeInterfaceFingerprint();
  finally
    FLock.Leave();
  end;
end;

static function TLspFrontend.ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
  ATextRev: Int64; ADefines: TStringList; AProvider: ISourceProvider): TFileSyntaxFacts;
begin
  Result := GetInstance().DoParseFileSyntax(AFileId, AFilePath, ASource, ATextRev, ADefines, AProvider);
end;

static function TLspFrontend.AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
  AContext: TCompilationContext; AProvider: ISourceProvider; ARev: Int64;
  AFileIdResolver: TFileIdResolver): TFileSemanticFacts;
begin
  Result := GetInstance().DoAnalyseFileSemantics(AFileId, AFilePath, ASource, AContext, AProvider, ARev, AFileIdResolver);
end;

static function TLspFrontend.LoadArtifactInterface(const AObjectPath: string; ARev: Int64;
  AFileId: TFileId; AFileIdResolver: TFileIdResolver): TFileSemanticFacts;
begin
  Result := GetInstance().DoLoadArtifactInterface(AObjectPath, ARev, AFileId, AFileIdResolver);
end;

initialization
  TLspFrontend.FInstance := nil;

finalization
  if TLspFrontend.FInstance <> nil then
  begin
    TLspFrontend.FInstance.Free();
    TLspFrontend.FInstance := nil;
  end;

end.
