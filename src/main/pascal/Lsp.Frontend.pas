{
  blaise-lsp - Compiler frontend adapter, ISourceProvider, and immutable fact extraction.
}
unit Lsp.Frontend;

interface

uses
  SysUtils, Classes, Generics.Collections,
  Lsp.Types, Lsp.Facts, Lsp.Project,
  uLexer, uParser, uAST, uUnitLoader, uSemantic, uToolingFacts,
  uUnitInterface, uUnitInterfaceIO, Streams;

type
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
    class function ConvertTokenKind(AKind: TTokenKind): TSyntaxTokenKind;
    class function ConvertTriviaKind(AKind: TTriviaKind): TSyntaxTriviaKind;
    class function ConvertDeclKind(AKind: TDeclKind): TSemanticDeclKind;
    class function ConvertVisibility(AVis: TVisibility): TSemanticVisibility;
    class function ConvertRefKind(AKind: TRefKind): TSemanticRefKind;
  public
    class function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList; AProvider: ISourceProvider): TFileSyntaxFacts;

    class function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext; AProvider: ISourceProvider; ARev: Int64;
      AFileIdResolver: TFunc<string, TFileId>): TFileSemanticFacts;

    class function LoadArtifactInterface(const AObjectPath: string; ARev: Int64;
      AFileId: TFileId; AFileIdResolver: TFunc<string, TFileId>): TFileSemanticFacts;
  end;

implementation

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
  Norm := NormalizeProjectPath(APath);
  FOoverlays[Norm] := AContent;
  FOoverlays[APath] := AContent;
end;

procedure TSnapshotSourceProvider.RemoveOverlay(const APath: string);
var
  Norm: string;
begin
  Norm := NormalizeProjectPath(APath);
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
  Norm := NormalizeProjectPath(APath);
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
begin
  Norm := NormalizeProjectPath(APath);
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
      AContent := Stream.ReadAllText();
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

class function TLspFrontend.ConvertTokenKind(AKind: TTokenKind): TSyntaxTokenKind;
begin
  case AKind of
    tkKeyword, tkPasKeyword: Result := stkKeyword;
    tkIdentifier: Result := stkIdentifier;
    tkInteger, tkReal, tkHexNumber: Result := stkNumber;
    tkString, tkCharLiteral: Result := stkString;
    tkOperator, tkAssign: Result := stkOperator;
    tkLParen, tkRParen, tkLBracket, tkRBracket, tkLBrace, tkRBrace,
    tkComma, tkSemi, tkColon, tkDot, tkAt, tkCaret: Result := stkPunctuation;
    tkAsmToken: Result := stkAsmBlock;
    tkEOF: Result := stkEOF;
  else
    Result := stkIdentifier;
  end;
end;

class function TLspFrontend.ConvertTriviaKind(AKind: TTriviaKind): TSyntaxTriviaKind;
begin
  case AKind of
    trkSpace: Result := strkWhitespace;
    trkLineBreak: Result := strkLineEnding;
    trkComment: Result := strkComment;
    trkDirective: Result := strkDirective;
    trkInactive: Result := strkInactiveSource;
  else
    Result := strkComment;
  end;
end;

class function TLspFrontend.ConvertDeclKind(AKind: TDeclKind): TSemanticDeclKind;
begin
  case AKind of
    dkUnit: Result := sdkUnit;
    dkProgram: Result := sdkProgram;
    dkType: Result := sdkType;
    dkClass: Result := sdkClass;
    dkRecord: Result := sdkRecord;
    dkInterface: Result := sdkInterface;
    dkEnum: Result := sdkEnum;
    dkEnumMember: Result := sdkEnumMember;
    dkField: Result := sdkField;
    dkProperty: Result := sdkProperty;
    dkMethod: Result := sdkMethod;
    dkConstructor: Result := sdkConstructor;
    dkDestructor: Result := sdkDestructor;
    dkOperator: Result := sdkOperator;
    dkProcedure: Result := sdkProcedure;
    dkFunction: Result := sdkFunction;
    dkParam: Result := sdkParam;
    dkLocalVar: Result := sdkLocalVar;
    dkGlobalVar: Result := sdkGlobalVar;
    dkThreadVar: Result := sdkThreadVar;
    dkConst: Result := sdkConst;
  else
    Result := sdkType;
  end;
end;

