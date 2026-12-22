// alicorn-dev is the build/test/smoke harness for Scratchpad's supported
// Odin/Alicorn frontend. The Go application and c-shared bridge own product
// state and semantics.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
)

type dependency struct {
	Repository string `json:"repository"`
	Ref        string `json:"ref"`
	Revision   string `json:"revision"`
}

type lockFile struct {
	Schema  uint32     `json:"schema"`
	Caliber dependency `json:"caliber"`
	Alicorn dependency `json:"alicorn"`
}

type artifactManifest struct {
	CaliberCommit string   `json:"caliber_commit"`
	AlicornCommit string   `json:"alicorn_commit"`
	ABIVersion    uint32   `json:"abi_version"`
	Artifacts     []string `json:"artifacts"`
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "alicorn-dev:", err)
		os.Exit(1)
	}
}

func run(args []string) error {
	if len(args) == 0 {
		return errors.New("usage: go run ./cmd/alicorn-dev <build|test|smoke|run|package> [options]")
	}
	command := args[0]
	flags := flag.NewFlagSet(command, flag.ContinueOnError)
	flags.SetOutput(os.Stderr)
	goPath := flags.String("go", os.Getenv("SCRATCHPAD_GO"), "64-bit Go executable (Windows cgo requires amd64)")
	odinArg := flags.String("odin", "", "Odin compiler (or use ALICORN_ODIN/PATH)")
	alicornRootArg := flags.String("alicorn-root", os.Getenv("ALICORN_CANDIDATE_ROOT"), "Alicorn checkout override for dependency validation")
	allowAlicornRevision := flags.Bool("allow-alicorn-revision", false, "allow an Alicorn candidate different from the lock")
	caliberRootArg := flags.String("caliber-root", os.Getenv("CALIBER_CANDIDATE_ROOT"), "Caliber checkout override for dependency validation")
	allowCaliberRevision := flags.Bool("allow-caliber-revision", false, "allow a Caliber candidate different from the lock")
	release := flags.Bool("release", false, "build optimized native artifacts")
	mutationDiagnostics := flags.Bool("app-mutation-diagnostics", false, "enable Alicorn's debug-only application mutation diagnostics")
	version := flags.String("version", "", "consumer package version (required for package)")
	outArg := flags.String("out", "", "artifact directory (package defaults under out/packages)")
	staticSDL := flags.Bool("static-sdl", false, "package Windows with Alicorn's prepared static SDL recipe")
	workspace := flags.String("workspace", "", "initial Scratchpad workspace directory; defaults to this checkout")
	renderer := flags.String("renderer", defaultFrontendRenderer(), "frontend renderer: sdl-gpu (reference) or webgpu (hosted)")
	gpuBackend := flags.String("backend", "d3d12", "hosted WebGPU adapter backend passed to the frontend: d3d12, vulkan, or auto")
	if err := flags.Parse(args[1:]); err != nil {
		return err
	}
	rendererName, rendererErr := normalizeFrontendRenderer(*renderer)
	if rendererErr != nil {
		return rendererErr
	}
	backendArgument, backendErr := normalizeWebGPUBackend(*gpuBackend)
	if backendErr != nil {
		return backendErr
	}
	if len(flags.Args()) != 0 {
		return fmt.Errorf("unexpected arguments: %s", strings.Join(flags.Args(), " "))
	}
	if rendererName == "webgpu" && command == "test" {
		return errors.New("--renderer=webgpu builds and runs the hosted frontend; use build, run, or smoke (the Go and Odin unit suites run against the reference renderer)")
	}
	if command != "build" && command != "test" && command != "smoke" && command != "run" && command != "package" {
		return fmt.Errorf("unknown command %q; expected build, test, smoke, run, or package", command)
	}
	if err := validateMutationDiagnosticsOption(command, *mutationDiagnostics, *release); err != nil {
		return err
	}
	if *staticSDL && command != "package" {
		return errors.New("--static-sdl is supported only by the package command")
	}
	if command == "package" {
		return errors.New("packaging is not wired for the dual-renderer frontend yet: the hosted WebGPU host links Odin's shared wgpu-native, and Alicorn's consumer packager needs a wgpu-native staging/license contract before a shipped package can start (see docs/frontends/alicorn/WEBGPU-RENDERER.md). Build/run/smoke are unaffected")
	}
	if *staticSDL && runtime.GOOS != "windows" {
		return errors.New("--static-sdl currently supports Windows x64 packages only")
	}
	root, err := repoRoot()
	if err != nil {
		return err
	}
	goExe, err := resolveGo(*goPath)
	if err != nil {
		return err
	}
	odinExe, err := resolveOdin(*odinArg)
	if err != nil {
		return err
	}
	if err := validateTools(root, goExe, odinExe); err != nil {
		return err
	}
	locked, err := readLock(root)
	if err != nil {
		return err
	}
	alicornRoot := *alicornRootArg
	if alicornRoot == "" {
		alicornRoot = filepath.Join(root, ".deps", "alicorn")
	}
	alicornRoot, err = filepath.Abs(alicornRoot)
	if err != nil {
		return err
	}
	alicornCommit, err := gitOutput(alicornRoot, "rev-parse", "HEAD")
	if err != nil {
		return fmt.Errorf("inspect Alicorn checkout at %s: %w", alicornRoot, err)
	}
	alicornCommit = strings.TrimSpace(alicornCommit)
	if err := validateLockedRevision("Alicorn", alicornCommit, locked.Alicorn.Revision, *allowAlicornRevision); err != nil {
		return err
	}
	if _, err := os.Stat(filepath.Join(alicornRoot, "runtime")); err != nil {
		return fmt.Errorf("Alicorn runtime source is missing from %s: %w", alicornRoot, err)
	}
	caliberRoot := *caliberRootArg
	if caliberRoot == "" {
		caliberRoot = filepath.Join(root, ".deps", "caliber")
	}
	caliberRoot, err = filepath.Abs(caliberRoot)
	if err != nil {
		return err
	}
	caliberCommit, err := gitOutput(caliberRoot, "rev-parse", "HEAD")
	if err != nil {
		return fmt.Errorf("inspect locked Caliber checkout: %w", err)
	}
	caliberCommit = strings.TrimSpace(caliberCommit)
	if err := validateLockedRevision("Caliber", caliberCommit, locked.Caliber.Revision, *allowCaliberRevision); err != nil {
		return err
	}
	if _, err := os.Stat(filepath.Join(caliberRoot, "include", "caliber.h")); err != nil {
		return fmt.Errorf("canonical Caliber header is missing: %w", err)
	}

	out := *outArg
	if out == "" {
		if command == "package" {
			if *version == "" {
				return errors.New("package requires --version, for example --version 0.1.1")
			}
			name := fmt.Sprintf("Scratchpad-v%s-%s-%s", strings.TrimPrefix(*version, "v"), runtime.GOOS, runtime.GOARCH)
			if *staticSDL {
				name += "-static-sdl"
			}
			out = filepath.Join("out", "packages", name)
		} else {
			out = "out/alicorn"
		}
	}
	if !filepath.IsAbs(out) {
		out = filepath.Join(root, out)
	}
	out, err = filepath.Abs(out)
	if err != nil {
		return err
	}
	if command == "package" {
		return packageScratchpad(root, alicornRoot, caliberRoot, goExe, odinExe, out, *version, *staticSDL)
	}
	if err := os.MkdirAll(out, 0o755); err != nil {
		return err
	}
	env, caliberLibrary, err := buildCaliberAndBackend(root, caliberRoot, goExe, out, *release)
	if err != nil {
		return err
	}
	if err := stageCaliberLibrary(caliberLibrary, out); err != nil {
		return err
	}
	backendPath := filepath.Join(out, backendLibraryName())
	manifest := artifactManifest{
		CaliberCommit: caliberCommit,
		AlicornCommit: alicornCommit,
		ABIVersion:    1,
		Artifacts:     []string{backendLibraryName(), filepath.Base(caliberLibrary)},
	}
	if err := writeManifest(out, manifest); err != nil {
		return err
	}
	collectionArg := "-collection:alicorn=" + filepath.ToSlash(alicornRoot)
	alikitCollectionArg := "-collection:alikit=" + filepath.ToSlash(filepath.Join(root, "third_party", "alicorn-kit"))

	if err := generateScratchpadThemes(root, alicornRoot, out, odinExe, collectionArg); err != nil {
		return err
	}
	accessKitFlags, err := accessKitLinkerFlags(alicornRoot)
	if err != nil {
		return err
	}
	accessKitCompilerArgs, err := accessKitCompilerArguments(alicornRoot)
	if err != nil {
		return err
	}
	switch command {
	case "build":
		frontendEnv, err := prepareNativeFrontendEnv(root, env)
		if err != nil {
			return err
		}
		compilerArgs := append(appMutationDiagnosticCompilerArgs(*mutationDiagnostics), accessKitCompilerArgs...)
		exe, err := buildFrontendWithOptions(root, out, odinExe, collectionArg, accessKitFlags,
			compilerArgs, true, *release, false, frontendEnv)
		if err != nil {
			return err
		}
		manifest.Artifacts = append(manifest.Artifacts, filepath.Base(exe))
		return writeManifest(out, manifest)
	case "test":
		if err := runGoTests(root, goExe, env); err != nil {
			return err
		}
		checkArgs := []string{"check", filepath.Join(root, "frontends", "alicorn"), collectionArg, alikitCollectionArg}
		checkArgs = append(checkArgs, accessKitCompilerArgs...)
		checkArgs = append(checkArgs, frontendWebGPUCompilerArguments()...)
		if err := runCommand(root, nil, "odin", odinExe, checkArgs...); err != nil {
			return fmt.Errorf("Alicorn frontend type check: %w", err)
		}
		frontendEnv, err := prepareNativeFrontendEnv(root, env)
		if err != nil {
			return err
		}
		testEnv := setEnv(frontendEnv, "SCRATCHPAD_BACKEND_LIBRARY", backendPath)
		testEnv = setRuntimePath(testEnv, out)
		testEnv = setEnv(testEnv, "SCRATCHPAD_DISABLE_RECOVERY", "1")
		testEnv = setEnv(testEnv, "SCRATCHPAD_DISABLE_SESSION", "1")
		testExe := filepath.Join(out, "scratchpad-alicorn-bridge-tests"+exeSuffix())
		if err := runCommand(root, testEnv, "odin", odinExe, "test", filepath.Join(root, "frontends", "alicorn", "bridge"), "-define:ODIN_TEST_THREADS=1", "-out:"+testExe); err != nil {
			return fmt.Errorf("Alicorn Caliber bridge/lifecycle tests: %w", err)
		}
		if runtime.GOOS == "windows" {
			sdl := filepath.Join(filepath.Dir(odinExe), "vendor", "sdl3", "SDL3.dll")
			if err := copyFile(sdl, filepath.Join(out, "SDL3.dll")); err != nil {
				return fmt.Errorf("stage SDL3 for Alicorn frontend tests: %w", err)
			}
		}
		if err := stageWebGPURuntime(odinExe, out); err != nil {
			return err
		}
		frontendTestExe := filepath.Join(out, "scratchpad-alicorn-frontend-tests"+exeSuffix())
		probeExe := filepath.Join(out, "scratchpad-crash-probe"+exeSuffix())
		probeArgs := []string{"build", filepath.Join(root, "tests", "fixtures", "crash_diagnostics"), "-debug", "-out:" + probeExe, collectionArg, alikitCollectionArg}
		probeArgs = append(probeArgs, accessKitCompilerArgs...)
		probeArgs = appendLinkerFlags(probeArgs, nativeFrontendLinkerFlagsFor(runtime.GOOS, frontendEnv, accessKitFlags))
		if err := runCommand(root, testEnv, "odin", odinExe, probeArgs...); err != nil {
			return fmt.Errorf("build diagnostic crash probe: %w", err)
		}
		testEnv = setEnv(testEnv, "SCRATCHPAD_DIAGNOSTIC_PROBE_EXE", probeExe)
		testArgs := []string{"test", filepath.Join(root, "frontends", "alicorn"), "-define:ODIN_TEST_THREADS=1", "-out:" + frontendTestExe, collectionArg, alikitCollectionArg}
		testArgs = append(testArgs, accessKitCompilerArgs...)
		testArgs = append(testArgs, frontendWebGPUCompilerArguments()...)
		testArgs = append(testArgs, appMutationDiagnosticCompilerArgs(*mutationDiagnostics)...)
		testArgs = appendLinkerFlags(testArgs, nativeFrontendLinkerFlagsFor(runtime.GOOS, frontendEnv, accessKitFlags))
		if err := runCommand(root, testEnv, "odin", odinExe, testArgs...); err != nil {
			return fmt.Errorf("Alicorn workbench integration tests: %w", err)
		}
		if runtime.GOOS != "linux" {
			// Linux has no custom title bar, so its tabs and workspace tools are
			// laid out differently. Test that layout here as well.
			if err := runCommand(root, testEnv, "odin", odinExe, append(testArgs, "-define:SCRATCHPAD_CUSTOM_TITLEBAR=false")...); err != nil {
				return fmt.Errorf("Alicorn workbench integration tests without a custom title bar: %w", err)
			}
		}
		return nil
	case "run", "smoke":
		frontendEnv, err := prepareNativeFrontendEnv(root, env)
		if err != nil {
			return err
		}
		compilerArgs := append(appMutationDiagnosticCompilerArgs(*mutationDiagnostics), accessKitCompilerArgs...)
		exe, err := buildFrontendWithOptions(root, out, odinExe, collectionArg, accessKitFlags,
			compilerArgs, true, *release, false, frontendEnv)
		if err != nil {
			return err
		}
		manifest.Artifacts = append(manifest.Artifacts, filepath.Base(exe))
		if err := writeManifest(out, manifest); err != nil {
			return err
		}
		workspacePath := *workspace
		if workspacePath == "" {
			workspacePath = root
		}
		launchEnv := setRuntimePath(frontendEnv, out)
		launchEnv = setEnv(launchEnv, "SCRATCHPAD_ALICORN_WORKSPACE", workspacePath)
		launchEnv = setEnv(launchEnv, frontendRendererEnv, rendererName)
		var launchArguments []string
		if rendererName == "webgpu" && backendArgument != "" {
			launchArguments = append(launchArguments, backendArgument)
		}
		if command == "smoke" {
			// Smoke the packaged sibling-library discovery path, even if the
			// developer's shell happens to have a backend override configured.
			launchEnv = unsetEnv(launchEnv, "SCRATCHPAD_BACKEND_LIBRARY")
			if runtime.GOOS == "linux" && os.Getenv("DISPLAY") == "" && os.Getenv("WAYLAND_DISPLAY") == "" {
				return errors.New("native smoke skipped: Linux has no DISPLAY/WAYLAND_DISPLAY; use `test` for headless foreign/type checks")
			}
			return runNativeSessionRestartSmoke(root, exe, launchEnv, launchArguments...)
		}
		return runCommand(root, launchEnv, "Alicorn frontend", exe, launchArguments...)
	}
	return nil
}

