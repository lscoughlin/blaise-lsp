unit LibA;
interface
type
  TCalc = class
  private
    FValue: Int;
  public
    constructor Create(AStart: Int);
    function Add(A, B: Int): Int;
    property Value: Int read FValue;
  end;
  TMode = (Idle, Running);
implementation
constructor TCalc.Create(AStart: Int);
begin
  FValue := AStart;
end;
function TCalc.Add(A, B: Int): Int;
begin
  Result := A + B;
end;
end.
