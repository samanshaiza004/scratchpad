package editor

import (
	"bytes"
	"math/rand"
	"testing"
	"unicode/utf8"
)

func TestPieceBufferInsertDeleteAndLines(t *testing.T) {
	e := NewScratchEditor([]byte("one\ntwo\nthree"))
	e.SetCursor(4)
	if err := e.Insert([]byte("X\n")); err != nil {
		t.Fatal(err)
	}
	if got := string(e.Buffer.Text()); got != "one\nX\ntwo\nthree" {
		t.Fatalf("text = %q", got)
	}
	if e.Buffer.LineCount() != 4 {
		t.Fatalf("line count = %d, want 4", e.Buffer.LineCount())
	}
	if got, _ := e.Buffer.Line(1); got != "X" {
		t.Fatalf("line 1 = %q", got)
	}

	e.SetSelection(4, 6)
	if err := e.Insert([]byte("Y")); err != nil {
		t.Fatal(err)
	}
	if got := string(e.Buffer.Text()); got != "one\nYtwo\nthree" {
		t.Fatalf("selection replace = %q", got)
	}
}

func TestBufferLineAtMatchesLineRanges(t *testing.T) {
	b := NewBuffer([]byte("one\ntwo\nthree"))
	want := []int{0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 2, 2}
	for offset, line := range want {
		got, ok := b.LineAt(offset)
		if !ok || got != line {
			t.Fatalf("LineAt(%d) = %d, %v, want %d, true", offset, got, ok, line)
		}
	}
	if _, ok := b.LineAt(-1); ok {
		t.Fatal("LineAt(-1) succeeded")
	}
	if _, ok := b.LineAt(b.ByteLen() + 1); ok {
		t.Fatal("LineAt(end+1) succeeded")
	}
}

func TestBufferBoundedLinesCopiesOneRange(t *testing.T) {
	b := NewBuffer([]byte("zero\none\n😀\ntail"))

	data, startByte, endLine, truncated, err := b.BoundedLines(1, 2, 100)
	if err != nil {
		t.Fatalf("BoundedLines = error: %v", err)
	}
	if string(data) != "one\n😀\n" || startByte != 5 || endLine != 3 || !truncated {
		t.Fatalf("BoundedLines = %q, start=%d, end=%d, truncated=%v", data, startByte, endLine, truncated)
	}

	limited, startByte, endLine, truncated, err := b.BoundedLines(0, 10, 8)
	if err != nil {
		t.Fatalf("byte-limited BoundedLines = error: %v", err)
	}
	if string(limited) != "zero\none" || startByte != 0 || endLine != 2 || !truncated {
		t.Fatalf("byte-limited BoundedLines = %q, start=%d, end=%d, truncated=%v", limited, startByte, endLine, truncated)
	}

	if _, _, _, _, err := b.BoundedLines(4, 1, 10); err == nil {
		t.Fatal("out-of-range BoundedLines succeeded")
	}
	if _, _, _, _, err := b.BoundedLines(0, 0, 10); err == nil {
		t.Fatal("zero-line BoundedLines succeeded")
	}
}

func TestBufferBoundedLinesDoesNotSplitCRLFTerminator(t *testing.T) {
	const maxBytes = 64 * 1024
	line := append(bytes.Repeat([]byte("x"), 255), '\n')
	prefix := bytes.Repeat(line, 255)
	source := append(prefix, bytes.Repeat([]byte("b"), 254)...)
	source = append(source, 'b', '\r', '\n', 'z')
	b := NewBuffer(source)

	data, startByte, endLine, truncated, err := b.BoundedLines(0, 256, maxBytes)
	if err != nil {
		t.Fatalf("BoundedLines = error: %v", err)
	}
	if len(data) != maxBytes-1 || data[len(data)-1] != 'b' || startByte != 0 || !truncated {
		t.Fatalf("bounded page ended inside CRLF: len=%d, last=%q, end_line=%d, truncated=%v", len(data), data[len(data)-1], endLine, truncated)
	}

	continuation, continuationStart, _, continuationTruncated, err := b.BoundedLineChunk(endLine-1, len(data), 16*1024)
	if err != nil {
		t.Fatalf("CRLF-boundary continuation = error: %v", err)
	}
	if len(continuation) != 0 || continuationStart != len(data) || continuationTruncated {
		t.Fatalf("CRLF-boundary continuation = %q, start=%d, truncated=%v", continuation, continuationStart, continuationTruncated)
	}
}

