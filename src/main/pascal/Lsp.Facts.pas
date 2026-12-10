{
  blaise-lsp - Immutable ARC-owned syntax & semantic fact tables.
  Produced by Lsp.Frontend, cached/snapshotted by Lsp.Analysis, and queried
  by Lsp.Ide.* with zero dependency on JSON or compiler AST/scope lifetimes.
}
unit Lsp.Facts;

interface

uses
  SysUtils, Classes, Generics.Collections, Lsp.Types;

type
  { Syntax token category (decoupled from uLexer.TTokenKind for IDE consumers). }
  TSyntaxTokenKind = (
    stkKeyword,
    stkIdentifier,
    stkNumber,
    stkString,
    stkOperator,
    stkPunctuation,
    stkAsmBlock,
    stkEOF
  );

  TSyntaxToken = record
    Kind:       TSyntaxTokenKind;
    Text:       string;      { parsed value }
    RawText:    string;      { original source spelling }
    Span:       TByteSpan;   { half-open UTF-8 byte range }
    Line:       Int;         { 1-based line }
    Col:        Int;         { 1-based col }
    FromEmbed:  Boolean;
  end;

  TSyntaxTriviaKind = (
    strkWhitespace,
    strkLineEnding,
    strkComment,
    strkDirective,
    strkInactiveSource
  );

  TSyntaxTrivia = record
    Kind: TSyntaxTriviaKind;
    Span: TByteSpan;
    Line: Int;
    Col:  Int;
    Text: string;
  end;

  TEmbedAssetRef = record
    DirectiveSpan: TByteSpan;
    AssetPath:     string;
    IsStringEmbed: Boolean;
  end;

  TUsesEdge = record
    UnitName:           string;
    Span:               TByteSpan;
    IsInterfaceSection: Boolean;
  end;

  { Recovered incomplete member access (e.g. `Customer.`) for completion. }
  TIncompleteMemberSite = record
    DotSpan:      TByteSpan;
    ReceiverName: string;
    ReceiverSpan: TByteSpan;
  end;

  { Folding region captured from syntax + trivia. }
  TFoldKind = (fkRegion, fkComment, fkImports);

  TSyntaxFold = record
    StartLine: Int;   { 0-based }
    EndLine:   Int;   { 0-based }
    Kind:      TFoldKind;
  end;

  { Enclosing syntax span for selectionRange growth. }
  TSyntaxNodeSpan = record
    Span: TByteSpan;
    Kind: string;     { 'unit','program','type','method','block','stmt','expr','ident' }
  end;

  { Immutable syntax facts for one file revision + lexical config. }
  TFileSyntaxFacts = class
  public
    FileId:            TFileId;
    FilePath:          string;
    TextRevision:      Int64;
    ConfigHash:        string;
    IsUnit:            Boolean;
    ModuleName:        string;
    ModuleNameSpan:    TByteSpan;
    Tokens:            TList<TSyntaxToken>;
    Trivia:            TList<TSyntaxTrivia>;
    UsesEdges:         TList<TUsesEdge>;
    EmbedAssets:       TList<TEmbedAssetRef>;
    IncompleteMembers: TList<TIncompleteMemberSite>;
    Folds:             TList<TSyntaxFold>;
    NodeSpans:         TList<TSyntaxNodeSpan>;
    Diagnostics:       TList<TLspDiagnostic>;
    { Lightweight outline declarations available immediately on file open
      even before project/semantic analysis completes. }
    OutlineDecls:      TList<string>; { 'Kind|Owner|Name|StartByte|EndByte|NameStart|NameEnd|Line' }
    constructor Create(AFileId: TFileId; const AFilePath: string; ATextRev: Int64);
    destructor Destroy; override;
  end;

  { Immutable semantic declaration fact (no AST/TSymbol pointers). }
  TSemanticDeclKind = (
    sdkUnit, sdkProgram, sdkType, sdkClass, sdkRecord, sdkInterface,
    sdkEnum, sdkEnumMember, sdkField, sdkProperty, sdkMethod,
    sdkConstructor, sdkDestructor, sdkOperator, sdkProcedure, sdkFunction,
    sdkParam, sdkLocalVar, sdkGlobalVar, sdkThreadVar, sdkConst
  );

  TSemanticVisibility = (
    svPublic, svPrivate, svProtected, svPublished,
    svStrictPrivate, svStrictProtected
  );

  TSemanticDecl = record
    DeclKey:            string;
    FileId:             TFileId;
    UnitName:           string;
    OwnerName:          string;
    Name:               string;
    Signature:          string;
    TypeName:           string;
    DocComment:         string;
    GenericOriginUnit:  string;
    GenericOriginKey:   string;
    Kind:               TSemanticDeclKind;
    Visibility:         TSemanticVisibility;
    IsInterfaceSection: Boolean;
    IsStatic:           Boolean;
    IsVirtual:          Boolean;
    IsOverride:         Boolean;
    IsExternal:         Boolean;
    IsFromArtifactOnly: Boolean; { True when sourced from .o/.bif with no .pas }
    Span:               TByteSpan;
    NameSpan:           TByteSpan;
    Line:               Int;
    Col:                Int;
    ImplDeclKey:        string;
    IntfDeclKey:        string;
  end;

  TSemanticRefKind = (
    srkRead, srkWrite, srkCall, srkTypeRef, srkMemberAccess,
    srkUnitRef, srkUnresolved, srkAmbiguous
  );

  TSemanticRef = record
    FileId:            TFileId;
    UnitName:          string;
    Name:              string;
    TargetDeclKey:     string;
    TargetUnit:        string;
    TargetQualified:   string;
    ExprTypeName:      string;
    ChosenOverloadKey: string;
    Kind:              TSemanticRefKind;
    Span:              TByteSpan;
    Line:              Int;
    Col:               Int;
    IsVirtualCall:     Boolean;
  end;

  TSemanticTypeRel = record
    SubTypeKey:      string;
    SuperTypeKey:    string;
    SubName:         string;
    SuperName:       string;
    UnitName:        string;
    IsInterfaceImpl: Boolean;
  end;

  TSemanticCallEdge = record
    CallerDeclKey: string;
    CalleeDeclKey: string;
    FileId:        TFileId;
    UnitName:      string;
    Span:          TByteSpan;
    Line:          Int;
    Col:           Int;
    IsVirtual:     Boolean;
  end;

  { Structured missing-unit diagnostic metadata for code actions. }
  TMissingUnitFixHint = record
    FileId:     TFileId;
    Span:       TByteSpan;
    SymbolName: string;
    UnitName:   string;
  end;

  { Immutable semantic facts for one analysed unit/file in a compilation context. }
  TFileSemanticFacts = class
  public
    FileId:               TFileId;
    UnitName:             string;
    ContextId:            string;
    AnalysisRevision:     Int64;
    InterfaceFingerprint: string;  { hash of exported interface decls/signatures/consts/generics }
    IsFromArtifactOnly:   Boolean;
    Decls:                TList<TSemanticDecl>;
    Refs:                 TList<TSemanticRef>;
    TypeRels:             TList<TSemanticTypeRel>;
    CallEdges:            TList<TSemanticCallEdge>;
    Diagnostics:          TList<TLspDiagnostic>;
    MissingUnitHints:     TList<TMissingUnitFixHint>;
    constructor Create(AFileId: TFileId; const AUnitName, AContextId: string; ARev: Int64);
    destructor Destroy; override;
    function FindDeclByKey(const AKey: string; out ADecl: TSemanticDecl): Boolean;
    procedure ComputeInterfaceFingerprint;
  end;

