unit HintDemo;

interface

type
  TCustomer = record
    Name: string;
  end;

function Add(A: Int; B: Int): Int; overload;
function Add(A: Float; B: Float): Float; overload;
procedure Greet(Customer: TCustomer);

implementation

var
  Customer: TCustomer;

procedure Greet(Customer: TCustomer);
begin
end;

function Add(A: Int; B: Int): Int; overload;
begin
  Result := A + B;
end;

function Add(A: Float; B: Float): Float; overload;
begin
  Result := A + B;
end;

procedure Demo(X: Int);
var
  Total: Int;
  Ratio: Float;
begin
  Total := Add(1, X);
  Ratio := Add(1.5, 2.5, 3.5);
  Greet(Customer);
  Bogus(Q, 1);
  BslUpper(S);
end;

end.
