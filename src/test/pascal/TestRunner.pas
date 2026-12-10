program TestRunner;

uses
  blaise.testing,
  blaise.testing.runner.text,
  Lsp.Test.Registry;

begin
  Halt(RunAll());
end.
