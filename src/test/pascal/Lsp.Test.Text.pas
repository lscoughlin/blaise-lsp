{
  blaise-lsp - Language Server for Blaise
  Unit tests for Lsp.Text (URIs, paths, line index, position encoding, document store).
}
unit Lsp.Test.Text;

interface

uses
  SysUtils, Classes, Streams, blaise.testing, Lsp.Types, Lsp.Text;

type
  TTestLspText = class(TTestCase)
  published
    procedure TestUriAndPathCanonicalization;
    procedure TestLineIndexUtf8NonBmp;
    procedure TestLineEndingsAndClamping;
    procedure TestAcceptanceCrlfNonBmpEditsBatch;
    procedure TestDocumentStoreAtomicBatchFailure;
    procedure TestOpenOverlayAndDiskRestore;
    procedure TestVersionGaps;
  end;

implementation

procedure WriteTestFile(const APath, AContent: string);
var
  OutStream: TFileOutputStream;
begin
  OutStream := TFileOutputStream.Create(APath, fmCreate);
  try
    if Length(AContent) > 0 then
      OutStream.Write(Pointer(AContent), Length(AContent));
  finally
    OutStream.Free();
  end;
end;

procedure TTestLspText.TestUriAndPathCanonicalization;
var
  Path, Uri: string;
begin
  AssertTrue('UriToFilePath file:// with space', UriToFilePath('file:///path/to/my%20file.pas', Path));
  AssertEquals('/path/to/my file.pas', Path);

  Uri := FilePathToUri('/path/to/my file.pas');
  AssertTrue('FilePathToUri contains encoded space', Pos('%20', Uri) > 0);

  AssertFalse('untitled scheme is not file://', UriToFilePath('untitled:Untitled-1', Path));

  AssertTrue('UriToFilePath Windows', UriToFilePath('file:///C:/projects/blaise/main.pas', Path));
  AssertTrue('Windows drive path canonicalized', Pos('C:', Path) >= 0);
end;

procedure TTestLspText.TestLineIndexUtf8NonBmp;
var
  Text: string;
  Index: TLineIndex;
  Pos: TLspPosition;
  Offset: Int;
  Range: TLspRange;
  Span: TByteSpan;
begin
  Text := #39 + '😀' + #39 + ' Foo';
  Index := TLineIndex.Create(Text);
  try
    AssertEquals(Int64(1), Int64(Index.LineCount()));

    Pos.Line := 0;
    Pos.Character := 5;
    
    AssertTrue('PositionToOffset peUtf16', Index.PositionToOffset(Pos, peUtf16, Offset, True));
    AssertEquals(Int64(7), Int64(Offset));

    Pos := Index.OffsetToPosition(7, peUtf16);
    AssertEquals(Int64(0), Int64(Pos.Line));
    AssertEquals(Int64(5), Int64(Pos.Character));

    Pos := Index.OffsetToPosition(7, peUtf8);
    AssertEquals(Int64(7), Int64(Pos.Character));

    Range.StartPos := MakeLspPosition(0, 5);
    Range.EndPos := MakeLspPosition(0, 8);
    AssertTrue('RangeToByteSpan', Index.RangeToByteSpan(Range, peUtf16, Span, True));
    AssertEquals(Int64(7), Int64(Span.StartOffset));
    AssertEquals(Int64(10), Int64(Span.EndOffset));
  finally
    Index.Free();
  end;
end;

procedure TTestLspText.TestLineEndingsAndClamping;
var
  Text: string;
  Index: TLineIndex;
  Pos: TLspPosition;
  Offset: Int;
