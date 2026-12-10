{
  blaise-lsp - Language Server for Blaise (Object Pascal)
  Document store, URI/path canonicalization, line indexing, and coordinate conversion.
}
unit Lsp.Text;

interface

uses
  SysUtils, Classes, Generics.Collections, Streams, StrUtils, Lsp.Types;

type
  { Line information record in the line index }
  TLineInfo = record
    StartOffset: Int;        { Byte offset of line start }
    ContentEndOffset: Int;   { Byte offset where line content ends (excluding line ending) }
    LineEndLen: Int;         { Length of line ending in bytes (0 for EOF, 1 for CR/LF, 2 for CRLF) }
  end;

  { UTF-8 line index supporting LF, CRLF, and CR, with UTF-16 / UTF-8 position conversions. }
  TLineIndex = class
  private
    FText: string;
    FLines: array of TLineInfo;
    procedure BuildIndex(const AText: string);
    function Utf8BytesToUtf16Units(const S: string; AStartByte, AEndByte: Int): Int;
    function Utf16UnitsToUtf8Bytes(const S: string; AStartByte, ATargetUnits: Int; out AConsumedBytes: Int): Boolean;
  public
    constructor Create(const AText: string);
    function LineCount: Int;
    function GetLine(AIndex: Int; out ALine: TLineInfo): Boolean;
    function PositionToOffset(const APos: TLspPosition; AEncoding: TPositionEncoding; out AOffset: Int; AStrict: Boolean = False): Boolean;
    function OffsetToPosition(AOffset: Int; AEncoding: TPositionEncoding): TLspPosition;
    function RangeToByteSpan(const ARange: TLspRange; AEncoding: TPositionEncoding; out ASpan: TByteSpan; AStrict: Boolean = False): Boolean;
    function ByteSpanToRange(const ASpan: TByteSpan; AEncoding: TPositionEncoding): TLspRange;
    function DetectLineEnding: string;
    property Text: string read FText;
  end;

  { Text content change for incremental document updates }
  TTextContentChange = record
    HasRange: Boolean;
    Range: TLspRange;
    NewText: string;
  end;

  { Record tracking an open or cached document }
  TDocumentRecord = class
  private
    FFileId: TFileId;
    FUri: string;
    FFilePath: string;
    FLanguageId: string;
    FIsOpen: Boolean;
    FVersion: Int64;
    FRevision: Int64;
    FText: string;
    FSyncBroken: Boolean;
    FSyncError: string;
    FLineIndex: TLineIndex;
    procedure UpdateLineIndex;
  public
    constructor Create(AFileId: TFileId; const AUri, AFilePath, ALanguageId: string; AVersion: Int64; const AText: string; AIsOpen: Boolean);
    destructor Destroy; override;
    
    property FileId: TFileId read FFileId;
    property Uri: string read FUri;
    property FilePath: string read FFilePath;
    property LanguageId: string read FLanguageId;
    property IsOpen: Boolean read FIsOpen write FIsOpen;
    property Version: Int64 read FVersion write FVersion;
    property Revision: Int64 read FRevision write FRevision;
    property Text: string read FText;
    property SyncBroken: Boolean read FSyncBroken write FSyncBroken;
    property SyncError: string read FSyncError write FSyncError;
    property LineIndex: TLineIndex read FLineIndex;
  end;

  { Document store managing interning, overlays, disk sync, and edits }
  TDocumentStore = class
  private
    FNextFileId: TFileId;
    FUriToFileId: TDictionary<string, TFileId>;
    FPathToFileId: TDictionary<string, TFileId>;
    FFiles: TDictionary<TFileId, TDocumentRecord>;
    FInternalRevision: Int64;
  public
    constructor Create;
    destructor Destroy; override;

    function InternUri(const AUri: string): TFileId;
    function InternPath(const APath: string): TFileId;
    function FindByUri(const AUri: string): TFileId;
    function FindByPath(const APath: string): TFileId;
    function GetDocument(AFileId: TFileId): TDocumentRecord;

    function DidOpen(const AUri, ALanguageId: string; AVersion: Int64; const AText: string): TFileId;
    function DidChange(const AUri: string; AVersion: Int64; const AEdits: array of TTextContentChange; AEncoding: TPositionEncoding; out AError: string): Boolean;
    function DidSave(const AUri: string; AHasText: Boolean; const AText: string): Boolean;
    { Authoritative full-text mirror for an open document: the caller has
      already applied the server's edit list to its own store and passes the
      resulting text. Unlike DidSave (where an open buffer is authoritative
      and the payload is ignored), this replaces the text and version. }
    function ApplyServerText(const AUri: string; AVersion: Int64; const AText: string): Boolean;
    function DidClose(const AUri: string): Boolean;
    
    procedure OnDiskChanged(const APath: string);
    procedure OnDiskDeleted(const APath: string);

    function GetEffectiveText(AFileId: TFileId; out AText: string): Boolean;
    { Copies FilePath -> Text for every open document into AOverlays.
      Lets a (re-)analysis resolve imports from open buffers instead of
      stale disk content; closed files keep resolving from disk. }
    procedure CollectOpenOverlays(AOverlays: TDictionary<string, string>);
  end;