func TestBufferBoundedLineChunksTraverseLongLineWithoutWholeCopy(t *testing.T) {
	line := bytes.Repeat([]byte("ab😀cd"), 400_000)
	source := append(append([]byte(nil), line...), '\r', '\n')
	b := NewBuffer(source)
	if b.LineCount() != 2 {
		t.Fatalf("line count = %d, want 2", b.LineCount())
	}

	const chunkBytes = 16 * 1024
	first, firstStart, lineLength, firstTruncated, err := b.BoundedLineChunk(0, 0, chunkBytes)
	if err != nil {
		t.Fatalf("first BoundedLineChunk = error: %v", err)
	}
	if firstStart != 0 || len(first) > chunkBytes || lineLength != len(line) || !firstTruncated {
		t.Fatalf("first chunk = len %d start %d line length %d truncated %v", len(first), firstStart, lineLength, firstTruncated)
	}
	if !bytes.Equal(first, line[:len(first)]) || !utf8.Valid(first) {
		t.Fatal("first bounded chunk changed source bytes or split a valid UTF-8 rune")
	}

	anchor := firstStart + len(first) - 3 // deliberately land inside the four-byte rune
	second, secondStart, secondLineLength, secondTruncated, err := b.BoundedLineChunk(0, anchor, chunkBytes)
	if err != nil {
		t.Fatalf("second BoundedLineChunk = error: %v", err)
	}
	if secondStart > anchor || anchor-secondStart > 3 || secondLineLength != lineLength || len(second) > chunkBytes || !secondTruncated {
		t.Fatalf("second chunk = len %d start %d anchor %d line length %d truncated %v", len(second), secondStart, anchor, secondLineLength, secondTruncated)
	}
	if !bytes.Equal(second, line[secondStart:secondStart+len(second)]) || !utf8.Valid(second) {
		t.Fatal("anchored chunk changed source bytes or split a valid UTF-8 rune")
	}

	lastAnchor := len(line) - chunkBytes/2
	last, lastStart, lastLineLength, lastTruncated, err := b.BoundedLineChunk(0, lastAnchor, chunkBytes)
	if err != nil {
		t.Fatalf("last BoundedLineChunk = error: %v", err)
	}
	if lastStart > lastAnchor || lastLineLength != len(line) || lastTruncated || lastStart+len(last) != len(line) {
		t.Fatalf("last chunk = len %d start %d line length %d truncated %v", len(last), lastStart, lastLineLength, lastTruncated)
	}
	if !bytes.Equal(last, line[lastStart:]) || !utf8.Valid(last) {
		t.Fatal("last bounded chunk changed source bytes or included the CRLF terminator")
	}

	if _, _, _, _, err := b.BoundedLineChunk(0, len(line)+1, chunkBytes); err == nil {
		t.Fatal("out-of-line anchor unexpectedly succeeded")
	}

	combining := NewBuffer([]byte("xe\u0301y"))
	combiningChunk, combiningStart, _, _, err := combining.BoundedLineChunk(0, 3, 8)
	if err != nil || combiningStart != 1 || string(combiningChunk) != "e\u0301y" {
		t.Fatalf("combining-mark chunk = %q start=%d err=%v", combiningChunk, combiningStart, err)
	}

	zwj := []byte("x👩‍💻y")
	zwjBuffer := NewBuffer(zwj)
	zwjChunk, zwjStart, _, _, err := zwjBuffer.BoundedLineChunk(0, 9, 32)
	if err != nil || zwjStart != 1 || !bytes.Equal(zwjChunk, zwj[1:]) {
		t.Fatalf("emoji ZWJ chunk = %q start=%d err=%v", zwjChunk, zwjStart, err)
	}
}

func TestBufferBoundedLineChunkPreservesCRLFAndTerminalCarriageReturn(t *testing.T) {
	source := []byte("crlf\r\nfinal\r")
	b := NewBuffer(source)
	if b.LineCount() != 2 {
		t.Fatalf("line count = %d, want 2", b.LineCount())
	}

	crlf, crlfStart, crlfLength, crlfTruncated, err := b.BoundedLineChunk(0, 0, 32)
	if err != nil {
		t.Fatalf("CRLF BoundedLineChunk = error: %v", err)
	}
	if crlfStart != 0 || crlfLength != len("crlf") || crlfTruncated || !bytes.Equal(crlf, source[:len("crlf")]) {
		t.Fatalf("CRLF chunk = %q start=%d length=%d truncated=%v", crlf, crlfStart, crlfLength, crlfTruncated)
	}

	finalStart := len("crlf\r\n")
	final, gotStart, finalLength, finalTruncated, err := b.BoundedLineChunk(1, 0, 32)
	if err != nil {
		t.Fatalf("terminal-CR BoundedLineChunk = error: %v", err)
	}
	if gotStart != finalStart || finalLength != len("final\r") || finalTruncated || !bytes.Equal(final, source[finalStart:]) {
		t.Fatalf("terminal-CR chunk = %q start=%d length=%d truncated=%v", final, gotStart, finalLength, finalTruncated)
	}

	// The final CR is content, not a terminator: anchored chunking must retain
	// it too, rather than silently shortening the source range.
	anchored, anchoredStart, anchoredLength, anchoredTruncated, err := b.BoundedLineChunk(1, len(source)-2, 2)
	if err != nil {
		t.Fatalf("anchored terminal-CR BoundedLineChunk = error: %v", err)
	}
	if anchoredStart != len(source)-2 || anchoredLength != len("final\r") || anchoredTruncated || !bytes.Equal(anchored, source[len(source)-2:]) {
		t.Fatalf("anchored terminal-CR chunk = %q start=%d length=%d truncated=%v", anchored, anchoredStart, anchoredLength, anchoredTruncated)
	}
}

func BenchmarkBufferBoundedLines(b *testing.B) {
	line := []byte("line: immutable visible resource\n")
	source := bytes.Repeat(line, 2_000)
	buffer := NewBuffer(source)
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		data, _, _, _, err := buffer.BoundedLines(900, 256, 64*1024)
		if err != nil || len(data) == 0 {
			b.Fatalf("bounded line extraction failed: len=%d err=%v", len(data), err)
		}
	}
}