func validateMutationDiagnosticsOption(command string, enabled, release bool) error {
	if !enabled {
		return nil
	}
	if command == "package" {
		return errors.New("--app-mutation-diagnostics is for debug builds and cannot be used with package")
	}
	if release {
		return errors.New("--app-mutation-diagnostics requires a debug build; remove --release")
	}
	return nil
}

func appMutationDiagnosticCompilerArgs(enabled bool) []string {
	if !enabled {
		return nil
	}
	return []string{"-debug", "-define:ALICORN_APP_MUTATION_DIAGNOSTICS=true"}
}

func validateLockedRevision(dependency, actual, required string, allowCandidate bool) error {
	if allowCandidate || actual == required {
		return nil
	}
	return fmt.Errorf("%s checkout is at %s; dependencies.lock.json requires %s", dependency, actual, required)
}

func repoRoot() (string, error) {
	output, err := commandOutput(".", "git", "rev-parse", "--show-toplevel")
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(string(output)), nil
}

func readLock(root string) (lockFile, error) {
	data, err := os.ReadFile(filepath.Join(root, "dependencies.lock.json"))
	if err != nil {
		return lockFile{}, err
	}
	var lock lockFile
	if err := json.Unmarshal(data, &lock); err != nil {
		return lockFile{}, fmt.Errorf("parse dependencies.lock.json: %w", err)
	}
	if lock.Schema != 1 || !validRevision(lock.Caliber.Revision) || !validRevision(lock.Alicorn.Revision) {
		return lockFile{}, errors.New("dependencies.lock.json must contain exact Caliber and Alicorn commit revisions")
	}
	if lock.Alicorn.Repository == "" || lock.Alicorn.Ref == "" || lock.Caliber.Repository == "" {
		return lockFile{}, errors.New("dependencies.lock.json is missing dependency repository/ref metadata")
	}
	return lock, nil
}

