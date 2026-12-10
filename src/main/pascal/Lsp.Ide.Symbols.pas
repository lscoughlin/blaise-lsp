{
  blaise-lsp - Workspace symbols (card F5).

  Answers workspace/symbol from pinned snapshot facts only. Queries match
  case-insensitively against original declaration spellings across every
  analysed unit: distinct scopes and overloads stay distinct because every
  declaration carries its own key, owner and span. Only authored
  declarations (a valid file, a non-empty span, no artifact-only flag) are
  returned, so generated interfaces with no source never surface. Results
  always reflect the pinned snapshot: after an edit the host replaces the
  per-unit facts and a fresh snapshot yields the current ranges.

  The wire adapter (TSymbolsHandler) advertises workspaceSymbolProvider and
  answers workspace/symbol. Every result is a WorkspaceSymbol object with a
  full Location (uri plus range), so the range representation follows the
  negotiated position encoding. A missing snapshot answers with an empty
  array so a request never blocks on analysis.
}
unit Lsp.Ide.Symbols;

interface

uses
  SysUtils, Classes, Generics.Collections, Streams,
  Json.Types, Json.Parser,
  Lsp.Types, Lsp.Text, Lsp.Server, Lsp.Facts, Lsp.Analysis;

const
  { LSP 3.17 SymbolKind values used by the workspace symbol encoder. }
  SYMK_FILE         = 1;
  SYMK_MODULE       = 2;
  SYMK_NAMESPACE    = 3;
  SYMK_PACKAGE      = 4;
  SYMK_CLASS        = 5;
  SYMK_METHOD       = 6;
  SYMK_PROPERTY     = 7;
  SYMK_FIELD        = 8;
  SYMK_CONSTRUCTOR  = 9;
  SYMK_ENUM         = 10;
  SYMK_INTERFACE    = 11;
  SYMK_FUNCTION     = 12;
  SYMK_VARIABLE     = 13;
  SYMK_CONSTANT     = 14;
  SYMK_STRING       = 15;
  SYMK_NUMBER       = 16;
  SYMK_BOOLEAN      = 17;
  SYMK_ARRAY        = 18;
  SYMK_OBJECT       = 19;
  SYMK_KEY          = 20;
  SYMK_NULL         = 21;
  SYMK_ENUMMEMBER   = 22;
  SYMK_STRUCT       = 23;
  SYMK_EVENT        = 24;
  SYMK_OPERATOR     = 25;
  SYMK_TYPEPARAM    = 26;

type
  { One workspace symbol in snapshot coordinates. Span is the declaration
    extent used for the result location; NameSpan is the identifier range.
    ContainerName carries the lexical owner for members and the unit name
    for top-level declarations, so same-spelled scopes stay distinct. }
  TWorkspaceSymbolEntry = record
    FileId:        TFileId;
    DeclKey:       string;
    UnitName:      string;
    OwnerName:     string;
    ContainerName: string;
    Name:          string;
    Kind:          Int32;
    Span:          TByteSpan;
    NameSpan:      TByteSpan;
  end;

{ Maps a semantic declaration kind onto an LSP SymbolKind value. Routines
  surface as Function (procedures included), members keep their own kinds,
  and plain type aliases surface as Struct. }
function SymbolKindOfDecl(AKind: TSemanticDeclKind): Int32;

{ True when ADecl names an authored source location: a valid file, a
  non-empty span and no artifact-only flag. Mirrors the navigate guard so
  generated interfaces never surface as workspace results. }
function IsSymbolDecl(const ADecl: TSemanticDecl): Boolean;

{ Every authored declaration whose name contains AQuery (case-insensitive
  substring on the original spelling) across all analysed roots in the
  snapshot. An empty query matches nothing rather than dumping the whole
  workspace. Results are sorted by file then offset and carry the ranges of
  exactly the pinned snapshot. Caller owns the returned list. }
function FindWorkspaceSymbols(ASnapshot: TAnalysisSnapshot; const AQuery: string;
  ACancel: TCancelToken = nil): TList<TWorkspaceSymbolEntry>;

type
  { Wire adapter: advertises workspaceSymbolProvider and answers
    workspace/symbol from the pinned snapshot. The snapshot is assigned by
    the owner (tests or the coordinator wiring); a nil snapshot answers
    with an empty array. }
  TSymbolsHandler = class(ILspRequestHandler)
  private
    [Weak] FServer: TLspServer;
    [Weak] FSnapshot: TAnalysisSnapshot;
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