// A page near the end of a large file has to cost what a page near its start
// costs: reading the accessible text and scrolling both ask for every page.
func BenchmarkBufferBoundedLinesNearEndOfLargeFile(b *testing.B) {
	line := []byte("line: immutable visible resource\n")
	buffer := NewBuffer(bytes.Repeat(line, 250_000))
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		data, _, _, _, err := buffer.BoundedLines(249_000, 256, 64*1024)
		if err != nil || len(data) == 0 {
			b.Fatalf("bounded line extraction failed: len=%d err=%v", len(data), err)
		}
	}
}

func TestLargeFileLinesMatchAcrossPieceBoundaries(t *testing.T) {
	var source []byte
	var starts []int
	for i := 0; len(source) < 3*originalPieceBytes+100; i++ {
		starts = append(starts, len(source))
		source = append(source, bytes.Repeat([]byte{'x'}, i%97)...)
		source = append(source, '\n')
	}
	// Put a newline on each side of the first boundary and a rune across the second.
	copy(source[originalPieceBytes-1:], "\n\n")
	copy(source[2*originalPieceBytes-1:], "é")
	starts = starts[:1]
	for i, c := range source {
		if c == '\n' {
			starts = append(starts, i+1)
		}
	}
	b := NewBuffer(source)
	if b.LineCount() != len(starts) || !bytes.Equal(b.Text(), source) {
		t.Fatalf("lines = %d, want %d", b.LineCount(), len(starts))
	}
	if limit := len(source)/originalPieceBytes + 1; b.PieceCount() > limit {
		t.Fatalf("pieces = %d, want at most %d", b.PieceCount(), limit)
	}
	for line, want := range starts {
		start, end, ok := b.LineRange(line)
		if !ok || start != want || end != len(source) && source[end] != '\n' {
			t.Fatalf("line %d = %d..%d, want start %d", line, start, end, want)
		}
		if got, ok := b.LineAt(start); !ok || got != line {
			t.Fatalf("LineAt(%d) = %d, want %d", start, got, line)
		}
		if got, ok := b.LineAt(end); !ok || got != line {
			t.Fatalf("LineAt(%d) = %d, want %d", end, got, line)
		}
	}
}

func TestBufferSnapshotSurvivesLaterEditsAndAddedStoreGrowth(t *testing.T) {
	b := NewBuffer([]byte("alpha\nbeta\n"))
	if err := b.Insert(b.ByteLen(), []byte("first")); err != nil {
		t.Fatal(err)
	}
	snapshot := b.Snapshot()
	if err := b.Insert(0, []byte("prefix ")); err != nil {
		t.Fatal(err)
	}
	if err := b.Insert(b.ByteLen(), []byte(" tail")); err != nil {
		t.Fatal(err)
	}
	if got := string(snapshot.Materialize()); got != "alpha\nbeta\nfirst" {
		t.Fatalf("snapshot changed after edits: %q", got)
	}
}

func TestLargeInsertDoesNotFlattenOriginal(t *testing.T) {
	source := make([]byte, 1<<20)
	for i := range source {
		source[i] = 'a'
	}
	b := NewBuffer(source)
	if err := b.Insert(900<<10, []byte("x")); err != nil {
		t.Fatal(err)
	}
	if b.ByteLen() != (1<<20)+1 {
		t.Fatalf("byte length = %d", b.ByteLen())
	}
	// The insertion adds itself and splits at most one of the original pieces.
	if limit := len(source)/originalPieceBytes + 2; b.PieceCount() > limit {
		t.Fatalf("pieces = %d, want at most %d", b.PieceCount(), limit)
	}
}

func TestEditorClipboardUndoRedoAndClusters(t *testing.T) {
	e := NewScratchEditor([]byte("a\u0301 👩‍💻 שלום"))
	e.SetCursor(len([]byte("a\u0301")))
	e.MoveLeft(false)
	if got := e.Cursor; got != 0 {
		t.Fatalf("combining cluster moved to byte %d, want 0", got)
	}
	e.MoveRight(false)
	if got := e.Cursor; got != len([]byte("a\u0301")) {
		t.Fatalf("combining cluster moved to byte %d, want %d", got, len([]byte("a\u0301")))
	}

	e.SetSelection(0, len([]byte("a\u0301")))
	if got := e.Copy(); got != "a\u0301" {
		t.Fatalf("copy = %q", got)
	}
	cut, err := e.Cut()
	if err != nil || cut != "a\u0301" {
		t.Fatalf("cut = %q, %v", cut, err)
	}
	if err := e.Paste("x"); err != nil {
		t.Fatal(err)
	}
	if err := e.Undo(); err != nil || string(e.Buffer.Text()) != " 👩‍💻 שלום" {
		t.Fatalf("undo text = %q, err=%v", e.Buffer.Text(), err)
	}
	if err := e.Redo(); err != nil || string(e.Buffer.Text()) != "x 👩‍💻 שלום" {
		t.Fatalf("redo text = %q, err=%v", e.Buffer.Text(), err)
	}

	e = NewScratchEditor([]byte("a\u0301 👩‍💻"))
	e.SetCursor(len([]byte("a\u0301 👩‍💻")))
	if err := e.Backspace(); err != nil || string(e.Buffer.Text()) != "a\u0301 " {
		t.Fatalf("cluster backspace = %q, err=%v", e.Buffer.Text(), err)
	}
}

