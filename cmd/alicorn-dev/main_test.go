package main

import (
	"path/filepath"
	"strings"
	"testing"
)

func TestAccessKitLinkerFlagsForWindows(t *testing.T) {
	root := filepath.Join("workspace", "alicorn")
	flags, library, err := accessKitLinkerFlagsFor(root, "windows", "amd64")
	if err != nil {
		t.Fatal(err)
	}
	libraryDirectory := filepath.Join(root, ".deps", "accesskit", "accesskit-c-0.23.1", "lib", "windows", "x86_64", "msvc", "static")
	if !strings.Contains(flags, "/LIBPATH:"+quoteLinkerPath(libraryDirectory)) {
		t.Fatalf("linker flags %q do not point at selected Alicorn dependency directory %q", flags, libraryDirectory)
	}
	for _, libraryName := range []string{"bcrypt.lib", "ntdll.lib", "propsys.lib", "runtimeobject.lib", "uiautomationcore.lib", "userenv.lib", "ws2_32.lib"} {
		if !strings.Contains(flags, libraryName) {
			t.Errorf("linker flags %q omit %s", flags, libraryName)
		}
	}
	if want := filepath.Join(libraryDirectory, "accesskit.lib"); library != want {
		t.Fatalf("AccessKit library = %q, want %q", library, want)
	}
}

func TestAccessKitLinkerFlagsForMacOS(t *testing.T) {
	for _, test := range []struct {
		goarch string
		arch   string
	}{
		{goarch: "arm64", arch: "arm64"},
		{goarch: "amd64", arch: "x86_64"},
	} {
		flags, library, err := accessKitLinkerFlagsFor("/workspace/alicorn", "darwin", test.goarch)
		if err != nil {
			t.Fatal(err)
		}
		libraryDirectory := filepath.Join("/workspace/alicorn", ".deps", "accesskit", "accesskit-c-0.23.1", "lib", "macos", test.arch, "static")
		if !strings.Contains(flags, "-L"+quoteLinkerPath(libraryDirectory)) {
			t.Errorf("linker flags %q do not point at %q", flags, libraryDirectory)
		}
		if want := filepath.Join(libraryDirectory, "libaccesskit.a"); library != want {
			t.Errorf("AccessKit library = %q, want %q", library, want)
		}
		for _, linkerToken := range []string{"-framework AppKit", "-framework Foundation", "-framework CoreFoundation", "-lobjc", "-lc++"} {
			if !strings.Contains(flags, linkerToken) {
				t.Errorf("linker flags %q omit %s", flags, linkerToken)
			}
		}
	}
}

func TestAccessKitLinkerFlagsForLinux(t *testing.T) {
	flags, library, err := accessKitLinkerFlagsFor("/workspace/alicorn", "linux", "amd64")
	if err != nil {
		t.Fatal(err)
	}
	directory := filepath.Join("/workspace/alicorn", ".deps", "accesskit", "accesskit-c-0.23.1", "lib", "linux", "x86_64", "static")
	if want := "-L" + quoteLinkerPath(directory) + " -ldl -lpthread -lm"; flags != want {
		t.Errorf("linker flags = %q, want %q", flags, want)
	}
	if want := filepath.Join(directory, "libaccesskit.a"); library != want {
		t.Errorf("AccessKit library = %q, want %q", library, want)
	}
	if _, _, err := accessKitLinkerFlagsFor("/workspace/alicorn", "linux", "arm64"); err == nil {
		t.Error("AccessKit has no pinned Linux library for arm64")
	}
}

func TestAppendLinkerFlags(t *testing.T) {
	args := []string{"build", "frontends/alicorn"}
	if got := appendLinkerFlags(args, ""); len(got) != len(args) {
		t.Fatalf("empty linker flags added an argument: %v", got)
	}
	got := appendLinkerFlags(args, "/LIBPATH:C:/deps/accesskit accesskit.lib")
	if len(got) != len(args)+1 || got[len(got)-1] != "-extra-linker-flags:/LIBPATH:C:/deps/accesskit accesskit.lib" {
		t.Fatalf("linker flags were not passed as one Odin argument: %v", got)
	}
}

