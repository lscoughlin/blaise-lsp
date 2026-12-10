program HierApp;
uses HierLib;
var
  R: IDevice;
begin
  Render(3);
  RunAll;
  R.Draw;
  Bogus;
  Ambig;
end.
