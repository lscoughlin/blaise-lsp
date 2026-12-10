{
  blaise-lsp - Typed member and scope completion (card F2).

  Completion over immutable syntax and semantic facts with no dependency on
  compiler object lifetimes. Member completion works at an unfinished
  receiver (for example Customer.|) because the frontend recovers
  incomplete member sites from broken code; scope completion covers visible
  locals (with shadowing), globals, dotted uses-unit names and qualified
  exports (LibA.TCalc).

  Every item carries a stable data identity (the semantic DeclKey for
  semantic items, a unit: tag for unit names) so completionItem/resolve
  can lazily fill in detail and documentation. The encoder emits plain
  insert text, or a snippet with one tab stop for callables, depending on
  the snippet capability the client negotiated.

  Visibility rule: strict-private members never complete. Private members
  are included because the request position alone cannot prove the caller
  sits outside the declaring type; a context-sensitive filter is a later
  card. Inherited members are not walked; only direct owners complete.
  Scope visibility is declaration-order based while semantic spans are
  unpopulated: current frontend facts carry 0-0 spans, so a local counts
  as visible once declared and shadowing resolves to the latest binding.
}
unit Lsp.Ide.Complete;

interface

uses
  SysUtils, Classes, Generics.Collections, StrUtils,
  Json.Types,
  Lsp.Types, Lsp.Text, Lsp.Server, Lsp.Facts;

const
  { LSP 3.17 CompletionItemKind values. }
  LCK_TEXT         = 1;
  LCK_METHOD       = 2;
  LCK_FUNCTION     = 3;
  LCK_CONSTRUCTOR  = 4;
  LCK_FIELD        = 5;
  LCK_VARIABLE     = 6;
  LCK_CLASS        = 7;
  LCK_INTERFACE    = 8;
  LCK_MODULE       = 9;
  LCK_PROPERTY     = 10;
  LCK_UNIT         = 11;
  LCK_VALUE        = 12;
  LCK_ENUM         = 13;
  LCK_KEYWORD      = 14;
  LCK_SNIPPET      = 15;
  LCK_COLOR        = 16;
  LCK_FILE         = 17;
  LCK_REFERENCE    = 18;
  LCK_FOLDER       = 19;
  LCK_ENUMMEMBER   = 20;
  LCK_CONSTANT     = 21;
  LCK_STRUCT       = 22;
  LCK_EVENT        = 23;
  LCK_OPERATOR     = 24;
  LCK_TYPEPARAM    = 25;

  { LSP 3.17 InsertTextFormat values. }
  COMPLETE_INSERT_PLAIN   = 1;
  COMPLETE_INSERT_SNIPPET = 2;

  { Default cap applied when the caller passes AMaxItems <= 0. }
  COMPLETE_MAX_ITEMS = 200;

  { Identity prefixes used in the data field for lazy resolve. }
  COMPLETE_ID_DECL = 'decl:';
  COMPLETE_ID_UNIT = 'unit:';

  { Trigger character advertised in server capabilities. }
  COMPLETE_TRIGGER_DOT = '.';

type
  { Where the cursor sits: after Receiver. (member) or in an open
    identifier position (scope). }
  TCompletionTrigger = (
    ctScope,
    ctMember
  );

  { Parsed completion context at a cursor byte offset. }
  TCompletionContext = record
    Trigger:      TCompletionTrigger;
    ReceiverName: string;    { member: receiver ident, unit name, or '' }
    ReceiverSpan: TByteSpan; { member: receiver byte range, else empty }
    Prefix:       string;    { typed fragment after the dot, or ident prefix }
    CursorOffset: Int;
  end;

  { One completion candidate. InsertText is always the plain label; when
    HasParams is set, SnippetText holds the one-tab-stop snippet form used
    for snippet-capable clients. Identity is the stable data value. }
  TCompletionItem = record
    ItemLabel:    string;
    Kind:         Int32;
    Detail:       string;
    Documentation: string;
    InsertText:   string;
    SnippetText:  string;
    HasParams:    Boolean;
    SortText:     string;
    FilterText:   string;
    Identity:     string;
    DeclKey:      string;   { '' for synthetic unit items }
    UnitName:     string;
  end;

  { Borrowed-facts source for the adapter. Implementations hand out pointers
    owned by the snapshot or cache; the completion core never frees them. }
  ICompletionFacts = interface
    function GetSyntax(AFileId: TFileId): TFileSyntaxFacts;
    function GetOwnSemantics(AFileId: TFileId): TFileSemanticFacts;
    function GetAllSemantics: TList<TFileSemanticFacts>;
  end;

{ Trigger classification at ACursorOffset (0-based UTF-8 bytes, clamped
  into range). Works on raw text alone so broken code still completes;
  when ASyntax is assigned, parser-recovered incomplete member sites
  override the scanned receiver name. }
function DetectCompletionContext(const AText: string; ACursorOffset: Int;
  ASyntax: TFileSyntaxFacts): TCompletionContext;

{ Best-effort receiver type for member completion: the TypeName of a
  visible variable-like decl (locals shadow-aware), the type name itself,
  or a routine return type parsed from its signature. Returns '' when
  unknown. }
function ResolveReceiverType(const AReceiverName: string; AFileId: TFileId;
  const AUnitName: string; ACursorOffset: Int;
  ADecls: TList<TSemanticDecl>): string;

{ True when the receiver names a unit from the uses clause (case blind). }
function IsUnitReceiver(const AReceiverName: string;
  AUses: TList<TUsesEdge>): Boolean;

{ Direct members of ATypeName (fields, properties, constructors, methods,
  operators and enum members), optionally filtered by APrefix. The caller
  owns the returned list. }
function BuildTypeMemberItems(const ATypeName: string;
  ADecls: TList<TSemanticDecl>; const APrefix: string; AMaxItems: Int;
  ACancel: TCancelToken = nil): TList<TCompletionItem>;

{ Interface-section exports of AUnitName, labelled unqualified because the
  receiver (LibA.) already names the unit. The caller owns the list. }
function BuildUnitMemberItems(const AUnitName: string;
  ADecls: TList<TSemanticDecl>; const APrefix: string; AMaxItems: Int;
  ACancel: TCancelToken = nil): TList<TCompletionItem>;