func TestEditorCommandTransactionUndoRedoPreservesSelectionState(t *testing.T) {
	tests := []struct {
		name                       string
		source, replacement        string
		beforeAnchor, beforeCursor int
		afterAnchor, afterCursor   int
	}{
		{
			name:        "empty code block caret",
			source:      "",
			replacement: "```\n\n```",
			afterAnchor: 4,
			afterCursor: 4,
		},
		{
			name:         "reversed selection",
			source:       "hello world",
			replacement:  "**world**",
			beforeAnchor: 11,
			beforeCursor: 6,
			afterAnchor:  8,
			afterCursor:  13,
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			e := NewScratchEditor([]byte(test.source))
			e.SetSelection(test.beforeAnchor, test.beforeCursor)
			start, end := test.beforeAnchor, test.beforeCursor
			if start > end {
				start, end = end, start
			}
			if err := e.ReplaceWithSelection(start, end, []byte(test.replacement), test.afterAnchor, test.afterCursor); err != nil {
				t.Fatal(err)
			}
			if anchor, cursor := e.Selection(); anchor != test.afterAnchor || cursor != test.afterCursor {
				t.Fatalf("post-edit selection = %d:%d, want %d:%d", anchor, cursor, test.afterAnchor, test.afterCursor)
			}

			if err := e.Undo(); err != nil {
				t.Fatal(err)
			}
			if got := string(e.Buffer.Text()); got != test.source {
				t.Fatalf("undo text = %q, want %q", got, test.source)
			}
			if anchor, cursor := e.Selection(); anchor != test.beforeAnchor || cursor != test.beforeCursor {
				t.Fatalf("undo selection = %d:%d, want %d:%d", anchor, cursor, test.beforeAnchor, test.beforeCursor)
			}

			if err := e.Redo(); err != nil {
				t.Fatal(err)
			}
			if anchor, cursor := e.Selection(); anchor != test.afterAnchor || cursor != test.afterCursor {
				t.Fatalf("redo selection = %d:%d, want %d:%d", anchor, cursor, test.afterAnchor, test.afterCursor)
			}
		})
	}
}

func TestEditorInputReplacementNormalizesEnterAndPreservesPostSelection(t *testing.T) {
	source := []byte("  alpha\r\n  beta")
	e := NewScratchEditor(source)
	start := len([]byte("  alpha"))

	if err := e.ReplaceInputWithSelection(start, start, []byte{'\n'}, start, start, start+4, start+4); err != nil {
		t.Fatal(err)
	}
	want := "  alpha\r\n  \r\n  beta"
	if got := string(e.Buffer.Text()); got != want {
		t.Fatalf("input Enter = %q, want %q", got, want)
	}
	if anchor, cursor := e.Selection(); anchor != start+4 || cursor != start+4 {
		t.Fatalf("post-Enter selection = %d:%d, want %d:%d", anchor, cursor, start+4, start+4)
	}

	if err := e.Undo(); err != nil {
		t.Fatal(err)
	}
	if got := string(e.Buffer.Text()); got != string(source) {
		t.Fatalf("undo text = %q, want %q", got, source)
	}
	if anchor, cursor := e.Selection(); anchor != start || cursor != start {
		t.Fatalf("undo selection = %d:%d, want %d:%d", anchor, cursor, start, start)
	}
	if err := e.Redo(); err != nil {
		t.Fatal(err)
	}
	if got := string(e.Buffer.Text()); got != want {
		t.Fatalf("redo text = %q, want %q", got, want)
	}
	if anchor, cursor := e.Selection(); anchor != start+4 || cursor != start+4 {
		t.Fatalf("redo selection = %d:%d, want %d:%d", anchor, cursor, start+4, start+4)
	}
}

func TestEditorSelectionAwareNoOpMovesSelectionWithoutUndo(t *testing.T) {
	e := NewScratchEditor([]byte("abc"))
	e.SetCursor(0)
	beforeRevision := e.Revision()

	if err := e.ReplaceWithSelection(0, 0, nil, 2, 2); err != nil {
		t.Fatal(err)
	}
	if anchor, cursor := e.Selection(); anchor != 2 || cursor != 2 {
		t.Fatalf("no-op selection = %d:%d, want 2:2", anchor, cursor)
	}
	if got := e.Revision(); got != beforeRevision {
		t.Fatalf("no-op selection revision = %d, want %d", got, beforeRevision)
	}
}