func validRevision(value string) bool {
	if len(value) != 40 {
		return false
	}
	for _, r := range value {
		if !strings.ContainsRune("0123456789abcdef", r) {
			return false
		}
	}
	return true
}

func resolveGo(requested string) (string, error) {
	if requested == "" {
		requested = "go"
	}
	resolved, err := exec.LookPath(requested)
	if err != nil {
		if filepath.IsAbs(requested) {
			return "", fmt.Errorf("Go executable not found: %s", requested)
		}
		return "", errors.New("Go was not found; install Go and add it to PATH, or pass --go PATH")
	}
	return filepath.Abs(resolved)
}

func resolveOdin(requested string) (string, error) {
	if requested == "" {
		requested = os.Getenv("ALICORN_ODIN")
	}
	if requested == "" {
		requested = "odin"
	}
	resolved, err := exec.LookPath(requested)
	if err != nil {
		if filepath.IsAbs(requested) || strings.ContainsRune(requested, filepath.Separator) {
			return "", fmt.Errorf("Odin executable not found: %s", requested)
		}
		return "", errors.New("Odin was not found; install Odin and add it to PATH, or pass --odin PATH / set ALICORN_ODIN")
	}
	return filepath.Abs(resolved)
}

func validateTools(root, goExe, odinExe string) error {
	for _, name := range []string{"cargo", "rustc"} {
		if _, err := exec.LookPath(name); err != nil {
			return fmt.Errorf("%s is required to build locked Caliber; install the Rust toolchain", name)
		}
	}
	goHostArch, err := commandOutput(root, goExe, "env", "GOHOSTARCH")
	if err != nil {
		return fmt.Errorf("inspect Go host architecture: %w", err)
	}
	goArch, err := commandOutput(root, goExe, "env", "GOARCH")
	if err != nil {
		return fmt.Errorf("inspect Go target architecture: %w", err)
	}
	cgo, err := commandOutput(root, goExe, "env", "CGO_ENABLED")
	if err != nil {
		return fmt.Errorf("inspect Go cgo setting: %w", err)
	}
	if runtime.GOOS == "windows" && (strings.TrimSpace(string(goHostArch)) != "amd64" || strings.TrimSpace(string(goArch)) != "amd64") {
		return fmt.Errorf("Windows Alicorn requires 64-bit Go and cgo (GOHOSTARCH=amd64 and GOARCH=amd64); selected %s (host) / %s (target). Install 64-bit Go or pass -Go/--go PATH", strings.TrimSpace(string(goHostArch)), strings.TrimSpace(string(goArch)))
	}
	if strings.TrimSpace(string(cgo)) != "1" {
		return errors.New("CGO_ENABLED must be 1 to build the shared Scratchpad backend")
	}
	if runtime.GOOS == "windows" {
		cc, err := commandOutput(root, goExe, "env", "CC")
		if err != nil {
			return fmt.Errorf("inspect cgo compiler: %w", err)
		}
		machine, err := commandOutput(root, strings.TrimSpace(string(cc)), "-dumpmachine")
		if err != nil {
			return fmt.Errorf("Windows cgo needs a working 64-bit MinGW-w64 GCC; check `go env CC`: %w", err)
		}
		if !strings.Contains(strings.ToLower(string(machine)), "x86_64") {
			return fmt.Errorf("Windows cgo compiler must target x86_64; %q reports %q", strings.TrimSpace(string(cc)), strings.TrimSpace(string(machine)))
		}
	}
	if _, err := commandOutput(root, odinExe, "version"); err != nil {
		return fmt.Errorf("Odin compiler did not run: %w", err)
	}
	return nil
}