{ URI & Path Canonicalization helpers }
function UriToFilePath(const AUri: string; out APath: string): Boolean;
function FilePathToUri(const APath: string): string;
function CanonicalizePath(const APath: string): string;
function CanonicalPathKey(const APath: string): string;
function ReadFileBytes(const APath: string; out ABytes: string): Boolean;

implementation

function ByteToHex(B: Byte): string;
var
  Res: string;
begin
  SetLength(Res, 2);
  if (B div 16) < 10 then
    Res[0] := Chr(Ord('0') + (B div 16))
  else
    Res[0] := Chr(Ord('A') + (B div 16) - 10);
    
  if (B mod 16) < 10 then
    Res[1] := Chr(Ord('0') + (B mod 16))
  else
    Res[1] := Chr(Ord('A') + (B mod 16) - 10);
  Result := Res;
end;

function ReadFileBytes(const APath: string; out ABytes: string): Boolean;
var
  Stream: TFileInputStream;
  Len: Int64;
  BytesRead: Int;
  Buf: array[0..4095] of Byte;
  Sb: TStringBuilder;
  I: Int;
begin
  ABytes := '';
  if not FileExists(APath) then
    Exit(False);
  try
    Stream := TFileInputStream.Create(APath);
    try
      Len := Stream.Size();
      Sb := TStringBuilder.Create();
      try
        while True do
        begin
          BytesRead := Stream.Read(@Buf[0], Length(Buf));
          if BytesRead <= 0 then
            Break;
          for I := 0 to BytesRead - 1 do
            Sb.AppendByte(Buf[I]);
        end;
        ABytes := Sb.ToString();
        Result := True;
      finally
        Sb.Free();
      end;
    finally
      Stream.Free();
    end;
  except
    Result := False;
  end;
end;

{ URI & Path Canonicalization }

function PercentDecode(const S: string): string;
var
  I, Len, Code: Int;
  Res: TStringBuilder;
  Hex: string;
  B: Byte;
begin
  Res := TStringBuilder.Create();
  try
    Len := Length(S);
    I := 0;
    while I < Len do
    begin
      B := OrdAt(S, I);
      if (B = Ord('%')) and (I + 2 < Len) then
      begin
        Hex := Copy(S, I + 1, 2);
        Code := StrToIntDef('$' + Hex, -1);
        if Code >= 0 then
        begin
          Res.AppendByte(Byte(Code));
          I := I + 3;
          Continue;
        end;
      end;
      Res.AppendByte(B);
      Inc(I);
    end;
    Result := Res.ToString();
  finally
    Res.Free();
  end;
end;

function PercentEncode(const S: string): string;
var
  I, Len, Code: Int;
  Res: TStringBuilder;
  B: Byte;
