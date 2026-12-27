package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
)

const accessKitVersion = "0.23.1"

func alicornUsesAccessKit(alicornRoot string) (bool, error) {
	// Alicorn moved the SDL3 AccessKit adapter out of the legacy native host
	// package. Support both layouts while older pinned checkouts are in use.
	for _, relative := range []string{
		filepath.Join("host", "sdl3", "accessibility", "accesskit.odin"),
		filepath.Join("native", "sdl_gpu", "accessibility_accesskit.odin"),
	} {
		path := filepath.Join(alicornRoot, relative)
		if _, err := os.Stat(path); err == nil {
			return true, nil
		} else if !errors.Is(err, os.ErrNotExist) {
			return false, fmt.Errorf("inspect Alicorn AccessKit integration at %s: %w", path, err)
		}
	}
	return false, nil
}

func accessKitLinkerFlags(alicornRoot string) (string, error) {
	// Older Alicorn checkouts do not use AccessKit and should not need its
	// native distribution just to build Scratchpad.
	usesAccessKit, err := alicornUsesAccessKit(alicornRoot)
	if err != nil {
		return "", err
	}
	if !usesAccessKit {
		return "", nil
	}

	flags, library, err := accessKitLinkerFlagsFor(alicornRoot, runtime.GOOS, runtime.GOARCH)
	if err != nil || flags == "" {
		return flags, err
	}
	if _, err := os.Stat(library); err == nil {
		return flags, nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return "", fmt.Errorf("inspect AccessKit library %s: %w", library, err)
	}

	if err := bootstrapAccessKit(alicornRoot); err != nil {
		return "", err
	}
	if _, err := os.Stat(library); err != nil {
		return "", fmt.Errorf("Alicorn AccessKit bootstrap completed without the expected library %s: %w", library, err)
	}
	return flags, nil
}

func accessKitCompilerArguments(alicornRoot string) ([]string, error) {
	usesAccessKit, err := alicornUsesAccessKit(alicornRoot)
	if err != nil {
		return nil, err
	}
	if !usesAccessKit {
		return nil, nil
	}

	switch runtime.GOOS {
	case "windows":
		helper := filepath.Join(alicornRoot, "tools", "common.ps1")
		if _, err := os.Stat(helper); err != nil {
			return nil, fmt.Errorf("Alicorn AccessKit bootstrap helper is unavailable at %s: %w", helper, err)
		}
		powershell, err := accessKitPowerShell(exec.LookPath)
		if err != nil {
			return nil, fmt.Errorf("PowerShell is required to resolve Alicorn's AccessKit collections: %w", err)
		}
		quotedHelper := strings.ReplaceAll(helper, "'", "''")
		script := fmt.Sprintf("$ErrorActionPreference = 'Stop'; . '%s'; $native = Get-AlicornAccessKit; [Console]::Out.WriteLine($native.BindingRoot); [Console]::Out.WriteLine($native.LibraryDirectory)", quotedHelper)
		cmd := exec.Command(powershell, "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", script)
		cmd.Dir = alicornRoot
		cmd.Stderr = os.Stderr
		output, err := cmd.Output()
		if err != nil {
			return nil, fmt.Errorf("resolve Alicorn AccessKit Odin collections: %w", err)
		}
		lines := strings.Split(strings.ReplaceAll(strings.TrimSpace(string(output)), "\r\n", "\n"), "\n")
		if len(lines) != 2 || strings.TrimSpace(lines[0]) == "" || strings.TrimSpace(lines[1]) == "" {
			return nil, fmt.Errorf("Alicorn AccessKit helper returned %d compiler collection paths, want 2", len(lines))
		}
		return accessKitCollectionCompilerArguments(strings.TrimSpace(lines[0]), strings.TrimSpace(lines[1])), nil
	case "darwin", "linux":
		helper := filepath.Join(alicornRoot, "tools", "accesskit.sh")
		if _, err := os.Stat(helper); err != nil {
			return nil, fmt.Errorf("Alicorn AccessKit bootstrap helper is unavailable at %s: %w", helper, err)
		}
		script := ". ./tools/accesskit.sh && binding=$(alicorn_accesskit_binding_root) && native=$(alicorn_accesskit_library_directory) && printf '%s\\n%s\\n' \"-collection:accesskit=$binding\" \"-collection:accesskit_c=$native\""
		cmd := exec.Command("sh", "-c", script)
		cmd.Dir = alicornRoot
		cmd.Env = setEnv(os.Environ(), "REPO_ROOT", alicornRoot)
		cmd.Stderr = os.Stderr
		output, err := cmd.Output()
		if err != nil {
			return nil, fmt.Errorf("resolve Alicorn AccessKit Odin collections: %w", err)
		}
		lines := strings.Split(strings.TrimSpace(string(output)), "\n")
		if len(lines) != 2 {
			return nil, fmt.Errorf("Alicorn AccessKit helper returned %d compiler collection lines, want 2", len(lines))
		}
		return []string{strings.TrimSpace(lines[0]), strings.TrimSpace(lines[1])}, nil
	default:
		return nil, fmt.Errorf("Alicorn AccessKit collections are not configured for %s", runtime.GOOS)
	}
}

func accessKitCollectionCompilerArguments(bindingRoot, nativeRoot string) []string {
	if bindingRoot == "" || nativeRoot == "" {
		return nil
	}
	return []string{
		"-collection:accesskit=" + filepath.ToSlash(bindingRoot),
		"-collection:accesskit_c=" + filepath.ToSlash(nativeRoot),
	}
}

