package main

import (
	"archive/tar"
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
)

const skippedFrameVerificationDefine = "-define:ALICORN_VERIFY_SKIPPED_FRAMES=true"

func alicornSkippedFrameVerificationFromEnv() (bool, error) {
	value, found := os.LookupEnv("ALICORN_VERIFY_SKIPPED_FRAMES")
	if !found || strings.TrimSpace(value) == "" {
		return false, nil
	}
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "1", "true", "yes", "on":
		return true, nil
	case "0", "false", "no", "off":
		return false, nil
	default:
		return false, fmt.Errorf("ALICORN_VERIFY_SKIPPED_FRAMES must be true/false or 1/0, got %q", value)
	}
}

func validateSkippedFrameVerificationOption(command string, enabled, release bool) error {
	if !enabled {
		return nil
	}
	if command == "package" {
		return errors.New("ALICORN_VERIFY_SKIPPED_FRAMES is for development builds and cannot be used with package")
	}
	if release {
		return errors.New("ALICORN_VERIFY_SKIPPED_FRAMES adds content-hash work and requires a debug build; remove --release")
	}
	return nil
}

func validatePresentationVerificationOption(command string, enabled, release bool) error {
	if !enabled {
		return nil
	}
	if command != "smoke" {
		return errors.New("--verify-presentation is supported only by the smoke command")
	}
	if release {
		return errors.New("--verify-presentation requires a debug build; remove --release")
	}
	return nil
}

func skippedFrameVerificationCompilerArgs(enabled bool) []string {
	if !enabled {
		return nil
	}
	return []string{skippedFrameVerificationDefine}
}

func compilerArgsWithoutCollection(args []string, collection string) []string {
	prefix := "-collection:" + collection + "="
	filtered := make([]string, 0, len(args))
	for _, arg := range args {
		if strings.HasPrefix(arg, prefix) {
			continue
		}
		filtered = append(filtered, arg)
	}
	return filtered
}

func printSkippedFrameVerificationFlags(enabled bool, build, userProfile, titlebar string) {
	value := "false"
	if enabled {
		value = "true"
	}
	fmt.Printf("presentation verification: build=%s user-profile=%s titlebar=%s ALICORN_VERIFY_SKIPPED_FRAMES=%s", build, userProfile, titlebar, value)
	if enabled {
		fmt.Printf(" (%s)", skippedFrameVerificationDefine)
	}
	fmt.Println()
}

type presentationTitlebarVariant struct {
	name      string
	customBar bool
}

