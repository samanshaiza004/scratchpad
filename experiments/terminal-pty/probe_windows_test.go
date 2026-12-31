//go:build windows

package ptyprobe

import (
	"strings"
	"testing"
)

func TestPTYResizeProbeUsesConsoleOutputDevice(t *testing.T) {
	p, cmd, output := startChild(t, "size-detail", 79, 31)
	got, err := finishChild(t, p, cmd, output)
	if err != nil {
		t.Fatalf("wait CONOUT$ size child: %v, output %q", err, got)
	}
	if !strings.Contains(got, "size-conout:79x31") {
		t.Fatalf("CONOUT$ resize dimensions absent from %q", got)
	}
}