func TestEditorWordNavigationMatchesShireiClassRuns(t *testing.T) {
	cases := []struct {
		text      string
		from      int
		wantLeft  int
		wantRight int
	}{
		{"hello world", 0, 0, 5},
		{"hello world", 5, 0, 11},
		{"hello world", 8, 6, 11},
		{"/opt/brew", 1, 0, 4},
		{"/opt/brew", 4, 1, 5},
		{"foo, bar", 3, 0, 4},
		{"foo, bar", 4, 3, 8},
		{"a_b2 c", 0, 0, 4},
		{"   ", 1, 0, 3},
		{"", 0, 0, 0},
	}
	for _, tc := range cases {
		b := NewBuffer([]byte(tc.text))
		if got := b.PreviousWord(tc.from); got != tc.wantLeft {
			t.Errorf("PreviousWord(%q, %d) = %d, want %d", tc.text, tc.from, got, tc.wantLeft)
		}
		if got := b.NextWord(tc.from); got != tc.wantRight {
			t.Errorf("NextWord(%q, %d) = %d, want %d", tc.text, tc.from, got, tc.wantRight)
		}
	}

	// Japanese script transitions are word boundaries, and combining marks
	// remain part of the surrounding word run.
	b := NewBuffer([]byte("漢字かなカナab"))
	for _, tc := range []struct{ at, left, right int }{
		{0, 0, 6}, {6, 0, 12}, {12, 6, 18}, {18, 12, 20}, {20, 18, 20},
	} {
		if got := b.PreviousWord(tc.at); got != tc.left {
			t.Errorf("PreviousWord(Japanese, %d) = %d, want %d", tc.at, got, tc.left)
		}
		if got := b.NextWord(tc.at); got != tc.right {
			t.Errorf("NextWord(Japanese, %d) = %d, want %d", tc.at, got, tc.right)
		}
	}
	b = NewBuffer([]byte("cafe\u0301s x"))
	if got := b.NextWord(0); got != len([]byte("cafe\u0301s")) {
		t.Fatalf("NextWord(combining word) = %d, want %d", got, len([]byte("cafe\u0301s")))
	}
	// An inherited combining mark after a Han base has a different script
	// class, but word motion must still stop only at a grapheme boundary.
	b = NewBuffer([]byte("漢\u0301字"))
	if got := b.NextWord(0); got != len([]byte("漢\u0301")) {
		t.Fatalf("NextWord(Han plus inherited mark) = %d, want %d", got, len([]byte("漢\u0301")))
	}
	if got := b.PreviousWord(len([]byte("漢\u0301"))); got != 0 {
		t.Fatalf("PreviousWord(Han plus inherited mark) = %d, want 0", got)
	}
}

func TestBufferWordRangeAtMatchesWordMotionClasses(t *testing.T) {
	cases := []struct {
		text      string
		at        int
		wantStart int
		wantEnd   int
	}{
		{"hello world", 1, 0, 5},
		{"hello world", 5, 5, 6},
		{"hello world", 8, 6, 11},
		{"hello world", len("hello world"), 6, 11},
		{"/opt/brew", 0, 0, 1},
		{"/opt/brew", 2, 1, 4},
		{"foo, bar", 3, 3, 4},
		{"   ", 1, 0, 3},
		{"漢字かなカナab", 0, 0, len([]byte("漢字"))},
		{"cafe\u0301s", len([]byte("cafe\u0301")), 0, len([]byte("cafe\u0301s"))},
	}
	for _, tc := range cases {
		b := NewBuffer([]byte(tc.text))
		start, end, ok := b.WordRangeAt(tc.at)
		if !ok || start != tc.wantStart || end != tc.wantEnd {
			t.Errorf("WordRangeAt(%q, %d) = %d:%d, %v; want %d:%d, true", tc.text, tc.at, start, end, ok, tc.wantStart, tc.wantEnd)
		}
	}
	empty := NewBuffer(nil)
	if _, _, ok := empty.WordRangeAt(0); ok {
		t.Fatal("empty buffer returned a word range")
	}
}

func TestEditorWordNavigationPreservesSelectionAndInvalidByteSafety(t *testing.T) {
	e := NewScratchEditor([]byte("hello world"))
	e.SetCursor(0)
	e.MoveWordRight(true)
	if e.Cursor != 5 || e.Anchor != 0 {
		t.Fatalf("shift-word-right selection = %d:%d, want 0:5", e.Anchor, e.Cursor)
	}
	e.MoveWordRight(true)
	if e.Cursor != 11 || e.Anchor != 0 {
		t.Fatalf("second shift-word-right selection = %d:%d, want 0:11", e.Anchor, e.Cursor)
	}
	e.MoveWordLeft(false)
	if e.Cursor != 6 || e.Anchor != 6 {
		t.Fatalf("word-left collapse = %d:%d, want 6:6", e.Anchor, e.Cursor)
	}

	// Malformed bytes remain one-byte navigation units and never cause a
	// result inside the valid UTF-8 rune on either side.
	b := NewBuffer([]byte{'a', ' ', 0xff, 'b', 0xc3})
	for _, tc := range []struct {
		name      string
		got, want int
	}{
		{"next through invalid", b.NextWord(1), 3},
		{"previous before invalid", b.PreviousWord(3), 2},
		{"previous trailing invalid", b.PreviousWord(5), 4},
	} {
		if tc.got != tc.want {
			t.Errorf("%s = %d, want %d", tc.name, tc.got, tc.want)
		}
	}

	b = NewBuffer(append([]byte("é"), 0x80))
	if got := b.PreviousWord(b.ByteLen()); got != len([]byte("é")) {
		t.Fatalf("PreviousWord after malformed continuation = %d, want %d", got, len([]byte("é")))
	}
}

