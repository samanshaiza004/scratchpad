package ptyprobe

import (
	"bufio"
	"context"
	"io"
	"os"
	"strings"
	"testing"
	"time"

	pty "github.com/aymanbagabas/go-pty"
)

const maxOutput = 4096

// TestProbeChild is also the executable launched inside the PTY. It uses a
// fixed test-binary entry point and environment-selected behavior, so no shell
// parses a command string or user-provided data.
func TestProbeChild(t *testing.T) {
	mode := os.Getenv("TERMINAL_PTY_PROBE_CHILD")
	if mode == "" {
		return
	}
	childMain(mode)
	os.Exit(0)
}

func TestPTYRoundTripResizeExitAndTeardown(t *testing.T) {
	p, cmd, output := startChild(t, "roundtrip", 101, 37)
	if _, err := p.Write([]byte("probe-input\n")); err != nil {
		t.Fatalf("write PTY input: %v", err)
	}
	got, err := finishChild(t, p, cmd, output)
	if err != nil {
		t.Fatalf("wait roundtrip child: %v", err)
	}
	if !strings.Contains(got, "child:probe-input") {
		t.Fatalf("round-trip output %q lacks child response", got)
	}

	p2, cmd2, output2 := startChild(t, "size", 101, 37)
	got, err = finishChild(t, p2, cmd2, output2)
	if err != nil {
		t.Fatalf("wait resize child: %v", err)
	}
	if !strings.Contains(got, "size:101x37") {
		t.Fatalf("resized dimensions absent from %q", got)
	}

	p3, cmd3, output3 := startChild(t, "exit", 80, 24)
	got, err = finishChild(t, p3, cmd3, output3)
	if err == nil || !strings.Contains(err.Error(), "exit status 23") {
		t.Fatalf("exit code: got %v, output %q", err, got)
	}
}

func TestPTYContextCancelAndTeardown(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 250*time.Millisecond)
	defer cancel()
	p, err := pty.New()
	if err != nil {
		t.Fatal(err)
	}
	cmd := p.CommandContext(ctx, testBinary(), "-test.run=^TestProbeChild$")
	cmd.Env = append(os.Environ(), "TERMINAL_PTY_PROBE_CHILD=wait")
	if err := cmd.Start(); err != nil {
		_ = p.Close()
		t.Fatalf("start cancel child: %v", err)
	}
	readDone := drainBounded(p)
	err = cmd.Wait()
	_ = p.Close()
	<-readDone
	if err == nil || ctx.Err() == nil {
		t.Fatalf("cancel result = %v, context = %v", err, ctx.Err())
	}
}

func startChild(t *testing.T, mode string, cols, rows int) (pty.Pty, *pty.Cmd, <-chan string) {
	t.Helper()
	p, err := pty.New()
	if err != nil {
		t.Fatal(err)
	}
	if err := p.Resize(cols, rows); err != nil {
		_ = p.Close()
		t.Fatalf("resize PTY: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	cmd := p.CommandContext(ctx, testBinary(), "-test.run=^TestProbeChild$")
	cmd.Env = append(os.Environ(), "TERMINAL_PTY_PROBE_CHILD="+mode)
	if err := cmd.Start(); err != nil {
		cancel()
		_ = p.Close()
		t.Fatalf("start child: %v", err)
	}
	t.Cleanup(func() {
		// finishChild already waited for the process and closed the PTY. The
		// pinned ConPTY implementation does not make Close idempotent, so only
		// perform teardown here when an assertion returned before completion.
		if cmd.ProcessState != nil {
			return
		}
		cancel()
		_ = p.Close()
		_ = cmd.Wait() // Reap the child even when an assertion fails early.
	})
	return p, cmd, drainBounded(p)
}

func testBinary() string {
	path, err := os.Executable()
	if err != nil {
		panic(err)
	}
	return path
}

func collect(t *testing.T, ch <-chan string) string {
	t.Helper()
	select {
	case got := <-ch:
		return got
	case <-time.After(5 * time.Second):
		t.Fatal("PTY output timed out")
		return ""
	}
}

func finishChild(t *testing.T, p pty.Pty, cmd *pty.Cmd, output <-chan string) (string, error) {
	t.Helper()
	// The PTY keeps its slave/output handles alive in the parent. Wait for the
	// child before closing them, then collect the drained output. Waiting for
	// EOF before closing the PTY hangs on Linux because the parent still owns a
	// slave handle even after the child exits.
	err := cmd.Wait()
	_ = p.Close()
	return collect(t, output), err
}

func drainBounded(r io.Reader) <-chan string {
	ch := make(chan string, 1)
	go func() {
		var retained strings.Builder
		buf := make([]byte, 1024)
		for {
			n, err := r.Read(buf)
			if n > 0 && retained.Len() < maxOutput {
				remaining := maxOutput - retained.Len()
				if n > remaining {
					n = remaining
				}
				_, _ = retained.Write(buf[:n])
			}
			if err != nil {
				break // EOF/EIO is expected after PTY teardown.
			}
		}
		ch <- retained.String()
	}()
	return ch
}

func readOneLine() (string, error) {
	s, err := bufio.NewReader(io.LimitReader(os.Stdin, maxOutput)).ReadString('\n')
	return strings.TrimSpace(s), err
}
