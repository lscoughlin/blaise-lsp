program FormatSample;
uses
  SysUtils;
const
  Greeting = '''
    Hello, Blaise!
      Indented line.
    ''';
var
  Total: Int;
function AddTwice(X: Int): Int;
begin
  Result := X + X;
end;
begin
  Total := AddTwice(21);
  // The answer prints below.
  Writeln(Greeting);
  Writeln(Total);
end.