func TestEditorWordDeletionUsesWordNavigationBoundaries(t *testing.T) {
	e := NewScratchEditor([]byte("hello world"))
	e.SetCursor(len([]byte("hello world")))
	if err := e.DeleteWordBackward(); err != nil {
		t.Fatal(err)
	}
	if got := string(e.Buffer.Text()); got != "hello " || e.Cursor != len([]byte("hello ")) {
		t.Fatalf("backward word delete = %q at %d", got, e.Cursor)
	}

	e = NewScratchEditor([]byte("hello world"))
	e.SetCursor(len("hello "))
	if err := e.DeleteWordForward(); err != nil {
		t.Fatal(err)
	}
	if got := string(e.Buffer.Text()); got != "hello " || e.Cursor != len("hello ") {
		t.Fatalf("forward word delete = %q at %d", got, e.Cursor)
	}

	e = NewScratchEditor([]byte("hello world"))
	e.SetSelection(2, 8)
	if err := e.DeleteWordBackward(); err != nil {
		t.Fatal(err)
	}
	if got := string(e.Buffer.Text()); got != "herld" {
		t.Fatalf("selection word delete = %q", got)
	}
}

func TestEditorCompositionAndBidiAffinity(t *testing.T) {
	e := NewScratchEditor([]byte("שלום"))
	e.SetCursor(0)
	e.BeginComposition("かな", [2]int{1, 2})
	if got := e.Composition(); got.Text != "かな" || got.Sel != [2]int{1, 2} {
		t.Fatalf("composition = %+v", got)
	}
	if err := e.CommitComposition(); err != nil {
		t.Fatal(err)
	}
	if string(e.Buffer.Text()) != "かなשלום" {
		t.Fatalf("composition commit = %q", e.Buffer.Text())
	}
	e.SetAffinity(AffinityTrailing)
	if e.DirectionAt() != DirectionRTL {
		t.Fatalf("direction at RTL text = %v", e.DirectionAt())
	}
	if e.Affinity != AffinityTrailing {
		t.Fatalf("affinity = %v", e.Affinity)
	}
}

func TestEditorSelectionDeletionHitTestingAndCompositionCancel(t *testing.T) {
	e := NewScratchEditor([]byte("one\ntwo"))
	e.SetSelection(4, 1)
	if from, to := e.selection(); from != 1 || to != 4 {
		t.Fatalf("selection = %d:%d, want 1:4", from, to)
	}
	if got := e.Copy(); got != "ne\n" {
		t.Fatalf("copy = %q", got)
	}
	if err := e.DeleteForward(); err != nil {
		t.Fatal(err)
	}
	if got := string(e.Buffer.Text()); got != "otwo" {
		t.Fatalf("selection delete = %q", got)
	}
	if err := e.Undo(); err != nil || string(e.Buffer.Text()) != "one\ntwo" {
		t.Fatalf("undo deletion = %q, err=%v", e.Buffer.Text(), err)
	}

	e.SetCursor(0)
	if at, ok := e.HitTest(1, 2, AffinityTrailing); !ok || at != len("one\n")+2 {
		t.Fatalf("hit test = %d, %v", at, ok)
	}
	if e.Affinity != AffinityTrailing {
		t.Fatalf("hit-test affinity = %v", e.Affinity)
	}
	e.BeginComposition("仮", [2]int{0, 1})
	e.CancelComposition()
	if got := e.Composition(); got != (Composition{}) {
		t.Fatalf("cancelled composition = %+v", got)
	}
}

func TestEditorOffsetsSnapToUTF8Boundaries(t *testing.T) {
	e := NewScratchEditor([]byte("éx"))
	e.SetCursor(1)
	if e.Cursor != 0 {
		t.Fatalf("cursor in multibyte rune = %d, want 0", e.Cursor)
	}
	e.SetSelection(1, 3)
	if e.Anchor != 0 || e.Cursor != 3 {
		t.Fatalf("selection boundaries = %d:%d, want 0:3", e.Anchor, e.Cursor)
	}
}

func TestResetAdvancesRevisionIdentity(t *testing.T) {
	e := NewScratchEditor([]byte("before"))
	if err := e.Insert([]byte(" edit")); err != nil {
		t.Fatal(err)
	}
	oldRevision := e.Revision()
	e.SetPreferredVerticalX(42)
	e.Reset([]byte("after"))
	if e.Revision() == oldRevision {
		t.Fatalf("reset reused revision %d", e.Revision())
	}
	if got := string(e.Buffer.Text()); got != "after" {
		t.Fatalf("reset text = %q", got)
	}
	if _, ok := e.EditsSince(oldRevision); ok {
		t.Fatal("reset should discard the old edit journal")
	}
	if _, ok := e.PreferredVerticalX(); ok {
		t.Fatal("reset retained preferred vertical X")
	}
}

func TestEditorBackspaceTreatsMalformedUTF8AsByteUnits(t *testing.T) {
	tests := []struct {
		name   string
		source []byte
		at     int
		want   []byte
	}{
		{name: "isolated continuation", source: []byte{'a', 0x80, 'b'}, at: 2, want: []byte{'a', 'b'}},
		{name: "truncated lead", source: []byte{'a', 0xe2, 0x82}, at: 3, want: []byte{'a', 0xe2}},
		{name: "malformed lead before ascii", source: []byte{0xc3, 'x'}, at: 2, want: []byte{0xc3}},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			e := NewScratchEditor(test.source)
			e.SetCursor(test.at)
			if err := e.Backspace(); err != nil {
				t.Fatal(err)
			}
			if got := e.Buffer.Text(); !bytes.Equal(got, test.want) {
				t.Fatalf("after backspace = %x, want %x", got, test.want)
			}
			if err := e.Undo(); err != nil {
				t.Fatal(err)
			}
			if got := e.Buffer.Text(); !bytes.Equal(got, test.source) {
				t.Fatalf("after undo = %x, want %x", got, test.source)
			}
			if err := e.Redo(); err != nil {
				t.Fatal(err)
			}
			if got := e.Buffer.Text(); !bytes.Equal(got, test.want) {
				t.Fatalf("after redo = %x, want %x", got, test.want)
			}
		})
	}
}

