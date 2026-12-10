unit Shapes;

interface

uses SysUtils;

type
  TShape = class
  private
    FSize: Int;
  public
    constructor Create(ASize: Int);
    procedure Draw; virtual;
    property Size: Int read FSize;
  end;

  TColor = (Red, Green, Blue);

  TAlias = Int;

const
  DefaultColor = 1;

var
  ShapeCount: Int;

procedure PaintShape(S: TShape);

implementation

procedure PaintShape(S: TShape);
begin
end;

constructor TShape.Create(ASize: Int);
begin
end;

procedure TShape.Draw;
begin
end;

end.