// accessKitLinkerFlagsFor mirrors Alicorn's pinned native link contract. Paths
// are absolute because Odin is invoked from Scratchpad, while the ignored
// dependency cache belongs to the selected Alicorn checkout.
func accessKitLinkerFlagsFor(alicornRoot, goos, goarch string) (string, string, error) {
	var libraryDirectory string
	switch goos {
	case "windows":
		if goarch != "amd64" {
			return "", "", fmt.Errorf("Alicorn AccessKit Windows library is configured for amd64, not %s", goarch)
		}
		libraryDirectory = filepath.Join(alicornRoot, ".deps", "accesskit", "accesskit-c-"+accessKitVersion, "lib", "windows", "x86_64", "msvc", "static")
		flags := fmt.Sprintf("/LIBPATH:%s bcrypt.lib ntdll.lib propsys.lib runtimeobject.lib uiautomationcore.lib userenv.lib ws2_32.lib", quoteLinkerPath(libraryDirectory))
		return flags, filepath.Join(libraryDirectory, "accesskit.lib"), nil
	case "darwin":
		arch := goarch
		if arch == "amd64" {
			arch = "x86_64"
		}
		if arch != "arm64" && arch != "x86_64" {
			return "", "", fmt.Errorf("Alicorn AccessKit macOS library does not support architecture %s", goarch)
		}
		libraryDirectory = filepath.Join(alicornRoot, ".deps", "accesskit", "accesskit-c-"+accessKitVersion, "lib", "macos", arch, "static")
		flags := fmt.Sprintf("-L%s -framework AppKit -framework Foundation -framework CoreFoundation -lobjc -lc++", quoteLinkerPath(libraryDirectory))
		return flags, filepath.Join(libraryDirectory, "libaccesskit.a"), nil
	case "linux":
		if goarch != "amd64" {
			return "", "", fmt.Errorf("Alicorn AccessKit Linux library does not support architecture %s", goarch)
		}
		libraryDirectory = filepath.Join(alicornRoot, ".deps", "accesskit", "accesskit-c-"+accessKitVersion, "lib", "linux", "x86_64", "static")
		flags := fmt.Sprintf("-L%s -ldl -lpthread -lm", quoteLinkerPath(libraryDirectory))
		return flags, filepath.Join(libraryDirectory, "libaccesskit.a"), nil
	default:
		return "", "", fmt.Errorf("Alicorn AccessKit linking is not configured for %s/%s", goos, goarch)
	}
}

func quoteLinkerPath(path string) string {
	if strings.ContainsAny(path, " \t\"") {
		return `"` + strings.ReplaceAll(path, `"`, `\"`) + `"`
	}
	return path
}

func appendLinkerFlags(args []string, flags string) []string {
	if flags == "" {
		return args
	}
	return append(args, "-extra-linker-flags:"+flags)
}

func bootstrapAccessKit(alicornRoot string) error {
	switch runtime.GOOS {
	case "windows":
		return bootstrapAccessKitWindows(alicornRoot)
	case "darwin", "linux":
		return bootstrapAccessKitUnix(alicornRoot)
	default:
		return nil
	}
}

func bootstrapAccessKitWindows(alicornRoot string) error {
	helper := filepath.Join(alicornRoot, "tools", "common.ps1")
	if _, err := os.Stat(helper); err != nil {
		return fmt.Errorf("AccessKit library is missing and Alicorn bootstrap helper is unavailable at %s: %w", helper, err)
	}
	powershell, err := accessKitPowerShell(exec.LookPath)
	if err != nil {
		return fmt.Errorf("AccessKit library is missing; Powershell is required to run Alicorn's pinned bootstrap helper: %w", err)
	}
	quotedHelper := strings.ReplaceAll(helper, "'", "''")
	script := fmt.Sprintf("$ErrorActionPreference = 'Stop'; . '%s'; Get-AlicornAccessKit | Out-Null", quotedHelper)
	cmd := exec.Command(powershell, "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", script)
	cmd.Dir = alicornRoot
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("run Alicorn's AccessKit bootstrap helper: %w", err)
	}
	return nil
}

// CI launches this driver from PowerShell 7. Starting Windows PowerShell 5
// beneath it inherits a cross-version PSModulePath and can hide Get-FileHash.
// Prefer pwsh when available, retaining the legacy fallback for older hosts.
func accessKitPowerShell(lookPath func(string) (string, error)) (string, error) {
	powershell, err := lookPath("pwsh.exe")
	if err != nil {
		return lookPath("powershell.exe")
	}
	return powershell, nil
}

func bootstrapAccessKitUnix(alicornRoot string) error {
	helper := filepath.Join(alicornRoot, "tools", "accesskit.sh")
	if _, err := os.Stat(helper); err != nil {
		return fmt.Errorf("AccessKit library is missing and Alicorn bootstrap helper is unavailable at %s: %w", helper, err)
	}
	cmd := exec.Command("sh", "-c", ". ./tools/accesskit.sh && alicorn_accesskit_linker_flags >/dev/null")
	cmd.Dir = alicornRoot
	cmd.Env = append(os.Environ(), "REPO_ROOT="+alicornRoot)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("run Alicorn's AccessKit bootstrap helper: %w", err)
	}
	return nil
}
