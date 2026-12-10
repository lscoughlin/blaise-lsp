unit AppB;

interface

uses LibA;

function Total(X: Int): Int;

implementation

function Total(X: Int): Int;
begin
  Result := Add(X, 1);
end;

end.
