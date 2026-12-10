unit AppUses;

interface

function Total(X: Int): Int;

implementation

uses Sys;

function Total(X: Int): Int;
begin
  Result := Calc(X); {UNRESOLVED:Calc:LibA}
end;

end.