{ Scope completion at ACursorOffset in AFileId/AUnitName: visible locals
  and params (inner declarations shadow outer ones), own-unit globals,
  then dotted uses-unit names (LibA) and qualified exports
  (LibA.TCalc). The caller owns the returned list. }
function BuildScopeItems(ADecls: TList<TSemanticDecl>;
  AUses: TList<TUsesEdge>; AFileId: TFileId; const AUnitName: string;
  ACursorOffset: Int; const APrefix: string; AMaxItems: Int;
  ACancel: TCancelToken = nil): TList<TCompletionItem>;

{ Rebuilds the full item for a data identity from current facts.
  Returns False for unknown identities. }
function TryResolveCompletionIdentity(const AIdentity: string;
  ADecls: TList<TSemanticDecl>; out AItem: TCompletionItem): Boolean;

function IdentityOfDecl(const ADeclKey: string): string;
function IdentityOfUnit(const AUnitName: string): string;
function CompletionItemKindFor(AKind: TSemanticDeclKind): Int32;

{ Encodes one item. Documentation is included only when AForResolve is
  set (list responses stay small; resolve fills docs lazily). Snippet
  insert text is used only when ASupportSnippets and the item HasParams. }
function EncodeCompletionItem(const AItem: TCompletionItem;
  ASupportSnippets: Boolean; AForResolve: Boolean): TJSONObject;

{ Encodes the isIncomplete/items object for a completion reply. }
function EncodeCompletionList(AItems: TList<TCompletionItem>;
  ASupportSnippets: Boolean; AIsIncomplete: Boolean): TJSONObject;

type
  { Wire adapter: answers textDocument/completion and
    completionItem/resolve from the fact source the coordinator injects.
    The handler keeps no per-file state; resolve is stateless. }
  TCompleteHandler = class(ILspRequestHandler)
  private
    [Weak] FServer: TLspServer;
    FFactSource: ICompletionFacts;
    function CollectDecls(AOwn: TFileSemanticFacts;
      AAll: TList<TFileSemanticFacts>): TList<TSemanticDecl>;
    function FactsFor(AFileId: TFileId; out ASyntax: TFileSyntaxFacts;
      out AOwn: TFileSemanticFacts;
      out AAll: TList<TFileSemanticFacts>): Boolean;
    function AnswerCompletion(AParams: TJSONData;
      out AResult: TJSONData; out AErrCode: Int32;
      out AErrMsg: string): Boolean;
    function AnswerResolve(AParams: TJSONData; out AResult: TJSONData;
      out AErrCode: Int32; out AErrMsg: string): Boolean;
  public
    constructor Create(AServer: TLspServer; AFactSource: ICompletionFacts);
    procedure PopulateServerCapabilities(
      const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData;
      ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32;
      out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList;
      AServer: TObject);
  end;

implementation

{ Byte at AOff as a one-character string, or '' past the ends. Blaise
  strings are 0-based UTF-8, so byte offsets index Copy directly. }
function CharAt(const S: string; AOff: Int): string;
begin
  if (AOff < 0) or (AOff >= Length(S)) then
    Result := ''
  else
    Result := Copy(S, AOff, 1);
end;

{ Identifier byte: ASCII letters, digits, underscore, or any UTF-8
  multibyte unit (all bytes >= $80). }