func buildCaliberAndBackend(root, caliberRoot, goExe, out string, release bool) ([]string, string, error) {
	caliberTarget := filepath.Join(root, "frontends", "alicorn", "build", "caliber-target")
	cargoArgs := []string{"build", "-p", "caliber-ffi", "--lib", "--target-dir", caliberTarget}
	if release {
		cargoArgs = append(cargoArgs, "--release")
	}
	buildEnv := nativeCompilerEnv(runtime.GOOS, os.Environ())
	if err := runCommand(caliberRoot, buildEnv, "cargo", "cargo", cargoArgs...); err != nil {
		return nil, "", err
	}
	caliberLibrary := caliberLibraryFromTarget(caliberTarget, release)
	if _, err := os.Stat(caliberLibrary); err != nil {
		return nil, "", fmt.Errorf("locked Caliber library was not produced at %s: %w", caliberLibrary, err)
	}
	if runtime.GOOS == "darwin" {
		if err := verifyDarwinLinkeditAlignment(caliberLibrary); err != nil {
			return nil, "", err
		}
	}
	if err := os.MkdirAll(out, 0o755); err != nil {
		return nil, "", err
	}
	backend := filepath.Join(out, backendLibraryName())
	backendDir := filepath.Join(root, "bridge", "caliber")
	goEnv := buildEnv
	goEnv = setEnv(goEnv, "CGO_ENABLED", "1")
	goEnv = setEnv(goEnv, "CALIBER_ROOT", caliberRoot)
	goEnv = setEnv(goEnv, "CGO_CFLAGS", strings.TrimSpace(envValue(goEnv, "CGO_CFLAGS")+" -I"+quoteLinkerPath(filepath.ToSlash(filepath.Join(caliberRoot, "include")))))
	cgoLdflags := strings.TrimSpace(envValue(goEnv, "CGO_LDFLAGS") + " -L" + quoteLinkerPath(filepath.Dir(caliberLibrary)))
	if runtime.GOOS == "linux" {
		// Linux does not search the executable directory for a shared
		// dependency by default; make the staged Caliber sibling discoverable.
		cgoLdflags += " -Wl,-rpath,$ORIGIN"
	}
	goEnv = setEnv(goEnv, "CGO_LDFLAGS", cgoLdflags)
	goEnv = setEnv(goEnv, "CGO_LDFLAGS_ALLOW", `-L.*|-l.*|-Wl,-rpath,.*`)
	goEnv = setRuntimePath(goEnv, filepath.Dir(caliberLibrary))
	goArgs := []string{"build", "-buildmode=c-shared", "-o", backend}
	if release {
		goArgs = append(goArgs, "-ldflags", "-s -w")
	}
	goArgs = append(goArgs, "./cshared")
	if err := runCommandWithEnv(backendDir, goEnv, "Go", goExe, goArgs...); err != nil {
		return nil, "", fmt.Errorf("build existing scratchpad_backend_* c-shared library: %w", err)
	}
	caliberCopy := filepath.Join(out, filepath.Base(caliberLibrary))
	if err := copyFile(caliberLibrary, caliberCopy); err != nil {
		return nil, "", err
	}
	if runtime.GOOS == "darwin" {
		if err := relocateDarwinCaliber(caliberCopy, backend); err != nil {
			return nil, "", err
		}
		if err := verifyDarwinBackendArtifact(backend); err != nil {
			return nil, "", err
		}
	}
	return goEnv, caliberLibrary, nil
}

