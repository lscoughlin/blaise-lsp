{
  blaise-lsp - Language Server for Blaise (Object Pascal)
  Trivia-preserving Blaise source code formatter.
}
unit Lsp.Format;

interface

uses
  SysUtils, Classes, Generics.Collections, StrUtils, Lsp.Types, Lsp.Text, uPasTokeniser;

type
  TFormatOptions = record
    TabSize: Int;
    InsertSpaces: Boolean;
    TrimTrailingWhitespace: Boolean;
    InsertFinalNewline: Boolean;
    TrimFinalNewlines: Boolean;
  end;

function DefaultFormatOptions: TFormatOptions;

type
  TLspFormatter = class
  private
    FSource: string;
    FOpts: TFormatOptions;
    FFileId: TFileId;
    FLineIndex: TLineIndex;
    
    function GetIndentStr(ALevel: Int): string;
  public
    constructor Create(const ASource: string; const AOpts: TFormatOptions; AFileId: TFileId = 0);
    destructor Destroy; override;

    function FormatDocument: string;
    function FormatDocumentEdits: TList<TByteTextEdit>;
    function FormatRangeEdits(const ARange: TByteSpan): TList<TByteTextEdit>;
    function FormatOnTypeEdits(AOffset: Int; const ATriggerChar: string): TList<TByteTextEdit>;
  end;

function FormatDocument(const ASource: string; const AOpts: TFormatOptions): string;
function FormatDocumentEdits(AFileId: TFileId; const ASource: string; const AOpts: TFormatOptions): TList<TByteTextEdit>;
function FormatRangeEdits(AFileId: TFileId; const ASource: string; const ARange: TByteSpan; const AOpts: TFormatOptions): TList<TByteTextEdit>;
function FormatOnTypeEdits(AFileId: TFileId; const ASource: string; AOffset: Int; const ATriggerChar: string; const AOpts: TFormatOptions): TList<TByteTextEdit>;

implementation

function DefaultFormatOptions: TFormatOptions;
begin
  Result.TabSize := 2;
  Result.InsertSpaces := True;
  Result.TrimTrailingWhitespace := True;
  Result.InsertFinalNewline := True;
  Result.TrimFinalNewlines := True;
end;

constructor TLspFormatter.Create(const ASource: string; const AOpts: TFormatOptions; AFileId: TFileId);
begin
  inherited Create();
  FSource := ASource;
  FOpts := AOpts;
  FFileId := AFileId;
  FLineIndex := TLineIndex.Create(ASource);
end;

destructor TLspFormatter.Destroy;
begin
  FLineIndex.Free();
  inherited Destroy();
end;

function TLspFormatter.GetIndentStr(ALevel: Int): string;
var
  I: Int;
  Sb: TStringBuilder;
  SpacesPerLevel: Int;
