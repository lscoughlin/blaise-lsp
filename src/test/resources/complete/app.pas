unit AppB;
interface
uses LibA;
var
  GlobalCount: Int;
procedure RunIt(ParamCount: Int);
implementation
var CalcObj: TCalc;
procedure RunIt(ParamCount: Int);
var LocalCount: Int;
begin
  CalcObj.
  LocalCount := ParamCount + GlobalCount;
end;
end.