func runGoTests(root, goExe string, env []string) error {
	if err := runCommandWithEnv(root, env, "Go", goExe, "test", "-tags", "treesitter_release", "./..."); err != nil {
		return fmt.Errorf("Scratchpad root Go tests: %w", err)
	}
	bridgeDir := filepath.Join(root, "bridge", "caliber")
	if err := runCommandWithEnv(bridgeDir, env, "Go", goExe, "test", "./..."); err != nil {
		return fmt.Errorf("frontend-neutral Caliber bridge tests: %w", err)
	}
	return nil
}

func prepareNativeFrontendEnv(root string, env []string) ([]string, error) {
	if runtime.GOOS != "darwin" {
		return env, nil
	}
	prefix := os.Getenv("SDL3_PREFIX")
	if prefix == "" {
		output, err := commandOutput(root, "brew", "--prefix", "sdl3")
		if err != nil {
			return nil, fmt.Errorf("locate SDL3 installed by Homebrew (install it with `brew install sdl3`): %w", err)
		}
		prefix = strings.TrimSpace(string(output))
	}
	return prepareNativeFrontendEnvWithPrefix(env, prefix)
}

func prepareNativeFrontendEnvWithPrefix(env []string, prefix string) ([]string, error) {
	libDir := filepath.Join(prefix, "lib")
	if _, err := os.Stat(filepath.Join(libDir, "libSDL3.dylib")); err != nil {
		return nil, fmt.Errorf("SDL3 shared library was not found under %s: %w", libDir, err)
	}
	env = prependPathEnv(env, "LIBRARY_PATH", libDir)
	env = prependPathEnv(env, "DYLD_LIBRARY_PATH", libDir)
	env = setEnv(env, "SDL3_PREFIX", prefix)
	return env, nil
}

func nativeFrontendLinkerFlagsFor(goos string, env []string, additional string) string {
	if goos == "darwin" {
		if prefix := envValue(env, "SDL3_PREFIX"); prefix != "" {
			additional = strings.TrimSpace(additional + " -L" + quoteLinkerPath(filepath.Join(prefix, "lib")))
		}
	}
	return additional
}

func prependPathEnv(env []string, key, directory string) []string {
	existing := envValue(env, key)
	if existing == "" {
		return setEnv(env, key, directory)
	}
	for _, part := range filepath.SplitList(existing) {
		if part == directory {
			return env
		}
	}
	return setEnv(env, key, directory+string(os.PathListSeparator)+existing)
}

func envValue(env []string, key string) string {
	prefix := key + "="
	for _, entry := range env {
		if strings.HasPrefix(entry, prefix) {
			return strings.TrimPrefix(entry, prefix)
		}
	}
	return ""
}

// generateScratchpadThemes uses Alicorn's first-party compiler to emit static
// Odin runtime data before any frontend check/build. The shipped application
// never parses theme files or depends on the compiler package.
func generateScratchpadThemes(root, alicornRoot, out, odinExe, collectionArg string) error {
	themeTool := filepath.Join(out, "alicorn-theme"+exeSuffix())
	args := []string{"build", filepath.Join(alicornRoot, "tools", "theme"), collectionArg, "-out:" + themeTool}
	args = appendDarwinMinimumOSVersion(args, runtime.GOOS)
	if err := runCommand(root, nativeCompilerEnv(runtime.GOOS, os.Environ()), "build Alicorn theme compiler", odinExe, args...); err != nil {
		return fmt.Errorf("build Alicorn theme compiler: %w", err)
	}

	themes := []struct {
		file   string
		output string
		symbol string
	}{
		{"scratchpad-workbench.json", "style_workbench_generated.odin", "scratchpad_workbench_theme"},
		{"scratchpad-paper.json", "style_paper_generated.odin", "scratchpad_editor_theme"},
		{"scratchpad-cool-light.json", "style_cool_light_generated.odin", "scratchpad_cool_light_theme"},
		{"scratchpad-charcoal-ink.json", "style_charcoal_ink_generated.odin", "scratchpad_charcoal_ink_theme"},
	}
	for _, item := range themes {
		args := []string{
			"compile", filepath.Join(root, "themes", item.file),
			"--output", filepath.Join(root, "frontends", "alicorn", item.output),
			"--symbol", item.symbol,
			"--runtime-import", "alicorn:runtime",
		}
		if err := runCommand(root, nil, "compile Scratchpad "+item.file, themeTool, args...); err != nil {
			return fmt.Errorf("generate static theme data from %s: %w", item.file, err)
		}
	}
	if err := generateScratchpadThemeDefaults(root); err != nil {
		return err
	}
	// Remove output from the retired Scratchpad-specific serializer after both
	// first-party compiler invocations succeeded.
	legacyOutput := filepath.Join(root, "frontends", "alicorn", "style_palette_generated.odin")
	if err := os.Remove(legacyOutput); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("remove stale Scratchpad-specific theme output: %w", err)
	}
	return nil
}

