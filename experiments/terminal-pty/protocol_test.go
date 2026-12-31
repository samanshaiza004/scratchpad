package ptyprobe

import (
	"bytes"
	"encoding/binary"
	"errors"
	"testing"
)

func TestFrameRoundTripAndBounds(t *testing.T) {
	want := Frame{Type: FrameOutput, Payload: bytes.Repeat([]byte("vt"), 4096)}
	var wire bytes.Buffer
	if err := WriteFrame(&wire, want); err != nil {
		t.Fatal(err)
	}
	got, err := ReadFrame(&wire)
	if err != nil {
		t.Fatal(err)
	}
	if got.Type != want.Type || !bytes.Equal(got.Payload, want.Payload) {
		t.Fatalf("frame mismatch: type=%d payload=%d bytes", got.Type, len(got.Payload))
	}

	oversized := Frame{Type: FrameOutput, Payload: make([]byte, MaxFramePayload+1)}
	if err := WriteFrame(&wire, oversized); !errors.Is(err, ErrInvalidFrameLength) {
		t.Fatalf("oversized write error = %v", err)
	}
	var header [5]byte
	header[0] = FrameOutput
	binary.LittleEndian.PutUint32(header[1:], MaxFramePayload+1)
	if _, err := ReadFrame(bytes.NewReader(header[:])); !errors.Is(err, ErrInvalidFrameLength) {
		t.Fatalf("oversized read error = %v", err)
	}
}
