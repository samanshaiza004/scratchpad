package ptyprobe

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
)

// MaxFramePayload bounds every message crossing the PTY worker pipe. Output
// frames use smaller chunks so a blocked consumer also applies backpressure to
// the PTY reader without retaining an unbounded burst in Go memory.
const MaxFramePayload = 64 * 1024

const (
	FrameOutput byte = iota + 1
	FrameExit
	FrameError
	FrameResize
)

const (
	FrameInput         byte = 0x11
	FrameResizeRequest byte = 0x12
	FrameCancel        byte = 0x13
)

type Frame struct {
	Type    byte
	Payload []byte
}

var ErrInvalidFrameLength = errors.New("terminal PTY frame length is invalid")

// ReadFrame reads one bounded frame: one type byte, a little-endian uint32
// payload length, then exactly that many bytes.
func ReadFrame(r io.Reader) (Frame, error) {
	var header [5]byte
	if _, err := io.ReadFull(r, header[:]); err != nil {
		return Frame{}, err
	}
	length := binary.LittleEndian.Uint32(header[1:])
	if length > MaxFramePayload {
		return Frame{}, fmt.Errorf("%w: %d > %d", ErrInvalidFrameLength, length, MaxFramePayload)
	}
	payload := make([]byte, int(length))
	if _, err := io.ReadFull(r, payload); err != nil {
		return Frame{}, err
	}
	return Frame{Type: header[0], Payload: payload}, nil
}

// WriteFrame writes one frame and rejects oversized payloads before writing a
// partial header. It handles writers that make short writes.
func WriteFrame(w io.Writer, frame Frame) error {
	if len(frame.Payload) > MaxFramePayload {
		return fmt.Errorf("%w: %d > %d", ErrInvalidFrameLength, len(frame.Payload), MaxFramePayload)
	}
	var header [5]byte
	header[0] = frame.Type
	binary.LittleEndian.PutUint32(header[1:], uint32(len(frame.Payload)))
	if err := writeFull(w, header[:]); err != nil {
		return err
	}
	return writeFull(w, frame.Payload)
}

func writeFull(w io.Writer, data []byte) error {
	for len(data) > 0 {
		n, err := w.Write(data)
		if n > 0 {
			data = data[n:]
		}
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
	}
	return nil
}
