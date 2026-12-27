package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

// windowsVCRuntimeName is part of Microsoft's C++ runtime, not of Windows. The
// prebuilt wgpu_native.dll and Caliber's DLL both import it, and Windows shows
// "VCRUNTIME140.dll was not found" before any of our code runs where nothing has
// installed it. Microsoft lists it as redistributable beside an application.
const windowsVCRuntimeName = "vcruntime140.dll"

// findWindowsVCRuntime returns the newest copy from Visual Studio's
// redistributable directory. System32 also has one, but that is the installed
// copy, which is not licensed for redistribution.
func findWindowsVCRuntime() (string, error) {
	var roots []string
	for _, key := range []string{"ProgramFiles", "ProgramFiles(x86)"} {
		if directory := os.Getenv(key); directory != "" {
			roots = append(roots, filepath.Join(directory, "Microsoft Visual Studio", "*", "*", "VC", "Redist", "MSVC", "*"))
		}
	}
	if directory := os.Getenv("VCToolsRedistDir"); directory != "" {
		roots = append(roots, filepath.Clean(directory))
	}
	return newestVCRuntime(roots)
}

func newestVCRuntime(roots []string) (string, error) {
	var found []string
	for _, root := range roots {
		matches, err := filepath.Glob(filepath.Join(root, "x64", "Microsoft.VC*.CRT", windowsVCRuntimeName))
		if err != nil {
			return "", err
		}
		found = append(found, matches...)
	}
	if len(found) == 0 {
		return "", errors.New("the redistributable vcruntime140.dll was not found; install Visual Studio's C++ build tools")
	}
	sort.Slice(found, func(i, j int) bool { return vcRuntimeVersion(found[i]) > vcRuntimeVersion(found[j]) })
	return found[0], nil
}

// vcRuntimeVersion makes 14.44.35112 comparable from the directory that holds
// the x64 files.
func vcRuntimeVersion(path string) string {
	parts := strings.Split(filepath.Base(filepath.Dir(filepath.Dir(filepath.Dir(path)))), ".")
	var key strings.Builder
	for _, part := range parts {
		number, _ := strconv.Atoi(part)
		fmt.Fprintf(&key, "%08d.", number)
	}
	return key.String()
}

// mingwLicenseSources are the notices of the C runtime that cgo links into the
// Go backend.
func mingwLicenseSources(cc string) ([]licenseSource, error) {
	root := filepath.Join(filepath.Dir(filepath.Dir(cc)), "share", "licenses")
	// MSYS2 has moved this notice between its GCC packages.
	exceptions, err := filepath.Glob(filepath.Join(root, "*", "COPYING.RUNTIME"))
	if err != nil {
		return nil, err
	}
	if len(exceptions) == 0 {
		present, _ := filepath.Glob(filepath.Join(root, "*gcc*", "*"))
		more, _ := filepath.Glob(filepath.Join(root, "*lib*", "*"))
		return nil, fmt.Errorf("find GCC's runtime exception for cgo's compiler %s: no COPYING.RUNTIME under %s; found %v", cc, root, append(present, more...))
	}
	sources := []licenseSource{
		{name: "MinGW-w64-runtime-COPYING.txt", path: filepath.Join(root, "crt", "COPYING.MinGW-w64-runtime.txt")},
		{name: "winpthreads-COPYING.txt", path: filepath.Join(root, "libwinpthread", "COPYING")},
		{name: "GCC-RUNTIME-EXCEPTION.txt", path: exceptions[0]},
	}
	for _, source := range sources {
		if _, err := os.Stat(source.path); err != nil {
			return nil, fmt.Errorf("find the licences of cgo's compiler %s: %w", cc, err)
		}
	}
	return sources, nil
}
