unit OldLib;
interface
procedure Hello(Name: Int);
var
  Count: Int;
implementation
procedure Hello(Name: Int);
begin
  Count := Name;
end;
end.
