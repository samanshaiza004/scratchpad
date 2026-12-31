package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
)

const (
	terminalEnabledDefine = "-define:SCRATCHPAD_TERMINAL_ENABLED=true"
	terminalWorkerEnv     = "SCRATCHPAD_TERMINAL_WORKER_PATH"
	terminalEnabledEnv    = "SCRATCHPAD_TERMINAL_ENABLED"
	ghosttyVTVersion      = "1.0.0"
)

type terminalBuildArtifacts struct {
	WorkerPath string
}

func validateTerminalOption(command string, enabled bool, goos string) error {
	if !enabled {
		return nil
	}
	if command != "build" && command != "run" {
		return errors.New("--terminal is supported only by the build and run commands")
	}
	if goos != "darwin" {
		return terminalUnsupportedHostError(goos)
	}
	return nil
}

func terminalEnabledForCommand(command string, requested bool, goos string) bool {
	if requested {
		return true
	}
	return goos == "darwin" && (command == "build" || command == "run")
}

func terminalUnsupportedHostError(goos string) error {
	return fmt.Errorf("--terminal currently supports macOS only; the Ghostty development adapter has no %s build yet", goos)
}

func terminalArtifactDirectory(out string) string {
	return filepath.Join(out, "terminal")
}

func terminalWorkerPath(out, goos string) string {
	name := "terminal-pty-worker"
	if goos == "windows" {
		name += ".exe"
	}
	return filepath.Join(terminalArtifactDirectory(out), name)
}

func terminalGhosttyPrefix(root string, env []string) string {
	prefix := envValue(env, "TERMINAL_VT_GHOSTTY_PREFIX")
	if prefix == "" {
		return filepath.Join(root, "experiments", "terminal-vt", ".out", "libghostty-vt-"+ghosttyVTVersion)
	}
	if !filepath.IsAbs(prefix) {
		prefix = filepath.Join(root, prefix)
	}
	return filepath.Clean(prefix)
}

