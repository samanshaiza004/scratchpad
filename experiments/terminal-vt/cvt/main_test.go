//go:build darwin && cgo

package main

import (
	"bytes"
	"encoding/binary"
	"strings"
	"testing"

	"charm.land/cvt"
)

func TestSnapshotV1EncodingRoundTrip(t *testing.T) {
	term := cvt.NewEmulator(80, 24)
	defer term.Close()
	if _, err := term.WriteString("hello\r\nworld"); err != nil {
		t.Fatal(err)
	}
	encoded := encodeSnapshot(term)
	decoded, err := decodeSnapshot(encoded)
	if err != nil {
		t.Fatal(err)
	}
	if decoded.Cols != 80 || decoded.Rows != 24 || decoded.Alternate || !decoded.CursorVisible {
		t.Fatalf("snapshot metadata = %+v", decoded)
	}
	wantText := strings.TrimRight(term.String(), "\n")
	if decoded.Text != wantText || binary.LittleEndian.Uint32(encoded[20:24]) != uint32(len(decoded.Text)) {
		t.Fatalf("snapshot text mismatch: %q / %q", decoded.Text, wantText)
	}
	if !bytes.Equal(encoded[:4], []byte("TVS1")) {
		t.Fatalf("snapshot magic = %q", encoded[:4])
	}
}

func TestCaliberSnapshotRoundTrip(t *testing.T) {
	boundary, err := newCaliberBoundary()
	if err != nil {
		t.Fatal(err)
	}
	defer boundary.close()
	input := []byte("TVS1\x50\x00\x18\x00sample")
	output, revision, copied, err := boundary.roundTrip(input)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(input, output) || revision == 0 || copied != uint64(len(input)*2) {
		t.Fatalf("round trip: equal=%v revision=%d copied=%d", bytes.Equal(input, output), revision, copied)
	}
}