func TestEditorMalformedUTF8OffsetsRemainEditable(t *testing.T) {
	e := NewScratchEditor([]byte{0xe2, 0x82, 'x'})
	e.SetCursor(1)
	if e.Cursor != 1 {
		t.Fatalf("cursor in malformed sequence = %d, want 1", e.Cursor)
	}
	if err := e.Backspace(); err != nil {
		t.Fatal(err)
	}
	if got := e.Buffer.Text(); !bytes.Equal(got, []byte{0x82, 'x'}) {
		t.Fatalf("deleting malformed lead = %x, want 82 78", got)
	}
	e.SetCursor(1)
	if err := e.Backspace(); err != nil {
		t.Fatal(err)
	}
	if got := e.Buffer.Text(); !bytes.Equal(got, []byte{'x'}) {
		t.Fatalf("deleting malformed continuation = %x, want 78", got)
	}
	if err := e.Undo(); err != nil {
		t.Fatal(err)
	}
	if got := e.Buffer.Text(); !bytes.Equal(got, []byte{0x82, 'x'}) {
		t.Fatalf("undo malformed continuation = %x, want 82 78", got)
	}
	if err := e.Undo(); err != nil {
		t.Fatal(err)
	}
	if got := e.Buffer.Text(); !bytes.Equal(got, []byte{0xe2, 0x82, 'x'}) {
		t.Fatalf("undo malformed lead = %x, want e2 82 78", got)
	}
}

func TestMalformedUTF8StaysSeparateFromCombiningMarks(t *testing.T) {
	source := []byte{0xff, 0xcc, 0x81, 'x'} // malformed byte, then U+0301.
	e := NewScratchEditor(source)
	e.SetCursor(0)
	if err := e.DeleteForward(); err != nil {
		t.Fatal(err)
	}
	if got := e.Buffer.Text(); !bytes.Equal(got, []byte{0xcc, 0x81, 'x'}) {
		t.Fatalf("forward deletion = %x, want cc 81 78", got)
	}

	e = NewScratchEditor([]byte{0xff, 0xcc, 0x81})
	e.SetCursor(e.Buffer.ByteLen())
	if err := e.Backspace(); err != nil {
		t.Fatal(err)
	}
	if got := e.Buffer.Text(); !bytes.Equal(got, []byte{0xff}) {
		t.Fatalf("backspace deletion = %x, want ff", got)
	}
}

func TestTreeBufferLineCursor(t *testing.T) {
	b := NewBuffer([]byte("one\ntwo\n\nthree"))
	cursor, ok := b.NewLineCursor(0)
	if !ok {
		t.Fatal("new line cursor failed")
	}
	for line := 0; ; line++ {
		got, ok := cursor.Line()
		if !ok {
			t.Fatalf("line cursor %d invalid", line)
		}
		want, _ := b.Line(line)
		if got != want {
			t.Fatalf("cursor line %d = %q, want %q", line, got, want)
		}
		if line+1 == b.LineCount() {
			if cursor.Next() {
				t.Fatal("cursor advanced past last line")
			}
			break
		}
		if !cursor.Next() {
			t.Fatalf("cursor stopped before line %d", line+1)
		}
	}
}

// sliceOracle retains the former linear piece sequence as test-only storage.
// It is intentionally not used by the application; it exists to differential
// test the balanced Buffer against the implementation it replaced.
type sliceOracle struct {
	original []byte
	added    []byte
	pieces   []piece
	bytes    int
	newlines int
}

func newSliceOracle(source []byte) sliceOracle {
	o := sliceOracle{original: append([]byte(nil), source...), bytes: len(source)}
	if len(source) > 0 {
		o.pieces = []piece{{source: originalSource, length: len(source), newlines: bytes.Count(source, []byte{'\n'})}}
		o.newlines = o.pieces[0].newlines
	}
	return o
}

func (o *sliceOracle) insert(at int, text []byte) {
	start := len(o.added)
	o.added = append(o.added, text...)
	index := o.splitAt(at)
	o.pieces = append(o.pieces, piece{})
	copy(o.pieces[index+1:], o.pieces[index:])
	o.pieces[index] = piece{source: addedSource, start: start, length: len(text), newlines: bytes.Count(text, []byte{'\n'})}
	o.bytes += len(text)
	o.newlines += bytes.Count(text, []byte{'\n'})
}

func (o *sliceOracle) delete(start, end int) {
	from := o.splitAt(start)
	to := o.splitAt(end)
	for _, p := range o.pieces[from:to] {
		o.newlines -= p.newlines
	}
	o.pieces = append(o.pieces[:from], o.pieces[to:]...)
	o.bytes -= end - start
}

func (o *sliceOracle) text() []byte { return o.slice(0, o.bytes) }

