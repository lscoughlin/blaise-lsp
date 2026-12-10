unit HierLib;
interface
procedure Render(Value: Int); overload;
procedure Render(Value: Int; Width: Int); overload;
procedure RunAll;
type
  IDevice = interface
    procedure Draw;
  end;
  TRed = class(TObject, IDevice)
  public
    procedure Draw; override;
  end;
  TBlue = class(TObject, IDevice)
  public
    procedure Draw; override;
  end;
implementation
procedure RunAll;
begin
  Render(1);
  Render(1, 2);
end;
procedure TRed.Draw;
begin
end;
procedure TBlue.Draw;
begin
end;
end.