// generateScratchpadThemeDefaults embeds the application-owned default
// palette sources so runtime user themes can compile as a sparse overlay over
// Alicorn and Scratchpad defaults without shipping filesystem dependencies.
func generateScratchpadThemeDefaults(root string) error {
	var source strings.Builder
	source.WriteString("package main\n\n")
	for _, item := range []struct{ file, symbol string }{
		{"scratchpad-workbench.json", "SCRATCHPAD_DEFAULT_WORKBENCH_THEME_JSON"},
		{"scratchpad-paper.json", "SCRATCHPAD_DEFAULT_PAPER_THEME_JSON"},
		{"scratchpad-cool-light.json", "SCRATCHPAD_COOL_LIGHT_THEME_JSON"},
		{"scratchpad-charcoal-ink.json", "SCRATCHPAD_CHARCOAL_INK_THEME_JSON"},
		{"catppuccin-mocha.json", "SCRATCHPAD_CATPPUCCIN_MOCHA_THEME_JSON"},
	} {
		data, err := os.ReadFile(filepath.Join(root, "themes", item.file))
		if err != nil {
			return fmt.Errorf("read Scratchpad default theme %s: %w", item.file, err)
		}
		fmt.Fprintf(&source, "%s :: %s\n", item.symbol, strconv.Quote(string(data)))
	}
	output := filepath.Join(root, "frontends", "alicorn", "theme_defaults_generated.odin")
	if err := os.WriteFile(output, []byte(source.String()), 0o644); err != nil {
		return fmt.Errorf("write generated Scratchpad theme defaults: %w", err)
	}
	return nil
}

func buildFrontend(root, out, odinExe, collectionArg, accessKitFlags string, release, consumerBuild bool, env []string, extraCompilerArguments ...string) (string, error) {
	return buildFrontendWithOptions(root, out, odinExe, collectionArg, accessKitFlags, extraCompilerArguments, true, release, consumerBuild, env)
}

func buildFrontendWithOptions(root, out, odinExe, collectionArg, accessKitFlags string, compilerArguments []string, stageSharedSDL, release, consumerBuild bool, env []string) (string, error) {
	if runtime.GOOS == "darwin" {
		var cleanup func()
		var err error
		env, cleanup, err = prepareMacSDLCompiler(out, odinExe, env)
		if err != nil {
			return "", err
		}
		defer cleanup()
	}
	if runtime.GOOS == "windows" && stageSharedSDL {
		sdl := filepath.Join(filepath.Dir(odinExe), "vendor", "sdl3", "SDL3.dll")
		if info, err := os.Stat(sdl); err != nil || info.Size() < 100_000 {
			return "", fmt.Errorf("a real Odin distribution with vendor/sdl3/SDL3.dll is required (missing or invalid: %s)", sdl)
		}
		if err := copyFile(sdl, filepath.Join(out, "SDL3.dll")); err != nil {
			return "", err
		}
	}
	alikitCollectionArg := "-collection:alikit=" + filepath.ToSlash(filepath.Join(root, "third_party", "alicorn-kit"))
	exe := filepath.Join(out, "scratchpad-alicorn"+exeSuffix())
	args := []string{"build", filepath.Join(root, "frontends", "alicorn"), "-out:" + exe, collectionArg, alikitCollectionArg}
	// The frontend carries both renderer entry points (see app_host.odin), so
	// it always compiles the hosted SDL3/WebGPU host. Odin's shared wgpu-native
	// is required because AccessKit's Rust static library and the static
	// wgpu-native library both define rust_eh_personality.
	args = append(args, frontendWebGPUCompilerArguments()...)
	if runtime.GOOS == "windows" {
		// Odin compiles this resource script and links the ICO into the PE
		// executable. runCommand uses root as the working directory, which is
		// also the base for the icon path inside Scratchpad.rc.
		args = append(args, "-resource:"+filepath.Join(root, "assets", "branding", "Scratchpad.rc"))
	}
	args = appendDarwinMinimumOSVersion(args, runtime.GOOS)
	linkerFlags := nativeFrontendLinkerFlagsFor(runtime.GOOS, env, accessKitFlags)
	if runtime.GOOS == "darwin" {
		linkerFlags += " -Wl,-t -Wl,-map," + quoteLinkerPath(filepath.Join(out, "native-link.map"))
	}
	args = appendLinkerFlags(args, linkerFlags)
	args = append(args, compilerArguments...)
	if revision, revisionErr := gitOutput(root, "rev-parse", "HEAD"); revisionErr == nil {
		buildRevision := strings.TrimSpace(revision)
		if dirty, dirtyErr := gitOutput(root, "status", "--porcelain", "--untracked-files=no"); dirtyErr == nil && strings.TrimSpace(dirty) != "" {
			buildRevision += "-dirty"
		}
		args = append(args, "-define:SCRATCHPAD_BUILD_REVISION="+buildRevision)
	}
	if release {
		args = append(args, "-o:speed")
	} else {
		args = append(args, "-debug")
	}
	if consumerBuild {
		args = append(args, "-define:SCRATCHPAD_CONSUMER_BUILD=true")
		if runtime.GOOS == "windows" {
			args = append(args, "-subsystem:windows")
		}
	}
	var err error
	if runtime.GOOS == "darwin" {
		err = runMacFrontendLink(root, out, env, odinExe, args)
	} else {
		err = runCommand(root, env, "odin", odinExe, args...)
	}
	if err != nil {
		return "", fmt.Errorf("build Scratchpad Alicorn frontend: %w", err)
	}
	if err := stageWebGPURuntime(odinExe, out); err != nil {
		return "", err
	}
	return exe, nil
}

// frontendRendererEnv selects the frontend renderer for launches that do not
// carry explicit flags (the smoke harness launches the executable directly).
const frontendRendererEnv = "SCRATCHPAD_RENDERER"

