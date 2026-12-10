{
  blaise-lsp - Coordinator-owned IDE facade (Lsp.Ide).

  TIdeCompositeHandler multiplexes leaf feature handlers behind the
  server's single ILspRequestHandler slot: the first handler that claims
  a method wins, capabilities merge, and notifications fan out.

  TFrontendAdapter adapts the static TLspFrontend entry points to the
  IAnalysisFrontend contract the analysis host consumes: open-buffer
  overlays become a snapshot source provider, and a path-to-id map feeds
  TLspFrontend's file id resolver (unknown files resolve to 0; their
  declarations stay reachable by key).
}
unit Lsp.Ide;

interface

uses
  SysUtils, Classes, Generics.Collections,
  Lsp.Types, Lsp.Server, Lsp.Analysis, Lsp.Frontend, Lsp.Facts, Lsp.Project;

type
  TIdeCompositeHandler = class(TObject, ILspRequestHandler)
  private
    FHandlers: TList<ILspRequestHandler>;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Add(const AHandler: ILspRequestHandler);
    procedure PopulateServerCapabilities(const AClientCaps: TClientCapabilities;
      ACapsObj: TJSONObject);
    function HandleRequest(const AMethod: string; AParams: TJSONData;
      ACancel: TCancelToken; out AResult: TJSONData; out AErrCode: Int32;
      out AErrMsg: string): Boolean;
    procedure OnDocumentChanged(AFileId: TFileId; AServer: TObject);
    procedure OnDocumentClosed(AFileId: TFileId; AServer: TObject);
    procedure OnWorkspaceChanged(const AAdded, ARemoved: TStringList;
      AServer: TObject);
  end;

  TFrontendAdapter = class(TObject, IAnalysisFrontend)
  private
    FPathIds: TDictionary<string, TFileId>;
  public
    constructor Create;
    destructor Destroy; override;
    function ParseFileSyntax(AFileId: TFileId; const AFilePath, ASource: string;
      ATextRev: Int64; ADefines: TStringList;
      const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
    function AnalyseFileSemantics(AFileId: TFileId; const AFilePath, ASource: string;
      AContext: TCompilationContext;
      const AOverlays: TDictionary<string, string>;
      ARev: Int64): TFileSemanticFacts;
  end;

implementation

constructor TIdeCompositeHandler.Create;
begin
  inherited Create();
  FHandlers := TList<ILspRequestHandler>.Create();
end;

destructor TIdeCompositeHandler.Destroy;
begin
  FHandlers.Free();
  inherited Destroy();
end;

procedure TIdeCompositeHandler.Add(const AHandler: ILspRequestHandler);
begin
  if AHandler <> nil then
    FHandlers.Add(AHandler);
end;

procedure TIdeCompositeHandler.PopulateServerCapabilities(
  const AClientCaps: TClientCapabilities; ACapsObj: TJSONObject);
var
  I: Int;
begin
  for I := 0 to FHandlers.Count - 1 do
    FHandlers[I].PopulateServerCapabilities(AClientCaps, ACapsObj);
end;

function TIdeCompositeHandler.HandleRequest(const AMethod: string;
  AParams: TJSONData; ACancel: TCancelToken; out AResult: TJSONData;
  out AErrCode: Int32; out AErrMsg: string): Boolean;
var
  I: Int;
begin
  Result := False;
  AResult := nil;
  AErrCode := LSP_ERR_METHOD_NOT_FOUND;
  AErrMsg := 'Method not found: ' + AMethod;
  for I := 0 to FHandlers.Count - 1 do
  begin
    if FHandlers[I].HandleRequest(AMethod, AParams, ACancel, AResult,
      AErrCode, AErrMsg) then
      Exit(True);
  end;
end;

procedure TIdeCompositeHandler.OnDocumentChanged(AFileId: TFileId;
  AServer: TObject);
var
  I: Int;
begin
  for I := 0 to FHandlers.Count - 1 do
    FHandlers[I].OnDocumentChanged(AFileId, AServer);
end;

procedure TIdeCompositeHandler.OnDocumentClosed(AFileId: TFileId;
  AServer: TObject);
var
  I: Int;
begin
  for I := 0 to FHandlers.Count - 1 do
    FHandlers[I].OnDocumentClosed(AFileId, AServer);
end;

procedure TIdeCompositeHandler.OnWorkspaceChanged(const AAdded,
  ARemoved: TStringList; AServer: TObject);
var
  I: Int;
begin
  for I := 0 to FHandlers.Count - 1 do
    FHandlers[I].OnWorkspaceChanged(AAdded, ARemoved, AServer);
end;

constructor TFrontendAdapter.Create;
begin
  inherited Create();
  FPathIds := TDictionary<string, TFileId>.Create();
end;

destructor TFrontendAdapter.Destroy;
begin
  FPathIds.Free();
  inherited Destroy();
end;

function TFrontendAdapter.ParseFileSyntax(AFileId: TFileId;
  const AFilePath, ASource: string; ATextRev: Int64; ADefines: TStringList;
  const AOverlays: TDictionary<string, string>): TFileSyntaxFacts;
var
  Provider: TSnapshotSourceProvider;
begin
  Provider := TSnapshotSourceProvider.Create();
  try
    if AOverlays <> nil then
      Provider.SetOverlay(AFilePath, ASource);
    Result := TLspFrontend.ParseFileSyntax(AFileId, AFilePath, ASource,
      ATextRev, ADefines, Provider);
  finally
    Provider.Free();
  end;
end;

function TFrontendAdapter.AnalyseFileSemantics(AFileId: TFileId;
  const AFilePath, ASource: string; AContext: TCompilationContext;
  const AOverlays: TDictionary<string, string>;
  ARev: Int64): TFileSemanticFacts;
var
  Provider: TSnapshotSourceProvider;
  OverlayKeys: TList<string>;
  OKey: string;
  Resolver: TFileIdResolver;
begin
  FPathIds[UpperCase(AFilePath)] := AFileId;
  Provider := TSnapshotSourceProvider.Create();
  try
    if AOverlays <> nil then
    begin
      OverlayKeys := AOverlays.Keys();
      try
        for OKey in OverlayKeys do
          Provider.SetOverlay(OKey, AOverlays[OKey]);
      finally
        OverlayKeys.Free();
      end;
    end;
    Provider.SetOverlay(AFilePath, ASource);
    Resolver := function(const APath: string): TFileId
    begin
      if not FPathIds.TryGetValue(UpperCase(APath), Result) then
        Result := 0;
    end;
    Result := TLspFrontend.AnalyseFileSemantics(AFileId, AFilePath, ASource,
      AContext, Provider, ARev, Resolver);
  finally
    Provider.Free();
  end;
end;

end.
