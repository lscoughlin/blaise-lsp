unit Regions;
interface
uses
  SysUtils,
  Classes;
type
  TShape = class
  private
    FSize: Int;
  public
    constructor Create(ASize: Int);
    procedure Draw; virtual;
    property Size: Int read FSize;
  end;
const
  DefaultSize = 4;
var
  ShapeCount: Int;
{ Block comment
  spanning two lines. }
// Line one
// Line two
procedure PaintShape(S: TShape);
implementation
uses Math;
procedure PaintShape(S: TShape);
var
  I: Int;
begin
  for I := 0 to S.Size - 1 do
  begin
    if I > 0 then
    begin
      S.Draw();
    end;
  end;
  try
    S.Draw();
  except
    on E: Exception do
      WriteLn('fail');
  end;
  case S.Size of
    0: WriteLn('empty');
  else
    WriteLn('big');
  end;
  repeat
    I := I - 1;
  until I <= 0;
end;
constructor TShape.Create(ASize: Int);
begin
  FSize := ASize;
end;
procedure TShape.Draw;
begin
end;
initialization
  ShapeCount := 0;
end.