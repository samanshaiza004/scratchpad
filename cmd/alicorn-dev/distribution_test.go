package main

import (
	"archive/tar"
	"compress/gzip"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLinuxImageLoadsOnlyFromItsOwnDirectory(t *testing.T) {
	bundled := map[string]bool{"libwgpu_native.so": true, "libSDL3.so.0": true}
	for _, test := range []struct {
		name  string
		image linuxImage
		want  string
	}{
		{"relocated", linuxImage{needed: []string{"libwgpu_native.so", "libSDL3.so.0", "libc.so.6"}, runpath: []string{"$ORIGIN"}}, ""},
		{"system only", linuxImage{needed: []string{"libc.so.6"}}, ""},
		// What Odin's link of a library without a SONAME records.
		{"dependency by path", linuxImage{needed: []string{"/home/me/odin/vendor/wgpu/lib/libwgpu_native.so"}, runpath: []string{"$ORIGIN"}}, "by path"},
		{"SDK runpath", linuxImage{needed: []string{"libwgpu_native.so"}, runpath: []string{"$ORIGIN", "/home/me/odin/vendor/wgpu/lib"}}, "searches"},
		{"empty runpath entry", linuxImage{needed: []string{"libwgpu_native.so"}, runpath: []string{"$ORIGIN", ""}}, "searches"},
		{"no runpath", linuxImage{needed: []string{"libwgpu_native.so"}}, "does not search"},
		{"missing library", linuxImage{needed: []string{"libfoo.so.1"}, runpath: []string{"$ORIGIN"}}, "neither in the package"},
	} {
		t.Run(test.name, func(t *testing.T) {
			err := checkLinuxImage("Scratchpad", test.image, bundled)
			if test.want == "" {
				if err != nil {
					t.Fatal(err)
				}
				return
			}
			if err == nil || !strings.Contains(err.Error(), test.want) {
				t.Fatalf("checkLinuxImage = %v, want an error with %q", err, test.want)
			}
		})
	}
}

func TestGlibcVersionsCompareAsNumbers(t *testing.T) {
	for _, test := range []struct {
		a, b string
		less bool
	}{{"", "2.2.5", true}, {"2.9", "2.17", true}, {"2.35", "2.4", false}, {"2.34", "2.34", false}} {
		if got := glibcLess(test.a, test.b); got != test.less {
			t.Errorf("glibcLess(%q, %q) = %t", test.a, test.b, got)
		}
	}
}

func TestLinuxSDLNeedsBothDisplaySystems(t *testing.T) {
	complete := "#define HAVE_DBUS_DBUS_H 1\n#define SDL_VIDEO_DRIVER_WAYLAND 1\n#define SDL_VIDEO_DRIVER_X11 1\n"
	if err := checkLinuxSDLConfig(complete); err != nil {
		t.Fatal(err)
	}
	withoutWayland := strings.Replace(complete, "#define SDL_VIDEO_DRIVER_WAYLAND 1", "/* #undef SDL_VIDEO_DRIVER_WAYLAND */", 1)
	if err := checkLinuxSDLConfig(withoutWayland); err == nil {
		t.Fatal("an SDL without Wayland was accepted")
	}
}

func TestLinuxPackageArchiveKeepsTheExecutableBit(t *testing.T) {
	root := t.TempDir()
	source := filepath.Join(root, "app")
	if err := os.MkdirAll(filepath.Join(source, "Resources"), 0o755); err != nil {
		t.Fatal(err)
	}
	for name, mode := range map[string]os.FileMode{"Scratchpad": 0o755, "Resources/Go-LICENSE.txt": 0o644} {
		if err := os.WriteFile(filepath.Join(source, filepath.FromSlash(name)), []byte(name), mode); err != nil {
			t.Fatal(err)
		}
	}
	archive := filepath.Join(root, "package.tar.gz")
	if err := tarDirectory(source, archive, "Scratchpad"); err != nil {
		t.Fatal(err)
	}
	file, err := os.Open(archive)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	compressed, err := gzip.NewReader(file)
	if err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(filepath.Join(source, "Scratchpad"))
	if err != nil {
		t.Fatal(err)
	}
	found := map[string]bool{}
	reader := tar.NewReader(compressed)
	for {
		header, err := reader.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			t.Fatal(err)
		}
		found[header.Name] = true
		if header.Uid != 0 || header.Uname != "" {
			t.Errorf("%s records the account that built it", header.Name)
		}
		// Windows has no executable bit, so compare with the source file.
		if header.Name == "Scratchpad/Scratchpad" && header.FileInfo().Mode().Perm() != info.Mode().Perm() {
			t.Errorf("executable mode = %v, want %v", header.FileInfo().Mode().Perm(), info.Mode().Perm())
		}
	}
	if !found["Scratchpad/Scratchpad"] || !found["Scratchpad/Resources/Go-LICENSE.txt"] {
		t.Fatalf("archive entries = %v", found)
	}
}