function SymbolKindOfDecl(AKind: TSemanticDeclKind): Int32;
begin
  case AKind of
    sdkUnit, sdkProgram: Result := SYMK_MODULE;
    sdkClass: Result := SYMK_CLASS;
    sdkRecord: Result := SYMK_STRUCT;
    sdkInterface: Result := SYMK_INTERFACE;
    sdkEnum: Result := SYMK_ENUM;
    sdkEnumMember: Result := SYMK_ENUMMEMBER;
    sdkType: Result := SYMK_STRUCT;
    sdkField: Result := SYMK_FIELD;
    sdkProperty: Result := SYMK_PROPERTY;
    sdkMethod: Result := SYMK_METHOD;
    sdkConstructor: Result := SYMK_CONSTRUCTOR;
    sdkDestructor: Result := SYMK_METHOD;
    sdkOperator: Result := SYMK_OPERATOR;
    sdkProcedure, sdkFunction: Result := SYMK_FUNCTION;
    sdkParam, sdkLocalVar, sdkGlobalVar, sdkThreadVar: Result := SYMK_VARIABLE;
    sdkConst: Result := SYMK_CONSTANT;
  else
    Result := SYMK_VARIABLE;
  end;
end;

function IsSymbolDecl(const ADecl: TSemanticDecl): Boolean;
begin
  Result := (ADecl.FileId > 0) and (not ADecl.IsFromArtifactOnly) and
    ByteSpanValid(ADecl.Span) and (ADecl.Span.EndOffset > ADecl.Span.StartOffset);
end;

{ 0-based byte scan for UpperNeedle in UpperHay, or False. Both sides are
  already upper-cased so non-ASCII bytes compare transparently. }
function ContainsUpper(const AUpperHay, AUpperNeedle: string): Boolean;
var
  I, J: Int;
  Match: Boolean;
begin
  Result := False;
  if Length(AUpperNeedle) = 0 then
    Exit;
  if Length(AUpperNeedle) > Length(AUpperHay) then
    Exit;
  I := 0;
  while I + Length(AUpperNeedle) <= Length(AUpperHay) do
  begin
    Match := True;
    for J := 0 to Length(AUpperNeedle) - 1 do
    begin
      if Copy(AUpperHay, I + J, 1) <> Copy(AUpperNeedle, J, 1) then
      begin
        Match := False;
        Break;
      end;
    end;
    if Match then
      Exit(True);
    I := I + 1;
  end;
end;

procedure SortSymbols(AList: TList<TWorkspaceSymbolEntry>);
var
  I, J: Int;
  Cur: TWorkspaceSymbolEntry;
begin
  for I := 1 to AList.Count - 1 do
  begin
    Cur := AList[I];
    J := I - 1;
    while (J >= 0) and ((AList[J].FileId > Cur.FileId) or
      ((AList[J].FileId = Cur.FileId) and (AList[J].Span.StartOffset > Cur.Span.StartOffset))) do
    begin
      AList[J + 1] := AList[J];
      J := J - 1;
    end;
    AList[J + 1] := Cur;
  end;
end;

function HasSymbolKey(AList: TList<TWorkspaceSymbolEntry>; const AKey: string): Boolean;
var
  I: Int;
begin
  Result := False;
  for I := 0 to AList.Count - 1 do
  begin
    if AList[I].DeclKey = AKey then
      Exit(True);
  end;
end;

function FindWorkspaceSymbols(ASnapshot: TAnalysisSnapshot; const AQuery: string;
  ACancel: TCancelToken = nil): TList<TWorkspaceSymbolEntry>;
var
  Sems: TList<TFileSemanticFacts>;
  Sem: TFileSemanticFacts;
  SI, DI: Int;
  Decl: TSemanticDecl;
  UpperQuery: string;
  Entry: TWorkspaceSymbolEntry;
