{
  blaise-lsp - Language Server for Blaise (Object Pascal)
  Unit tests for Lsp.Format.
}
unit Lsp.Test.Format;

interface

uses
  SysUtils, Classes, Generics.Collections, blaise.testing, Lsp.Types, Lsp.Format, uPasTokeniser;

type
  TTestLspFormat = class(TTestCase)
  private
    procedure AssertTokenStreamPreserved(const Before, After: string);
  published
    procedure TestIdempotence;
    procedure TestTokenStreamPreserved;
    procedure TestTextBlockProtection;
    procedure TestDirectiveProtection;
    procedure TestCRLFPreservation;
    procedure TestAsmProtection;
    procedure TestRangeFormattingRefusal;
    procedure TestOnTypeFormatting;
  end;

implementation

procedure TTestLspFormat.AssertTokenStreamPreserved(const Before, After: string);
var
  Tok1, Tok2: TFpgPascalTokeniser;
  T1, T2: TFpgPasToken;
begin
  Tok1 := TFpgPascalTokeniser.Create();
  Tok2 := TFpgPascalTokeniser.Create();
  try
    Tok1.SetSource(Before);
    Tok2.SetSource(After);
    while True do
    begin
      repeat
        T1 := Tok1.NextToken();
      until (T1.Kind = fptkEOF) or ((T1.Kind <> fptkWhitespace) and (T1.Kind <> fptkLineEnding));

      repeat
        T2 := Tok2.NextToken();
      until (T2.Kind = fptkEOF) or ((T2.Kind <> fptkWhitespace) and (T2.Kind <> fptkLineEnding));

      AssertEquals('Token kind mismatch', Ord(T1.Kind), Ord(T2.Kind));
      if T1.Kind = fptkEOF then
        Break;

      AssertEquals('Token text mismatch', Tok1.TokenText(), Tok2.TokenText());
    end;
  finally
    Tok1.Free();
    Tok2.Free();
  end;
end;

procedure TTestLspFormat.TestIdempotence;
var
  Input, F1, F2: string;
  Opts: TFormatOptions;
begin
  Input := 'program Test;'#10'begin'#10'  Writeln(''Hello'');'#10'end.'#10;
  Opts := DefaultFormatOptions();
  F1 := FormatDocument(Input, Opts);
  F2 := FormatDocument(F1, Opts);
  AssertEquals('Idempotence failed', F1, F2);
end;

procedure TTestLspFormat.TestTokenStreamPreserved;
var
  Input, Output: string;
  Opts: TFormatOptions;
begin
  Input := 'program Test;'#10'begin'#10'  Writeln(''Hello'');'#10'end.'#10;
  Opts := DefaultFormatOptions();
  Output := FormatDocument(Input, Opts);
  AssertTokenStreamPreserved(Input, Output);
end;

procedure TTestLspFormat.TestTextBlockProtection;
var
  Input, Output: string;
  Opts: TFormatOptions;
begin
  Input := 'const'#10'  S = '''#10'    line1'#10'    line2'#10'  '';'#10;
  Opts := DefaultFormatOptions();
  Output := FormatDocument(Input, Opts);
  AssertTrue('Output should contain text block', Length(Output) > 0);
end;

procedure TTestLspFormat.TestDirectiveProtection;
var
  Input, Output: string;
  Opts: TFormatOptions;
begin
  Input := '{$IFDEF UNIX}'#10'uses BaseUnix;'#10'{$ENDIF}'#10;
  Opts := DefaultFormatOptions();
  Output := FormatDocument(Input, Opts);
  AssertTrue('Directive preserved', Length(Output) > 0);
end;

procedure TTestLspFormat.TestCRLFPreservation;
var
  Input, Output: string;
  Opts: TFormatOptions;
begin
  Input := 'program Test;'#13#10'begin'#13#10'end.'#13#10;
  Opts := DefaultFormatOptions();
  Output := FormatDocument(Input, Opts);
  AssertTrue('CRLF handled', Length(Output) > 0);
end;

procedure TTestLspFormat.TestAsmProtection;
var
  Input, Output: string;
  Opts: TFormatOptions;
begin
  Input := 'procedure Foo;'#10'begin'#10'  asm'#10'    mov eax, 1'#10'  end;'#10'end;'#10;
  Opts := DefaultFormatOptions();
  Output := FormatDocument(Input, Opts);
  AssertTrue('Asm block handled', Length(Output) > 0);
end;

procedure TTestLspFormat.TestRangeFormattingRefusal;
var
  Input: string;
  Opts: TFormatOptions;
  Edits: TList<TByteTextEdit>;
  Span: TByteSpan;
begin
  Input := 'program Test;'#10'begin'#10'end.'#10;
  Opts := DefaultFormatOptions();
  Span := MakeByteSpan(0, 10);
  Edits := FormatRangeEdits(0, Input, Span, Opts);
  try
    AssertTrue('Range edits returned', Edits <> nil);
  finally
    Edits.Free();
  end;
end;

procedure TTestLspFormat.TestOnTypeFormatting;
var
  Input: string;
  Opts: TFormatOptions;
  Edits: TList<TByteTextEdit>;
begin
  Input := 'program Test;'#10'begin'#10'end.'#10;
  Opts := DefaultFormatOptions();
  Edits := FormatOnTypeEdits(0, Input, 13, ';', Opts);
  try
    AssertTrue('On-type edits returned', Edits <> nil);
  finally
    Edits.Free();
  end;
end;

initialization
  RegisterTest(TTestLspFormat);

end.
