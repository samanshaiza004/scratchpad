package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"io"
	"reflect"
	"sync"
	"testing"
	"time"

	pty "github.com/aymanbagabas/go-pty"
	terminalpty "scratchpad/experiments/terminal-pty"
)

func TestTerminalChildEnvironmentProvidesUsableTerm(t *testing.T) {
	tests := []struct {
		name   string
		parent []string
		want   []string
	}{
		{
			name:   "missing TERM",
			parent: []string{"PATH=/bin", "LANG=en_US.UTF-8"},
			want:   []string{"PATH=/bin", "LANG=en_US.UTF-8", "TERM=xterm-256color"},
		},
		{
			name:   "dumb TERM",
			parent: []string{"TERM=dumb", "PATH=/bin"},
			want:   []string{"TERM=xterm-256color", "PATH=/bin"},
		},
		{
			name:   "usable TERM preserved",
			parent: []string{"TERM=screen-256color", "PATH=/bin"},
			want:   []string{"TERM=screen-256color", "PATH=/bin"},
		},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			if got := terminalChildEnvironment(test.parent); !reflect.DeepEqual(got, test.want) {
				t.Fatalf("terminalChildEnvironment() = %v, want %v", got, test.want)
			}
		})
	}
}

type regressionPTY struct {
	chunks        [][]byte
	readStarted   chan struct{}
	resizeStarted chan struct{}
	resizeRelease chan struct{}
	readIndex     int
}

func (p *regressionPTY) Read(dst []byte) (int, error) {
	if p.readIndex >= len(p.chunks) {
		return 0, io.EOF
	}
	chunk := p.chunks[p.readIndex]
	p.readIndex++
	n := copy(dst, chunk)
	if p.readStarted != nil {
		p.readStarted <- struct{}{}
	}
	return n, nil
}

func (*regressionPTY) Write(data []byte) (int, error) { return len(data), nil }
func (*regressionPTY) Close() error                   { return nil }
func (*regressionPTY) Name() string                   { return "regression-pty" }
func (*regressionPTY) Command(string, ...string) *pty.Cmd {
	return nil
}
func (*regressionPTY) CommandContext(context.Context, string, ...string) *pty.Cmd {
	return nil
}
func (p *regressionPTY) Resize(int, int) error {
	if p.resizeStarted != nil {
		close(p.resizeStarted)
		<-p.resizeRelease
	}
	return nil
}
func (*regressionPTY) Fd() uintptr { return 0 }

type gatedSlowWriter struct {
	started chan struct{}
	release <-chan struct{}
	once    sync.Once
	buffer  bytes.Buffer
}

func (w *gatedSlowWriter) Write(data []byte) (int, error) {
	w.once.Do(func() {
		close(w.started)
		<-w.release
	})
	time.Sleep(time.Millisecond)
	return w.buffer.Write(data)
}

type observedBufferWriter struct {
	started chan struct{}
	once    sync.Once
	buffer  bytes.Buffer
}

func (w *observedBufferWriter) Write(data []byte) (int, error) {
	w.once.Do(func() { close(w.started) })
	return w.buffer.Write(data)
}

func TestStreamPTYPreservesReadChunksAcrossCancellationWithSlowConsumer(t *testing.T) {
	const chunkCount = 10
	chunks := make([][]byte, chunkCount)
	var expected []byte
	for i := range chunks {
		chunks[i] = bytes.Repeat([]byte{byte(i + 1)}, outputChunkBytes)
		expected = append(expected, chunks[i]...)
	}
	readStarted := make(chan struct{}, chunkCount)
	terminal := &regressionPTY{chunks: chunks, readStarted: readStarted}
	release := make(chan struct{})
	writer := &gatedSlowWriter{started: make(chan struct{}), release: release}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	done := make(chan error, 1)
	go func() { done <- streamPTY(ctx, terminal, cancel, &frameWriter{w: writer}) }()
	select {
	case <-writer.started:
	case <-time.After(2 * time.Second):
		t.Fatal("slow output writer did not start")
	}
	for i := 0; i < chunkCount; i++ {
		select {
		case <-readStarted:
		case <-time.After(2 * time.Second):
			t.Fatalf("PTY reader only returned %d chunks", i)
		}
	}
	// The stream consumer is held in its first frame write. With the eight
	// queued slots full, the reader has already read chunk ten and is blocked
	// handing it off when cancellation becomes observable.
	cancel()
	time.Sleep(25 * time.Millisecond)
	close(release)
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("streamPTY returned error: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("streamPTY did not drain and finish after cancellation")
	}

	got := readOutputFrames(t, bytes.NewReader(writer.buffer.Bytes()))
	if !bytes.Equal(got, expected) {
		t.Fatalf("output lost or changed during cancellation: got %d bytes, want %d", len(got), len(expected))
	}
}