func TestApplicationMutationDiagnosticsCompilerArgument(t *testing.T) {
	if got := appMutationDiagnosticCompilerArgs(false); len(got) != 0 {
		t.Fatalf("disabled diagnostics compiler args = %v, want none", got)
	}
	got := appMutationDiagnosticCompilerArgs(true)
	if len(got) != 2 || got[0] != "-debug" || got[1] != "-define:ALICORN_APP_MUTATION_DIAGNOSTICS=true" {
		t.Fatalf("diagnostics compiler args = %v, want debug mode and the Alicorn compile-time define", got)
	}
}

func TestValidateApplicationMutationDiagnosticsOption(t *testing.T) {
	tests := []struct {
		name    string
		command string
		enabled bool
		release bool
		wantErr string
	}{
		{name: "disabled release", command: "build", release: true},
		{name: "debug test", command: "test", enabled: true},
		{name: "debug run", command: "run", enabled: true},
		{name: "reject package", command: "package", enabled: true, wantErr: "cannot be used with package"},
		{name: "reject release", command: "build", enabled: true, release: true, wantErr: "requires a debug build"},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			err := validateMutationDiagnosticsOption(test.command, test.enabled, test.release)
			if test.wantErr == "" && err != nil {
				t.Fatalf("unexpected option error: %v", err)
			}
			if test.wantErr != "" && (err == nil || !strings.Contains(err.Error(), test.wantErr)) {
				t.Fatalf("option error = %v, want text containing %q", err, test.wantErr)
			}
		})
	}
}

func TestAppendDarwinMinimumOSVersion(t *testing.T) {
	args := []string{"build", "frontends/alicorn"}
	if got := appendDarwinMinimumOSVersion(args, "darwin"); len(got) != len(args)+1 || got[len(got)-1] != "-minimum-os-version:13.0" {
		t.Fatalf("Darwin minimum OS args = %v, want explicit macOS 13 target", got)
	}
	if got := appendDarwinMinimumOSVersion(args, "windows"); len(got) != len(args) {
		t.Fatalf("non-Darwin build args changed: %v", got)
	}
}

func TestNativeFrontendLinkerFlagsForMacOS(t *testing.T) {
	prefix := filepath.Join("workspace", "SDL Framework")
	flags := nativeFrontendLinkerFlagsFor("darwin", []string{"SDL3_PREFIX=" + prefix}, "-framework AppKit")
	if !strings.Contains(flags, "-L"+quoteLinkerPath(filepath.Join(prefix, "lib"))) {
		t.Fatalf("macOS linker flags %q omit SDL3's library directory", flags)
	}
	if !strings.Contains(flags, "-framework AppKit") {
		t.Fatalf("macOS linker flags %q dropped existing flags", flags)
	}
}

func TestNativeFrontendLinkerFlagsLeaveOtherPlatformsUnchanged(t *testing.T) {
	flags := nativeFrontendLinkerFlagsFor("windows", []string{"SDL3_PREFIX=C:/SDL"}, "/LIBPATH:accesskit")
	if flags != "/LIBPATH:accesskit" {
		t.Fatalf("non-macOS linker flags = %q, want original flags", flags)
	}
}

func TestSharedWebGPULibraryCoversEachSupportedPlatform(t *testing.T) {
	for platform, want := range map[[2]string]string{
		{"windows", "amd64"}: "wgpu_native.dll",
		{"darwin", "arm64"}:  "libwgpu_native.dylib",
		{"linux", "amd64"}:   "libwgpu_native.so",
	} {
		library, err := sharedWebGPULibrary(platform[0], platform[1])
		if err != nil || filepath.Base(library) != want {
			t.Errorf("%v: library %q, error %v; want %s", platform, library, err, want)
		}
	}
	if _, err := sharedWebGPULibrary("linux", "riscv64"); err == nil {
		t.Error("an unsupported platform must be reported")
	}
}

func TestValidateLockedRevision(t *testing.T) {
	tests := []struct {
		name    string
		actual  string
		allow   bool
		wantErr bool
	}{
		{name: "locked revision", actual: "abc", wantErr: false},
		{name: "candidate without override", actual: "def", wantErr: true},
		{name: "candidate with override", actual: "def", allow: true, wantErr: false},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			err := validateLockedRevision("Caliber", test.actual, "abc", test.allow)
			if (err != nil) != test.wantErr {
				t.Fatalf("validateLockedRevision() error = %v, wantErr %t", err, test.wantErr)
			}
		})
	}
}