function IsIdentChar(const C: string): Boolean;
begin
  if C = '' then
    Exit(False);
  if C = '_' then
    Exit(True);
  if (CompareStr(C, 'a') >= 0) and (CompareStr(C, 'z') <= 0) then
    Exit(True);
  if (CompareStr(C, 'A') >= 0) and (CompareStr(C, 'Z') <= 0) then
    Exit(True);
  if (CompareStr(C, '0') >= 0) and (CompareStr(C, '9') <= 0) then
    Exit(True);
  Result := CompareStr(C, #127) > 0;
end;

function IsSpaceChar(const C: string): Boolean;
begin
  Result := (C = ' ') or (C = #9) or (C = #10) or (C = #13);
end;

function MakeCompletionContext(ATrigger: TCompletionTrigger;
  ACursorOffset: Int): TCompletionContext;
begin
  Result.Trigger := ATrigger;
  Result.ReceiverName := '';
  Result.ReceiverSpan := MakeByteSpan(0, 0);
  Result.Prefix := '';
  Result.CursorOffset := ACursorOffset;
end;

{ Case-blind label prefix check using 0-based Pos. }
function MatchesPrefix(const ALabel, APrefix: string): Boolean;
begin
  if APrefix = '' then
    Exit(True);
  Result := Pos(UpperCase(APrefix), UpperCase(ALabel)) = 0;
end;

function DetectCompletionContext(const AText: string; ACursorOffset: Int;
  ASyntax: TFileSyntaxFacts): TCompletionContext;
var
  Cursor, IdentStart, DotOff, RecvEnd, RecvStart, I: Int;
  Site: TIncompleteMemberSite;
begin
  Result := MakeCompletionContext(ctScope, ACursorOffset);
  Cursor := ACursorOffset;
  if Cursor < 0 then
    Cursor := 0;
  if Cursor > Length(AText) then
    Cursor := Length(AText);
  Result.CursorOffset := Cursor;

  { Scan back over the identifier fragment under (or before) the cursor. }
  IdentStart := Cursor;
  while (IdentStart > 0) and IsIdentChar(CharAt(AText, IdentStart - 1)) do
    Dec(IdentStart);
  Result.Prefix := Copy(AText, IdentStart, Cursor - IdentStart);

  { Skip whitespace between the fragment and a possible dot so
    Receiver.  Prefix| still counts as member access. }
  I := IdentStart;
  while (I > 0) and IsSpaceChar(CharAt(AText, I - 1)) do
    Dec(I);
  if (I = 0) or (CharAt(AText, I - 1) <> COMPLETE_TRIGGER_DOT) then
    Exit;
  { A double dot is a range bound, not member access. }
  if (I >= 2) and (CharAt(AText, I - 2) = COMPLETE_TRIGGER_DOT) then
    Exit;
  DotOff := I - 1;

  { Scan back over the receiver identifier, if any. }
  RecvEnd := DotOff;
  RecvStart := RecvEnd;
  while (RecvStart > 0) and IsIdentChar(CharAt(AText, RecvStart - 1)) do
    Dec(RecvStart);

  Result.Trigger := ctMember;
  Result.ReceiverName := Copy(AText, RecvStart, RecvEnd - RecvStart);
  Result.ReceiverSpan := MakeByteSpan(RecvStart, RecvEnd);

  { Parser recovery wins: the incomplete member site at this dot knows the
    real receiver even when it is not a bare identifier (call results,
    chains) or when trailing broken code confused the raw scan. }
  if ASyntax <> nil then
  begin
    for I := 0 to ASyntax.IncompleteMembers.Count - 1 do
    begin
      Site := ASyntax.IncompleteMembers[I];
      if Site.DotSpan.StartOffset <> DotOff then
        Continue;
      if Site.ReceiverName <> '' then
        Result.ReceiverName := Site.ReceiverName;
      Result.ReceiverSpan := Site.ReceiverSpan;
      Break;
    end;
  end;
end;

function CompletionItemKindFor(AKind: TSemanticDeclKind): Int32;
begin
  case AKind of
    sdkField: Result := LCK_FIELD;
    sdkProperty: Result := LCK_PROPERTY;
    sdkMethod: Result := LCK_METHOD;
    sdkConstructor: Result := LCK_CONSTRUCTOR;
    sdkDestructor: Result := LCK_METHOD;
    sdkOperator: Result := LCK_OPERATOR;
    sdkProcedure: Result := LCK_FUNCTION;
    sdkFunction: Result := LCK_FUNCTION;
    sdkParam: Result := LCK_VARIABLE;
    sdkLocalVar: Result := LCK_VARIABLE;
    sdkGlobalVar: Result := LCK_VARIABLE;
    sdkThreadVar: Result := LCK_VARIABLE;
    sdkConst: Result := LCK_CONSTANT;
    sdkEnumMember: Result := LCK_ENUMMEMBER;
    sdkClass: Result := LCK_CLASS;
    sdkRecord: Result := LCK_STRUCT;
    sdkInterface: Result := LCK_INTERFACE;
    sdkEnum: Result := LCK_ENUM;
    sdkType: Result := LCK_STRUCT;
    sdkUnit: Result := LCK_MODULE;
    sdkProgram: Result := LCK_MODULE;
  else
    Result := LCK_TEXT;
  end;
end;

function IdentityOfDecl(const ADeclKey: string): string;
begin
  Result := COMPLETE_ID_DECL + ADeclKey;
end;

function IdentityOfUnit(const AUnitName: string): string;
begin
  Result := COMPLETE_ID_UNIT + AUnitName;
end;

{ True for member decls that may complete outside their own strict-private
  scope. Strict-private never completes; anything else is the next card's
  context filter to refine. }
function IsCompletableMember(const ADecl: TSemanticDecl): Boolean;
begin
  if ADecl.Visibility = svStrictPrivate then
    Exit(False);
  case ADecl.Kind of
    sdkField, sdkProperty, sdkMethod, sdkConstructor, sdkDestructor,
    sdkOperator, sdkEnumMember, sdkConst,
    sdkProcedure, sdkFunction:
      Result := True;
  else
    Result := False;
  end;
end;

{ True for decls that may surface as a unit's dotted members or qualified
  exports. Params and locals belong to a routine body, never to the unit
  interface, so LibA. must not offer TCalc.Add's parameter A. }
function IsExportableUnitMember(const ADecl: TSemanticDecl): Boolean;
begin
  if not ADecl.IsInterfaceSection then
    Exit(False);
  if ADecl.Visibility = svStrictPrivate then
    Exit(False);
  if ADecl.Name = '' then
    Exit(False);
  case ADecl.Kind of
    sdkLocalVar, sdkParam:
      Result := False;
  else
    Result := True;
  end;
end;

{ Name($1)-style snippet when the signature carries a parameter list;
  '' when there is nothing to expand (plain label completion). }
function SnippetFor(const AName, ASignature: string): string;
var
  OpenPos, ClosePos: Int;
  Params: string;
begin
  Result := '';
  OpenPos := Pos('(', ASignature);
  if OpenPos < 0 then
    Exit;
  ClosePos := Length(ASignature) - 1;
  while (ClosePos > OpenPos) and (CharAt(ASignature, ClosePos) <> ')') do
    Dec(ClosePos);
  if ClosePos <= OpenPos then
    Exit;
  Params := Trim(Copy(ASignature, OpenPos + 1, ClosePos - OpenPos - 1));
  if Params = '' then
    Exit;
  Result := AName + '(${1:' + Params + '})';
end;

function DetailFor(const ADecl: TSemanticDecl): string;
begin
  if ADecl.Signature <> '' then
    Result := ADecl.Signature
  else if ADecl.TypeName <> '' then
    Result := ADecl.Name + ': ' + ADecl.TypeName
  else
    Result := '';
end;

function BuildItemFromDecl(const ADecl: TSemanticDecl;
  const ALabel: string; const AGroup: string): TCompletionItem;
begin
  Result.ItemLabel := ALabel;
  Result.Kind := CompletionItemKindFor(ADecl.Kind);
  Result.Detail := DetailFor(ADecl);
  Result.Documentation := ADecl.DocComment;
  Result.InsertText := ALabel;
  Result.SnippetText := SnippetFor(ALabel, ADecl.Signature);
  Result.HasParams := Result.SnippetText <> '';
  Result.SortText := AGroup + LowerCase(ALabel);
  Result.FilterText := ALabel;
  Result.Identity := IdentityOfDecl(ADecl.DeclKey);
  Result.DeclKey := ADecl.DeclKey;
  Result.UnitName := ADecl.UnitName;
end;

procedure SortCompletionItems(AItems: TList<TCompletionItem>);
var
  I, J: Int;
  Temp: TCompletionItem;
begin
  for I := 1 to AItems.Count - 1 do
  begin
    J := I;
    while (J > 0) and
      (CompareStr(AItems[J].SortText, AItems[J - 1].SortText) < 0) do
    begin
      Temp := AItems[J];
      AItems[J] := AItems[J - 1];
      AItems[J - 1] := Temp;
      Dec(J);
    end;
  end;
end;

procedure CapCompletionItems(AItems: TList<TCompletionItem>; AMaxItems: Int);
var
  Cap: Int;
begin
  if AMaxItems <= 0 then
    Cap := COMPLETE_MAX_ITEMS
  else
    Cap := AMaxItems;
  while AItems.Count > Cap do
    AItems.Delete(AItems.Count - 1);
end;

function IsUnitReceiver(const AReceiverName: string;
  AUses: TList<TUsesEdge>): Boolean;
var
  I: Int;
begin
  Result := False;
  if (AReceiverName = '') or (AUses = nil) then
    Exit;
  for I := 0 to AUses.Count - 1 do
  begin
    if SameText(AUses[I].UnitName, AReceiverName) then
      Exit(True);
  end;
end;

{ Owning routine span for a local/param: the routine decl in the same file
  and unit whose span contains the cursor. Falls back to the first same
  name match when spans are missing. }
function FindOwnerRoutineSpan(ADecls: TList<TSemanticDecl>;
  const AOwnerName: string; AFileId: TFileId; const AUnitName: string;
  ACursorOffset: Int; out ASpan: TByteSpan): Boolean;
var
  I: Int;
  Decl: TSemanticDecl;
  Found: Boolean;
begin
  Result := False;
  Found := False;
  ASpan := MakeByteSpan(0, 0);
  for I := 0 to ADecls.Count - 1 do
  begin
    Decl := ADecls[I];
    if Decl.FileId <> AFileId then
      Continue;
    if not SameText(Decl.UnitName, AUnitName) then
      Continue;
    if not SameText(Decl.Name, AOwnerName) then
      Continue;
    case Decl.Kind of
      sdkProcedure, sdkFunction, sdkMethod, sdkConstructor, sdkDestructor,
      sdkOperator:
        begin
          if not Found then
          begin
            ASpan := Decl.Span;
            Found := True;
          end;
          if (Decl.Span.StartOffset <= ACursorOffset) and
            (ACursorOffset <= Decl.Span.EndOffset) then
          begin
            ASpan := Decl.Span;
            Exit(True);
          end;
        end;
    end;
  end;
  Result := Found;
end;

{ A local or param is visible when declared before the cursor inside the
  routine that contains the cursor; without routine spans, declaration
  order in the same file and unit decides. }
function IsLocalVisible(const ADecl: TSemanticDecl;
  ADecls: TList<TSemanticDecl>; AFileId: TFileId; const AUnitName: string;
  ACursorOffset: Int): Boolean;
var
  RoutineSpan: TByteSpan;
  HasRoutine: Boolean;
begin
  Result := False;
  if ADecl.FileId <> AFileId then
    Exit;
  if not SameText(ADecl.UnitName, AUnitName) then
    Exit;
  if ADecl.Span.StartOffset > ACursorOffset then
    Exit;
  HasRoutine := FindOwnerRoutineSpan(ADecls, ADecl.OwnerName, AFileId,
    AUnitName, ACursorOffset, RoutineSpan);
  if not HasRoutine then
    Exit(True);
  if not ByteSpanValid(RoutineSpan) or
    (RoutineSpan.EndOffset <= RoutineSpan.StartOffset) then
    Exit(True);
  Result := (RoutineSpan.StartOffset <= ACursorOffset) and
    (ACursorOffset <= RoutineSpan.EndOffset);
end;

{ Return type parsed from a routine signature tail (Name(...): T).
  Returns '' when the tail is not a plain type name. }
function ReturnTypeOfSignature(const ASignature: string): string;
var
  ColonPos, I: Int;
  Tail: string;
begin
  Result := '';
  ColonPos := -1;
  for I := Length(ASignature) - 1 downto 0 do
  begin
    if CharAt(ASignature, I) = ':' then
    begin
      ColonPos := I;
      Break;
    end;
    if CharAt(ASignature, I) = '(' then
      Break;
  end;
  if ColonPos < 0 then
    Exit;
  Tail := Trim(Copy(ASignature, ColonPos + 1, Length(ASignature) - ColonPos - 1));
  if (Length(Tail) > 0) and (CharAt(Tail, Length(Tail) - 1) = ';') then
    Tail := Trim(Copy(Tail, 0, Length(Tail) - 1));
  if Tail = '' then
    Exit;
  for I := 0 to Length(Tail) - 1 do
  begin
    if not IsIdentChar(CharAt(Tail, I)) then
      Exit;
  end;
  Result := Tail;
end;

function ResolveReceiverType(const AReceiverName: string; AFileId: TFileId;
  const AUnitName: string; ACursorOffset: Int;
  ADecls: TList<TSemanticDecl>): string;
var
  I: Int;
  Decl, Best: TSemanticDecl;
  HasBest: Boolean;
  RetType: string;
begin
  Result := '';
  if (AReceiverName = '') or (ADecls = nil) then
    Exit;
  { Pass 1: a visible variable-like decl carrying the receiver's type.
    Locals and params must be visible at the cursor; the latest visible
    declaration wins so shadowing resolves to the inner binding. }
  HasBest := False;
  for I := 0 to ADecls.Count - 1 do
  begin
    Decl := ADecls[I];
    if not SameText(Decl.Name, AReceiverName) then
      Continue;
    case Decl.Kind of
      sdkLocalVar, sdkParam, sdkGlobalVar, sdkThreadVar, sdkField,
      sdkProperty:
        begin
          if Decl.TypeName = '' then
            Continue;
          if (Decl.Kind = sdkLocalVar) or (Decl.Kind = sdkParam) then
          begin
            if not IsLocalVisible(Decl, ADecls, AFileId, AUnitName,
              ACursorOffset) then
              Continue;
            if HasBest and (Best.Span.StartOffset > Decl.Span.StartOffset) then
              Continue;
          end;
          Best := Decl;
          HasBest := True;
        end;
    end;
  end;
  if HasBest then
    Exit(Best.TypeName);
  { Pass 2: the receiver names a type (static-style TCalc.Create). }
  for I := 0 to ADecls.Count - 1 do
  begin
    Decl := ADecls[I];
    if not SameText(Decl.Name, AReceiverName) then
      Continue;
    case Decl.Kind of
      sdkClass, sdkRecord, sdkInterface, sdkEnum, sdkType:
        Exit(Decl.Name);
    end;
  end;
  { Pass 3: factory-style call result (Factory.Create().). }
  for I := 0 to ADecls.Count - 1 do
  begin
    Decl := ADecls[I];
    if not SameText(Decl.Name, AReceiverName) then
      Continue;
    case Decl.Kind of
      sdkFunction, sdkMethod, sdkConstructor:
        begin
          RetType := ReturnTypeOfSignature(Decl.Signature);
          if RetType <> '' then
            Exit(RetType);
        end;
    end;
  end;
end;

{ Sort group for a type member: fields, properties, constructors, then
  callables, then enum members and constants. }
function MemberGroupFor(const ADecl: TSemanticDecl): string;
begin
  case ADecl.Kind of
    sdkField: Result := '0';
    sdkProperty: Result := '1';
    sdkConstructor: Result := '2';
    sdkMethod, sdkFunction, sdkProcedure, sdkDestructor, sdkOperator:
      Result := '3';
  else
    Result := '4';
  end;
end;

{ One entry per member name: interface and implementation decls carry
  different DeclKeys, so dedupe on owner, kind and name. The first decl
  wins, which is the interface one while facts keep source order. }
procedure TryAddMemberItem(AItems: TList<TCompletionItem>;
  ASeen: TStringList; const ADecl: TSemanticDecl; const ALabel: string;
  const AGroup: string; const APrefix: string);
var
  Key: string;
begin
  if not MatchesPrefix(ALabel, APrefix) then
    Exit;
  Key := LowerCase(ADecl.OwnerName) + '|' + IntToStr(Ord(ADecl.Kind)) +
    '|' + LowerCase(ALabel);
  if ASeen.IndexOf(Key) >= 0 then
    Exit;
  ASeen.Add(Key);
  AItems.Add(BuildItemFromDecl(ADecl, ALabel, AGroup));
end;

function BuildTypeMemberItems(const ATypeName: string;
  ADecls: TList<TSemanticDecl>; const APrefix: string; AMaxItems: Int;
  ACancel: TCancelToken = nil): TList<TCompletionItem>;
var
  I: Int;
  Decl: TSemanticDecl;
  Seen: TStringList;
begin
  Result := TList<TCompletionItem>.Create();
  if (ATypeName = '') or (ADecls = nil) then
    Exit;
  Seen := TStringList.Create();
  try
    for I := 0 to ADecls.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Exit;
      Decl := ADecls[I];
      if not SameText(Decl.OwnerName, ATypeName) then
        Continue;
      if not IsCompletableMember(Decl) then
        Continue;
      TryAddMemberItem(Result, Seen, Decl, Decl.Name, MemberGroupFor(Decl),
        APrefix);
    end;
  finally
    Seen.Free();
  end;
  SortCompletionItems(Result);
  CapCompletionItems(Result, AMaxItems);
end;

function BuildUnitMemberItems(const AUnitName: string;
  ADecls: TList<TSemanticDecl>; const APrefix: string; AMaxItems: Int;
  ACancel: TCancelToken = nil): TList<TCompletionItem>;
var
  I: Int;
  Decl: TSemanticDecl;
  Seen: TStringList;
begin
  Result := TList<TCompletionItem>.Create();
  if (AUnitName = '') or (ADecls = nil) then
    Exit;
  Seen := TStringList.Create();
  try
    for I := 0 to ADecls.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Exit;
      Decl := ADecls[I];
      if not SameText(Decl.UnitName, AUnitName) then
        Continue;
      if not IsExportableUnitMember(Decl) then
        Continue;
      TryAddMemberItem(Result, Seen, Decl, Decl.Name, MemberGroupFor(Decl),
        APrefix);
    end;
  finally
    Seen.Free();
  end;
  SortCompletionItems(Result);
  CapCompletionItems(Result, AMaxItems);
end;

{ Rank for a visible local/param: the owning routine span size, so the
  innermost declaration wins. Capped at MaxInt32 when no routine span is
  known. }
function LocalRank(const ADecl: TSemanticDecl; ADecls: TList<TSemanticDecl>;
  AFileId: TFileId; const AUnitName: string; ACursorOffset: Int): Int64;
var
  RoutineSpan: TByteSpan;
begin
  if FindOwnerRoutineSpan(ADecls, ADecl.OwnerName, AFileId, AUnitName,
    ACursorOffset, RoutineSpan) and ByteSpanValid(RoutineSpan) and
    (RoutineSpan.EndOffset > RoutineSpan.StartOffset) then
    Result := Int64(RoutineSpan.EndOffset - RoutineSpan.StartOffset)
  else
    Result := Int64(2147483647);
end;

function ScopeGroupFor(const ADecl: TSemanticDecl): string;
begin
  case ADecl.Kind of
    sdkLocalVar, sdkParam: Result := '0';
    sdkConst, sdkEnumMember, sdkGlobalVar, sdkThreadVar: Result := '1';
    sdkProcedure, sdkFunction: Result := '2';
    sdkClass, sdkRecord, sdkInterface, sdkEnum, sdkType: Result := '3';
  else
    Result := '4';
  end;
end;

{ True for decls that may appear unqualified in scope position. Members
  with an owning type never do; enum members do (Pascal scope rule). }
function IsScopeVisibleGlobal(const ADecl: TSemanticDecl): Boolean;
begin
  case ADecl.Kind of
    sdkGlobalVar, sdkThreadVar, sdkConst, sdkEnumMember,
    sdkProcedure, sdkFunction,
    sdkClass, sdkRecord, sdkInterface, sdkEnum, sdkType:
      Result := True;
  else
    Result := False;
  end;
end;

function BuildScopeItems(ADecls: TList<TSemanticDecl>;
  AUses: TList<TUsesEdge>; AFileId: TFileId; const AUnitName: string;
  ACursorOffset: Int; const APrefix: string; AMaxItems: Int;
  ACancel: TCancelToken = nil): TList<TCompletionItem>;
var
  I, J: Int;
  Decl, Winner: TSemanticDecl;
  Rank, WinnerRank: Int64;
  Winners: TList<TSemanticDecl>;
  Claimed, SeenUnits, SeenGlobals: TStringList;
  UnitItem, QItem: TCompletionItem;
  UnitName, QName: string;
  HasWinner: Boolean;
begin
  Result := TList<TCompletionItem>.Create();
  Winners := TList<TSemanticDecl>.Create();
  Claimed := TStringList.Create();
  SeenUnits := TStringList.Create();
  SeenGlobals := TStringList.Create();
  try
    { Pass 1: visible locals and params, shadow-resolved to the innermost
      declaration; a claimed name hides every outer binding. }
    if ADecls <> nil then
    begin
      for I := 0 to ADecls.Count - 1 do
      begin
        if (ACancel <> nil) and ACancel.IsCancelled() then
          Exit;
        Decl := ADecls[I];
        if (Decl.Kind <> sdkLocalVar) and (Decl.Kind <> sdkParam) then
          Continue;
        if not IsLocalVisible(Decl, ADecls, AFileId, AUnitName,
          ACursorOffset) then
          Continue;
        HasWinner := False;
        for J := 0 to Winners.Count - 1 do
        begin
          if SameText(Winners[J].Name, Decl.Name) then
          begin
            HasWinner := True;
            Winner := Winners[J];
            WinnerRank := LocalRank(Winner, ADecls, AFileId, AUnitName,
              ACursorOffset);
            Rank := LocalRank(Decl, ADecls, AFileId, AUnitName,
              ACursorOffset);
            if (Rank < WinnerRank) or
              ((Rank = WinnerRank) and
              (Decl.Span.StartOffset >= Winner.Span.StartOffset)) then
              Winners[J] := Decl;
            Break;
          end;
        end;
        if not HasWinner then
          Winners.Add(Decl);
      end;
      for I := 0 to Winners.Count - 1 do
      begin
        Decl := Winners[I];
        Claimed.Add(LowerCase(Decl.Name));
        if MatchesPrefix(Decl.Name, APrefix) then
          Result.Add(BuildItemFromDecl(Decl, Decl.Name,
            ScopeGroupFor(Decl)));
      end;
    end;
    { Pass 2: own-unit globals; shadowed names stay hidden. }
    if ADecls <> nil then
    begin
      for I := 0 to ADecls.Count - 1 do
      begin
        if (ACancel <> nil) and ACancel.IsCancelled() then
          Exit;
        Decl := ADecls[I];
        if not SameText(Decl.UnitName, AUnitName) then
          Continue;
        if Decl.FileId <> AFileId then
          Continue;
        if not IsScopeVisibleGlobal(Decl) then
          Continue;
        if Decl.Name = '' then
          Continue;
        if Claimed.IndexOf(LowerCase(Decl.Name)) >= 0 then
          Continue;
        if SeenGlobals.IndexOf(LowerCase(Decl.Name) + '|' +
          IntToStr(Ord(Decl.Kind))) >= 0 then
          Continue;
        if not MatchesPrefix(Decl.Name, APrefix) then
          Continue;
        SeenGlobals.Add(LowerCase(Decl.Name) + '|' +
          IntToStr(Ord(Decl.Kind)));
        Result.Add(BuildItemFromDecl(Decl, Decl.Name,
          ScopeGroupFor(Decl)));
      end;
    end;
    { Pass 3: dotted uses-unit names (LibA). }
    if AUses <> nil then
    begin
      for I := 0 to AUses.Count - 1 do
      begin
        UnitName := AUses[I].UnitName;
        if UnitName = '' then
          Continue;
        if SeenUnits.IndexOf(LowerCase(UnitName)) >= 0 then
          Continue;
        SeenUnits.Add(LowerCase(UnitName));
        if not MatchesPrefix(UnitName, APrefix) then
          Continue;
        UnitItem.ItemLabel := UnitName;
        UnitItem.Kind := LCK_MODULE;
        UnitItem.Detail := 'unit ' + UnitName;
        UnitItem.Documentation := '';
        UnitItem.InsertText := UnitName;
        UnitItem.SnippetText := '';
        UnitItem.HasParams := False;
        UnitItem.SortText := '4' + LowerCase(UnitName);
        UnitItem.FilterText := UnitName;
        UnitItem.Identity := IdentityOfUnit(UnitName);
        UnitItem.DeclKey := '';
        UnitItem.UnitName := UnitName;
        Result.Add(UnitItem);
      end;
    end;
    { Pass 4: qualified exports (LibA.TCalc), matched on the qualified
      label or on the bare export name. }
    if (AUses <> nil) and (ADecls <> nil) then
    begin
      for I := 0 to ADecls.Count - 1 do
      begin
        if (ACancel <> nil) and ACancel.IsCancelled() then
          Exit;
        Decl := ADecls[I];
        if Decl.Name = '' then
          Continue;
        if SeenUnits.IndexOf(LowerCase(Decl.UnitName)) < 0 then
          Continue;
        if not IsExportableUnitMember(Decl) then
          Continue;
        QName := Decl.UnitName + '.' + Decl.Name;
        if not MatchesPrefix(QName, APrefix) and
          not MatchesPrefix(Decl.Name, APrefix) then
          Continue;
        if SeenGlobals.IndexOf(LowerCase(QName)) >= 0 then
          Continue;
        SeenGlobals.Add(LowerCase(QName));
        QItem := BuildItemFromDecl(Decl, QName, '5');
        QItem.FilterText := QName;
        QItem.Identity := IdentityOfDecl(Decl.DeclKey);
        Result.Add(QItem);
      end;
    end;
  finally
    SeenGlobals.Free();
    SeenUnits.Free();
    Claimed.Free();
    Winners.Free();
  end;
  SortCompletionItems(Result);
  CapCompletionItems(Result, AMaxItems);
end;

function TryResolveCompletionIdentity(const AIdentity: string;
  ADecls: TList<TSemanticDecl>; out AItem: TCompletionItem): Boolean;
var
  Key: string;
  I: Int;
begin
  Result := False;
  if Copy(AIdentity, 0, Length(COMPLETE_ID_UNIT)) = COMPLETE_ID_UNIT then
  begin
    Key := Copy(AIdentity, Length(COMPLETE_ID_UNIT),
      Length(AIdentity) - Length(COMPLETE_ID_UNIT));
    if Key = '' then
      Exit;
    AItem.ItemLabel := Key;
    AItem.Kind := LCK_MODULE;
    AItem.Detail := 'unit ' + Key;
    AItem.Documentation := '';
    AItem.InsertText := Key;
    AItem.SnippetText := '';
    AItem.HasParams := False;
    AItem.SortText := '4' + LowerCase(Key);
    AItem.FilterText := Key;
    AItem.Identity := AIdentity;
    AItem.DeclKey := '';
    AItem.UnitName := Key;
    Exit(True);
  end;
  if Copy(AIdentity, 0, Length(COMPLETE_ID_DECL)) <> COMPLETE_ID_DECL then
    Exit;
  Key := Copy(AIdentity, Length(COMPLETE_ID_DECL),
    Length(AIdentity) - Length(COMPLETE_ID_DECL));
  if (Key = '') or (ADecls = nil) then
    Exit;
  { Interface decls first: they carry the canonical signature. }
  for I := 0 to ADecls.Count - 1 do
  begin
    if (ADecls[I].DeclKey = Key) and ADecls[I].IsInterfaceSection then
    begin
      AItem := BuildItemFromDecl(ADecls[I], ADecls[I].Name, '0');
      Exit(True);
    end;
  end;
  for I := 0 to ADecls.Count - 1 do
  begin
    if ADecls[I].DeclKey = Key then
    begin
      AItem := BuildItemFromDecl(ADecls[I], ADecls[I].Name, '0');
      Exit(True);
    end;
  end;
end;

function EncodeCompletionItem(const AItem: TCompletionItem;
  ASupportSnippets: Boolean; AForResolve: Boolean): TJSONObject;
begin
  Result := TJSONObject.Create();
  Result.Add('label', AItem.ItemLabel);
  Result.Add('kind', Int64(AItem.Kind));
  if AItem.Detail <> '' then
    Result.Add('detail', AItem.Detail);
  { Documentation stays out of list responses and is filled in by
    completionItem/resolve; the wire stays small until the client asks. }
  if AForResolve and (AItem.Documentation <> '') then
    Result.Add('documentation', AItem.Documentation);
  if ASupportSnippets and AItem.HasParams then
  begin
    Result.Add('insertText', AItem.SnippetText);
    Result.Add('insertTextFormat', Int64(COMPLETE_INSERT_SNIPPET));
  end
  else
  begin
    Result.Add('insertText', AItem.InsertText);
    Result.Add('insertTextFormat', Int64(COMPLETE_INSERT_PLAIN));
  end;
  Result.Add('sortText', AItem.SortText);
  if AItem.FilterText <> AItem.ItemLabel then
    Result.Add('filterText', AItem.FilterText);
  Result.Add('data', AItem.Identity);
end;

function EncodeCompletionList(AItems: TList<TCompletionItem>;
  ASupportSnippets: Boolean; AIsIncomplete: Boolean): TJSONObject;
var
  Arr: TJSONArray;
  I: Int;
begin
  Result := TJSONObject.Create();
  Result.Add('isIncomplete', AIsIncomplete);
  Arr := TJSONArray.Create();
  Result.Add('items', Arr);
  if AItems <> nil then
  begin
    for I := 0 to AItems.Count - 1 do
      Arr.Add(EncodeCompletionItem(AItems[I], ASupportSnippets, False));
  end;
end;

{ TCompleteHandler }

constructor TCompleteHandler.Create(AServer: TLspServer;
  AFactSource: ICompletionFacts);
begin
  inherited Create();
  FServer := AServer;
  FFactSource := AFactSource;
end;

procedure TCompleteHandler.PopulateServerCapabilities(
  const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
var
  ProviderObj: TJSONObject;
  Triggers: TJSONArray;
begin
  ProviderObj := TJSONObject.Create();
  ProviderObj.Add('resolveProvider', True);
  Triggers := TJSONArray.Create();
  Triggers.Add(COMPLETE_TRIGGER_DOT);
  ProviderObj.Add('triggerCharacters', Triggers);
  ACapsObj.Add('completionProvider', ProviderObj);
end;

function TCompleteHandler.FactsFor(AFileId: TFileId;
  out ASyntax: TFileSyntaxFacts; out AOwn: TFileSemanticFacts;
  out AAll: TList<TFileSemanticFacts>): Boolean;
begin
  Result := False;
  ASyntax := nil;
  AOwn := nil;
  AAll := nil;
  if FFactSource = nil then
    Exit;
  ASyntax := FFactSource.GetSyntax(AFileId);
  AOwn := FFactSource.GetOwnSemantics(AFileId);
  AAll := FFactSource.GetAllSemantics();
  Result := True;
end;

{ Concatenated borrowed decls, deduplicated by DeclKey. The returned list
  is owned by the caller; the decl records stay with their facts. }
function TCompleteHandler.CollectDecls(AOwn: TFileSemanticFacts;
  AAll: TList<TFileSemanticFacts>): TList<TSemanticDecl>;
var
  I, J: Int;
  Seen: TStringList;
  Facts: TFileSemanticFacts;
begin
  Result := TList<TSemanticDecl>.Create();
  Seen := TStringList.Create();
  try
    if AOwn <> nil then
    begin
      for I := 0 to AOwn.Decls.Count - 1 do
      begin
        if Seen.IndexOf(AOwn.Decls[I].DeclKey) < 0 then
        begin
          Seen.Add(AOwn.Decls[I].DeclKey);
          Result.Add(AOwn.Decls[I]);
        end;
      end;
    end;
    if AAll <> nil then
    begin
      for I := 0 to AAll.Count - 1 do
      begin
        Facts := AAll[I];
        if Facts = nil then
          Continue;
        for J := 0 to Facts.Decls.Count - 1 do
        begin
          if Seen.IndexOf(Facts.Decls[J].DeclKey) < 0 then
          begin
            Seen.Add(Facts.Decls[J].DeclKey);
            Result.Add(Facts.Decls[J]);
          end;
        end;
      end;
    end;
  finally
    Seen.Free();
  end;
end;

function ReadCompletionPosition(AParams: TJSONData;
  out APos: TLspPosition): Boolean;
var
  PosNode, LineNode, CharNode: TJSONData;
begin
  Result := False;
  APos := MakeLspPosition(0, 0);
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;
  PosNode := AParams.FindPath('position');
  if (PosNode = nil) or (PosNode.JSONType <> jtObject) then
    Exit;
  LineNode := PosNode.FindPath('line');
  CharNode := PosNode.FindPath('character');
  if (LineNode = nil) or (CharNode = nil) then
    Exit;
  if (LineNode.JSONType <> jtNumber) or (CharNode.JSONType <> jtNumber) then
    Exit;
  APos := MakeLspPosition(Int(LineNode.AsInt64), Int(CharNode.AsInt64));
  Result := True;
end;

function ReadCompletionUri(AParams: TJSONData; out AUri: string): Boolean;
var
  TextDoc, UriNode: TJSONData;
begin
  Result := False;
  AUri := '';
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit;
  TextDoc := AParams.FindPath('textDocument');
  if (TextDoc = nil) or (TextDoc.JSONType <> jtObject) then
    Exit;
  UriNode := TextDoc.FindPath('uri');
  if (UriNode = nil) or (UriNode.JSONType <> jtString) then
    Exit;
  AUri := UriNode.AsString;
  Result := AUri <> '';
end;

function TCompleteHandler.AnswerCompletion(AParams: TJSONData;
  out AResult: TJSONData; out AErrCode: Int32;
  out AErrMsg: string): Boolean;
var
  Uri: string;
  Pos: TLspPosition;
  FileId: TFileId;
  Doc: TDocumentRecord;
  Offset: Int;
  Syntax: TFileSyntaxFacts;
  Own: TFileSemanticFacts;
  All: TList<TFileSemanticFacts>;
  UseEdges: TList<TUsesEdge>;
  UnitName: string;
  Decls: TList<TSemanticDecl>;
  Items: TList<TCompletionItem>;
  Ctx: TCompletionContext;
  ReceiverType: string;
  Snippets: Boolean;
begin
  AResult := nil;
  AErrCode := LSP_ERR_INVALID_PARAMS;
  AErrMsg := 'completion requires textDocument.uri and position';
  Result := False;
  if not ReadCompletionUri(AParams, Uri) then
    Exit(True);
  if not ReadCompletionPosition(AParams, Pos) then
    Exit(True);
  if FServer = nil then
  begin
    AResult := EncodeCompletionList(nil, False, False);
    AErrCode := 0;
    AErrMsg := '';
    Exit(True);
  end;
  FileId := FServer.Documents.FindByUri(Uri);
  if FileId <= 0 then
  begin
    AResult := EncodeCompletionList(nil, False, False);
    AErrCode := 0;
    AErrMsg := '';
    Exit(True);
  end;
  Doc := FServer.Documents.GetDocument(FileId);
  if (Doc = nil) or (Doc.SyncBroken) then
  begin
    AResult := EncodeCompletionList(nil, False, False);
    AErrCode := 0;
    AErrMsg := '';
    Exit(True);
  end;
  if not Doc.LineIndex.PositionToOffset(Pos,
    FServer.ClientCaps.PositionEncoding, Offset) then
  begin
    AErrCode := LSP_ERR_INVALID_PARAMS;
    AErrMsg := 'completion position outside the document';
    Exit(True);
  end;
  FactsFor(FileId, Syntax, Own, All);
  if Own <> nil then
    UnitName := Own.UnitName
  else if Syntax <> nil then
    UnitName := Syntax.ModuleName
  else
    UnitName := '';
  UseEdges := nil;
  if Syntax <> nil then
    UseEdges := Syntax.UsesEdges;
  Decls := CollectDecls(Own, All);
  try
    Ctx := DetectCompletionContext(Doc.Text, Offset, Syntax);
    if Ctx.Trigger = ctMember then
    begin
      if (Syntax <> nil) and IsUnitReceiver(Ctx.ReceiverName,
        Syntax.UsesEdges) then
        Items := BuildUnitMemberItems(Ctx.ReceiverName, Decls, Ctx.Prefix,
          0, nil)
      else
      begin
        ReceiverType := ResolveReceiverType(Ctx.ReceiverName, FileId,
          UnitName, Ctx.CursorOffset, Decls);
        Items := BuildTypeMemberItems(ReceiverType, Decls, Ctx.Prefix,
          0, nil);
      end;
    end
    else
      Items := BuildScopeItems(Decls, UseEdges, FileId, UnitName,
        Ctx.CursorOffset, Ctx.Prefix, 0, nil);
    try
      Snippets := FServer.ClientCaps.SupportsSnippets;
      AResult := EncodeCompletionList(Items, Snippets, False);
    finally
      Items.Free();
    end;
  finally
    Decls.Free();
  end;
  AErrCode := 0;
  AErrMsg := '';
  Result := True;
end;

function TCompleteHandler.AnswerResolve(AParams: TJSONData;
  out AResult: TJSONData; out AErrCode: Int32;
  out AErrMsg: string): Boolean;
var
  DataNode: TJSONData;
  Identity: string;
  Own: TFileSemanticFacts;
  All: TList<TFileSemanticFacts>;
  Syntax: TFileSyntaxFacts;
  Decls: TList<TSemanticDecl>;
  Item: TCompletionItem;
  Snippets: Boolean;
begin
  AResult := nil;
  AErrCode := LSP_ERR_INVALID_PARAMS;
  AErrMsg := 'completionItem/resolve requires data';
  Result := False;
  if (AParams = nil) or (AParams.JSONType <> jtObject) then
    Exit(True);
  DataNode := AParams.FindPath('data');
  if (DataNode = nil) or (DataNode.JSONType <> jtString) then
    Exit(True);
  Identity := DataNode.AsString;
  if FFactSource = nil then
  begin
    AErrCode := LSP_ERR_REQUEST_FAILED;
    AErrMsg := 'no completion facts available';
    Exit(True);
  end;
  FactsFor(0, Syntax, Own, All);
  Decls := CollectDecls(Own, All);
  try
    if not TryResolveCompletionIdentity(Identity, Decls, Item) then
    begin
      AErrCode := LSP_ERR_INVALID_PARAMS;
      AErrMsg := 'unknown completion identity';
      Exit(True);
    end;
    Snippets := False;
    if FServer <> nil then
      Snippets := FServer.ClientCaps.SupportsSnippets;
    AResult := EncodeCompletionItem(Item, Snippets, True);
  finally
    Decls.Free();
  end;
  AErrCode := 0;
  AErrMsg := '';
  Result := True;
end;

function TCompleteHandler.HandleRequest(const AMethod: string;
  AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData;
  out AErrCode: Int32; out AErrMsg: string): Boolean;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  Result := False;
  if AMethod = 'textDocument/completion' then
    Exit(AnswerCompletion(AParams, AResult, AErrCode, AErrMsg));
  if AMethod = 'completionItem/resolve' then
    Exit(AnswerResolve(AParams, AResult, AErrCode, AErrMsg));
end;

procedure TCompleteHandler.OnDocumentChanged(AFileId: TFileId;
  AServer: TObject);
begin
  { Stateless: every request reads current facts, so overlay edits need
    no eager work here. }
end;

procedure TCompleteHandler.OnDocumentClosed(AFileId: TFileId;
  AServer: TObject);
begin
end;

procedure TCompleteHandler.OnWorkspaceChanged(const AAdded,
  ARemoved: TStringList; AServer: TObject);
begin
end;

end.
