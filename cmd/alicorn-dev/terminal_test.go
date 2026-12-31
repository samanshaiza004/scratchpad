package main

import (
	"path/filepath"
	"strings"
	"testing"
)

func TestValidateTerminalOption(t *testing.T) {
	tests := []struct {
		name    string
		command string
		enabled bool
		goos    string
		wantErr string
	}{
		{name: "default build remains supported", command: "build", goos: "linux"},
		{name: "default run remains supported", command: "run", goos: "windows"},
		{name: "macOS build", command: "build", enabled: true, goos: "darwin"},
		{name: "macOS run", command: "run", enabled: true, goos: "darwin"},
		{name: "reject test command", command: "test", enabled: true, goos: "darwin", wantErr: "only by the build and run"},
		{name: "reject package command", command: "package", enabled: true, goos: "darwin", wantErr: "only by the build and run"},
		{name: "reject Linux", command: "build", enabled: true, goos: "linux", wantErr: "supports macOS only"},
		{name: "reject Windows", command: "run", enabled: true, goos: "windows", wantErr: "supports macOS only"},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			err := validateTerminalOption(test.command, test.enabled, test.goos)
			if test.wantErr == "" {
				if err != nil {
					t.Fatalf("validateTerminalOption() error = %v", err)
				}
				return
			}
			if err == nil || !strings.Contains(err.Error(), test.wantErr) {
				t.Fatalf("validateTerminalOption() error = %v, want text containing %q", err, test.wantErr)
			}
		})
	}
}

func TestTerminalEnabledByDefaultForMacOSBuildAndRun(t *testing.T) {
	tests := []struct {
		name      string
		command   string
		requested bool
		goos      string
		want      bool
	}{
		{name: "macOS build", command: "build", goos: "darwin", want: true},
		{name: "macOS run", command: "run", goos: "darwin", want: true},
		{name: "explicit terminal on another host", command: "build", requested: true, goos: "linux", want: true},
		{name: "macOS tests stay isolated", command: "test", goos: "darwin", want: false},
		{name: "macOS package uses packager path", command: "package", goos: "darwin", want: false},
		{name: "Linux build stays native", command: "build", goos: "linux", want: false},
		{name: "Windows run stays native", command: "run", goos: "windows", want: false},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			if got := terminalEnabledForCommand(test.command, test.requested, test.goos); got != test.want {
				t.Fatalf("terminalEnabledForCommand(%q, %t, %q) = %t, want %t", test.command, test.requested, test.goos, got, test.want)
			}
		})
	}
}

func TestTerminalArtifactPathsKeepDirectoriesWithSpaces(t *testing.T) {
	out := filepath.Join(t.TempDir(), "Scratchpad Build Output")
	if got, want := terminalWorkerPath(out, "darwin"), filepath.Join(out, "terminal", "terminal-pty-worker"); got != want {
		t.Fatalf("macOS worker path = %q, want %q", got, want)
	}
	if got, want := terminalWorkerPath(out, "windows"), filepath.Join(out, "terminal", "terminal-pty-worker.exe"); got != want {
		t.Fatalf("Windows worker path = %q, want %q", got, want)
	}
}

func TestTerminalGhosttyPrefix(t *testing.T) {
	root := filepath.Join(string(filepath.Separator), "workspace with spaces")
	if got, want := terminalGhosttyPrefix(root, nil), filepath.Join(root, "experiments", "terminal-vt", ".out", "libghostty-vt-1.0.0"); got != want {
		t.Fatalf("default Ghostty prefix = %q, want %q", got, want)
	}
	custom := filepath.Join("custom tools", "ghostty")
	if got, want := terminalGhosttyPrefix(root, []string{"TERMINAL_VT_GHOSTTY_PREFIX=" + custom}), filepath.Join(root, custom); got != want {
		t.Fatalf("relative Ghostty prefix = %q, want %q", got, want)
	}
}

