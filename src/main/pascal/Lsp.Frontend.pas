{
  blaise-lsp - Compiler frontend adapter, ISourceProvider, and immutable fact extraction.
}
unit Lsp.Frontend;

interface

uses
  SysUtils, Classes, Generics.Collections,
  Lsp.Types, Lsp.Facts, Lsp.Project, Lsp.Text,
  uLexer, uParser, uAST, uUnitLoader, uSemantic, uToolingFacts,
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
    class var FInstance: TLspFrontend;
    class function GetInstance: TLspFrontend;
  public
    constructor Create;
    destructor Destroy; override;

    class function ConvertTokenKind(AKind: TTokenKind): TSyntaxTokenKind;
    class function ConvertTriviaKind(AKind: TLexTriviaKind): TSyntaxTriviaKind;
    class function ConvertDeclKind(AKind: TToolingDeclKind): TSemanticDeclKind;
    class function ConvertVisibility(AVis: TMemberVisibility): TSemanticVisibility;
    class function ConvertRefKind(AKind: TToolingRefKind): TSemanticRefKind;

    function DoParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList; AProvider: ISourceProvider): TFileSyntaxFacts;

    function DoAnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext; AProvider: ISourceProvider; ARev: Int64;
      AFileIdResolver: TFileIdResolver): TFileSemanticFacts;

    function DoLoadArtifactInterface(const AObjectPath: string; ARev: Int64;
      AFileId: TFileId; AFileIdResolver: TFileIdResolver): TFileSemanticFacts;

    { Static facades protected by monitor / lock }
    class function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList; AProvider: ISourceProvider): TFileSyntaxFacts;

    class function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext; AProvider: ISourceProvider; ARev: Int64;
      AFileIdResolver: TFileIdResolver): TFileSemanticFacts;

    class function LoadArtifactInterface(const AObjectPath: string; ARev: Int64;
      AFileId: TFileId; AFileIdResolver: TFileIdResolver): TFileSemanticFacts;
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
        repeat
          BytesRead := Stream.Read(@Buf[0], SizeOf(Buf));
          if BytesRead > 0 then
            SB.Append(TEncoding.UTF8.GetString(Buf, 0, BytesRead));
        until BytesRead <= 0;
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

class function TLspFrontend.GetInstance: TLspFrontend;
begin
  if FInstance = nil then
    FInstance := TLspFrontend.Create();
  Result := FInstance;
end;

class function TLspFrontend.ConvertTokenKind(AKind: TTokenKind): TSyntaxTokenKind;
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

class function TLspFrontend.ConvertTriviaKind(AKind: TLexTriviaKind): TSyntaxTriviaKind;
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

class function TLspFrontend.ConvertDeclKind(AKind: TToolingDeclKind): TSemanticDeclKind;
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

class function TLspFrontend.ConvertVisibility(AVis: TMemberVisibility): TSemanticVisibility;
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

class function TLspFrontend.ConvertRefKind(AKind: TToolingRefKind): TSemanticRefKind;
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

function TLspFrontend.DoParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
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
  LTrv: TLexTrivia;
  UEdge: TUsesEdge;
  Diag: TLspDiagnostic;
  Fold: TSyntaxFold;
  NodeSpan: TSyntaxNodeSpan;
  IncMember: TIncompleteMemberSite;
  OutlineStr: string;
  RawDiag: TToolingDiagnostic;