func verifySkippedFramePresentation(
	root, out, alicornRoot, odinExe string,
	config alicornConfig,
	frontendEnv []string,
	caliberLibrary, backendPath string,
	mutationDiagnostics bool,
	backendArgument string,
) error {
	if runtime.GOOS != "windows" && runtime.GOOS != "darwin" {
		return errors.New("verify-presentation requires a native Windows or macOS session; use `test` for headless validation")
	}

	verifyRoot := filepath.Join(out, "presentation-verification")
	if err := os.MkdirAll(verifyRoot, 0o755); err != nil {
		return fmt.Errorf("create presentation verification output: %w", err)
	}

	runtimeFixture, err := createAlicornPresentationFixture(alicornRoot)
	if err != nil {
		return err
	}
	defer os.RemoveAll(runtimeFixture)

	printSkippedFrameVerificationFlags(true, "debug", "not-used", "runtime-tests")
	runtimeTestExe := filepath.Join(verifyRoot, "alicorn-runtime-verify-tests"+exeSuffix())
	runtimeArgs := []string{"test", filepath.Join(runtimeFixture, "runtime"), skippedFrameVerificationDefine,
		"-collection:alicorn=" + filepath.ToSlash(runtimeFixture), "-out:" + runtimeTestExe}
	fixtureCompilerArgs := compilerArgsWithoutCollection(config.Odin.CheckArguments, "alicorn")
	runtimeArgs = append(runtimeArgs, fixtureCompilerArgs...)
	if err := runCommand(runtimeFixture, frontendEnv, "Alicorn runtime presentation/lifecycle tests with skipped-frame verification", odinExe, runtimeArgs...); err != nil {
		return err
	}
	fmt.Println("presentation verification: focused Alicorn lifecycle/presentation tests passed (timing baselines excluded)")

	if err := proveSkippedFrameFaultDetection(alicornRoot, odinExe, frontendEnv, fixtureCompilerArgs, verifyRoot); err != nil {
		return err
	}

	variants := []presentationTitlebarVariant{
		{name: "custom-titlebar", customBar: true},
		{name: "native-titlebar", customBar: false},
	}
	for _, variant := range variants {
		variantOut := filepath.Join(verifyRoot, variant.name)
		if err := os.MkdirAll(variantOut, 0o755); err != nil {
			return fmt.Errorf("create %s output: %w", variant.name, err)
		}
		for _, source := range []string{backendPath, filepath.Join(out, filepath.Base(caliberLibrary))} {
			if err := copyFile(source, filepath.Join(variantOut, filepath.Base(source))); err != nil {
				return fmt.Errorf("stage %s for %s: %w", filepath.Base(source), variant.name, err)
			}
		}

		printSkippedFrameVerificationFlags(true, "debug", "isolated-temporary", variant.name)
		compilerArgs := append(appMutationDiagnosticCompilerArgs(mutationDiagnostics),
			skippedFrameVerificationDefine,
			fmt.Sprintf("-define:SCRATCHPAD_CUSTOM_TITLEBAR=%t", variant.customBar),
		)
		compilerArgs = append(compilerArgs, config.Odin.CheckArguments...)
		exe, err := buildFrontendWithOptions(root, variantOut, odinExe, config, config.Odin.LinkerFlags,
			compilerArgs, true, false, false, false, frontendEnv)
		if err != nil {
			return fmt.Errorf("build %s with skipped-frame verification: %w", variant.name, err)
		}
		launchArgs := []string{}
		if backendArgument != "" {
			launchArgs = append(launchArgs, backendArgument)
		}
		fmt.Printf("presentation verification: synthetic isolated-profile lifecycle smoke (%s)\n", variant.name)
		if err := runNativeSessionRestartSmoke(root, exe, frontendEnv, launchArgs...); err != nil {
			return fmt.Errorf("%s synthetic lifecycle smoke: %w", variant.name, err)
		}
	}
	return nil
}

// proveSkippedFrameFaultDetection adds a private package-local probe to a
// temporary source archive. The probe deliberately changes renderer-visible
// paint without calling the display-dirty writer; the verification build must
// panic before it can silently skip the changed frame.
func proveSkippedFrameFaultDetection(alicornRoot, odinExe string, env, compilerArgs []string, out string) error {
	probeRoot, err := createAlicornPresentationFixture(alicornRoot)
	if err != nil {
		return err
	}
	defer os.RemoveAll(probeRoot)
	probeSource := `package alicorn

import "core:fmt"

main :: proc() {
	rt: Runtime
	rt.display = make([dynamic]Paint_Command, context.allocator)
	rt.presentation_revision = 1
	rt.presentation_need.inputs = presentation_inputs_current(&rt)
	rt.presentation_need.verify_hash = presentation_content_hash(&rt)

	// Simulate a paint writer that forgot presentation_display_written.
	append(&rt.display, Paint_Command{
		owner = 1,
		bounds = Rect{w = 16, h = 16},
		clip = Rect{w = 16, h = 16},
		opacity = 1,
		payload = Backdrop_Effect_Paint{sigma = 2},
	})
	if presentation_publish_if_needed(&rt) {
		fmt.eprintln("fault probe unexpectedly published a frame")
		return
	}
	fmt.eprintln("fault probe unexpectedly skipped changed paint without a verifier panic")
}
`
	if err := os.WriteFile(filepath.Join(probeRoot, "runtime", "issue86_missed_update_probe.odin"), []byte(probeSource), 0o644); err != nil {
		return fmt.Errorf("write isolated missed-update probe: %w", err)
	}

	probeExe := filepath.Join(out, "alicorn-intentional-missed-update"+exeSuffix())
	args := []string{"run", filepath.Join(probeRoot, "runtime"), "-debug",
		"-collection:alicorn=" + filepath.ToSlash(probeRoot), skippedFrameVerificationDefine,
		"-out:" + probeExe}
	args = append(args, compilerArgs...)
	cmd := exec.Command(odinExe, args...)
	cmd.Dir = probeRoot
	cmd.Env = env
	output, runErr := cmd.CombinedOutput()
	text := string(output)
	if runErr == nil {
		return fmt.Errorf("intentional missed-update probe passed unexpectedly: %s", strings.TrimSpace(text))
	}
	if !strings.Contains(text, "Alicorn skipped a frame whose content had changed") {
		return fmt.Errorf("intentional missed-update probe failed for the wrong reason (%v): %s", runErr, strings.TrimSpace(text))
	}
	fmt.Println("presentation verification: intentional unmarked paint update was rejected (expected panic observed)")
	return nil
}

