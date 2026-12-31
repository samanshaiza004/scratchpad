package main

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"time"

	pty "github.com/aymanbagabas/go-pty"
	terminalpty "scratchpad/experiments/terminal-pty"
)

const outputChunkBytes = 16 * 1024
const outputQuietPeriod = 2 * time.Millisecond

type frameWriter struct {
	mu sync.Mutex
	w  io.Writer
}

func (w *frameWriter) write(frame terminalpty.Frame) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	return terminalpty.WriteFrame(w.w, frame)
}

func (w *frameWriter) resize(terminal pty.Pty, cols, rows, cellWidth, cellHeight int) (applied bool, err error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if err := terminal.Resize(cols, rows); err != nil {
		return false, err
	}
	var payload [8]byte
	binary.LittleEndian.PutUint16(payload[0:2], uint16(cols))
	binary.LittleEndian.PutUint16(payload[2:4], uint16(rows))
	binary.LittleEndian.PutUint16(payload[4:6], uint16(cellWidth))
	binary.LittleEndian.PutUint16(payload[6:8], uint16(cellHeight))
	return true, terminalpty.WriteFrame(w.w, terminalpty.Frame{Type: terminalpty.FrameResize, Payload: payload[:]})
}

func parseResizeRequest(payload []byte) (cols, rows, cellWidth, cellHeight int, err error) {
	if len(payload) != 8 {
		return 0, 0, 0, 0, errors.New("resize control must contain four u16 dimensions")
	}
	cols = int(binary.LittleEndian.Uint16(payload[0:2]))
	rows = int(binary.LittleEndian.Uint16(payload[2:4]))
	cellWidth = int(binary.LittleEndian.Uint16(payload[4:6]))
	cellHeight = int(binary.LittleEndian.Uint16(payload[6:8]))
	if cols == 0 || rows == 0 || cellWidth == 0 || cellHeight == 0 {
		return 0, 0, 0, 0, errors.New("resize dimensions must be nonzero")
	}
	return cols, rows, cellWidth, cellHeight, nil
}