class function TLspFrontend.ConvertVisibility(AVis: TVisibility): TSemanticVisibility;
begin
  case AVis of
    visPublic: Result := svPublic;
    visPrivate: Result := svPrivate;
    visProtected: Result := svProtected;
    visPublished: Result := svPublished;
    visStrictPrivate: Result := svStrictPrivate;
    visStrictProtected: Result := svStrictProtected;
  else
    Result := svPublic;
  end;
end;

class function TLspFrontend.ConvertRefKind(AKind: TRefKind): TSemanticRefKind;
begin
  case AKind of
    rkRead: Result := srkRead;
    rkWrite: Result := srkWrite;
    rkCall: Result := srkCall;
    rkTypeRef: Result := srkTypeRef;
    rkMemberAccess: Result := srkMemberAccess;
    rkUnitRef: Result := srkUnitRef;
    rkUnresolved: Result := srkUnresolved;
    rkAmbiguous: Result := srkAmbiguous;
  else
    Result := srkRead;
  end;
end;

class function TLspFrontend.ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
  ATextRev: Int64; ADefines: TStringList; AProvider: ISourceProvider): TFileSyntaxFacts;
var
  Lexer: TLexer;
  Parser: TParser;
  UnitObj: TUnit;
  ProgObj: TProgram;
  IsUnitTop: Boolean;
  I: Int;
  Tok: TSyntaxToken;
  Trv: TSyntaxTrivia;
  LTok: TToken;
  LTrv: TTrivia;
  UEdge: TUsesEdge;
  Diag: TLspDiagnostic;
  Fold: TSyntaxFold;
  NodeSpan: TSyntaxNodeSpan;
  IncMember: TIncompleteMemberSite;
  OutlineStr: string;
begin
  Result := TFileSyntaxFacts.Create(AFileId, AFilePath, ATextRev);

  Lexer := TLexer.Create(ASource, AFilePath);
  Lexer.ToolingMode := True;
  Lexer.SourceProvider := AProvider;
  if ADefines <> nil then
    Lexer.ApplyDefines(ADefines);

  Parser := TParser.Create(Lexer);
  Parser.ToolingMode := True;

  UnitObj := nil;
  ProgObj := nil;
  try
    { Determine if unit or program }
    IsUnitTop := Parser.IsUnitTopLevel();
    Result.IsUnit := IsUnitTop;

    if IsUnitTop then
      UnitObj := Parser.ParseUnitTooling()
    else
      ProgObj := Parser.ParseTooling();

    { Capture tokens }
    for I := 0 to Lexer.Tokens.Count - 1 do
    begin
      LTok := Lexer.Tokens[I];
      Tok.Kind := ConvertTokenKind(LTok.Kind);
      Tok.Text := LTok.Value;
      Tok.RawText := LTok.RawValue;
      Tok.Span.StartByte := LTok.StartByte;
      Tok.Span.EndByte := LTok.EndByte;
      Tok.Line := LTok.Line;
      Tok.Col := LTok.Col;
      Tok.FromEmbed := LTok.FromEmbed;
      Result.Tokens.Add(Tok);
    end;

    { Capture trivia }
    for I := 0 to Lexer.Trivia.Count - 1 do
    begin
      LTrv := Lexer.Trivia[I];
      Trv.Kind := ConvertTriviaKind(LTrv.Kind);
      Trv.Span.StartByte := LTrv.StartByte;
      Trv.Span.EndByte := LTrv.EndByte;
      Trv.Line := LTrv.Line;
      Trv.Col := LTrv.Col;
      Trv.Text := LTrv.Text;
      Result.Trivia.Add(Trv);
    end;

    { Capture parser diagnostics }
    for I := 0 to Parser.Diagnostics.Count - 1 do
    begin
      Diag := Parser.Diagnostics[I];
      Result.Diagnostics.Add(Diag);
    end;

    { Extract module name and span }
    if IsUnitTop and (UnitObj <> nil) then
    begin
      Result.ModuleName := UnitObj.Name;
      Result.ModuleNameSpan := UnitObj.NameSpan;
    end
    else if not IsUnitTop and (ProgObj <> nil) then
    begin
      Result.ModuleName := ProgObj.Name;
      Result.ModuleNameSpan := ProgObj.NameSpan;
    end;

    { Extract uses edges }
    if IsUnitTop and (UnitObj <> nil) then
    begin
      for I := 0 to UnitObj.InterfaceUses.Count - 1 do
      begin
        UEdge := UnitObj.InterfaceUses[I];
        Result.UsesEdges.Add(UEdge);
      end;
      for I := 0 to UnitObj.ImplementationUses.Count - 1 do
      begin
        UEdge := UnitObj.ImplementationUses[I];
        Result.UsesEdges.Add(UEdge);
      end;
    end;

    { Extract outline decls, folds, node spans, incomplete members }
    { (Populated from Parser / AST tooling collectors) }
    for I := 0 to Parser.OutlineDecls.Count - 1 do
    begin
      OutlineStr := Parser.OutlineDecls[I];
      Result.OutlineDecls.Add(OutlineStr);
    end;

    for I := 0 to Parser.Folds.Count - 1 do
    begin
      Fold := Parser.Folds[I];
      Result.Folds.Add(Fold);
    end;

    for I := 0 to Parser.NodeSpans.Count - 1 do
    begin
      NodeSpan := Parser.NodeSpans[I];
      Result.NodeSpans.Add(NodeSpan);
    end;

    for I := 0 to Parser.IncompleteMembers.Count - 1 do
    begin
      IncMember := Parser.IncompleteMembers[I];
      Result.IncompleteMembers.Add(IncMember);
    end;

  finally
    if UnitObj <> nil then
      UnitObj.Free();
    if ProgObj <> nil then
      ProgObj.Free();
    Parser.Free();
    Lexer.Free();
  end;