begin
  Result := TList<TWorkspaceSymbolEntry>.Create();
  if ASnapshot = nil then
    Exit;
  { An empty query matches nothing: dumping every workspace declaration
    would be unbounded and no client needs it. }
  if Length(AQuery) = 0 then
    Exit;
  UpperQuery := UpperCase(AQuery);
  Sems := ASnapshot.GetAllSemantics();
  try
    for SI := 0 to Sems.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Exit;
      Sem := Sems[SI];
      for DI := 0 to Sem.Decls.Count - 1 do
      begin
        if (ACancel <> nil) and ACancel.IsCancelled() then
          Exit;
        Decl := Sem.Decls[DI];
        if not IsSymbolDecl(Decl) then
          Continue;
        if not ContainsUpper(UpperCase(Decl.Name), UpperQuery) then
          Continue;
        { The same declaration analysed in two contexts carries one key:
          keep it once while overloads (distinct keys) stay distinct. }
        if HasSymbolKey(Result, Decl.DeclKey) then
          Continue;
        Entry.FileId := Decl.FileId;
        Entry.DeclKey := Decl.DeclKey;
        Entry.UnitName := Decl.UnitName;
        Entry.OwnerName := Decl.OwnerName;
        if Decl.OwnerName <> '' then
          Entry.ContainerName := Decl.OwnerName
        else
          Entry.ContainerName := Decl.UnitName;
        Entry.Name := Decl.Name;
        Entry.Kind := SymbolKindOfDecl(Decl.Kind);
        Entry.Span := Decl.Span;
        Entry.NameSpan := Decl.NameSpan;
        Result.Add(Entry);
      end;
    end;
  finally
    Sems.Free();
  end;
  SortSymbols(Result);
end;

{ ------------------------------------------------------------------ }
{ Wire adapter                                                       }
{ ------------------------------------------------------------------ }

constructor TSymbolsHandler.Create(AServer: TLspServer);
begin
  inherited Create();
  FServer := AServer;
  FSnapshot := nil;
end;

procedure TSymbolsHandler.PopulateServerCapabilities(const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
begin
  { Workspace symbols have one encoding; only the position encoding is
    negotiated per client. }
  ACapsObj.Add('workspaceSymbolProvider', True);
end;

function EncodeSymbolRange(AIndex: TLineIndex; const ASpan: TByteSpan; AEnc: TPositionEncoding): TJSONObject;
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

function TSymbolsHandler.HandleRequest(const AMethod: string; AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32; out AErrMsg: string): Boolean;
var
  Query: string;
  QueryNode: TJSONData;
  Entries: TList<TWorkspaceSymbolEntry>;
  Arr: TJSONArray;
  I: Int;
  ItemObj, LocObj, RangeObj: TJSONObject;
  Idx: TLineIndex;
  FileUri: string;
  Enc: TPositionEncoding;
begin
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  Result := False;
  if AMethod <> 'workspace/symbol' then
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
  if ACancel <> nil then
  begin
    if ACancel.IsCancelled() then
      Exit;
  end;

  Query := '';
  if (AParams <> nil) and (AParams.JSONType = jtObject) then
  begin
    QueryNode := AParams.FindPath('query');
    if (QueryNode <> nil) and (QueryNode.JSONType = jtString) then
      Query := QueryNode.AsString;
  end;

  Entries := FindWorkspaceSymbols(FSnapshot, Query, ACancel);
  try
    Enc := FServer.ClientCaps.PositionEncoding;
    for I := 0 to Entries.Count - 1 do
    begin
      if (ACancel <> nil) and ACancel.IsCancelled() then
        Break;
      Idx := FSnapshot.GetLineIndex(Entries[I].FileId);
      FileUri := FSnapshot.GetFileUri(Entries[I].FileId);
      RangeObj := EncodeSymbolRange(Idx, Entries[I].Span, Enc);
      LocObj := TJSONObject.Create();
      LocObj.Add('uri', FileUri);
      LocObj.Add('range', RangeObj);
      ItemObj := TJSONObject.Create();
      { Original spelling, LSP kind, container scope and full location:
        WorkspaceSymbol shape with a Location (uri plus range). }
      ItemObj.Add('name', Entries[I].Name);
      ItemObj.Add('kind', Int64(Entries[I].Kind));
      ItemObj.Add('location', LocObj);
      ItemObj.Add('containerName', Entries[I].ContainerName);
      Arr.Add(ItemObj);
    end;
  finally
    Entries.Free();
  end;
end;

procedure TSymbolsHandler.OnDocumentChanged(AFileId: TFileId; AServer: TObject);
begin
  { Workspace symbols are computed on demand from the pinned snapshot; no
    cached per-file state is retained here, so overlay edits need no eager
    work. A fresh snapshot from the host picks up the new facts. }
end;

procedure TSymbolsHandler.OnDocumentClosed(AFileId: TFileId; AServer: TObject);
begin
end;

procedure TSymbolsHandler.OnWorkspaceChanged(const AAdded, ARemoved: TStringList; AServer: TObject);
begin
end;

end.
