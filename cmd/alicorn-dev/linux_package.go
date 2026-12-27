package main

import (
	"archive/tar"
	"compress/gzip"
	"debug/elf"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

// linuxOriginRunpath makes the loader look beside the image itself. Any other
// entry would name a directory of the machine that built the package.
const linuxOriginRunpath = "$ORIGIN"

// linuxSystemLibraries are the parts of glibc and GCC's runtime that every
// supported desktop has. Everything else has to be in the package. SDL, wgpu and
// AccessKit open the display, Vulkan and D-Bus libraries while running.
var linuxSystemLibraries = map[string]bool{
	"ld-linux-x86-64.so.2": true,
	"libc.so.6":            true,
	"libdl.so.2":           true,
	"libgcc_s.so.1":        true,
	"libm.so.6":            true,
	"libpthread.so.0":      true,
	"librt.so.1":           true,
}

// linuxImage is what the loader reads from one ELF file.
type linuxImage struct {
	needed  []string
	runpath []string
	glibc   string
}

func readLinuxImage(path string) (linuxImage, error) {
	file, err := elf.Open(path)
	if err != nil {
		return linuxImage{}, fmt.Errorf("inspect ELF image %s: %w", path, err)
	}
	defer file.Close()
	if file.Machine != elf.EM_X86_64 {
		return linuxImage{}, fmt.Errorf("%s is built for %s, want x86_64", filepath.Base(path), file.Machine)
	}
	image := linuxImage{}
	if image.needed, err = file.ImportedLibraries(); err != nil {
		return linuxImage{}, fmt.Errorf("read DT_NEEDED of %s: %w", path, err)
	}
	for _, tag := range []elf.DynTag{elf.DT_RPATH, elf.DT_RUNPATH} {
		values, err := file.DynString(tag)
		if err != nil {
			return linuxImage{}, fmt.Errorf("read %s of %s: %w", tag, path, err)
		}
		for _, value := range values {
			image.runpath = append(image.runpath, strings.Split(value, ":")...)
		}
	}
	symbols, err := file.ImportedSymbols()
	if err != nil {
		return linuxImage{}, fmt.Errorf("read imported symbols of %s: %w", path, err)
	}
	for _, symbol := range symbols {
		if version, ok := strings.CutPrefix(symbol.Version, "GLIBC_"); ok && glibcLess(image.glibc, version) {
			image.glibc = version
		}
	}
	return image, nil
}

func glibcLess(a, b string) bool {
	left, right := strings.Split(a, "."), strings.Split(b, ".")
	for i := 0; i < len(left) || i < len(right); i++ {
		var x, y int
		if i < len(left) {
			x, _ = strconv.Atoi(left[i])
		}
		if i < len(right) {
			y, _ = strconv.Atoi(right[i])
		}
		if x != y {
			return x < y
		}
	}
	return false
}

// checkLinuxImage reports why an image would not load from an unrelated
// directory on another machine.
func checkLinuxImage(name string, image linuxImage, bundled map[string]bool) error {
	usesBundled := false
	for _, needed := range image.needed {
		switch {
		case strings.ContainsRune(needed, '/'):
			return fmt.Errorf("%s needs %q by path, so it loads only on the machine that built it", name, needed)
		case bundled[needed]:
			usesBundled = true
		case !linuxSystemLibraries[needed]:
			return fmt.Errorf("%s needs %s, which is neither in the package nor part of the base system", name, needed)
		}
	}
	origin := false
	for _, entry := range image.runpath {
		if entry != linuxOriginRunpath {
			return fmt.Errorf("%s searches %q for its libraries; only %s may be recorded", name, entry, linuxOriginRunpath)
		}
		origin = true
	}
	if usesBundled && !origin {
		return fmt.Errorf("%s needs a library from the package but does not search %s", name, linuxOriginRunpath)
	}
	return nil
}

// relocateLinuxImage rewrites what the linker recorded about the build machine.
//
// Rust's shared libraries have no SONAME, so a linker that is given one by path
// may record that whole path as the name of the dependency. A search path cannot
// repair this, because the loader does not search for a name with a slash. The
// hosted build records plain names.
func relocateLinuxImage(path string, bundled map[string]bool) error {
	image, err := readLinuxImage(path)
	if err != nil {
		return err
	}
	fmt.Printf("%s as linked: needed=%v runpath=%v\n", filepath.Base(path), image.needed, image.runpath)
	var args []string
	usesBundled := false
	for _, needed := range image.needed {
		base := needed[strings.LastIndexByte(needed, '/')+1:]
		usesBundled = usesBundled || bundled[base]
		if base != needed && bundled[base] {
			args = append(args, "--replace-needed", needed, base)
		}
	}
	if usesBundled && (len(image.runpath) != 1 || image.runpath[0] != linuxOriginRunpath) {
		args = append(args, "--set-rpath", linuxOriginRunpath)
	} else if !usesBundled && len(image.runpath) != 0 {
		args = append(args, "--remove-rpath")
	}
	if len(args) == 0 {
		return nil
	}
	if _, err := exec.LookPath("patchelf"); err != nil {
		return errors.New("patchelf is required to build a Linux package; install it with the system package manager")
	}
	return runCommand(".", nil, "relocate Linux image", "patchelf", append(args, path)...)
}

type linuxPackageInput struct {
	executable     string
	buildDir       string
	appDir         string
	sdlRuntime     string
	alicornRoot    string
	caliberLibrary string
	version        string
	licenses       []string
}

// assembleLinuxPackage lays the application out in one directory, as on Windows,
// and writes the same alicorn-package.json that Alicorn's packagers write there.
// Alicorn has no Linux packager.
func assembleLinuxPackage(input linuxPackageInput, revision string) (string, string, error) {
	executable := filepath.Join(input.appDir, "Scratchpad")
	images := map[string]string{
		"Scratchpad":                        input.executable,
		"libSDL3.so.0":                      input.sdlRuntime,
		"libwgpu_native.so":                 filepath.Join(input.buildDir, "libwgpu_native.so"),
		backendLibraryName():                filepath.Join(input.buildDir, backendLibraryName()),
		filepath.Base(input.caliberLibrary): filepath.Join(input.buildDir, filepath.Base(input.caliberLibrary)),
	}
	names := make([]string, 0, len(images))
	bundled := map[string]bool{}
	for name := range images {
		names = append(names, name)
		if name != "Scratchpad" {
			bundled[name] = true
		}
	}
	sort.Strings(names)
	for _, name := range names {
		if err := copyFile(images[name], filepath.Join(input.appDir, name)); err != nil {
			return "", "", fmt.Errorf("stage %s: %w", name, err)
		}
	}
	system := map[string]bool{}
	glibc := ""
	entries := []map[string]string{}
	for _, name := range names {
		path := filepath.Join(input.appDir, name)
		if err := relocateLinuxImage(path, bundled); err != nil {
			return "", "", err
		}
		image, err := readLinuxImage(path)
		if err != nil {
			return "", "", err
		}
		if err := checkLinuxImage(name, image, bundled); err != nil {
			return "", "", err
		}
		for _, needed := range image.needed {
			if !bundled[needed] {
				system[needed] = true
			}
		}
		if glibcLess(glibc, image.glibc) {
			glibc = image.glibc
		}
		hash, err := fileSHA256(path)
		if err != nil {
			return "", "", err
		}
		if name != "Scratchpad" {
			entries = append(entries, map[string]string{"name": name, "sha256": hash})
		}
	}
	for _, license := range input.licenses {
		if err := copyPackageFile(filepath.Join(input.buildDir, filepath.FromSlash(license)), filepath.Join(input.appDir, "Resources", filepath.Base(license))); err != nil {
			return "", "", err
		}
	}
	systemNames := make([]string, 0, len(system))
	for name := range system {
		systemNames = append(systemNames, name)
	}
	sort.Strings(systemNames)
	hash, err := fileSHA256(executable)
	if err != nil {
		return "", "", err
	}
	manifest := map[string]any{
		"schema":      1,
		"application": map[string]any{"name": "Scratchpad", "version": input.version, "executable": "Scratchpad", "sha256": hash},
		"target":      "linux-x86_64",
		"host": map[string]any{
			"alicornRevision": revision,
			"sdlVersion":      pinnedSDLVersion, "sdlLinkage": "shared",
			"sdlSource": pinnedSDLSource, "sdlSourceSha256": pinnedSDLSourceSHA256,
			"accesskit":  map[string]string{"version": accessKitVersion, "linkage": "static"},
			"wgpuNative": map[string]string{"version": wgpuNativeVersion, "sourceRevision": wgpuNativeRevision, "linkage": "shared", "path": "libwgpu_native.so"},
		},
		"dependencies": map[string]any{"system": systemNames, "minimumGlibc": glibc, "bundled": entries},
	}
	data, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		return "", "", err
	}
	if err := os.WriteFile(filepath.Join(input.appDir, "alicorn-package.json"), append(data, '\n'), 0o644); err != nil {
		return "", "", err
	}
	return executable, glibc, nil
}

