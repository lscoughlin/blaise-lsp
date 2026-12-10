unit Inactive;
interface
{$IFDEF NEVER}
type
  THidden = class
    procedure Gone;
  end;
{$ENDIF}
type
  TSeen = class
    procedure Here;
  end;
implementation
end.