func defaultFrontendRenderer() string {
	if value := os.Getenv(frontendRendererEnv); strings.TrimSpace(value) != "" {
		return value
	}
	return "sdl-gpu"
}

func normalizeFrontendRenderer(value string) (string, error) {
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "", "sdl-gpu", "sdl_gpu", "sdlgpu", "native":
		return "sdl-gpu", nil
	case "webgpu", "web-gpu", "gpu":
		return "webgpu", nil
	}
	return "", fmt.Errorf("unknown renderer %q; expected sdl-gpu (reference) or webgpu (hosted)", value)
}

// normalizeWebGPUBackend mirrors the flag the hosted WebGPU host consumes from
// os.args. "auto" omits the flag so wgpu selects the adapter backend itself.
func normalizeWebGPUBackend(value string) (string, error) {
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "", "d3d12", "direct3d12":
		return "--backend=d3d12", nil
	case "vulkan":
		return "--backend=vulkan", nil
	case "auto":
		return "", nil
	}
	return "", fmt.Errorf("unknown WebGPU backend %q; expected d3d12, vulkan, or auto", value)
}

func frontendWebGPUCompilerArguments() []string {
	// AccessKit's Rust static library and Odin's static wgpu-native both define
	// rust_eh_personality. Link Odin's bundled shared WGPU library instead,
	// exactly as Alicorn's examples/16_native_webgpu_ui does.
	return []string{"-define:WGPU_SHARED=true"}
}

// stageWebGPURuntime copies the shared wgpu-native library next to the hosted
// executable; the WebGPU host loads it at process start.
func stageWebGPURuntime(odinExe, out string) error {
	library, err := sharedWebGPULibrary(runtime.GOOS, runtime.GOARCH)
	if err != nil {
		return err
	}
	odinRoot, err := odinInstallRoot(odinExe)
	if err != nil {
		return err
	}
	source := filepath.Join(odinRoot, "vendor", "wgpu", "lib", library)
	if info, err := os.Stat(source); err != nil || info.Size() < 100_000 {
		return fmt.Errorf("shared wgpu-native library is missing or invalid: %s (Alicorn's tools/setup_linux_wgpu_native.sh and tools/setup_macos_wgpu_native.sh install it)", source)
	}
	if err := copyFile(source, filepath.Join(out, filepath.Base(source))); err != nil {
		return fmt.Errorf("stage wgpu_native for the hosted renderer: %w", err)
	}
	return nil
}

// sharedWebGPULibrary is where Odin's vendor:wgpu looks for the shared library,
// below vendor/wgpu/lib.
func sharedWebGPULibrary(goos, goarch string) (string, error) {
	switch goos + "/" + goarch {
	case "windows/amd64":
		return filepath.Join("wgpu-windows-x86_64-msvc-release", "lib", "wgpu_native.dll"), nil
	case "darwin/arm64":
		return filepath.Join("wgpu-macos-aarch64-release", "lib", "libwgpu_native.dylib"), nil
	case "linux/amd64":
		return filepath.Join("wgpu-linux-x86_64-release", "lib", "libwgpu_native.so"), nil
	}
	return "", fmt.Errorf("the hosted WebGPU renderer has no shared wgpu-native library for %s/%s", goos, goarch)
}

// odinInstallRoot asks the compiler, because odin on PATH can be a link into
// another directory.
func odinInstallRoot(odinExe string) (string, error) {
	output, err := exec.Command(odinExe, "root").Output()
	if err != nil {
		return "", fmt.Errorf("ask %s for its root: %w", odinExe, err)
	}
	return filepath.Clean(strings.TrimSpace(string(output))), nil
}

func appendDarwinMinimumOSVersion(args []string, goos string) []string {
	if goos == "darwin" {
		return append(args, "-minimum-os-version:13.0")
	}
	return args
}

func stageCaliberLibrary(caliberLibrary, out string) error {
	copyPath := filepath.Join(out, filepath.Base(caliberLibrary))
	if _, err := os.Stat(copyPath); err == nil {
		return nil
	}
	if err := copyFile(caliberLibrary, copyPath); err != nil {
		return err
	}
	if runtime.GOOS == "darwin" {
		return runCommand(".", nil, "install_name_tool", "install_name_tool", "-id", "@rpath/libcaliber_ffi.dylib", copyPath)
	}
	return nil
}

func relocateDarwinCaliber(copyPath, backend string) error {
	if err := runCommand(".", nil, "install_name_tool", "install_name_tool", "-id", "@rpath/libcaliber_ffi.dylib", copyPath); err != nil {
		return err
	}
	linkedLibraries, err := commandOutput(".", "otool", "-L", backend)
	if err != nil {
		return fmt.Errorf("inspect macOS backend dependencies before relocation: %w", err)
	}
	currentName, err := darwinDependencyInstallName(string(linkedLibraries), "libcaliber_ffi.dylib")
	if err != nil {
		return err
	}
	const desiredName = "@rpath/libcaliber_ffi.dylib"
	if currentName == desiredName {
		return nil
	}
	if err := runCommand(".", nil, "install_name_tool", "install_name_tool", "-change", currentName, desiredName, backend); err != nil {
		return err
	}
	return nil
}

func darwinDependencyInstallName(linkedLibraries, libraryName string) (string, error) {
	var matchedName string
	for _, line := range strings.Split(linkedLibraries, "\n") {
		name := strings.TrimSpace(line)
		if name == "" || strings.HasSuffix(name, ":") {
			continue
		}
		if compatibility := strings.Index(name, " (compatibility version "); compatibility >= 0 {
			name = name[:compatibility]
		}
		base := name
		if separator := strings.LastIndexByte(base, '/'); separator >= 0 {
			base = base[separator+1:]
		}
		if base != libraryName {
			continue
		}
		if matchedName != "" && matchedName != name {
			return "", fmt.Errorf("macOS backend links multiple %s install names: %q and %q", libraryName, matchedName, name)
		}
		matchedName = name
	}
	if matchedName == "" {
		return "", fmt.Errorf("macOS backend does not link %s", libraryName)
	}
	return matchedName, nil
}

