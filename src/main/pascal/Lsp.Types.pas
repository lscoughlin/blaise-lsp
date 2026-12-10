{
  blaise-lsp - Language Server for Blaise (Object Pascal)
  Shared protocol, source-coordinate and cancellation primitives.
  No dependency on JSON or compiler internals.
}
unit Lsp.Types;

interface

uses
  SysUtils, Classes, Generics.Collections;

const
  { Standard JSON-RPC 2.0 and LSP 3.17 error codes }
  LSP_ERR_PARSE_ERROR               = -32700;
  LSP_ERR_INVALID_REQUEST           = -32600;
  LSP_ERR_METHOD_NOT_FOUND          = -32601;
  LSP_ERR_INVALID_PARAMS            = -32602;
  LSP_ERR_INTERNAL_ERROR            = -32603;
  LSP_ERR_SERVER_NOT_INITIALIZED    = -32002;
  LSP_ERR_UNKNOWN_ERROR_CODE        = -32001;
  LSP_ERR_REQUEST_FAILED            = -32803;
  LSP_ERR_SERVER_CANCELLED          = -32802;
  LSP_ERR_CONTENT_MODIFIED          = -32801;
  LSP_ERR_REQUEST_CANCELLED         = -32800;

  LSP_DIAG_ERROR       = 1;
  LSP_DIAG_WARNING     = 2;
  LSP_DIAG_INFORMATION = 3;
  LSP_DIAG_HINT        = 4;

type
  { Interned file identifier. 0 = invalid / unknown file. }
  TFileId = Int32;

  { Negotiated LSP position encoding. UTF-16 is the LSP 3.17 default. }
  TPositionEncoding = (
    peUtf16,
    peUtf8
  );

  { Half-open UTF-8 byte range [StartOffset, EndOffset) inside a document. }
  TByteSpan = record
    StartOffset: Int;
    EndOffset:   Int;
  end;

  { 0-based LSP line & character position (character unit depends on TPositionEncoding). }
  TLspPosition = record
    Line:      Int;
    Character: Int;
  end;

  { Half-open LSP range [StartPos, EndPos). }
  TLspRange = record
    StartPos: TLspPosition;
    EndPos:   TLspPosition;
  end;

  { Location in internal coordinates (FileId + byte span). }
  TFileSpan = record
    FileId: TFileId;
    Span:   TByteSpan;
  end;

  TLspRelatedInfo = record
    FileId:  TFileId;
    Span:    TByteSpan;
    Message: string;
  end;

  TLspDiagnostic = record
    FileId:   TFileId;
    Span:     TByteSpan;
    Severity: Int32;     { LSP_DIAG_* }
    Code:     string;
    Source:   string;    { e.g. 'blaise' }
    Message:  string;
    Related:  array of TLspRelatedInfo;
  end;

  { Text edit in internal byte-span coordinates. }
  TByteTextEdit = record
    FileId:  TFileId;
    Span:    TByteSpan;
    NewText: string;
  end;

  { Cancellation token checked between files, declarations and expensive queries. }
  TCancelToken = class
  private
    FCancelled: Int32;
  public
    constructor Create;
    procedure Cancel;
    function IsCancelled: Boolean;
  end;

function MakeByteSpan(AStart, AEnd: Int): TByteSpan;
function MakeLspPosition(ALine, AChar: Int): TLspPosition;
function MakeLspRange(const AStart, AEnd: TLspPosition): TLspRange;
function ByteSpanValid(const ASpan: TByteSpan): Boolean;

implementation

function MakeByteSpan(AStart, AEnd: Int): TByteSpan;
begin
  Result.StartOffset := AStart;
  if AEnd < AStart then
    Result.EndOffset := AStart
  else
    Result.EndOffset := AEnd;
end;

function MakeLspPosition(ALine, AChar: Int): TLspPosition;
begin
  Result.Line := ALine;
  Result.Character := AChar;
end;

function MakeLspRange(const AStart, AEnd: TLspPosition): TLspRange;
begin
  Result.StartPos := AStart;
  Result.EndPos := AEnd;
end;

function ByteSpanValid(const ASpan: TByteSpan): Boolean;
begin
  Result := (ASpan.StartOffset >= 0) and (ASpan.EndOffset >= ASpan.StartOffset);
end;

constructor TCancelToken.Create;
begin
  inherited Create();
  FCancelled := 0;
end;

procedure TCancelToken.Cancel;
begin
  FCancelled := 1;
end;

function TCancelToken.IsCancelled: Boolean;
begin
  Result := FCancelled <> 0;
end;

end.