func main() {
	if err := run(os.Args[1:], os.Stdin, os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(args []string, controls io.ReadCloser, output io.Writer) error {
	if len(args) < 3 {
		return emitError(output, "usage: terminal-pty-worker COLS ROWS EXECUTABLE [ARG ...]")
	}
	cols, err := strconv.Atoi(args[0])
	if err != nil || cols < 1 || cols > 65535 {
		return emitError(output, "invalid initial terminal columns")
	}
	rows, err := strconv.Atoi(args[1])
	if err != nil || rows < 1 || rows > 65535 {
		return emitError(output, "invalid initial terminal rows")
	}

	terminal, err := pty.New()
	if err != nil {
		return emitError(output, "create PTY: "+err.Error())
	}
	if err := terminal.Resize(cols, rows); err != nil {
		_ = terminal.Close()
		return emitError(output, "initial PTY resize: "+err.Error())
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	cmd := terminal.CommandContext(ctx, args[2], args[3:]...)
	cmd.Env = terminalChildEnvironment(os.Environ())
	if err := cmd.Start(); err != nil {
		_ = terminal.Close()
		return emitError(output, "start PTY child: "+err.Error())
	}

	frames := &frameWriter{w: output}
	readDone := make(chan error, 1)
	go func() {
		readDone <- streamPTY(ctx, terminal, cancel, frames)
	}()

	controlDone := make(chan error, 1)
	go func() {
		controlDone <- readControls(ctx, controls, terminal, cancel, frames)
	}()

	waitErr := cmd.Wait()
	cancel()
	var controlErr error
	controlFinished := false
	select {
	case controlErr = <-controlDone:
		controlFinished = true
	case <-time.After(100 * time.Millisecond):
		// Closing a platform pipe is not guaranteed to interrupt a concurrent
		// Read immediately. The PTY child has exited; process teardown reclaims
		// this worker-local reader if the host pipe does not wake it.
	}
	_ = terminal.Close()
	readErr := <-readDone

	if controlFinished && controlErr != nil && !errors.Is(controlErr, os.ErrClosed) {
		_ = frames.write(terminalpty.Frame{Type: terminalpty.FrameError, Payload: []byte("read PTY controls: " + controlErr.Error())})
	}
	if readErr != nil && !errors.Is(readErr, os.ErrClosed) {
		if err := frames.write(terminalpty.Frame{Type: terminalpty.FrameError, Payload: []byte("stream PTY output: " + readErr.Error())}); err != nil {
			return err
		}
	}
	status := int32(0)
	if waitErr != nil || readErr != nil {
		var exitErr *exec.ExitError
		if errors.As(waitErr, &exitErr) {
			status = int32(exitErr.ExitCode())
		} else {
			status = -1
		}
	}
	payload := make([]byte, 4)
	binary.LittleEndian.PutUint32(payload, uint32(status))
	writeErr := frames.write(terminalpty.Frame{Type: terminalpty.FrameExit, Payload: payload})
	_ = controls.Close() // the worker has published its terminal exit frame
	return writeErr
}

func terminalChildEnvironment(parent []string) []string {
	result := make([]string, 0, len(parent)+1)
	termFound := false
	for _, entry := range parent {
		key, value, hasValue := strings.Cut(entry, "=")
		if key != "TERM" {
			result = append(result, entry)
			continue
		}
		termFound = true
		if !hasValue || value == "" || value == "dumb" {
			result = append(result, "TERM=xterm-256color")
		} else {
			result = append(result, entry)
		}
	}
	if !termFound {
		result = append(result, "TERM=xterm-256color")
	}
	return result
}

func streamPTY(ctx context.Context, terminal pty.Pty, cancel context.CancelFunc, frames *frameWriter) error {
	chunks := make(chan []byte, 8)
	readerDone := make(chan error, 1)
	go func() {
		defer close(chunks)
		buf := make([]byte, outputChunkBytes)
		for {
			n, err := terminal.Read(buf)
			if n > 0 {
				chunk := append([]byte(nil), buf[:n]...)
				select {
				case chunks <- chunk:
				case <-ctx.Done():
					// A successful PTY read owns these bytes. Cancellation stops
					// the child, but the stream loop must still receive this chunk.
					chunks <- chunk
				}
			}
			if err != nil {
				readerDone <- err
				return
			}
		}
	}()

	batch := make([]byte, 0, outputChunkBytes)
	timer := time.NewTimer(time.Hour)
	defer timer.Stop()
	if !timer.Stop() {
		<-timer.C
	}
	timerActive := false
	resetQuietTimer := func() {
		if timerActive && !timer.Stop() {
			select {
			case <-timer.C:
			default:
			}
		}
		timer.Reset(outputQuietPeriod)
		timerActive = true
	}
	stopQuietTimer := func() {
		if timerActive && !timer.Stop() {
			select {
			case <-timer.C:
			default:
			}
		}
		timerActive = false
	}
	flush := func() error {
		if len(batch) == 0 {
			return nil
		}
		err := frames.write(terminalpty.Frame{Type: terminalpty.FrameOutput, Payload: batch})
		batch = batch[:0]
		return err
	}

	for {
		if len(batch) == 0 {
			chunk, ok := <-chunks
			if !ok {
				return finishPTYRead(readerDone)
			}
			batch = append(batch, chunk...)
			resetQuietTimer()
			if len(batch) == outputChunkBytes {
				if err := flush(); err != nil {
					stopPTYReader(cancel, chunks, readerDone)
					return err
				}
				stopQuietTimer()
			}
			continue
		}

		select {
		case chunk, ok := <-chunks:
			if !ok {
				stopQuietTimer()
				if err := flush(); err != nil {
					stopPTYReader(cancel, chunks, readerDone)
					return err
				}
				return finishPTYRead(readerDone)
			}
			if len(batch)+len(chunk) > outputChunkBytes {
				if err := flush(); err != nil {
					stopPTYReader(cancel, chunks, readerDone)
					return err
				}
			}
			batch = append(batch, chunk...)
			resetQuietTimer()
			if len(batch) == outputChunkBytes {
				if err := flush(); err != nil {
					stopPTYReader(cancel, chunks, readerDone)
					return err
				}
				stopQuietTimer()
			}
		case <-timer.C:
			timerActive = false
			if err := flush(); err != nil {
				stopPTYReader(cancel, chunks, readerDone)
				return err
			}
		}
	}
}

func stopPTYReader(cancel context.CancelFunc, chunks <-chan []byte, readerDone <-chan error) {
	cancel()
	for range chunks {
		// The output sink failed, so the queued bytes cannot be published.
		// Continue draining to let the PTY reader finish after its child stops.
	}
	<-readerDone
}

func finishPTYRead(readerDone <-chan error) error {
	err := <-readerDone
	if expectedPTYEnd(err) {
		return nil
	}
	return err
}

func readControls(ctx context.Context, r io.Reader, terminal pty.Pty, cancel context.CancelFunc, frames *frameWriter) error {
	for {
		frame, err := terminalpty.ReadFrame(r)
		if err != nil {
			if errors.Is(err, io.EOF) || errors.Is(err, io.ErrClosedPipe) || errors.Is(err, os.ErrClosed) {
				if ctx.Err() != nil {
					return nil
				}
				cancel()
				return err
			}
			cancel()
			return err
		}
		if ctx.Err() != nil {
			return nil
		}
		switch frame.Type {
		case terminalpty.FrameInput:
			if err := writePTY(terminal, frame.Payload); err != nil {
				if writeErr := frames.write(terminalpty.Frame{Type: terminalpty.FrameError, Payload: []byte("write PTY input: " + err.Error())}); writeErr != nil {
					cancel()
					return writeErr
				}
			}
		case terminalpty.FrameResizeRequest:
			cols, rows, cellWidth, cellHeight, err := parseResizeRequest(frame.Payload)
			if err != nil {
				if writeErr := frames.write(terminalpty.Frame{Type: terminalpty.FrameError, Payload: []byte(err.Error())}); writeErr != nil {
					cancel()
					return writeErr
				}
				continue
			}
			applied, err := frames.resize(terminal, cols, rows, cellWidth, cellHeight)
			if err != nil && !applied {
				if writeErr := frames.write(terminalpty.Frame{Type: terminalpty.FrameError, Payload: []byte("resize PTY: " + err.Error())}); writeErr != nil {
					cancel()
					return writeErr
				}
				continue
			}
			if err != nil {
				cancel()
				return err
			}
		case terminalpty.FrameCancel:
			if len(frame.Payload) != 0 {
				if err := frames.write(terminalpty.Frame{Type: terminalpty.FrameError, Payload: []byte("cancel control must be empty")}); err != nil {
					cancel()
					return err
				}
				continue
			}
			cancel()
			return nil
		default:
			cancel()
			return fmt.Errorf("unknown PTY control frame type %d", frame.Type)
		}
	}
}

func writePTY(terminal pty.Pty, data []byte) error {
	for len(data) > 0 {
		n, err := terminal.Write(data)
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

func emitError(output io.Writer, message string) error {
	if err := terminalpty.WriteFrame(output, terminalpty.Frame{Type: terminalpty.FrameError, Payload: []byte(message)}); err != nil {
		return err
	}
	var exitPayload [4]byte
	binary.LittleEndian.PutUint32(exitPayload[:], 0xffffffff)
	if err := terminalpty.WriteFrame(output, terminalpty.Frame{Type: terminalpty.FrameExit, Payload: exitPayload[:]}); err != nil {
		return err
	}
	return errors.New(message)
}
