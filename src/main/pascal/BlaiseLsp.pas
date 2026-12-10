program BlaiseLsp;

uses
  SysUtils, Classes, Streams,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Server, Lsp.Ide.Outline,
  Lsp.Analysis, Lsp.Frontend;

procedure PrintUsage;
begin
  WriteLn(StdErr, 'blaise-lsp - Language Server for Blaise');
  WriteLn(StdErr, 'Usage: blaise-lsp [--stdio] [--version] [--help]');
end;

var
  I: Int;
  Arg: string;
  InStream: TFileInputStream;
  OutStream: TFileOutputStream;
  Server: TLspServer;
  ExitCode: Int32;
begin
  for I := 1 to ParamCount() do
  begin
    Arg := ParamStr(I);
    if Arg = '--version' then
    begin
      WriteLn(StdErr, 'blaise-lsp 0.1.0-SNAPSHOT');
      Halt(0);
    end
    else if Arg = '--help' then
    begin
      PrintUsage();
      Halt(0);
    end
    else if Arg <> '--stdio' then
    begin
      WriteLn(StdErr, 'Unknown argument: ' + Arg);
      PrintUsage();
      Halt(1);
    end;
  end;

  ExitCode := 1;
  try
    InStream := TFileInputStream.FromHandle(0);
    OutStream := TFileOutputStream.FromHandle(1);
    try
      Server := TLspServer.Create(InStream, OutStream, nil);
      try
        Server.Handler := TOutlineHandler.Create(Server);
        WriteLn(StdErr, 'blaise-lsp server starting on stdio...');
        ExitCode := Server.Run();
        WriteLn(StdErr, 'blaise-lsp server exited with code ' + IntToStr(ExitCode));
      finally
        Server.Free();
      end;
    finally
      OutStream.Free();
      InStream.Free();
    end;
  except
    on E: Exception do
    begin
      WriteLn(StdErr, 'Fatal error in blaise-lsp: ' + E.Message);
      ExitCode := 1;
    end;
  end;

  Halt(ExitCode);
end.