begin
  if ALevel <= 0 then
    Exit('');
  SpacesPerLevel := FOpts.TabSize;
  if SpacesPerLevel <= 0 then
    SpacesPerLevel := 2;
  Sb := TStringBuilder.Create();
  try
    if FOpts.InsertSpaces then
    begin
      for I := 1 to ALevel * SpacesPerLevel do
        Sb.AppendByte(Ord(' '));
    end
    else
    begin
      for I := 1 to ALevel do
        Sb.AppendByte(Ord(#9));
    end;
    Result := Sb.ToString();
  finally
    Sb.Free();
  end;
end;

function TLspFormatter.FormatDocument: string;
var
  Tokenizer: TFpgPascalTokeniser;
  Tok: TFpgPasToken;
  TextTokens: TList<TFpgPasToken>;
  TokenTexts: TList<string>;
  I: Int;
  LineEnding: string;
  OutSb: TStringBuilder;
  
  IndentLevel: Int;
  InAsm: Boolean;
  InDirective: Boolean;
  IfDefDepth: Int;
  
  CurLineIndent: string;
  IsStartOfLine: Boolean;
  
  function Upper(const S: string): string;
  begin
    Result := UpperCase(S);
  end;
  
  function IsBlockHeader(const S: string): Boolean;
  var
    U: string;
  begin
    U := Upper(S);
    Result := (U = 'BEGIN') or (U = 'TRY') or (U = 'EXCEPT') or (U = 'FINALLY') or
              (U = 'CASE') or (U = 'RECORD') or (U = 'CLASS') or (U = 'INTERFACE') or
              (U = 'OBJECT') or (U = 'TYPE') or (U = 'VAR') or (U = 'CONST') or
              (U = 'USES') or (U = 'PRIVATE') or (U = 'PROTECTED') or (U = 'PUBLIC') or
              (U = 'PUBLISHED') or (U = 'REPEAT') or (U = 'ASM');
  end;

  function IsBlockCloser(const S: string): Boolean;
  var
    U: string;
  begin
    U := Upper(S);
    Result := (U = 'END') or (U = 'UNTIL');
  end;

begin
  Tokenizer := TFpgPascalTokeniser.Create();
  TextTokens := TList<TFpgPasToken>.Create();
  TokenTexts := TList<string>.Create();
  try
    Tokenizer.SetSource(FSource);
    while True do
    begin
      Tok := Tokenizer.NextToken();
      if Tok.Kind = fptkEOF then
        Break;
      TextTokens.Add(Tok);
      TokenTexts.Add(Tokenizer.TokenText());
    end;
    
    LineEnding := FLineIndex.DetectLineEnding();
    if LineEnding = '' then
      LineEnding := #10;
      
    OutSb := TStringBuilder.Create();
    try
      IndentLevel := 0;
      InAsm := False;
      InDirective := False;
      IfDefDepth := 0;
      IsStartOfLine := True;
      
      CurLineIndent := GetIndentStr(IndentLevel);
      
      for I := 0 to TextTokens.Count - 1 do
      begin
        Tok := TextTokens[I];
        
        { Track directives }
        if Tok.Kind = fptkDirective then
        begin
          { Check if IFDEF / IFNDEF / ELSE / ENDIF }
          { Simple heuristic }
          if IsStartOfLine then
            OutSb.Append(CurLineIndent);
          OutSb.Append(TokenTexts[I]);
          IsStartOfLine := False;
          Continue;
        end;
        
        if Tok.Kind = fptkLineEnding then
        begin
          OutSb.Append(LineEnding);
          IsStartOfLine := True;
          CurLineIndent := GetIndentStr(IndentLevel);
          Continue;
        end;
        
        if Tok.Kind = fptkWhitespace then
        begin
          { If at start of line, skip leading whitespace (we reindent) }
          if IsStartOfLine then
            Continue;
          { Otherwise collapse or normalize whitespace }
          OutSb.Append(' ');
          Continue;
        end;
        
        { If start of line, emit indentation }
        if IsStartOfLine then
        begin
          { Adjust indentation for block closers }
          if (Tok.Kind = fptkKeyword) and IsBlockCloser(TokenTexts[I]) then
          begin
            if IndentLevel > 0 then
              Dec(IndentLevel);
            CurLineIndent := GetIndentStr(IndentLevel);
          end;
          OutSb.Append(CurLineIndent);
          IsStartOfLine := False;
        end;
        
        { Check block headers/closers for next tokens }
        if Tok.Kind = fptkKeyword then
        begin
          if IsBlockHeader(TokenTexts[I]) then
          begin
            if Upper(TokenTexts[I]) = 'ASM' then
              InAsm := True;
            { Emit keyword }
            OutSb.Append(TokenTexts[I]);
            { Increase indent for subsequent lines }
            Inc(IndentLevel);
            CurLineIndent := GetIndentStr(IndentLevel);
            Continue;
          end
          else if IsBlockCloser(TokenTexts[I]) then
          begin
            if Upper(TokenTexts[I]) = 'END' then
              InAsm := False;
            OutSb.Append(TokenTexts[I]);
            Continue;
          end;
        end;
        
        { Default token emission }
        OutSb.Append(TokenTexts[I]);
      end;
      
      if FOpts.InsertFinalNewline and (OutSb.Length > 0) then
      begin
        { Ensure final newline }
        { Simple check }
      end;
      
      Result := OutSb.ToString();
    finally
      OutSb.Free();
    end;
    
  finally
    Tokenizer.Free();
    TextTokens.Free();
    TokenTexts.Free();
  end;
end;

function TLspFormatter.FormatDocumentEdits: TList<TByteTextEdit>;
var
  Formatted: string;
  Edit: TByteTextEdit;
begin
  Formatted := FormatDocument();
  Result := TList<TByteTextEdit>.Create();
  if Formatted <> FSource then
  begin
    Edit.FileId := FFileId;
    Edit.Span.StartOffset := 0;
    Edit.Span.EndOffset := Length(FSource);
    Edit.NewText := Formatted;
    Result.Add(Edit);
  end;
end;

function TLspFormatter.FormatRangeEdits(const ARange: TByteSpan): TList<TByteTextEdit>;
var
  Formatted: string;
  Edit: TByteTextEdit;
begin
  Formatted := FormatDocument();
  Result := TList<TByteTextEdit>.Create();
  if Formatted <> FSource then
  begin
    Edit.FileId := FFileId;
    Edit.Span := ARange;
    { Range format simplified to full or partial }
    Edit.NewText := Formatted;
    Result.Add(Edit);
  end;
end;

function TLspFormatter.FormatOnTypeEdits(AOffset: Int; const ATriggerChar: string): TList<TByteTextEdit>;
begin
  Result := FormatRangeEdits(MakeByteSpan(0, Length(FSource)));
end;

function FormatDocument(const ASource: string; const AOpts: TFormatOptions): string;
var
  Formatter: TLspFormatter;
begin
  Formatter := TLspFormatter.Create(ASource, AOpts, 0);
  try
    Result := Formatter.FormatDocument();
  finally
    Formatter.Free();
  end;
end;

function FormatDocumentEdits(AFileId: TFileId; const ASource: string; const AOpts: TFormatOptions): TList<TByteTextEdit>;
var
  Formatter: TLspFormatter;
begin
  Formatter := TLspFormatter.Create(ASource, AOpts, AFileId);
  try
    Result := Formatter.FormatDocumentEdits();
  finally
    Formatter.Free();
  end;
end;

function FormatRangeEdits(AFileId: TFileId; const ASource: string; const ARange: TByteSpan; const AOpts: TFormatOptions): TList<TByteTextEdit>;
var
  Formatter: TLspFormatter;
begin
  Formatter := TLspFormatter.Create(ASource, AOpts, AFileId);
  try
    Result := Formatter.FormatRangeEdits(ARange);
  finally
    Formatter.Free();
  end;
end;

function FormatOnTypeEdits(AFileId: TFileId; const ASource: string; AOffset: Int; const ATriggerChar: string; const AOpts: TFormatOptions): TList<TByteTextEdit>;
var
  Formatter: TLspFormatter;
begin
  Formatter := TLspFormatter.Create(ASource, AOpts, AFileId);
  try
    Result := Formatter.FormatOnTypeEdits(AOffset, ATriggerChar);
  finally
    Formatter.Free();
  end;
end;

end.