func verifyDarwinBackendArtifact(backend string) error {
	loadCommands, err := commandOutput(".", "otool", "-l", backend)
	if err != nil {
		return fmt.Errorf("inspect macOS backend load commands: %w", err)
	}
	linkedLibraries, err := commandOutput(".", "otool", "-L", backend)
	if err != nil {
		return fmt.Errorf("inspect macOS backend dependencies: %w", err)
	}
	if err := validateDarwinBackendArtifact(string(loadCommands), string(linkedLibraries)); err != nil {
		return fmt.Errorf("invalid macOS backend artifact %s: %w", backend, err)
	}
	return nil
}

func validateDarwinBackendArtifact(loadCommands, linkedLibraries string) error {
	rpaths := darwinRuntimePaths(loadCommands)
	for _, expected := range []string{"@loader_path", "@executable_path"} {
		count := 0
		for _, path := range rpaths {
			if path == expected {
				count++
			}
		}
		if count != 1 {
			return fmt.Errorf("LC_RPATH %s occurs %d times, want exactly once", expected, count)
		}
	}
	for _, line := range strings.Split(linkedLibraries, "\n") {
		fields := strings.Fields(line)
		if len(fields) > 0 && fields[0] == "@rpath/libcaliber_ffi.dylib" {
			return nil
		}
	}
	return fmt.Errorf(
		"backend does not link @rpath/libcaliber_ffi.dylib; otool -L reported:\n%s",
		strings.TrimSpace(linkedLibraries),
	)
}

func darwinRuntimePaths(loadCommands string) []string {
	lines := strings.Split(loadCommands, "\n")
	var paths []string
	for i, line := range lines {
		if strings.TrimSpace(line) != "cmd LC_RPATH" {
			continue
		}
		for j := i + 1; j < len(lines); j++ {
			trimmed := strings.TrimSpace(lines[j])
			if strings.HasPrefix(trimmed, "Load command ") {
				break
			}
			fields := strings.Fields(trimmed)
			if len(fields) >= 2 && fields[0] == "path" {
				paths = append(paths, fields[1])
				break
			}
		}
	}
	return paths
}

func writeManifest(out string, manifest artifactManifest) error {
	data, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(out, "artifact-manifest.json"), append(data, '\n'), 0o644)
}

func caliberLibraryFromTarget(targetDir string, release bool) string {
	name := "libcaliber_ffi.so"
	if runtime.GOOS == "darwin" {
		name = "libcaliber_ffi.dylib"
	} else if runtime.GOOS == "windows" {
		name = "caliber_ffi.dll"
	}
	profile := "debug"
	if release {
		profile = "release"
	}
	return filepath.Join(targetDir, profile, name)
}

func backendLibraryName() string {
	switch runtime.GOOS {
	case "darwin":
		return "libscratchpad_backend.dylib"
	case "windows":
		return "scratchpad_backend.dll"
	default:
		return "libscratchpad_backend.so"
	}
}

func exeSuffix() string {
	if runtime.GOOS == "windows" {
		return ".exe"
	}
	return ""
}

func copyFile(source, destination string) error {
	data, err := os.ReadFile(source)
	if err != nil {
		return err
	}
	return os.WriteFile(destination, data, 0o755)
}

func commandOutput(dir, name string, args ...string) ([]byte, error) {
	cmd := exec.Command(name, args...)
	cmd.Dir = dir
	output, err := cmd.CombinedOutput()
	if err != nil {
		return nil, fmt.Errorf("%s %s: %w\n%s", name, strings.Join(args, " "), err, strings.TrimSpace(string(output)))
	}
	return output, nil
}

func gitOutput(dir string, args ...string) (string, error) {
	output, err := commandOutput(dir, "git", args...)
	if err != nil {
		return "", err
	}
	return string(output), nil
}

func runCommand(dir string, env []string, label, name string, args ...string) error {
	return runCommandWithEnv(dir, env, label, name, args...)
}

func runCommandWithEnv(dir string, env []string, label, name string, args ...string) error {
	cmd := exec.Command(name, args...)
	cmd.Dir = dir
	if env != nil {
		cmd.Env = env
	}
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	start := time.Now()
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("%s %s failed after %s: %w", label, strings.Join(args, " "), time.Since(start).Round(time.Millisecond), err)
	}
	return nil
}

func runCommandWithTimeout(dir string, env []string, timeout time.Duration, name string, args ...string) error {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Dir = dir
	cmd.Env = env
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		if ctx.Err() == context.DeadlineExceeded {
			return fmt.Errorf("native Alicorn smoke timed out after %s", timeout)
		}
		return fmt.Errorf("native Alicorn smoke failed: %w", err)
	}
	return nil
}

func setEnv(env []string, key, value string) []string {
	prefix := key + "="
	filtered := make([]string, 0, len(env)+1)
	for _, entry := range env {
		if !strings.HasPrefix(entry, prefix) {
			filtered = append(filtered, entry)
		}
	}
	return append(filtered, prefix+value)
}

func unsetEnv(env []string, key string) []string {
	prefix := key + "="
	filtered := env[:0]
	for _, entry := range env {
		if !strings.HasPrefix(entry, prefix) {
			filtered = append(filtered, entry)
		}
	}
	return filtered
}

func setRuntimePath(env []string, directory string) []string {
	key := "LD_LIBRARY_PATH"
	if runtime.GOOS == "darwin" {
		key = "DYLD_LIBRARY_PATH"
	} else if runtime.GOOS == "windows" {
		key = "PATH"
	}
	value := directory
	if existing := envValue(env, key); existing != "" {
		value += string(os.PathListSeparator) + existing
	}
	return setEnv(env, key, value)
}