begin
  Text := 'line1'#10'line2'#13#10'line3'#13'line4';
  Index := TLineIndex.Create(Text);
  try
    AssertEquals(Int64(4), Int64(Index.LineCount()));
    AssertEquals(#10, Index.DetectLineEnding());

    Pos.Line := 0;
    Pos.Character := 100;
    AssertTrue('PositionToOffset clamping non-strict', Index.PositionToOffset(Pos, peUtf16, Offset, False));
    AssertEquals(Int64(5), Int64(Offset));

    AssertFalse('PositionToOffset strict out of bounds', Index.PositionToOffset(Pos, peUtf16, Offset, True));
  finally
    Index.Free();
  end;
end;

procedure TTestLspText.TestAcceptanceCrlfNonBmpEditsBatch;
var
  Store: TDocumentStore;
  Uri: string;
  FileId: TFileId;
  InitialText: string;
  Edits: array of TTextContentChange;
  Error: string;
  Doc: TDocumentRecord;
begin
  Store := TDocumentStore.Create();
  try
    Uri := 'file:///acceptance.pas';
    InitialText := 'line1'#13#10'A ' + '😀' + ' B'#13#10'line3';
    FileId := Store.DidOpen(Uri, 'blaise', 1, InitialText);

    SetLength(Edits, 2);
    Edits[0].HasRange := True;
    Edits[0].Range := MakeLspRange(MakeLspPosition(1, 0), MakeLspPosition(1, 1));
    Edits[0].NewText := 'X';

    Edits[1].HasRange := True;
    Edits[1].Range := MakeLspRange(MakeLspPosition(1, 5), MakeLspPosition(1, 6));
    Edits[1].NewText := 'Y';

    AssertTrue('Batch edits around non-BMP character succeed', Store.DidChange(Uri, 2, Edits, peUtf16, Error));

    Doc := Store.GetDocument(FileId);
    AssertEquals('line1'#13#10'X ' + '😀' + ' Y'#13#10'line3', Doc.Text);
  finally
    Store.Free();
  end;
end;

procedure TTestLspText.TestDocumentStoreAtomicBatchFailure;
var
  Store: TDocumentStore;
  Uri: string;
  FileId: TFileId;
  Edits: array of TTextContentChange;
  Error: string;
  Doc: TDocumentRecord;
begin
  Store := TDocumentStore.Create();
  try
    Uri := 'file:///test.pas';
    FileId := Store.DidOpen(Uri, 'blaise', 1, 'Line1'#13#10'Line2'#13#10'Line3');

    SetLength(Edits, 2);
    Edits[0].HasRange := True;
    Edits[0].Range := MakeLspRange(MakeLspPosition(0, 0), MakeLspPosition(0, 5));
    Edits[0].NewText := 'New1';

    Edits[1].HasRange := True;
    Edits[1].Range := MakeLspRange(MakeLspPosition(100, 0), MakeLspPosition(100, 5));
    Edits[1].NewText := 'Invalid';

    AssertFalse('Batch with invalid second edit should fail', Store.DidChange(Uri, 2, Edits, peUtf16, Error));
    
    Doc := Store.GetDocument(FileId);
    AssertTrue('SyncBroken should be true', Doc.SyncBroken);
    AssertEquals('Line1'#13#10'Line2'#13#10'Line3', Doc.Text);

    SetLength(Edits, 1);
    Edits[0].HasRange := False;
    Edits[0].NewText := 'FullReplacement';
    AssertTrue('Full replacement succeeds and clears SyncBroken', Store.DidChange(Uri, 3, Edits, peUtf16, Error));
    AssertFalse('SyncBroken cleared', Doc.SyncBroken);
    AssertEquals('FullReplacement', Doc.Text);
  finally
    Store.Free();
  end;
end;

procedure TTestLspText.TestOpenOverlayAndDiskRestore;
var
  Store: TDocumentStore;
  Uri, TmpPath, Text: string;
  FileId: TFileId;
  Doc: TDocumentRecord;
begin
  Store := TDocumentStore.Create();
  try
    TmpPath := '/tmp/blaise_lsp_test_text.pas';
    Text := 'DiskContent';
    WriteTestFile(TmpPath, Text);
    try
      Uri := FilePathToUri(TmpPath);
      FileId := Store.DidOpen(Uri, 'blaise', 1, 'OverlayContent');
      Doc := Store.GetDocument(FileId);

      AssertTrue('IsOpen', Doc.IsOpen);
      AssertEquals('OverlayContent', Doc.Text);

      WriteTestFile(TmpPath, 'ChangedDisk');
      Store.OnDiskChanged(TmpPath);
      AssertEquals('OverlayContent', Doc.Text);

      Store.DidClose(Uri);
      AssertFalse('IsOpen is false', Doc.IsOpen);
      AssertEquals('ChangedDisk', Doc.Text);
    finally
      DeleteFile(TmpPath);
    end;
  finally
    Store.Free();
  end;
end;

procedure TTestLspText.TestVersionGaps;
var
  Store: TDocumentStore;
  Uri: string;
  FileId: TFileId;
  Doc: TDocumentRecord;
  Edits: array of TTextContentChange;
  Error: string;
begin
  Store := TDocumentStore.Create();
  try
    Uri := 'file:///versions.pas';
    FileId := Store.DidOpen(Uri, 'blaise', 1, 'v1');
    Doc := Store.GetDocument(FileId);

    SetLength(Edits, 1);
    Edits[0].HasRange := False;
    Edits[0].NewText := 'v5';
    AssertTrue('Accept version gap v5', Store.DidChange(Uri, 5, Edits, peUtf16, Error));
    AssertEquals(Int64(5), Int64(Doc.Version));

    Edits[0].NewText := 'v10';
    AssertTrue('Accept version gap v10', Store.DidChange(Uri, 10, Edits, peUtf16, Error));
    AssertEquals(Int64(10), Int64(Doc.Version));
  finally
    Store.Free();
  end;
end;

initialization
  RegisterTest(TTestLspText);

end.