end;

class function TLspFrontend.AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
  AContext: TCompilationContext; AProvider: ISourceProvider; ARev: Int64;
  AFileIdResolver: TFunc<string, TFileId>): TFileSemanticFacts;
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
  RawHint: TToolingMissingUnitHint;
  SearchPaths: TStringList;
begin
  Result := TFileSemanticFacts.Create(AFileId, AFilePath, ARev);

  Lexer := TLexer.Create(ASource, AFilePath);
  Lexer.ToolingMode := True;
  Lexer.SourceProvider := AProvider;
  if AContext.Defines <> nil then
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
    if AContext.UnitPaths <> nil then
      SearchPaths.AddStrings(AContext.UnitPaths);
    if AContext.SourceDir <> '' then
      SearchPaths.Add(AContext.SourceDir);
    if AContext.TestSourceDir <> '' then
      SearchPaths.Add(AContext.TestSourceDir);

    Loader := TUnitLoader.Create();
    Loader.SourceProvider := AProvider;
    Loader.UnitPaths := SearchPaths;
    if AContext.Defines <> nil then
      Loader.Defines := AContext.Defines;

    { Load dependencies and catch circular dependencies / unit not found }
    try
      Loader.LoadDependencies(UnitObj, ProgObj);
    except
      on E: ECircularDependency do
      begin
        { Record structured cycle diagnostic }
        Diag.FileId := AFileId;
        Diag.Message := 'Circular dependency detected: ' + E.Message;
        Diag.Severity := 1; { Error }
        Diag.Span := E.Span;
        Diag.Code := 'circular-dependency';
        Result.Diagnostics.Add(Diag);
      end;
      on E: EUnitNotFound do
      begin
        Diag.FileId := AFileId;
        Diag.Message := 'Unit not found: ' + E.Message;
        Diag.Severity := 1;
        Diag.Span := E.Span;
        Diag.Code := 'unit-not-found';
        Result.Diagnostics.Add(Diag);
      end;
    end;

    ToolingFacts := TToolingFacts.Create();
    Semantic := TSemanticAnalyser.Create();
    Semantic.ToolingFacts := ToolingFacts;
    Semantic.ToolingMode := True;
    Semantic.ToolingFileName := AFilePath;
    Semantic.Loader := Loader;

    { Import prebuilt ifaces and analyze }
    try
      Semantic.AnalyseTooling(ProgObj, UnitObj);
    except
      on E: Exception do
      begin
        Diag.FileId := AFileId;
        Diag.Message := 'Semantic analysis error: ' + E.Message;
        Diag.Severity := 1;
        Diag.Span := MakeByteSpan(0, 0);
        Diag.Code := 'semantic-error';
        Result.Diagnostics.Add(Diag);
      end;
    end;

    { Copy ToolingFacts into TFileSemanticFacts }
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
      Decl.DocComment := RawDecl.DocComment;
      Decl.GenericOriginUnit := RawDecl.GenericOriginUnit;
      Decl.GenericOriginKey := RawDecl.GenericOriginKey;
      Decl.Kind := ConvertDeclKind(RawDecl.Kind);
      Decl.Visibility := ConvertVisibility(RawDecl.Visibility);
      Decl.IsInterfaceSection := RawDecl.IsInterfaceSection;
      Decl.IsStatic := RawDecl.IsStatic;
      Decl.IsVirtual := RawDecl.IsVirtual;
      Decl.IsOverride := RawDecl.IsOverride;
      Decl.IsExternal := RawDecl.IsExternal;
      Decl.IsFromArtifactOnly := RawDecl.IsFromArtifactOnly;
      Decl.Span := RawDecl.Span;
      Decl.NameSpan := RawDecl.NameSpan;
      Decl.Line := RawDecl.Line;
      Decl.Col := RawDecl.Col;
      Decl.ImplDeclKey := RawDecl.ImplDeclKey;
      Decl.IntfDeclKey := RawDecl.IntfDeclKey;
      Result.Decls.Add(Decl);
    end;

    for I := 0 to ToolingFacts.Refs.Count - 1 do
    begin
      RawRef := ToolingFacts.Refs[I];
      Ref.FileId := AFileId;
      Ref.UnitName := RawRef.UnitName;
      Ref.Name := RawRef.Name;
      Ref.TargetDeclKey := RawRef.TargetDeclKey;
      Ref.TargetUnit := RawRef.TargetUnit;
      Ref.TargetQualified := RawRef.TargetQualified;
      Ref.ExprTypeName := RawRef.ExprTypeName;
      Ref.ChosenOverloadKey := RawRef.ChosenOverloadKey;
      Ref.Kind := ConvertRefKind(RawRef.Kind);
      Ref.Span := RawRef.Span;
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
      CEdge.Span := RawCEdge.Span;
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
      Diag.Severity := RawDiag.Severity;
      Diag.Span := RawDiag.Span;
      Diag.Code := RawDiag.Code;
      Result.Diagnostics.Add(Diag);
    end;

    for I := 0 to ToolingFacts.MissingUnitHints.Count - 1 do
    begin
      RawHint := ToolingFacts.MissingUnitHints[I];
      Hint.FileId := AFileId;
      Hint.Span := RawHint.Span;
      Hint.SymbolName := RawHint.SymbolName;
      Hint.UnitName := RawHint.UnitName;
      Result.MissingUnitHints.Add(Hint);
    end;

    Result.ComputeInterfaceFingerprint();

  finally
    if SearchPaths <> nil then
      SearchPaths.Free();
    if ToolingFacts <> nil then
      ToolingFacts.Free();
    if Semantic <> nil then
      Semantic.Free();
    if Loader <> nil then
      Loader.Free();
    if UnitObj <> nil then
      UnitObj.Free();
    if ProgObj <> nil then
      ProgObj.Free();
    Parser.Free();
    Lexer.Free();
  end;
