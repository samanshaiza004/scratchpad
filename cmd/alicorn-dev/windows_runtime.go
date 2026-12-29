package main

import (
	"fmt"
	"os"
	"path/filepath"
)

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
