//go:build darwin || linux

package main

import (
	"bytes"
	"encoding/binary"
	"io"
	"os/exec"
	"strings"
	"testing"
	"time"

	terminalpty "scratchpad/experiments/terminal-pty"
)

func TestWorkerInteractiveShellStartsWithDumbParentTerm(t *testing.T) {
	zsh, err := exec.LookPath("zsh")
	if err != nil {
		t.Skip("zsh is not installed")
	}
	t.Setenv("TERM", "dumb")
	controlReader, controlWriter := io.Pipe()
	outputReader, outputWriter := io.Pipe()
	defer controlWriter.Close()
	defer outputReader.Close()
	done := make(chan error, 1)
	go func() {
		done <- run([]string{"80", "24", zsh, "-f", "-i"}, controlReader, outputWriter)
	}()
	timeout := time.AfterFunc(5*time.Second, func() { _ = outputReader.CloseWithError(io.ErrNoProgress) })
	defer timeout.Stop()
	frame, err := terminalpty.ReadFrame(outputReader)
	if err != nil {
		t.Fatalf("read initial interactive shell output: %v", err)
	}
	if frame.Type != terminalpty.FrameOutput || len(frame.Payload) == 0 {
		t.Fatalf("initial interactive shell frame = type %d payload %q", frame.Type, frame.Payload)
	}
	if err := terminalpty.WriteFrame(controlWriter, terminalpty.Frame{Type: terminalpty.FrameCancel}); err != nil {
		t.Fatalf("cancel interactive shell: %v", err)
	}
	for {
		frame, err = terminalpty.ReadFrame(outputReader)
		if err != nil {
			t.Fatalf("read interactive shell exit: %v", err)
		}
		if frame.Type == terminalpty.FrameExit {
			break
		}
	}
	if err := <-done; err != nil {
		t.Fatalf("worker returned error after cancel: %v", err)
	}
}

func TestWorkerLiveInputResizeOutputBurstAndExit(t *testing.T) {
	controlReader, controlWriter := io.Pipe()
	outputReader, outputWriter := io.Pipe()
	done := make(chan error, 1)
	script := `printf 'LIVE-READY\n'; IFS= read -r value; printf 'LIVE-INPUT:%s\n' "$value"; stty size | sed 's/^/LIVE-SIZE:/'; i=0; while [ "$i" -lt 2500 ]; do printf 'BURST-%04d payload-for-bounded-frame-check\n' "$i"; i=$((i+1)); done; printf 'BURST-END\n'`
	go func() {
		done <- run([]string{"80", "24", "/bin/sh", "-c", script}, controlReader, outputWriter)
	}()

	var output bytes.Buffer
	var resized bool
	var resizeSent bool
	var inputSent bool
	var frames int
	var outputFrames int
	timeout := time.AfterFunc(10*time.Second, func() { _ = outputReader.CloseWithError(io.ErrNoProgress) })
	defer timeout.Stop()
	for {
		frame, err := terminalpty.ReadFrame(outputReader)
		if err != nil {
			t.Fatalf("read worker frame: %v", err)
		}
		frames++
		switch frame.Type {
		case terminalpty.FrameOutput:
			outputFrames++
			output.Write(frame.Payload)
		case terminalpty.FrameResize:
			if len(frame.Payload) != 8 ||
				binary.LittleEndian.Uint16(frame.Payload[0:2]) != 91 ||
				binary.LittleEndian.Uint16(frame.Payload[2:4]) != 33 ||
				binary.LittleEndian.Uint16(frame.Payload[4:6]) != 9 ||
				binary.LittleEndian.Uint16(frame.Payload[6:8]) != 18 {
				t.Fatalf("resize acknowledgement = %v", frame.Payload)
			}
			resized = true
			if !inputSent {
				if err := terminalpty.WriteFrame(controlWriter, terminalpty.Frame{Type: terminalpty.FrameInput, Payload: []byte("probe-input\n")}); err != nil {
					t.Fatal(err)
				}
				inputSent = true
			}
		case terminalpty.FrameError:
			t.Fatalf("worker error frame: %s", frame.Payload)
		case terminalpty.FrameExit:
			if len(frame.Payload) != 4 || int32(binary.LittleEndian.Uint32(frame.Payload)) != 0 {
				t.Fatalf("worker exit frame = %v", frame.Payload)
			}
			if !resized {
				t.Fatal("worker exited without acknowledging resize")
			}
			if err := <-done; err != nil {
				t.Fatalf("worker returned error: %v", err)
			}
			text := output.String()
			for _, marker := range []string{"LIVE-READY", "LIVE-INPUT:probe-input", "LIVE-SIZE:33 91", "BURST-2499", "BURST-END"} {
				if !strings.Contains(text, marker) {
					t.Errorf("worker output %q lacks %q", text[len(text)-min(len(text), 400):], marker)
				}
			}
			if frames < 3 {
				t.Errorf("burst was not split into bounded output frames: got %d frames", frames)
			}
			if outputFrames > 100 {
				t.Errorf("PTY burst was not coalesced into bounded frames: got %d output frames", outputFrames)
			}
			return
		default:
			t.Fatalf("unexpected worker frame type %d", frame.Type)
		}
		if !resizeSent && strings.Contains(output.String(), "LIVE-READY") {
			var resize [8]byte
			binary.LittleEndian.PutUint16(resize[0:2], 91)
			binary.LittleEndian.PutUint16(resize[2:4], 33)
			binary.LittleEndian.PutUint16(resize[4:6], 9)
			binary.LittleEndian.PutUint16(resize[6:8], 18)
			if err := terminalpty.WriteFrame(controlWriter, terminalpty.Frame{Type: terminalpty.FrameResizeRequest, Payload: resize[:]}); err != nil {
				t.Fatal(err)
			}
			resizeSent = true
		}
	}
}