begin
  Res := TStringBuilder.Create();
  try
    Len := Length(S);
    I := 0;
    while I < Len do
    begin
      B := OrdAt(S, I);
      Code := B;
      if ((Code >= 48) and (Code <= 57)) or   { 0-9 }
         ((Code >= 65) and (Code <= 90)) or   { A-Z }
         ((Code >= 97) and (Code <= 122)) or { a-z }
         (Code = 45) or (Code = 46) or (Code = 95) or (Code = 126) or { - . _ ~ }
         (Code = 47) or (Code = 58) or (Code = 92) then { / : \ }
      begin
        Res.AppendByte(B);
      end
      else
      begin
        Res.AppendByte(Ord('%'));
        var HexStr: string := ByteToHex(B);
        Res.Append(HexStr);
      end;
      Inc(I);
    end;
    Result := Res.ToString();
  finally
    Res.Free();
  end;
end;

function CanonicalizePath(const APath: string): string;
var
  Parts: TStringList;
  I, J: Int;
  P, Segment: string;
  IsAbsolute: Boolean;
  CleanParts: TStringList;
  Res: TStringBuilder;
  CurPart: TStringBuilder;
begin
  if APath = '' then
    Exit('');

  P := ReplaceAll(APath, '\', '/');
  IsAbsolute := (Length(P) > 0) and (OrdAt(P, 0) = Ord('/'));
  if (Length(P) >= 2) and (OrdAt(P, 1) = Ord(':')) and 
     (((OrdAt(P, 0) >= Ord('a')) and (OrdAt(P, 0) <= Ord('z'))) or 
      ((OrdAt(P, 0) >= Ord('A')) and (OrdAt(P, 0) <= Ord('Z')))) then
    IsAbsolute := True;

  Parts := TStringList.Create();
  try
    CurPart := TStringBuilder.Create();
    try
      for I := 0 to Length(P) - 1 do
      begin
        if OrdAt(P, I) = Ord('/') then
        begin
          Parts.Add(CurPart.ToString());
          CurPart.Clear();
        end
        else
          CurPart.AppendByte(OrdAt(P, I));
      end;
      Parts.Add(CurPart.ToString());
    finally
      CurPart.Free();
    end;

    CleanParts := TStringList.Create();
    try
      for I := 0 to Parts.Count - 1 do
      begin
        Segment := Parts[I];
        if (Segment = '') or (Segment = '.') then
          Continue;
        if Segment = '..' then
        begin
          if CleanParts.Count > 0 then
            CleanParts.Delete(CleanParts.Count - 1)
          else if not IsAbsolute then
            CleanParts.Add('..');
        end
        else
          CleanParts.Add(Segment);
      end;

      Res := TStringBuilder.Create();
      try
        if IsAbsolute then
        begin
          if (Length(P) >= 2) and (OrdAt(P, 1) = Ord(':')) then
          begin
            Res.Append(UpperCase(Copy(P, 0, 1)));
            Res.Append(':');
            for J := 0 to CleanParts.Count - 1 do
            begin
              Res.Append('/');
              Res.Append(CleanParts[J]);
            end;
          end
          else
          begin
            for J := 0 to CleanParts.Count - 1 do
            begin
              Res.Append('/');
              Res.Append(CleanParts[J]);
            end;
            if CleanParts.Count = 0 then
              Res.Append('/');
          end;
        end
        else
        begin
          for J := 0 to CleanParts.Count - 1 do
          begin
            if J > 0 then
              Res.Append('/');
            Res.Append(CleanParts[J]);
          end;
        end;
        Result := Res.ToString();
      finally
        Res.Free();
      end;
    finally
      CleanParts.Free();
    end;
  finally
    Parts.Free();
  end;
end;

function CanonicalPathKey(const APath: string): string;
var
  Can: string;
begin
  Can := CanonicalizePath(APath);
  {$IFDEF DARWIN}
  Result := LowerCase(Can);
  {$ELSE}
  {$IFDEF WINDOWS}
  Result := LowerCase(Can);
  {$ELSE}
  Result := Can;
  {$ENDIF}
  {$ENDIF}
end;

function UriToFilePath(const AUri: string; out APath: string): Boolean;
var
  LowerUri: string;
  PathPart: string;
begin
  APath := '';
  LowerUri := LowerCase(AUri);
  if not (Copy(LowerUri, 0, 7) = 'file://') then
    Exit(False);

  PathPart := Copy(AUri, 7, Length(AUri) - 7);
  PathPart := PercentDecode(PathPart);

  if (Length(PathPart) >= 3) and (OrdAt(PathPart, 0) = Ord('/')) and (OrdAt(PathPart, 2) = Ord(':')) and 
     (((OrdAt(PathPart, 1) >= Ord('a')) and (OrdAt(PathPart, 1) <= Ord('z'))) or 
      ((OrdAt(PathPart, 1) >= Ord('A')) and (OrdAt(PathPart, 1) <= Ord('Z')))) then
  begin
    PathPart := Copy(PathPart, 1, Length(PathPart) - 1);
  end;

  APath := CanonicalizePath(PathPart);
  Result := True;
end;

function FilePathToUri(const APath: string): string;
var
  NormPath: string;
begin
  NormPath := ReplaceAll(APath, '\', '/');
  if (Length(NormPath) >= 2) and (OrdAt(NormPath, 1) = Ord(':')) then
    NormPath := '/' + NormPath;
  if (Length(NormPath) > 0) and (OrdAt(NormPath, 0) <> Ord('/')) then
    NormPath := '/' + NormPath;
  Result := 'file://' + PercentEncode(NormPath);
end;

{ TLineIndex implementation }

constructor TLineIndex.Create(const AText: string);
begin
  inherited Create();
  BuildIndex(AText);
end;

procedure TLineIndex.BuildIndex(const AText: string);
var
  I, Len, StartOffset, ListCount: Int;
  B: Byte;
  List: array of TLineInfo;

  procedure AddLine(AStart, AContentEnd, AEndLen: Int);
  begin
    if ListCount >= Length(List) then
      SetLength(List, Length(List) * 2 + 8);
    List[ListCount].StartOffset := AStart;
    List[ListCount].ContentEndOffset := AContentEnd;
    List[ListCount].LineEndLen := AEndLen;
    Inc(ListCount);
  end;

begin
  FText := AText;
  Len := Length(AText);
  SetLength(List, 16);
  ListCount := 0;

  StartOffset := 0;
  I := 0;
  while I < Len do
  begin
    B := OrdAt(AText, I);
    if B = Ord(#13) then
    begin
      if (I + 1 < Len) and (OrdAt(AText, I + 1) = Ord(#10)) then
      begin
        AddLine(StartOffset, I, 2);
        I := I + 2;
        StartOffset := I;
      end
      else
      begin
        AddLine(StartOffset, I, 1);
        Inc(I);
        StartOffset := I;
      end;
    end
    else if B = Ord(#10) then
    begin
      AddLine(StartOffset, I, 1);
      Inc(I);
      StartOffset := I;
    end
    else
    begin
      Inc(I);
    end;
  end;

  if (StartOffset <= Len) then
  begin
    AddLine(StartOffset, Len, 0);
  end;

  SetLength(FLines, ListCount);
  for I := 0 to ListCount - 1 do
    FLines[I] := List[I];
end;

function TLineIndex.LineCount: Int;
begin
  Result := Length(FLines);
end;

function TLineIndex.GetLine(AIndex: Int; out ALine: TLineInfo): Boolean;
begin
  if (AIndex >= 0) and (AIndex < Length(FLines)) then
  begin
    ALine := FLines[AIndex];
    Result := True;
  end
  else
    Result := False;
end;

function TLineIndex.DetectLineEnding: string;
var
  I, EndPos: Int;
begin
  Result := #10;
  for I := 0 to Length(FLines) - 1 do
  begin
    if FLines[I].LineEndLen = 2 then
      Exit(#13#10)
    else if FLines[I].LineEndLen = 1 then
    begin
      EndPos := FLines[I].ContentEndOffset;
      if (EndPos < Length(FText)) and (OrdAt(FText, EndPos) = Ord(#13)) then
        Exit(#13)
      else
        Exit(#10);
    end;
  end;
end;

function TLineIndex.Utf8BytesToUtf16Units(const S: string; AStartByte, AEndByte: Int): Int;
var
  I: Int;
  B: Byte;
begin
  Result := 0;
  I := AStartByte;
  while I < AEndByte do
  begin
    B := OrdAt(S, I);
    if B < $80 then
    begin
      Inc(Result);
      Inc(I);
    end
    else if (B shr 5) = $6 then
    begin
      Inc(Result);
      Inc(I, 2);
    end
    else if (B shr 4) = $E then
    begin
      Inc(Result);
      Inc(I, 3);
    end
    else if (B shr 3) = $1E then
    begin
      Inc(Result, 2);
      Inc(I, 4);
    end
    else
    begin
      Inc(Result);
      Inc(I);
    end;
  end;
end;

function TLineIndex.Utf16UnitsToUtf8Bytes(const S: string; AStartByte, ATargetUnits: Int; out AConsumedBytes: Int): Boolean;
var
  I, Units, Len, Step, AddUnits: Int;
  B: Byte;
begin
  AConsumedBytes := 0;
  Units := 0;
  I := AStartByte;
  Len := Length(S);
  while (I < Len) and (Units < ATargetUnits) do
  begin
    B := OrdAt(S, I);
    Step := 1;
    AddUnits := 1;
    if B < $80 then
      Step := 1
    else if (B shr 5) = $6 then
      Step := 2
    else if (B shr 4) = $E then
      Step := 3
    else if (B shr 3) = $1E then
    begin
      Step := 4;
      AddUnits := 2;
    end;

    if Units + AddUnits > ATargetUnits then
      Break;

    Units := Units + AddUnits;
    AConsumedBytes := AConsumedBytes + Step;
    I := I + Step;
  end;
  Result := (Units = ATargetUnits);
end;

function TLineIndex.PositionToOffset(const APos: TLspPosition; AEncoding: TPositionEncoding; out AOffset: Int; AStrict: Boolean): Boolean;
var
  LineInfo: TLineInfo;
  ClampedLine, Consumed: Int;
begin
  AOffset := 0;
  ClampedLine := APos.Line;
  if ClampedLine < 0 then
  begin
    if AStrict then Exit(False);
    ClampedLine := 0;
  end;
  if ClampedLine >= Length(FLines) then
  begin
    if AStrict then Exit(False);
    if Length(FLines) > 0 then
      ClampedLine := Length(FLines) - 1
    else
    begin
      AOffset := 0;
      Exit(True);
    end;
  end;

  LineInfo := FLines[ClampedLine];
  
  if AEncoding = peUtf8 then
  begin
    AOffset := LineInfo.StartOffset + APos.Character;
    if AOffset > LineInfo.ContentEndOffset then
    begin
      if AStrict then Exit(False);
      AOffset := LineInfo.ContentEndOffset;
    end;
    if AOffset < LineInfo.StartOffset then
    begin
      if AStrict then Exit(False);
      AOffset := LineInfo.StartOffset;
    end;
    Result := True;
  end
  else
  begin
    Consumed := 0;
    if Utf16UnitsToUtf8Bytes(FText, LineInfo.StartOffset, APos.Character, Consumed) then
    begin
      AOffset := LineInfo.StartOffset + Consumed;
      if AOffset > LineInfo.ContentEndOffset then
      begin
        if AStrict then Exit(False);
        AOffset := LineInfo.ContentEndOffset;
      end;
      Result := True;
    end
    else
    begin
      if AStrict then Exit(False);
      AOffset := LineInfo.ContentEndOffset;
      Result := True;
    end;
  end;
end;

function TLineIndex.OffsetToPosition(AOffset: Int; AEncoding: TPositionEncoding): TLspPosition;
var
  Low, High, Mid, LineIdx: Int;
  LineInfo: TLineInfo;
begin
  Low := 0;
  High := Length(FLines) - 1;
  LineIdx := 0;
  while Low <= High do
  begin
    Mid := (Low + High) div 2;
    LineInfo := FLines[Mid];
    if AOffset >= LineInfo.StartOffset then
    begin
      if (Mid = Length(FLines) - 1) or (AOffset < FLines[Mid + 1].StartOffset) then
      begin
        LineIdx := Mid;
        Break;
      end
      else
        Low := Mid + 1;
    end
    else
      High := Mid - 1;
  end;

  if LineIdx >= Length(FLines) then
    LineIdx := Length(FLines) - 1;
  if LineIdx < 0 then
    LineIdx := 0;

  LineInfo := FLines[LineIdx];
  if AOffset > LineInfo.ContentEndOffset then
    AOffset := LineInfo.ContentEndOffset;
  if AOffset < LineInfo.StartOffset then
    AOffset := LineInfo.StartOffset;

  Result.Line := LineIdx;
  if AEncoding = peUtf8 then
    Result.Character := AOffset - LineInfo.StartOffset
  else
    Result.Character := Utf8BytesToUtf16Units(FText, LineInfo.StartOffset, AOffset);
end;

function TLineIndex.RangeToByteSpan(const ARange: TLspRange; AEncoding: TPositionEncoding; out ASpan: TByteSpan; AStrict: Boolean): Boolean;
var
  StartOff, EndOff: Int;
begin
  if not PositionToOffset(ARange.StartPos, AEncoding, StartOff, AStrict) then
    Exit(False);
  if not PositionToOffset(ARange.EndPos, AEncoding, EndOff, AStrict) then
    Exit(False);
  if StartOff > EndOff then
    Exit(False);
  ASpan := MakeByteSpan(StartOff, EndOff);
  Result := True;
end;

function TLineIndex.ByteSpanToRange(const ASpan: TByteSpan; AEncoding: TPositionEncoding): TLspRange;
begin
  Result.StartPos := OffsetToPosition(ASpan.StartOffset, AEncoding);
  Result.EndPos := OffsetToPosition(ASpan.EndOffset, AEncoding);
end;

{ TDocumentRecord implementation }

constructor TDocumentRecord.Create(AFileId: TFileId; const AUri, AFilePath, ALanguageId: string; AVersion: Int64; const AText: string; AIsOpen: Boolean);
begin
  inherited Create();
  FFileId := AFileId;
  FUri := AUri;
  FFilePath := AFilePath;
  FLanguageId := ALanguageId;
  FVersion := AVersion;
  FRevision := 1;
  FText := AText;
  FIsOpen := AIsOpen;
  FSyncBroken := False;
  FSyncError := '';
  FLineIndex := TLineIndex.Create(AText);
end;

destructor TDocumentRecord.Destroy;
begin
  FLineIndex.Free();
  inherited Destroy();
end;

procedure TDocumentRecord.UpdateLineIndex;
begin
  FLineIndex.Free();
  FLineIndex := TLineIndex.Create(FText);
  Inc(FRevision);
end;

{ TDocumentStore implementation }

constructor TDocumentStore.Create;
begin
  inherited Create();
  FNextFileId := 1;
  FUriToFileId := TDictionary<string, TFileId>.Create();
  FPathToFileId := TDictionary<string, TFileId>.Create();
  FFiles := TDictionary<TFileId, TDocumentRecord>.Create();
  FInternalRevision := 1;
end;

destructor TDocumentStore.Destroy;
begin
  FFiles.Free();
  FPathToFileId.Free();
  FUriToFileId.Free();
  inherited Destroy();
end;

function TDocumentStore.InternUri(const AUri: string): TFileId;
var
  FilePath, Key: string;
begin
  if FUriToFileId.TryGetValue(AUri, Result) then
    Exit(Result);

  Result := FNextFileId;
  Inc(FNextFileId);
  FUriToFileId.Add(AUri, Result);

  if UriToFilePath(AUri, FilePath) then
  begin
    Key := CanonicalPathKey(FilePath);
    if not FPathToFileId.ContainsKey(Key) then
      FPathToFileId.Add(Key, Result);
  end;
end;

function TDocumentStore.InternPath(const APath: string): TFileId;
var
  CanPath, Key, Uri: string;
begin
  CanPath := CanonicalizePath(APath);
  Key := CanonicalPathKey(CanPath);
  if FPathToFileId.TryGetValue(Key, Result) then
    Exit(Result);

  Result := FNextFileId;
  Inc(FNextFileId);
  FPathToFileId.Add(Key, Result);

  Uri := FilePathToUri(CanPath);
  if not FUriToFileId.ContainsKey(Uri) then
    FUriToFileId.Add(Uri, Result);
end;

function TDocumentStore.FindByUri(const AUri: string): TFileId;
begin
  if not FUriToFileId.TryGetValue(AUri, Result) then
    Result := 0;
end;

function TDocumentStore.FindByPath(const APath: string): TFileId;
var
  CanPath, Key: string;
begin
  CanPath := CanonicalizePath(APath);
  Key := CanonicalPathKey(CanPath);
  if not FPathToFileId.TryGetValue(Key, Result) then
    Result := 0;
end;

function TDocumentStore.GetDocument(AFileId: TFileId): TDocumentRecord;
begin
  if not FFiles.TryGetValue(AFileId, Result) then
    Result := nil;
end;

function TDocumentStore.DidOpen(const AUri, ALanguageId: string; AVersion: Int64; const AText: string): TFileId;
var
  FileId: TFileId;
  FilePath: string;
  Doc: TDocumentRecord;
begin
  FileId := InternUri(AUri);
  UriToFilePath(AUri, FilePath);

  if FFiles.TryGetValue(FileId, Doc) then
  begin
    Doc.FIsOpen := True;
    Doc.FVersion := AVersion;
    Doc.FText := AText;
    Doc.FLanguageId := ALanguageId;
    Doc.FSyncBroken := False;
    Doc.FSyncError := '';
    Doc.UpdateLineIndex();
  end
  else
  begin
    Doc := TDocumentRecord.Create(FileId, AUri, FilePath, ALanguageId, AVersion, AText, True);
    FFiles.Add(FileId, Doc);
  end;
  Result := FileId;
end;

function TDocumentStore.DidChange(const AUri: string; AVersion: Int64; const AEdits: array of TTextContentChange; AEncoding: TPositionEncoding; out AError: string): Boolean;
var
  FileId: TFileId;
  Doc: TDocumentRecord;
  WorkingText: string;
  TempIndex: TLineIndex;
  I: Int;
  Edit: TTextContentChange;
  Span: TByteSpan;
  ResBuilder: TStringBuilder;
begin
  AError := '';
  FileId := FindByUri(AUri);
  if FileId = 0 then
  begin
    AError := 'Document not found: ' + AUri;
    Exit(False);
  end;

  Doc := GetDocument(FileId);
  if (Doc = nil) or not Doc.IsOpen then
  begin
    AError := 'Document not open: ' + AUri;
    Exit(False);
  end;

  WorkingText := Doc.Text;
  TempIndex := TLineIndex.Create(WorkingText);
  try
    for I := 0 to High(AEdits) do
    begin
      Edit := AEdits[I];
      if not Edit.HasRange then
      begin
        WorkingText := Edit.NewText;
        TempIndex.Free();
        TempIndex := TLineIndex.Create(WorkingText);
        Continue;
      end;

      if not TempIndex.RangeToByteSpan(Edit.Range, AEncoding, Span, True) then
      begin
        Doc.SyncBroken := True;
        Doc.SyncError := 'Invalid edit range at index ' + IntToStr(I);
        AError := Doc.SyncError;
        Exit(False);
      end;

      ResBuilder := TStringBuilder.Create();
      try
        ResBuilder.Append(Copy(WorkingText, 0, Span.StartOffset));
        ResBuilder.Append(Edit.NewText);
        ResBuilder.Append(Copy(WorkingText, Span.EndOffset, Length(WorkingText) - Span.EndOffset));
        WorkingText := ResBuilder.ToString();
      finally
        ResBuilder.Free();
      end;

      TempIndex.Free();
      TempIndex := TLineIndex.Create(WorkingText);
    end;

    Doc.FText := WorkingText;
    Doc.FVersion := AVersion;
    Doc.FSyncBroken := False;
    Doc.FSyncError := '';
    Doc.UpdateLineIndex();
    Result := True;
  finally
    TempIndex.Free();
  end;
end;

function TDocumentStore.DidSave(const AUri: string; AHasText: Boolean; const AText: string): Boolean;
var
  FileId: TFileId;
  Doc: TDocumentRecord;
begin
  FileId := FindByUri(AUri);
  if FileId = 0 then
    Exit(False);
  Doc := GetDocument(FileId);
  if Doc = nil then
    Exit(False);

  if AHasText then
  begin
    if not Doc.IsOpen then
    begin
      Doc.FText := AText;
      Doc.UpdateLineIndex();
    end;
  end;
  Result := True;
end;

function TDocumentStore.ApplyServerText(const AUri: string; AVersion: Int64;
  const AText: string): Boolean;
var
  FileId: TFileId;
  Doc: TDocumentRecord;
begin
  FileId := FindByUri(AUri);
  if FileId = 0 then
    Exit(False);
  Doc := GetDocument(FileId);
  if (Doc = nil) or not Doc.IsOpen then
    Exit(False);
  Doc.FText := AText;
  Doc.FVersion := AVersion;
  Doc.FSyncBroken := False;
  Doc.FSyncError := '';
  Doc.UpdateLineIndex();
  Result := True;
end;

function TDocumentStore.DidClose(const AUri: string): Boolean;
var
  FileId: TFileId;
  Doc: TDocumentRecord;
  DiskText: string;
begin
  FileId := FindByUri(AUri);
  if FileId = 0 then
    Exit(False);
  Doc := GetDocument(FileId);
  if Doc = nil then
    Exit(False);

  Doc.IsOpen := False;
  if (Doc.FilePath <> '') and FileExists(Doc.FilePath) then
  begin
    if ReadFileBytes(Doc.FilePath, DiskText) then
    begin
      Doc.FText := DiskText;
      Doc.SyncBroken := False;
      Doc.SyncError := '';
      Doc.UpdateLineIndex();
    end;
  end
  else
  begin
    if Copy(AUri, 0, 9) <> 'untitled:' then
    begin
      Doc.FText := '';
      Doc.SyncBroken := False;
      Doc.SyncError := '';
      Doc.UpdateLineIndex();
    end;
  end;
  Result := True;
end;

procedure TDocumentStore.OnDiskChanged(const APath: string);
var
  FileId: TFileId;
  Doc: TDocumentRecord;
  DiskText: string;
begin
  FileId := FindByPath(APath);
  if FileId = 0 then
    Exit;
  Doc := GetDocument(FileId);
  if (Doc = nil) or Doc.IsOpen then
    Exit;

  if FileExists(APath) then
  begin
    if ReadFileBytes(APath, DiskText) then
    begin
      Doc.FText := DiskText;
      Doc.UpdateLineIndex();
    end;
  end;
end;

procedure TDocumentStore.OnDiskDeleted(const APath: string);
var
  FileId: TFileId;
  Doc: TDocumentRecord;
begin
  FileId := FindByPath(APath);
  if FileId = 0 then
    Exit;
  Doc := GetDocument(FileId);
  if (Doc = nil) or Doc.IsOpen then
    Exit;

  Doc.FText := '';
  Doc.UpdateLineIndex();
end;

function TDocumentStore.GetEffectiveText(AFileId: TFileId; out AText: string): Boolean;
var
  Doc: TDocumentRecord;
  DiskText: string;
begin
  AText := '';
  Doc := GetDocument(AFileId);
  if Doc = nil then
    Exit(False);

  if Doc.IsOpen then
  begin
    AText := Doc.Text;
    Exit(True);
  end;

  if (Doc.FilePath <> '') and FileExists(Doc.FilePath) then
  begin
    if ReadFileBytes(Doc.FilePath, DiskText) then
    begin
      AText := DiskText;
      Exit(True);
    end;
  end;

  AText := Doc.Text;
  Result := True;
end;

procedure TDocumentStore.CollectOpenOverlays(
  AOverlays: TDictionary<string, string>);
var
  Docs: TList<TDocumentRecord>;
  Doc: TDocumentRecord;
begin
  if AOverlays = nil then
    Exit;
  Docs := FFiles.Values();
  try
    for Doc in Docs do
      if (Doc <> nil) and Doc.IsOpen and (Doc.FilePath <> '') then
        AOverlays[Doc.FilePath] := Doc.Text;
  finally
    Docs.Free();
  end;
end;

end.
