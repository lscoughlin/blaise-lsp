program Hello;

uses
  Greeter.Messages,
  Greeter.Names;

begin
  WriteLn(Greeting('Blaise'));
  WriteLn(Shout('Blaise'));
end.
