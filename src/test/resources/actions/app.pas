unit App;

interface

function Total(X: Int): Int;

implementation

function Total(X: Int): Int;
begin
  Result := Calc(X); {UNRESOLVED:Calc:LibA}
end;

end.