func createAlicornPresentationFixture(alicornRoot string) (string, error) {
	status, err := gitOutput(alicornRoot, "status", "--porcelain", "--untracked-files=all")
	if err != nil {
		return "", fmt.Errorf("check Alicorn source before presentation validation: %w", err)
	}
	if strings.TrimSpace(status) != "" {
		return "", errors.New("presentation validation requires a clean Alicorn source checkout so its isolated fixture matches the selected revision")
	}
	fixtureRoot, err := os.MkdirTemp("", "scratchpad-alicorn-presentation-fixture-")
	if err != nil {
		return "", fmt.Errorf("create isolated Alicorn presentation fixture: %w", err)
	}
	archive, err := commandOutput(alicornRoot, "git", "archive", "--format=tar", "HEAD",
		"runtime", "host/clipboard", "text_interaction", "third_party/Runa",
		"assets/fonts", "assets/icons/generated")
	if err != nil {
		_ = os.RemoveAll(fixtureRoot)
		return "", fmt.Errorf("archive Alicorn source for presentation fixture: %w", err)
	}
	if err := extractSourceArchive(archive, fixtureRoot); err != nil {
		_ = os.RemoveAll(fixtureRoot)
		return "", fmt.Errorf("extract isolated Alicorn presentation fixture: %w", err)
	}
	return fixtureRoot, nil
}

func extractSourceArchive(data []byte, root string) error {
	reader := tar.NewReader(bytes.NewReader(data))
	for {
		header, err := reader.Next()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		if strings.HasPrefix(filepath.ToSlash(header.Name), "runtime/") &&
			strings.HasSuffix(header.Name, "_test.odin") && filepath.Base(filepath.FromSlash(header.Name)) != "presentation_need_test.odin" {
			// Keep this correctness path independent from runtime performance
			// baselines and unrelated tests that print timing samples.
			continue
		}
		name := filepath.Clean(filepath.FromSlash(header.Name))
		if filepath.IsAbs(name) || name == "." || name == ".." || strings.HasPrefix(name, ".."+string(filepath.Separator)) {
			return fmt.Errorf("source archive has unsafe entry %q", header.Name)
		}
		path := filepath.Join(root, name)
		switch header.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(path, 0o755); err != nil {
				return err
			}
		case tar.TypeXHeader, tar.TypeXGlobalHeader:
			// git archive uses a PAX global header for long path names. The
			// following regular-file entries already carry their resolved names.
			continue
		case tar.TypeReg, tar.TypeRegA:
			if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
				return err
			}
			file, err := os.OpenFile(path, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, os.FileMode(header.Mode)&0o644)
			if err != nil {
				return err
			}
			_, copyErr := io.Copy(file, reader)
			closeErr := file.Close()
			if copyErr != nil {
				return copyErr
			}
			if closeErr != nil {
				return closeErr
			}
		default:
			return fmt.Errorf("source archive contains unsupported entry type %d at %q", header.Typeflag, header.Name)
		}
	}
}
