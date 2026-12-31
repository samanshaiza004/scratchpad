package main

import (
	"bytes"
	"context"
	"io"
	"sync"
	"testing"
	"time"

	pty "github.com/aymanbagabas/go-pty"
	terminalpty "scratchpad/experiments/terminal-pty"
)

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
		_, err := frames.resize(terminal, 91, 33)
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
	if first.Type != terminalpty.FrameResize || second.Type != terminalpty.FrameOutput || string(second.Payload) != "new-size-output" {
		t.Fatalf("frame order = (%d, %q), (%d, %q)", first.Type, first.Payload, second.Type, second.Payload)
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
