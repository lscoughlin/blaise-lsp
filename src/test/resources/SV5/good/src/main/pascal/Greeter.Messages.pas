{ Greeting messages.

  Greeting(Name) returns 'Hello, <Name>!'.  An empty Name returns
  'Hello, world!'.  Name is copied unchanged; no escaping is done. }

unit Greeter.Messages;

interface

{ Returns the greeting for AName.  An empty AName greets the world. }
function Greeting(AName: string): string;

implementation

function Greeting(AName: string): string;
begin
  if AName = '' then
    Result := 'Hello, world!'
  else
    Result := 'Hello, ' + AName + '!';
end;

end.