func TestNewestVCRuntimeComparesVersionsAsNumbers(t *testing.T) {
	root := t.TempDir()
	want := filepath.Join(root, "14.44.35112", "x64", "Microsoft.VC143.CRT", windowsVCRuntimeName)
	for _, path := range []string{filepath.Join(root, "14.5.1", "x64", "Microsoft.VC143.CRT", windowsVCRuntimeName), want} {
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte("dll"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	got, err := newestVCRuntime([]string{filepath.Join(root, "*")})
	if err != nil || got != want {
		t.Fatalf("newestVCRuntime = %q, %v; want %q", got, err, want)
	}
	if _, err := newestVCRuntime([]string{filepath.Join(root, "none")}); err == nil {
		t.Fatal("a missing runtime was not reported")
	}
}

func TestLinkedRustCratesLeaveOutBuildDependencies(t *testing.T) {
	build := "build"
	var metadata rustMetadata
	for _, name := range []string{"root", "linked", "indirect", "builder"} {
		metadata.Packages = append(metadata.Packages, rustCrate{ID: name, Name: name})
	}
	type kinds = []struct {
		Kind *string `json:"kind"`
	}
	add := func(from, to string, kind *string) {
		node := struct {
			ID   string `json:"id"`
			Deps []struct {
				Package string `json:"pkg"`
				Kinds   []struct {
					Kind *string `json:"kind"`
				} `json:"dep_kinds"`
			} `json:"deps"`
		}{ID: from}
		node.Deps = append(node.Deps, struct {
			Package string `json:"pkg"`
			Kinds   []struct {
				Kind *string `json:"kind"`
			} `json:"dep_kinds"`
		}{to, kinds{{kind}}})
		metadata.Resolve.Nodes = append(metadata.Resolve.Nodes, node)
	}
	add("root", "linked", nil)
	add("root", "builder", &build)
	add("linked", "indirect", nil)
	crates, err := linkedRustCrates(metadata, "root")
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, crate := range crates {
		names = append(names, crate.Name)
	}
	if got := strings.Join(names, " "); got != "indirect linked root" {
		t.Fatalf("linked crates = %s", got)
	}
}

func TestPackageWithoutANoticeIsRejected(t *testing.T) {
	directory := t.TempDir()
	names := requiredPackageNotices("windows")
	for _, name := range names {
		if err := os.WriteFile(filepath.Join(directory, name), []byte("notice"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := verifyPackagedNotices(directory, "windows"); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(directory, "wgpu-native-LICENSE-MIT.txt"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := verifyPackagedNotices(directory, "windows"); err == nil || !strings.Contains(err.Error(), "wgpu-native-LICENSE-MIT.txt") {
		t.Fatalf("an empty notice was accepted: %v", err)
	}
}

func TestConsumerLogNeedsAnAdapterAndAccessibility(t *testing.T) {
	good := "[alicorn-webgpu] adapter backend=Vulkan type=CPU"
	if err := checkConsumerLog(good); err != nil {
		t.Fatal(err)
	}
	for _, log := range []string{"", good + "\naccessibility WebGPU host adapter initialization failed; native semantics are unavailable"} {
		if checkConsumerLog(log) == nil {
			t.Errorf("log was accepted: %q", log)
		}
	}
}

func TestNoticesCoverTheModulesOfTheBackend(t *testing.T) {
	goExe, err := resolveGo("go")
	if err != nil {
		t.Skip(err)
	}
	root, err := filepath.Abs(filepath.Join("..", ".."))
	if err != nil {
		t.Fatal(err)
	}
	modules, err := goRuntimeModules(root, goExe)
	if err != nil {
		t.Fatal(err)
	}
	found := map[string]bool{}
	for _, module := range modules {
		found[module.path] = true
	}
	for _, path := range []string{"github.com/tree-sitter/go-tree-sitter", "github.com/yuin/goldmark/v2"} {
		if !found[path] {
			t.Errorf("no notice for %s in %v", path, found)
		}
	}
	if found["scratchpad"] {
		t.Error("the application is listed as its own dependency")
	}
}
