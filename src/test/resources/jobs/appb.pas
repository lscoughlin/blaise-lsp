unit AppB;

interface

uses LibA;

procedure PaintAll(W: TWidget);

implementation

procedure PaintAll(W: TWidget);
begin
  W.Draw;
end;

end.