func TestValidateDarwinBackendArtifact(t *testing.T) {
	loadCommands := `Load command 12
          cmd LC_RPATH
      cmdsize 32
         path @loader_path (offset 12)
Load command 13
          cmd LC_RPATH
      cmdsize 40
         path @executable_path (offset 12)
`
	linkedLibraries := `out/libscratchpad_backend.dylib:
	libscratchpad_backend.dylib (compatibility version 0.0.0, current version 0.0.0)
	@rpath/libcaliber_ffi.dylib (compatibility version 0.0.0, current version 0.0.0)
`

	if err := validateDarwinBackendArtifact(loadCommands, linkedLibraries); err != nil {
		t.Fatalf("valid relocatable backend rejected: %v", err)
	}
}

func TestDarwinDependencyInstallNameReadsActualOtoolPath(t *testing.T) {
	tests := []struct {
		name            string
		linkedLibraries string
		want            string
		wantError       string
	}{
		{
			name: "already relocatable",
			linkedLibraries: `backend.dylib:
	backend.dylib (compatibility version 0.0.0, current version 0.0.0)
	@rpath/libcaliber_ffi.dylib (compatibility version 0.0.0, current version 0.0.0)
`,
			want: "@rpath/libcaliber_ffi.dylib",
		},
		{
			name: "absolute Cargo path with spaces",
			linkedLibraries: `backend.dylib:
	/Users/runner/work/Scratchpad Build/debug/deps/libcaliber_ffi.dylib (compatibility version 0.0.0, current version 0.0.0)
`,
			want: "/Users/runner/work/Scratchpad Build/debug/deps/libcaliber_ffi.dylib",
		},
		{
			name:            "missing Caliber dependency",
			linkedLibraries: "backend.dylib:\n\t/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit\n",
			wantError:       "does not link libcaliber_ffi.dylib",
		},
		{
			name: "ambiguous Caliber dependencies",
			linkedLibraries: `backend.dylib:
	@rpath/libcaliber_ffi.dylib (compatibility version 0.0.0, current version 0.0.0)
	/old/path/libcaliber_ffi.dylib (compatibility version 0.0.0, current version 0.0.0)
`,
			wantError: "multiple libcaliber_ffi.dylib install names",
		},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			got, err := darwinDependencyInstallName(test.linkedLibraries, "libcaliber_ffi.dylib")
			if test.wantError != "" {
				if err == nil || !strings.Contains(err.Error(), test.wantError) {
					t.Fatalf("error = %v, want substring %q", err, test.wantError)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if got != test.want {
				t.Fatalf("install name = %q, want %q", got, test.want)
			}
		})
	}
}

func TestValidateDarwinBackendArtifactRejectsInvalidLoadCommands(t *testing.T) {
	validLoadCommands := `Load command 12
          cmd LC_RPATH
      cmdsize 32
         path @loader_path (offset 12)
Load command 13
          cmd LC_RPATH
      cmdsize 40
         path @executable_path (offset 12)
`
	validLinkedLibraries := "\t@rpath/libcaliber_ffi.dylib (compatibility version 0.0.0, current version 0.0.0)\n"
	tests := []struct {
		name            string
		loadCommands    string
		linkedLibraries string
		wantError       string
	}{
		{
			name: "duplicate loader rpath",
			loadCommands: validLoadCommands + `Load command 14
          cmd LC_RPATH
      cmdsize 32
         path @loader_path (offset 12)
`,
			linkedLibraries: validLinkedLibraries,
			wantError:       "@loader_path",
		},
		{
			name:            "missing executable rpath",
			loadCommands:    strings.Replace(validLoadCommands, "Load command 13\n          cmd LC_RPATH\n      cmdsize 40\n         path @executable_path (offset 12)\n", "", 1),
			linkedLibraries: validLinkedLibraries,
			wantError:       "@executable_path",
		},
		{
			name:            "unrelocated Caliber dependency",
			loadCommands:    validLoadCommands,
			linkedLibraries: "\t/old/build/path/libcaliber_ffi.dylib (compatibility version 0.0.0, current version 0.0.0)\n",
			wantError:       "/old/build/path/libcaliber_ffi.dylib",
		},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			err := validateDarwinBackendArtifact(test.loadCommands, test.linkedLibraries)
			if err == nil || !strings.Contains(err.Error(), test.wantError) {
				t.Fatalf("validation error = %v, want error containing %q", err, test.wantError)
			}
		})
	}
}