implementation

constructor TFileSyntaxFacts.Create(AFileId: TFileId; const AFilePath: string; ATextRev: Int64);
begin
  inherited Create();
  FileId := AFileId;
  FilePath := AFilePath;
  TextRevision := ATextRev;
  ConfigHash := '';
  IsUnit := False;
  ModuleName := '';
  ModuleNameSpan := MakeByteSpan(0, 0);
  Tokens := TList<TSyntaxToken>.Create();
  Trivia := TList<TSyntaxTrivia>.Create();
  UsesEdges := TList<TUsesEdge>.Create();
  EmbedAssets := TList<TEmbedAssetRef>.Create();
  IncompleteMembers := TList<TIncompleteMemberSite>.Create();
  Folds := TList<TSyntaxFold>.Create();
  NodeSpans := TList<TSyntaxNodeSpan>.Create();
  Diagnostics := TList<TLspDiagnostic>.Create();
  OutlineDecls := TList<string>.Create();
end;

destructor TFileSyntaxFacts.Destroy;
begin
  OutlineDecls.Free();
  Diagnostics.Free();
  NodeSpans.Free();
  Folds.Free();
  IncompleteMembers.Free();
  EmbedAssets.Free();
  UsesEdges.Free();
  Trivia.Free();
  Tokens.Free();
  inherited Destroy();
end;

constructor TFileSemanticFacts.Create(AFileId: TFileId; const AUnitName, AContextId: string; ARev: Int64);
begin
  inherited Create();
  FileId := AFileId;
  UnitName := AUnitName;
  ContextId := AContextId;
  AnalysisRevision := ARev;
  InterfaceFingerprint := '';
  IsFromArtifactOnly := False;
  Decls := TList<TSemanticDecl>.Create();
  Refs := TList<TSemanticRef>.Create();
  TypeRels := TList<TSemanticTypeRel>.Create();
  CallEdges := TList<TSemanticCallEdge>.Create();
  Diagnostics := TList<TLspDiagnostic>.Create();
  MissingUnitHints := TList<TMissingUnitFixHint>.Create();
end;

destructor TFileSemanticFacts.Destroy;
begin
  MissingUnitHints.Free();
  Diagnostics.Free();
  CallEdges.Free();
  TypeRels.Free();
  Refs.Free();
  Decls.Free();
  inherited Destroy();
end;

function TFileSemanticFacts.FindDeclByKey(const AKey: string; out ADecl: TSemanticDecl): Boolean;
var
  I: Int;
begin
  Result := False;
  for I := 0 to Decls.Count - 1 do
  begin
    if Decls[I].DeclKey = AKey then
    begin
      ADecl := Decls[I];
      Exit(True);
    end;
  end;
end;

{ Fingerprint of the exported interface: declaration keys, signatures and
  kinds for interface-section decls. A private body edit leaves it unchanged
  so dependents stay reusable; an export edit changes it. }
procedure TFileSemanticFacts.ComputeInterfaceFingerprint;
var
  I: Int;
  Payload: string;
begin
  Payload := UnitName + #1 + ContextId + #1;
  for I := 0 to Decls.Count - 1 do
  begin
    if Decls[I].IsInterfaceSection then
      Payload := Payload + Decls[I].DeclKey + #2 + Decls[I].Signature + #2 +
        IntToStr(Ord(Decls[I].Kind)) + #1;
  end;
  InterfaceFingerprint := IntToStr(GCHashOf(Payload)) + '.' + IntToStr(Length(Payload));
end;

end.