func TestResizeAckPrecedesOutputProducedAtNewPTYSize(t *testing.T) {
	terminal := &regressionPTY{
		resizeStarted: make(chan struct{}),
		resizeRelease: make(chan struct{}),
	}
	writer := &observedBufferWriter{started: make(chan struct{})}
	frames := &frameWriter{w: writer}
	resizeDone := make(chan error, 1)
	go func() {
		_, err := frames.resize(terminal, 91, 33, 9, 18)
		resizeDone <- err
	}()
	select {
	case <-terminal.resizeStarted:
	case <-time.After(2 * time.Second):
		t.Fatal("PTY resize did not start")
	}

	outputDone := make(chan error, 1)
	go func() {
		outputDone <- frames.write(terminalpty.Frame{Type: terminalpty.FrameOutput, Payload: []byte("new-size-output")})
	}()
	select {
	case <-writer.started:
		t.Fatal("output reached the frame writer before resize acknowledgement")
	case <-time.After(25 * time.Millisecond):
	}
	close(terminal.resizeRelease)
	if err := <-resizeDone; err != nil {
		t.Fatalf("resize acknowledgement failed: %v", err)
	}
	if err := <-outputDone; err != nil {
		t.Fatalf("new-size output frame failed: %v", err)
	}

	reader := bytes.NewReader(writer.buffer.Bytes())
	first, err := terminalpty.ReadFrame(reader)
	if err != nil {
		t.Fatal(err)
	}
	second, err := terminalpty.ReadFrame(reader)
	if err != nil {
		t.Fatal(err)
	}
	if first.Type != terminalpty.FrameResize || len(first.Payload) != 8 ||
		binary.LittleEndian.Uint16(first.Payload[0:2]) != 91 ||
		binary.LittleEndian.Uint16(first.Payload[2:4]) != 33 ||
		binary.LittleEndian.Uint16(first.Payload[4:6]) != 9 ||
		binary.LittleEndian.Uint16(first.Payload[6:8]) != 18 ||
		second.Type != terminalpty.FrameOutput || string(second.Payload) != "new-size-output" {
		t.Fatalf("frame order = (%d, %q), (%d, %q)", first.Type, first.Payload, second.Type, second.Payload)
	}
}

func TestParseResizeRequestRequiresFourNonzeroDimensions(t *testing.T) {
	valid := []byte{91, 0, 33, 0, 9, 0, 18, 0}
	cols, rows, cellWidth, cellHeight, err := parseResizeRequest(valid)
	if err != nil || cols != 91 || rows != 33 || cellWidth != 9 || cellHeight != 18 {
		t.Fatalf("parse valid resize = (%d, %d, %d, %d, %v)", cols, rows, cellWidth, cellHeight, err)
	}

	if _, _, _, _, err := parseResizeRequest(valid[:7]); err == nil {
		t.Fatal("accepted resize payload with only three and a half u16 fields")
	}
	for _, index := range []int{0, 2, 4, 6} {
		zeroDimension := append([]byte(nil), valid...)
		zeroDimension[index] = 0
		zeroDimension[index+1] = 0
		if _, _, _, _, err := parseResizeRequest(zeroDimension); err == nil {
			t.Errorf("accepted zero dimension in u16 field at byte %d", index)
		}
	}
}

func readOutputFrames(t *testing.T, reader io.Reader) []byte {
	t.Helper()
	var output []byte
	for {
		frame, err := terminalpty.ReadFrame(reader)
		if err == io.EOF {
			return output
		}
		if err != nil {
			t.Fatalf("read output frame: %v", err)
		}
		if frame.Type != terminalpty.FrameOutput {
			t.Fatalf("unexpected frame type %d", frame.Type)
		}
		output = append(output, frame.Payload...)
	}
}