begin
  FLock.Enter();
  try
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
      IsUnitTop := Parser.IsUnitTopLevel();
      Result.IsUnit := IsUnitTop;

      if IsUnitTop then
        UnitObj := Parser.ParseUnitTooling()
      else
        ProgObj := Parser.ParseTooling();

      for I := 0 to Lexer.Tokens.Count - 1 do
      begin
        LTok := Lexer.Tokens[I];
        Tok.Kind := ConvertTokenKind(LTok.Kind);
        Tok.Text := LTok.Value;
        Tok.RawText := LTok.RawValue;
        Tok.Span.StartByte := LTok.ByteStart;
        Tok.Span.EndByte := LTok.ByteEnd;
        Tok.Line := LTok.Line;
        Tok.Col := LTok.Col;
        Tok.FromEmbed := LTok.FromEmbed;
        Result.Tokens.Add(Tok);
      end;

      for I := 0 to Lexer.Trivia.Count - 1 do
      begin
        LTrv := Lexer.Trivia[I];
        Trv.Kind := ConvertTriviaKind(LTrv.Kind);
        Trv.Span.StartByte := LTrv.ByteStart;
        Trv.Span.EndByte := LTrv.ByteEnd;
        Trv.Line := LTrv.Line;
        Trv.Col := LTrv.Col;
        Trv.Text := LTrv.Text;
        Result.Trivia.Add(Trv);
      end;

      for I := 0 to Parser.ToolingDiagnostics.Count - 1 do
      begin
        RawDiag := Parser.ToolingDiagnostics[I];
        Diag.FileId := AFileId;
        Diag.Message := RawDiag.Message;
        if RawDiag.Severity = tdsError then
          Diag.Severity := 1
        else if RawDiag.Severity = tdsWarning then
          Diag.Severity := 2
        else
          Diag.Severity := 3;
        Diag.Span := MakeByteSpan(0, 0);
        Diag.Code := RawDiag.Code;
        Result.Diagnostics.Add(Diag);
      end;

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
  RawHint: TToolingMissingUnitHint;
  SearchPaths: TStringList;
begin
  FLock.Enter();
  try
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

      try
        Loader.LoadDependencies(UnitObj, ProgObj);
      except
        on E: ECircularDependency do
        begin
          Diag.FileId := AFileId;
          Diag.Message := 'Circular dependency detected: ' + E.Message;
          Diag.Severity := 1;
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
        Decl.IsInterfaceSection := RawDecl.IsInterfaceSection;
        Decl.IsStatic := RawDecl.IsStatic;
        Decl.IsVirtual := RawDecl.IsVirtual;
        Decl.IsOverride := RawDecl.IsOverride;
        Decl.IsExternal := RawDecl.IsExternal;
        Decl.IsFromArtifactOnly := False;
        Decl.Span := MakeByteSpan(0, 0);
        Decl.NameSpan := MakeByteSpan(0, 0);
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
        Ref.Span := MakeByteSpan(0, 0);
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
        Diag.Code := RawDiag.Code;
        Result.Diagnostics.Add(Diag);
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
  finally
    FLock.Leave();
  end;
end;

function TLspFrontend.DoLoadArtifactInterface(const AObjectPath: string; ARev: Int64;
  AFileId: TFileId; AFileIdResolver: TFileIdResolver): TFileSemanticFacts;
var
  Reader: TUnitInterfaceReader;
  UFace: TUnitInterface;
  I: Int;
  RawDecl: TToolingDecl;
  Decl: TSemanticDecl;
begin
  FLock.Enter();
  try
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
        UFace.Free();
      end;
    finally
      Reader.Free();
    end;

    Result.ComputeInterfaceFingerprint();
  finally
    FLock.Leave();
  end;
end;

class function TLspFrontend.ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
  ATextRev: Int64; ADefines: TStringList; AProvider: ISourceProvider): TFileSyntaxFacts;
begin
  Result := GetInstance().DoParseFileSyntax(AFileId, AFilePath, ASource, ATextRev, ADefines, AProvider);
end;

class function TLspFrontend.AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
  AContext: TCompilationContext; AProvider: ISourceProvider; ARev: Int64;
  AFileIdResolver: TFileIdResolver): TFileSemanticFacts;
begin
  Result := GetInstance().DoAnalyseFileSemantics(AFileId, AFilePath, ASource, AContext, AProvider, ARev, AFileIdResolver);
end;

class function TLspFrontend.LoadArtifactInterface(const AObjectPath: string; ARev: Int64;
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