end;

class function TLspFrontend.LoadArtifactInterface(const AObjectPath: string; ARev: Int64;
  AFileId: TFileId; AFileIdResolver: TFunc<string, TFileId>): TFileSemanticFacts;
var
  Reader: TUnitInterfaceReader;
  UFace: TUnitInterface;
  I: Int;
  RawDecl: TToolingDecl;
  Decl: TSemanticDecl;
begin
  Result := TFileSemanticFacts.Create(AFileId, AObjectPath, ARev);
  Reader := TUnitInterfaceReader.Create();
  try
    UFace := Reader.ReadFromFile(AObjectPath);
    if UFace <> nil then
    try
      for I := 0 to UFace.ToolingDecls.Count - 1 do
      begin
        RawDecl := UFace.ToolingDecls[I];
        Decl.DeclKey := RawDecl.DeclKey;
        Decl.FileId := AFileId;
        Decl.UnitName := RawDecl.UnitName;
        Decl.OwnerName := RawDecl.OwnerName;
        Decl.Name := RawDecl.Name;
        Decl.Signature := RawDecl.Signature;
        Decl.TypeName := RawDecl.TypeName;
        Decl.DocComment := RawDecl.DocComment;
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
        Decl.Span := RawDecl.Span;
        Decl.NameSpan := RawDecl.NameSpan;
        Decl.Line := RawDecl.Line;
        Decl.Col := RawDecl.Col;
        Decl.ImplDeclKey := RawDecl.ImplDeclKey;
        Decl.IntfDeclKey := RawDecl.IntfDeclKey;
        Result.Decls.Add(Decl);
      end;
    finally
      UFace.Free();
    end;
  finally
    Reader.Free();
  end;

  Result.ComputeInterfaceFingerprint();
end;

end.