func (o *sliceOracle) lines() int { return o.newlines + 1 }

func (o *sliceOracle) line(line int) []byte {
	start := 0
	for i := 0; i < line; i++ {
		start += bytes.IndexByte(o.text()[start:], '\n') + 1
	}
	end := bytes.IndexByte(o.text()[start:], '\n')
	if end < 0 {
		end = o.bytes - start
	}
	return o.text()[start : start+end]
}

func (o *sliceOracle) splitAt(at int) int {
	if at <= 0 {
		return 0
	}
	if at >= o.bytes {
		return len(o.pieces)
	}
	offset := 0
	for i, p := range o.pieces {
		if at == offset {
			return i
		}
		if at < offset+p.length {
			leftLength := at - offset
			left := p
			left.length = leftLength
			left.newlines = bytes.Count(o.pieceBytes(p)[:leftLength], []byte{'\n'})
			right := p
			right.start += leftLength
			right.length -= leftLength
			right.newlines -= left.newlines
			o.pieces = append(o.pieces, piece{})
			copy(o.pieces[i+2:], o.pieces[i+1:])
			o.pieces[i] = left
			o.pieces[i+1] = right
			return i + 1
		}
		offset += p.length
	}
	return len(o.pieces)
}

func (o *sliceOracle) pieceBytes(p piece) []byte {
	if p.source == originalSource {
		return o.original[p.start : p.start+p.length]
	}
	return o.added[p.start : p.start+p.length]
}

func (o *sliceOracle) slice(start, end int) []byte {
	out := make([]byte, 0, end-start)
	offset := 0
	for _, p := range o.pieces {
		pieceEnd := offset + p.length
		if pieceEnd <= start {
			offset = pieceEnd
			continue
		}
		if offset >= end {
			break
		}
		from := 0
		if start > offset {
			from = start - offset
		}
		to := p.length
		if end < pieceEnd {
			to = end - offset
		}
		out = append(out, o.pieceBytes(p)[from:to]...)
		offset = pieceEnd
	}
	return out
}

func TestTreeBufferDifferentialAgainstSliceOracle(t *testing.T) {
	source := []byte("one\ntwo\nthree\nfour\n")
	b := NewBuffer(source)
	o := newSliceOracle(source)
	rng := rand.New(rand.NewSource(0x53435241544348))
	insertions := [][]byte{[]byte("x"), []byte("\n"), []byte("ab\n"), []byte("é")}

	for step := 0; step < 5000; step++ {
		at := rng.Intn(o.bytes + 1)
		if rng.Intn(3) == 0 || o.bytes == 0 {
			text := insertions[rng.Intn(len(insertions))]
			if err := b.Insert(at, text); err != nil {
				t.Fatal(err)
			}
			o.insert(at, text)
		} else {
			end := at + rng.Intn(8)
			if end > o.bytes {
				end = o.bytes
			}
			if err := b.Delete(at, end); err != nil {
				t.Fatal(err)
			}
			o.delete(at, end)
		}

		if !bytes.Equal(b.Text(), o.text()) {
			t.Fatalf("step %d text mismatch", step)
		}
		if b.LineCount() != o.lines() {
			t.Fatalf("step %d line count = %d, want %d", step, b.LineCount(), o.lines())
		}
		if step%17 == 0 {
			for line := 0; line < o.lines(); line++ {
				got, _ := b.Line(line)
				if !bytes.Equal([]byte(got), o.line(line)) {
					t.Fatalf("step %d line %d = %q, want %q", step, line, got, o.line(line))
				}
			}
		}
	}
	checkTreeInvariants(t, b.root)
	cursor, ok := b.NewLineCursor(0)
	if !ok {
		t.Fatal("fragmented line cursor failed")
	}
	for line := 0; ; line++ {
		got, ok := cursor.Line()
		if !ok {
			t.Fatalf("fragmented cursor line %d invalid", line)
		}
		want, _ := b.Line(line)
		if got != want {
			t.Fatalf("fragmented cursor line %d = %q, want %q", line, got, want)
		}
		if line+1 == b.LineCount() {
			break
		}
		if !cursor.Next() {
			t.Fatalf("fragmented cursor stopped before line %d", line+1)
		}
	}
}

func checkTreeInvariants(t *testing.T, n *pieceNode) (bytes, newlines, pieces int) {
	t.Helper()
	if n == nil {
		return 0, 0, 0
	}
	leftBytes, leftNewlines, leftPieces := checkTreeInvariants(t, n.left)
	rightBytes, rightNewlines, rightPieces := checkTreeInvariants(t, n.right)
	if n.left != nil && n.left.priority > n.priority {
		t.Fatalf("left heap invariant violated")
	}
	if n.right != nil && n.right.priority > n.priority {
		t.Fatalf("right heap invariant violated")
	}
	wantBytes := leftBytes + n.piece.length + rightBytes
	wantNewlines := leftNewlines + n.piece.newlines + rightNewlines
	wantPieces := leftPieces + 1 + rightPieces
	if n.bytes != wantBytes || n.newlines != wantNewlines || n.pieces != wantPieces {
		t.Fatalf("node summary = (%d,%d,%d), want (%d,%d,%d)", n.bytes, n.newlines, n.pieces, wantBytes, wantNewlines, wantPieces)
	}
	return wantBytes, wantNewlines, wantPieces
}
