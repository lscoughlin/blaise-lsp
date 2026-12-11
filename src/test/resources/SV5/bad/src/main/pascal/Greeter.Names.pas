{ Shouted greetings.

  Shout(Name) is the greeting from Greeter.Messages in upper case.  It is
  the second unit of the two-unit sample: it depends on Greeter.Messages. }

unit Greeter.Names;

interface

{ Returns Greeting(AName) with every letter in upper case. }
function Shout(AName: string): string;

implementation

uses
  Greeter.Messages;

function Shout(AName: string): string;
begin
  Result := UpperCase(Greeting(AName));
end;

end.