func buildTerminalArtifacts(root, out, goExe, caliberRoot string, env []string) (terminalBuildArtifacts, error) {
	if runtime.GOOS != "darwin" {
		return terminalBuildArtifacts{}, terminalUnsupportedHostError(runtime.GOOS)
	}

	terminalDir := terminalArtifactDirectory(out)
	if err := os.MkdirAll(terminalDir, 0o755); err != nil {
		return terminalBuildArtifacts{}, fmt.Errorf("create terminal artifact directory: %w", err)
	}
	worker := terminalWorkerPath(out, runtime.GOOS)
	workerModule := filepath.Join(root, "experiments", "terminal-pty")
	if err := runCommand(workerModule, os.Environ(), "build terminal PTY worker", goExe,
		"build", "-o", worker, "./worker"); err != nil {
		return terminalBuildArtifacts{}, err
	}

	prefix := terminalGhosttyPrefix(root, env)
	helperEnv := setEnv(env, "TERMINAL_VT_GHOSTTY_PREFIX", prefix)
	helper := filepath.Join(root, "experiments", "terminal-vt", "tools", "build_ghostty.sh")
	if err := runCommand(root, helperEnv, "prepare checksummed libghostty-vt", helper); err != nil {
		return terminalBuildArtifacts{}, err
	}
	ghosttyHeader := filepath.Join(prefix, "include", "ghostty", "vt.h")
	ghosttySourceLibrary := filepath.Join(prefix, "lib", "libghostty-vt.1.dylib")
	if err := requireRegularFile(ghosttyHeader, "Ghostty VT header"); err != nil {
		return terminalBuildArtifacts{}, err
	}
	if err := requireRegularFile(ghosttySourceLibrary, "Ghostty VT library"); err != nil {
		return terminalBuildArtifacts{}, err
	}

	adapterSource := filepath.Join(root, "experiments", "terminal-vt", "adapter")
	archive := filepath.Join(terminalDir, "libterminalvtadapter.a")
	ghosttyObject := filepath.Join(terminalDir, "ghostty_adapter.o")
	caliberObject := filepath.Join(terminalDir, "caliber_api.o")
	compiler := envValue(env, "TERMINAL_VT_CC")
	if compiler == "" {
		compiler = "cc"
	}
	archiver := envValue(env, "TERMINAL_VT_AR")
	if archiver == "" {
		archiver = "ar"
	}
	commonCArgs := []string{"-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", "-mmacosx-version-min=14.0",
		"-I" + filepath.Join(prefix, "include"), "-I" + filepath.Join(caliberRoot, "include")}
	if err := runCommand(root, env, "compile Ghostty terminal adapter", compiler,
		append(append([]string(nil), commonCArgs...), "-c", filepath.Join(adapterSource, "adapter.c"), "-o", ghosttyObject)...); err != nil {
		return terminalBuildArtifacts{}, err
	}
	if err := runCommand(root, env, "compile Caliber terminal adapter", compiler,
		append(append([]string(nil), commonCArgs...), "-c", filepath.Join(adapterSource, "caliber_api.c"), "-o", caliberObject)...); err != nil {
		return terminalBuildArtifacts{}, err
	}
	if err := runCommand(root, env, "archive terminal C adapter", archiver, "rcs", archive, ghosttyObject, caliberObject); err != nil {
		return terminalBuildArtifacts{}, err
	}

	ghosttyLibrary := filepath.Join(terminalDir, filepath.Base(ghosttySourceLibrary))
	if err := copyFile(ghosttySourceLibrary, ghosttyLibrary); err != nil {
		return terminalBuildArtifacts{}, fmt.Errorf("stage libghostty-vt: %w", err)
	}
	if err := runCommand(root, nil, "make libghostty-vt relocatable", "install_name_tool",
		"-id", "@rpath/libghostty-vt.1.dylib", ghosttyLibrary); err != nil {
		return terminalBuildArtifacts{}, err
	}

	return terminalBuildArtifacts{WorkerPath: worker}, nil
}

func requireRegularFile(path, description string) error {
	info, err := os.Stat(path)
	if err != nil {
		return fmt.Errorf("%s is missing at %s: %w", description, path, err)
	}
	if !info.Mode().IsRegular() {
		return fmt.Errorf("%s is not a regular file: %s", description, path)
	}
	return nil
}

func terminalCompilerArguments(arguments []string, enabled bool) []string {
	result := append([]string(nil), arguments...)
	if !enabled {
		return result
	}
	for _, argument := range result {
		if argument == terminalEnabledDefine {
			return result
		}
	}
	return append(result, terminalEnabledDefine)
}

func appendTerminalLinkerFlags(existing, out string) string {
	terminalDir := terminalArtifactDirectory(out)
	parts := []string{
		"-L" + quoteLinkerPath(terminalDir),
		quoteLinkerPath(filepath.Join(terminalDir, "libterminalvtadapter.a")),
		quoteLinkerPath(filepath.Join(terminalDir, "libghostty-vt.1.dylib")),
		"-L" + quoteLinkerPath(out), "-lcaliber_ffi",
		"-Wl,-rpath,@executable_path", "-Wl,-rpath,@executable_path/terminal",
	}
	if strings.TrimSpace(existing) != "" {
		return strings.TrimSpace(existing) + " " + strings.Join(parts, " ")
	}
	return strings.Join(parts, " ")
}

func terminalLinkerFlagsFor(existing, out string, enabled bool) string {
	if !enabled {
		return existing
	}
	return appendTerminalLinkerFlags(existing, out)
}

func terminalRuntimeEnvironment(env []string, enabled bool, worker string) []string {
	if !enabled {
		env = unsetEnv(env, terminalEnabledEnv)
		return unsetEnv(env, terminalWorkerEnv)
	}
	env = setEnv(env, terminalEnabledEnv, "1")
	return setEnv(env, terminalWorkerEnv, worker)
}
