program BlaiseLsp;

uses
  SysUtils, Classes, Streams,
  Lsp.Types, Lsp.Transport, Lsp.Text, Lsp.Server, Lsp.Ide;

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
  Assembly: TServerAssembly;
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
        { The assembly owns the analysis host, the frontend adapter, every
          leaf handler and the multiplexing composite. Provider wiring
          follows card merges. WireWorkspace loads the PasBuild project
          graph on a worker thread; analysis is standalone until a graph
          arrives and whenever no project.xml exists. }
        Assembly := TServerAssembly.Create();
        try
          { Attach first: leaves bind the live server for open-buffer
            text and client capabilities. Wire* calls follow as their
            cards merge. }
          Assembly.AttachToServer(Server);
          Assembly.WireCompletion();
          Assembly.WireNavigate();
          Assembly.WireOccurrences();
          Assembly.WireDiagnostics();
          Assembly.WireSymbols();
          Assembly.WireHierarchy();
          Assembly.WireRegions();
          Assembly.WireTokens();
          Assembly.WireHints();
          Assembly.WireRename();
          Assembly.WireActions();
          Assembly.WireFormat();
          Assembly.WireLinks();
          Assembly.WireMoves();
          Assembly.WireWorkspace();
          WriteLn(StdErr, 'blaise-lsp server starting on stdio...');
          ExitCode := Server.Run();
          { Stop the load worker (bounded) before the process exits. }
          Assembly.Shutdown();
          WriteLn(StdErr, 'blaise-lsp server exited with code ' + IntToStr(ExitCode));
        finally
          Assembly.Free();
        end;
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
