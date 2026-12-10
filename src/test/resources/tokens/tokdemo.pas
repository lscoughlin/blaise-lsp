{ Demo header café }
unit TokDemo;
interface
const
  Limit = 10;
type
  TPoint = record
    X: Int;
  end;
var
  Count: Int;
  P: TPoint;
procedure Format(Value: Int);
implementation
procedure Format(Value: Int);
begin
  Count := Count + Value;
  P.X := 1;
  Mystery := 'x';
end;
{$IFDEF NEVER}
  InactiveVar := 1;
{$ENDIF}
begin
  Format(Count,
end.