func TestWorkerStartErrorIsFramed(t *testing.T) {
	var output bytes.Buffer
	controlReader := io.NopCloser(bytes.NewReader(nil))
	err := run([]string{"80", "24", "/path/that/does/not/exist"}, controlReader, &output)
	if err == nil {
		t.Fatal("missing executable returned nil")
	}
	frame, readErr := terminalpty.ReadFrame(bytes.NewReader(output.Bytes()))
	if readErr != nil {
		t.Fatal(readErr)
	}
	if frame.Type != terminalpty.FrameError || !strings.Contains(string(frame.Payload), "start PTY child") {
		t.Fatalf("error frame = type %d payload %q", frame.Type, frame.Payload)
	}
	exitFrame, readErr := terminalpty.ReadFrame(bytes.NewReader(output.Bytes()[5+len(frame.Payload):]))
	if readErr != nil || exitFrame.Type != terminalpty.FrameExit || int32(binary.LittleEndian.Uint32(exitFrame.Payload)) != -1 {
		t.Fatalf("error exit frame = type %d payload %v, err %v", exitFrame.Type, exitFrame.Payload, readErr)
	}
}

func TestWorkerPreservesNonzeroChildExitStatus(t *testing.T) {
	controlReader, controlWriter := io.Pipe()
	outputReader, outputWriter := io.Pipe()
	done := make(chan error, 1)
	go func() {
		done <- run([]string{"80", "24", "/bin/sh", "-c", "exit 23"}, controlReader, outputWriter)
	}()
	defer controlWriter.Close()
	defer outputReader.Close()

	for {
		frame, err := terminalpty.ReadFrame(outputReader)
		if err != nil {
			t.Fatalf("read worker frame: %v", err)
		}
		switch frame.Type {
		case terminalpty.FrameOutput:
			continue
		case terminalpty.FrameError:
			t.Fatalf("unexpected worker error frame: %s", frame.Payload)
		case terminalpty.FrameExit:
			if len(frame.Payload) != 4 || int32(binary.LittleEndian.Uint32(frame.Payload)) != 23 {
				t.Fatalf("worker exit status = %v, want 23", frame.Payload)
			}
			if err := <-done; err != nil {
				t.Fatalf("worker returned error: %v", err)
			}
			return
		default:
			t.Fatalf("unexpected worker frame type %d", frame.Type)
		}
	}
}

func TestWorkerControlPipeEOFStopsLongRunningChild(t *testing.T) {
	controlReader, controlWriter := io.Pipe()
	outputReader, outputWriter := io.Pipe()
	done := make(chan error, 1)
	go func() {
		done <- run([]string{"80", "24", "/bin/sh", "-c", "printf 'EOF-READY\\n'; sleep 30"}, controlReader, outputWriter)
	}()
	defer controlWriter.Close()
	defer outputReader.Close()

	timeout := time.AfterFunc(3*time.Second, func() { _ = outputReader.CloseWithError(io.ErrNoProgress) })
	defer timeout.Stop()
	ready := false
	finished := false
	for !finished {
		frame, err := terminalpty.ReadFrame(outputReader)
		if err != nil {
			t.Fatalf("read worker frame: %v", err)
		}
		switch frame.Type {
		case terminalpty.FrameOutput:
			if strings.Contains(string(frame.Payload), "EOF-READY") && !ready {
				ready = true
				if err := controlWriter.Close(); err != nil {
					t.Fatalf("close control pipe: %v", err)
				}
			}
		case terminalpty.FrameError:
			if !strings.Contains(string(frame.Payload), "read PTY controls") {
				t.Fatalf("unexpected worker error frame: %s", frame.Payload)
			}
		case terminalpty.FrameExit:
			if !ready {
				t.Fatal("worker exited before the child announced readiness")
			}
			if len(frame.Payload) != 4 || int32(binary.LittleEndian.Uint32(frame.Payload)) == 0 {
				t.Fatalf("control EOF left long-running child successful: %v", frame.Payload)
			}
			finished = true
		default:
			t.Fatalf("unexpected worker frame type %d", frame.Type)
		}
	}
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("worker returned error: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("worker did not stop child after control-pipe EOF")
	}
}