func TestTerminalCompilerArguments(t *testing.T) {
	base := []string{"-debug", "-define:EXISTING=true"}
	if got := terminalCompilerArguments(base, false); strings.Contains(strings.Join(got, " "), "SCRATCHPAD_TERMINAL_ENABLED") {
		t.Fatalf("default compiler arguments enabled terminal: %v", got)
	}
	got := terminalCompilerArguments(base, true)
	if got[len(got)-1] != terminalEnabledDefine {
		t.Fatalf("terminal compiler arguments = %v, want appended define %q", got, terminalEnabledDefine)
	}
	got = terminalCompilerArguments(got, true)
	if count := countString(got, terminalEnabledDefine); count != 1 {
		t.Fatalf("terminal compile define repeated %d times: %v", count, got)
	}
	if len(base) != 2 {
		t.Fatalf("terminal compiler arguments mutated caller slice: %v", base)
	}
}

func TestAppendTerminalLinkerFlagsPreservesSpacesAndExistingFlags(t *testing.T) {
	out := filepath.Join(string(filepath.Separator), "workspace with spaces", "out")
	got := appendTerminalLinkerFlags("-framework AppKit", out)
	if !strings.HasPrefix(got, "-framework AppKit ") {
		t.Fatalf("terminal linker flags lost existing flags: %q", got)
	}
	terminalDir := terminalArtifactDirectory(out)
	for _, want := range []string{
		"-L" + quoteLinkerPath(terminalDir),
		quoteLinkerPath(filepath.Join(terminalDir, "libterminalvtadapter.a")),
		quoteLinkerPath(filepath.Join(terminalDir, "libghostty-vt.1.dylib")),
		"-lcaliber_ffi", "-Wl,-rpath,@executable_path/terminal",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("terminal linker flags %q omit %q", got, want)
		}
	}
}

func TestTerminalLinkerFlagsAreOptIn(t *testing.T) {
	base := "-framework AppKit"
	if got := terminalLinkerFlagsFor(base, filepath.Join("out", "Scratchpad Build"), false); got != base {
		t.Fatalf("default linker flags changed: got %q, want %q", got, base)
	}
	if got := terminalLinkerFlagsFor(base, filepath.Join("out", "Scratchpad Build"), true); got == base || !strings.Contains(got, "libterminalvtadapter.a") {
		t.Fatalf("terminal linker flags were not added for opt-in build: %q", got)
	}
}

func TestTerminalBuildUsesMacOS14Minimum(t *testing.T) {
	args := []string{"build", "frontends/alicorn"}
	got := appendDarwinMinimumOSVersionValue(args, "darwin", "14.0")
	if got[len(got)-1] != "-minimum-os-version:14.0" {
		t.Fatalf("terminal Darwin minimum OS args = %v", got)
	}
	if nonDarwin := appendDarwinMinimumOSVersionValue(args, "linux", "14.0"); len(nonDarwin) != len(args) {
		t.Fatalf("non-Darwin minimum OS args changed: %v", nonDarwin)
	}
}

func TestTerminalRuntimeEnvironment(t *testing.T) {
	worker := filepath.Join(string(filepath.Separator), "output with spaces", "terminal", "terminal-pty-worker")
	env := []string{"OTHER=value", terminalEnabledEnv + "=old", terminalWorkerEnv + "=/old/path"}
	got := terminalRuntimeEnvironment(env, true, worker)
	if envValue(got, terminalEnabledEnv) != "1" || envValue(got, terminalWorkerEnv) != worker || envValue(got, "OTHER") != "value" {
		t.Fatalf("enabled terminal environment = %v", got)
	}
	got = terminalRuntimeEnvironment(got, false, "")
	if envValue(got, terminalEnabledEnv) != "" || envValue(got, terminalWorkerEnv) != "" || envValue(got, "OTHER") != "value" {
		t.Fatalf("default terminal environment = %v", got)
	}
}

func countString(values []string, target string) int {
	count := 0
	for _, value := range values {
		if value == target {
			count++
		}
	}
	return count
}
