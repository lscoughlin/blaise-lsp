unit AppFixed;

interface

function Total(X: Int): Int;

implementation

uses LibA;

function Total(X: Int): Int;
begin
  Result := Calc(X); {UNRESOLVED:Calc:LibA!}
end;

end.