// tarDirectory writes a gzipped tar, which keeps the executable bit when it is
// unpacked with the system's own tools. ZIP does not reliably do that.
func tarDirectory(sourceDir, destination, topLevel string) error {
	file, err := os.Create(destination)
	if err != nil {
		return err
	}
	compressor := gzip.NewWriter(file)
	writer := tar.NewWriter(compressor)
	walkErr := filepath.WalkDir(sourceDir, func(path string, entry os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		if !info.IsDir() && !info.Mode().IsRegular() {
			return fmt.Errorf("package contains something other than a file or directory: %s", path)
		}
		rel, err := filepath.Rel(sourceDir, path)
		if err != nil {
			return err
		}
		header, err := tar.FileInfoHeader(info, "")
		if err != nil {
			return err
		}
		header.Name = filepath.ToSlash(filepath.Join(topLevel, rel))
		// The account that built the package means nothing elsewhere.
		header.Uid, header.Gid, header.Uname, header.Gname = 0, 0, "", ""
		if info.IsDir() {
			header.Name += "/"
			return writer.WriteHeader(header)
		}
		if err := writer.WriteHeader(header); err != nil {
			return err
		}
		input, err := os.Open(path)
		if err != nil {
			return err
		}
		defer input.Close()
		_, err = io.Copy(writer, input)
		return err
	})
	return errors.Join(walkErr, writer.Close(), compressor.Close(), file.Close())
}

func linuxArchiveSmoke(root, archive, tempParent string) error {
	extractDir, err := os.MkdirTemp(tempParent, ".tar-smoke-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(extractDir)
	if err := runCommand(root, nil, "extract Linux package for relocation smoke", "tar", "-xzf", archive, "-C", extractDir); err != nil {
		return err
	}
	return consumerPackageSmoke(root, filepath.Join(extractDir, "Scratchpad", "Scratchpad"), tempParent)
}
