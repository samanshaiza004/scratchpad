package main

import (
	"archive/zip"
	"bytes"
	"crypto/sha256"
	"debug/pe"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strings"
	"time"
)

const (
	packageOutputMarker   = "scratchpad-consumer-package-v1\n"
	pinnedSDLVersion      = "3.4.20"
	pinnedSDLSource       = "https://github.com/libsdl-org/SDL/releases/download/release-3.4.20/SDL3-3.4.20.tar.gz"
	pinnedSDLSourceSHA256 = "f3bb06f55bed9557227a700af2ea62e49497ebdf58037732a731a5fb3ef8581f"
)

type packageMetadata struct {
	Name                string   `json:"name"`
	Version             string   `json:"version"`
	BundleIdentifier    string   `json:"bundleIdentifier"`
	ExecutableName      string   `json:"executableName"`
	MinimumMacOSVersion string   `json:"minimumMacOSVersion"`
	Icon                string   `json:"icon"`
	Resources           []string `json:"resources"`
	PrivateLibraries    []string `json:"privateLibraries"`
}

type goModuleLicense struct {
	Path     string   `json:"path"`
	Version  string   `json:"version"`
	Licenses []string `json:"licenses"`
}

type scratchpadBuildManifest struct {
	Schema       uint32            `json:"schema"`
	Application  releaseApp        `json:"application"`
	Source       releaseSource     `json:"source"`
	Target       releaseTarget     `json:"target"`
	Dependencies releaseDeps       `json:"dependencies"`
	Licenses     []string          `json:"licenses"`
	Validation   releaseValidation `json:"validation"`
}

type releaseApp struct {
	Name       string `json:"name"`
	Version    string `json:"version"`
	Executable string `json:"executable"`
}

type releaseSource struct {
	Scratchpad string `json:"scratchpadRevision"`
	Alicorn    string `json:"alicornRevision"`
	Caliber    string `json:"caliberRevision"`
}

type releaseTarget struct {
	OS             string `json:"os"`
	Architecture   string `json:"architecture"`
	WindowsGUI     bool   `json:"windowsGuiSubsystem"`
	MacAdHocSigned bool   `json:"macAdHocSigned"`
	Notarized      bool   `json:"notarized"`
}

type releaseDeps struct {
	GoModules    []goModuleLicense `json:"goModules"`
	SDL3         releaseSDL        `json:"sdl3"`
	WgpuNative   releaseWgpu       `json:"wgpuNative"`
	MinimumGlibc string            `json:"minimumGlibc,omitempty"`
}

type releaseWgpu struct {
	Version string `json:"version"`
	Linkage string `json:"linkage"`
	SHA256  string `json:"sha256"`
}

type releaseSDL struct {
	Version           string `json:"version"`
	Linkage           string `json:"linkage"`
	RecipeFingerprint string `json:"recipeFingerprint,omitempty"`
}

type releaseValidation struct {
	NativeDependencyAudit     string `json:"nativeDependencyAudit"`
	CodeSignatureVerification string `json:"codeSignatureVerification,omitempty"`
	RelocatedArchiveLaunch    string `json:"relocatedArchiveLaunch"`
	Notices                   string `json:"notices"`
}

type releaseArtifact struct {
	Name   string `json:"name"`
	SHA256 string `json:"sha256"`
	Size   int64  `json:"sizeBytes"`
}

type releaseManifest struct {
	Schema       uint32            `json:"schema"`
	Application  releaseApp        `json:"application"`
	Source       releaseSource     `json:"source"`
	Target       releaseTarget     `json:"target"`
	Dependencies releaseDeps       `json:"dependencies"`
	Licenses     []string          `json:"licenses"`
	Validation   releaseValidation `json:"validation"`
	Artifacts    []releaseArtifact `json:"artifacts"`
	SignedImages []releaseArtifact `json:"signedImages,omitempty"`
}

type licenseSource struct {
	name string
	path string
}

type moduleRecord struct {
	path    string
	version string
	dir     string
}

func packageScratchpad(root, alicornRoot, caliberRoot, goExe, odinExe, output, version string, staticSDL bool) error {
	if _, err := sharedWebGPULibrary(runtime.GOOS, runtime.GOARCH); err != nil {
		return fmt.Errorf("consumer packages need the WebGPU renderer: %w", err)
	}
	if runtime.GOOS == "windows" && runtime.GOARCH != "amd64" {
		return fmt.Errorf("Scratchpad Windows packages require amd64, got %s", runtime.GOARCH)
	}
	if staticSDL && runtime.GOOS != "windows" {
		return errors.New("static SDL packaging currently supports Windows x64 only")
	}
	if runtime.GOOS == "darwin" && runtime.GOARCH != "arm64" {
		return fmt.Errorf("Scratchpad macOS packages require arm64, got %s", runtime.GOARCH)
	}
	version = strings.TrimPrefix(version, "v")
	if !validPackageVersion(version) {
		return fmt.Errorf("invalid package version %q; use major.minor.patch such as 0.1.1", version)
	}
	output, err := safePackageOutput(root, output)
	if err != nil {
		return err
	}
	parent := filepath.Dir(output)
	if err := os.MkdirAll(parent, 0o755); err != nil {
		return err
	}
	if err := validateReplaceablePackageOutput(output); err != nil {
		return err
	}
	staging, err := os.MkdirTemp(parent, ".scratchpad-package-staging-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(staging)

	buildDir := filepath.Join(staging, "build")
	appDir := filepath.Join(staging, "app")
	if err := os.MkdirAll(buildDir, 0o755); err != nil {
		return err
	}
	if err := os.MkdirAll(appDir, 0o755); err != nil {
		return err
	}
	var staticRecipe *windowsStaticLinkRecipe
	if staticSDL {
		recipe, err := prepareWindowsStaticLinkRecipe(alicornRoot, odinExe)
		if err != nil {
			return fmt.Errorf("prepare Alicorn static native-link recipe: %w", err)
		}
		staticRecipe = &recipe
	}
	var sdlRuntime, builtSDLLicense string
	if runtime.GOOS != "windows" {
		sdlRuntime, builtSDLLicense, err = buildPinnedSDL(root, buildDir)
		if err != nil {
			return fmt.Errorf("build pinned SDL runtime: %w", err)
		}
	}

	buildEnv, caliberLibrary, err := buildCaliberAndBackend(root, caliberRoot, goExe, buildDir, true)
	if err != nil {
		return fmt.Errorf("build optimized Caliber and Scratchpad backend: %w", err)
	}
	if err := stageCaliberLibrary(caliberLibrary, buildDir); err != nil {
		return err
	}
	collectionArg := "-collection:alicorn=" + filepath.ToSlash(alicornRoot)
	if err := generateScratchpadThemes(root, alicornRoot, buildDir, odinExe, collectionArg); err != nil {
		return err
	}
	accessKitFlags := ""
	var accessKitCompilerArgs []string
	if staticRecipe == nil {
		accessKitFlags, err = accessKitLinkerFlags(alicornRoot)
		if err != nil {
			return err
		}
		accessKitCompilerArgs, err = accessKitCompilerArguments(alicornRoot)
		if err != nil {
			return err
		}
	}
	frontendEnv := buildEnv
	if runtime.GOOS == "darwin" {
		frontendEnv = setEnv(frontendEnv, "MACOSX_DEPLOYMENT_TARGET", "13.0")
		frontendEnv, err = prepareNativeFrontendEnvWithPrefix(frontendEnv, filepath.Dir(filepath.Dir(sdlRuntime)))
	} else {
		if staticRecipe != nil {
			frontendEnv = setEnv(buildEnv, "ODIN_ROOT", staticRecipe.Environment.ODINRoot)
		} else {
			frontendEnv, err = prepareNativeFrontendEnv(root, buildEnv)
		}
		if runtime.GOOS == "linux" {
			// Link the SDL that is being packaged, not one the system has.
			frontendEnv = prependPathEnv(frontendEnv, "LIBRARY_PATH", filepath.Dir(sdlRuntime))
		}
	}
	if err != nil {
		return err
	}
	var executable string
	if staticRecipe != nil {
		executable, err = buildFrontendWithOptions(root, buildDir, staticRecipe.Odin.Executable, collectionArg, "", staticRecipe.Odin.CompilerArguments, false, true, true, frontendEnv)
	} else {
		executable, err = buildFrontend(root, buildDir, odinExe, collectionArg, accessKitFlags, true, true, frontendEnv, accessKitCompilerArgs...)
	}
	if err != nil {
		return err
	}

	goModules, licenseNames, err := stageConsumerLicenses(root, alicornRoot, caliberRoot, goExe, odinExe, buildDir, builtSDLLicense, staticRecipe)
	if err != nil {
		return err
	}
	privateLibraries := []string{backendLibraryName(), filepath.Base(caliberLibrary)}
	if runtime.GOOS == "windows" {
		// wgpu_native.dll is passed to Alicorn's packager as a private library
		// here; on macOS --wgpu-runtime adds it.
		vcRuntime, err := findWindowsVCRuntime()
		if err != nil {
			return err
		}
		if err := copyPackageFile(vcRuntime, filepath.Join(buildDir, windowsVCRuntimeName)); err != nil {
			return err
		}
		privateLibraries = append(privateLibraries, "wgpu_native.dll", windowsVCRuntimeName)
	}
	iconName := nativePackageIconName(runtime.GOOS)
	if iconName != "" {
		if err := copyPackageFile(filepath.Join(root, "assets", "branding", iconName), filepath.Join(buildDir, iconName)); err != nil {
			return fmt.Errorf("stage %s package icon: %w", runtime.GOOS, err)
		}
	}
	metadata := packageMetadata{
		Name: "Scratchpad", Version: version,
		BundleIdentifier: "com.samanshaiza004.scratchpad",
		ExecutableName:   "Scratchpad", MinimumMacOSVersion: "13.0", Icon: iconName,
		Resources:        nativePackageResources(runtime.GOOS, licenseNames),
		PrivateLibraries: privateLibraries,
	}
	metadataBytes, err := json.MarshalIndent(metadata, "", "  ")
	if err != nil {
		return err
	}
	metadataPath := filepath.Join(buildDir, "scratchpad-package.json")
	if err := os.WriteFile(metadataPath, append(metadataBytes, '\n'), 0o644); err != nil {
		return err
	}

	source, err := packageSource(root, alicornRoot, caliberRoot)
	if err != nil {
		return err
	}
	manifest := scratchpadBuildManifest{
		Schema:       1,
		Application:  releaseApp{Name: "Scratchpad", Version: version, Executable: "Scratchpad"},
		Source:       source,
		Target:       releaseTarget{OS: runtime.GOOS, Architecture: runtime.GOARCH, WindowsGUI: runtime.GOOS == "windows", MacAdHocSigned: runtime.GOOS == "darwin", Notarized: false},
		Dependencies: releaseDeps{GoModules: goModules},
		Licenses:     licenseNames,
	}
	sdlLinkage := "shared"
	sdlVersion := ""
	if staticRecipe != nil {
		sdlLinkage = "static"
		sdlVersion = staticRecipe.Artifacts.SDL.Version
	}
	var appExecutable string
	if runtime.GOOS == "linux" {
		appExecutable, manifest.Dependencies.MinimumGlibc, err = assembleLinuxPackage(linuxPackageInput{
			executable: executable, buildDir: buildDir, appDir: appDir, sdlRuntime: sdlRuntime,
			alicornRoot: alicornRoot, caliberLibrary: caliberLibrary, version: version, licenses: licenseNames,
		}, source.Alicorn)
	} else {
		appExecutable, err = assembleConsumerPackage(root, alicornRoot, odinExe, executable, buildDir, appDir, metadataPath, manifest, version, sdlRuntime, sdlLinkage, sdlVersion)
	}
	if err != nil {
		return err
	}
	if err := verifyPackagedNotices(appDir, runtime.GOOS); err != nil {
		return err
	}
	wgpuHash, err := fileSHA256(filepath.Join(buildDir, webGPULibraryName()))
	if err != nil {
		return err
	}
	manifest.Dependencies.WgpuNative = releaseWgpu{Version: wgpuNativeVersion, Linkage: "shared", SHA256: wgpuHash}
	manifest.Dependencies.SDL3, err = readSDLPackageMetadata(filepath.Join(appDir, "alicorn-package.json"))
	if err != nil {
		return err
	}
	if staticRecipe != nil {
		manifest.Dependencies.SDL3.RecipeFingerprint = staticRecipe.Provenance.Fingerprint
	}
	if runtime.GOOS != "darwin" {
		if err := consumerPackageSmoke(root, appExecutable, staging); err != nil {
			return err
		}
	}
	manifest.Validation = releaseValidation{
		NativeDependencyAudit:  "passed",
		RelocatedArchiveLaunch: "passed",
		Notices:                "passed",
	}
	if runtime.GOOS == "darwin" {
		manifest.Validation.CodeSignatureVerification = "passed"
	}
	if err := writePackageBuildManifest(appDir, manifest); err != nil {
		return err
	}
	if runtime.GOOS == "darwin" {
		bundle := filepath.Join(appDir, "Scratchpad.app")
		if err := signAndVerifyMacBundle(bundle); err != nil {
			return err
		}
		if err := consumerPackageSmoke(root, filepath.Join(bundle, "Contents", "MacOS", "Scratchpad"), staging); err != nil {
			return err
		}
	}
	archiveName := fmt.Sprintf("Scratchpad-v%s-%s-%s.zip", version, runtime.GOOS, runtime.GOARCH)
	if staticRecipe != nil {
		archiveName = fmt.Sprintf("Scratchpad-v%s-%s-%s-static-sdl.zip", version, runtime.GOOS, runtime.GOARCH)
	}
	if runtime.GOOS == "linux" {
		archiveName = strings.TrimSuffix(archiveName, ".zip") + ".tar.gz"
	}
	archivePath := filepath.Join(staging, archiveName)
	if runtime.GOOS == "windows" {
		if err := zipDirectory(appDir, archivePath, "Scratchpad"); err != nil {
			return err
		}
		if err := verifyWindowsGuiSubsystem(filepath.Join(appDir, "Scratchpad.exe")); err != nil {
			return err
		}
		if err := windowsArchiveSmoke(root, archivePath, staging); err != nil {
			return err
		}
	} else if runtime.GOOS == "linux" {
		if err := tarDirectory(appDir, archivePath, "Scratchpad"); err != nil {
			return err
		}
		if err := linuxArchiveSmoke(root, archivePath, staging); err != nil {
			return err
		}
	} else {
		bundle := filepath.Join(appDir, "Scratchpad.app")
		if err := runCommand(root, nil, "create macOS app ZIP", "ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", bundle, archivePath); err != nil {
			return err
		}
		if err := macArchiveSmoke(root, archivePath, staging); err != nil {
			return err
		}
	}
	archiveInfo, err := os.Stat(archivePath)
	if err != nil {
		return err
	}
	archiveHash, err := fileSHA256(archivePath)
	if err != nil {
		return err
	}
	artifacts := []releaseArtifact{{Name: archiveName, SHA256: archiveHash, Size: archiveInfo.Size()}}
	manifest.Validation.RelocatedArchiveLaunch = "passed"
	release := makeReleaseManifest(manifest, artifacts)
	if runtime.GOOS == "darwin" {
		release.SignedImages, err = signedMacPackageImages(filepath.Join(appDir, "Scratchpad.app"))
		if err != nil {
			return err
		}
		for _, name := range []string{"native-link-trace.txt", "native-link.map", "native-link-input.json"} {
			if err := copyPackageFile(filepath.Join(buildDir, name), filepath.Join(staging, name)); err != nil {
				return err
			}
		}
	}
	manifestBytes, err := json.MarshalIndent(release, "", "  ")
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(staging, "release-manifest.json"), append(manifestBytes, '\n'), 0o644); err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(staging, "SHA256SUMS.txt"), []byte(fmt.Sprintf("%s  %s\n", archiveHash, archiveName)), 0o644); err != nil {
		return err
	}
	if err := os.RemoveAll(buildDir); err != nil {
		return fmt.Errorf("remove temporary package build files: %w", err)
	}
	if err := os.WriteFile(filepath.Join(staging, ".scratchpad-package-output"), []byte(packageOutputMarker), 0o600); err != nil {
		return err
	}
	return publishPackageDirectory(output, staging)
}

func validPackageVersion(version string) bool {
	parts := strings.Split(version, ".")
	if len(parts) != 3 {
		return false
	}
	for _, part := range parts {
		if part == "" || (len(part) > 1 && part[0] == '0') {
			return false
		}
		for _, r := range part {
			if r < '0' || r > '9' {
				return false
			}
		}
	}
	return true
}

func safePackageOutput(root, output string) (string, error) {
	root, err := filepath.Abs(root)
	if err != nil {
		return "", err
	}
	outRoot, err := filepath.Abs(filepath.Join(root, "out"))
	if err != nil {
		return "", err
	}
	output, err = filepath.Abs(output)
	if err != nil {
		return "", err
	}
	rel, err := filepath.Rel(outRoot, output)
	if err != nil || rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return "", fmt.Errorf("package output must be a child of %s", outRoot)
	}
	if evalRoot, evalErr := filepath.EvalSymlinks(outRoot); evalErr == nil {
		parent := filepath.Dir(output)
		if evalParent, parentErr := filepath.EvalSymlinks(parent); parentErr == nil {
			evalRel, relErr := filepath.Rel(evalRoot, evalParent)
			if relErr != nil || evalRel == ".." || strings.HasPrefix(evalRel, ".."+string(filepath.Separator)) {
				return "", errors.New("package output resolves outside the repository out directory")
			}
		}
	}
	return output, nil
}

func validateReplaceablePackageOutput(output string) error {
	info, err := os.Stat(output)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if !info.IsDir() {
		return fmt.Errorf("package output exists and is not a directory: %s", output)
	}
	marker, err := os.ReadFile(filepath.Join(output, ".scratchpad-package-output"))
	if err != nil || string(marker) != packageOutputMarker {
		return fmt.Errorf("refusing to replace non-Scratchpad package output at %s", output)
	}
	return nil
}

func publishPackageDirectory(output, staging string) error {
	backup := ""
	if _, err := os.Stat(output); err == nil {
		backup = output + ".previous-" + fmt.Sprint(time.Now().UnixNano())
		if err := os.Rename(output, backup); err != nil {
			return err
		}
	}
	if err := os.Rename(staging, output); err != nil {
		if backup != "" {
			_ = os.Rename(backup, output)
		}
		return err
	}
	if backup != "" {
		if err := os.RemoveAll(backup); err != nil {
			return fmt.Errorf("package published, but previous generated output cleanup failed: %w", err)
		}
	}
	fmt.Println("Verified consumer package:", output)
	return nil
}

func nativePackageIconName(goos string) string {
	switch goos {
	case "windows":
		return "Scratchpad.ico"
	case "darwin":
		return "Scratchpad.icns"
	default:
		return ""
	}
}

func packageSource(root, alicornRoot, caliberRoot string) (releaseSource, error) {
	var revisions []string
	for _, dir := range []string{root, alicornRoot, caliberRoot} {
		revision, err := gitOutput(dir, "rev-parse", "HEAD")
		if err != nil {
			return releaseSource{}, fmt.Errorf("inspect package source at %s: %w", dir, err)
		}
		revisions = append(revisions, strings.TrimSpace(revision))
	}
	return releaseSource{Scratchpad: revisions[0], Alicorn: revisions[1], Caliber: revisions[2]}, nil
}

func stageConsumerLicenses(root, alicornRoot, caliberRoot, goExe, odinExe, buildDir, builtSDLLicense string, staticRecipe *windowsStaticLinkRecipe) ([]goModuleLicense, []string, error) {
	accessKitApache := filepath.Join(alicornRoot, ".deps", "accesskit", "accesskit-c-0.23.1", "LICENSE-APACHE")
	accessKitMIT := filepath.Join(alicornRoot, ".deps", "accesskit", "accesskit-c-0.23.1", "LICENSE-MIT")
	sdlLicense := filepath.Join(root, "packaging", "SDL-LICENSE.txt")
	odinLicense, err := odinToolchainLicensePath(odinExe)
	if err != nil {
		return nil, nil, fmt.Errorf("locate Odin toolchain license: %w", err)
	}
	if staticRecipe != nil {
		accessKitApache = staticRecipe.Artifacts.AccessKit.Licenses[0]
		accessKitMIT = staticRecipe.Artifacts.AccessKit.Licenses[1]
		sdlLicense = staticRecipe.Artifacts.SDL.License
	}
	licenseSources := []licenseSource{
		{name: "Scratchpad-LICENSE.txt", path: filepath.Join(root, "LICENSE")},
		{name: "Alicorn-LICENSE.txt", path: filepath.Join(alicornRoot, "LICENSE")},
		{name: "Atkinson-Hyperlegible-Next-OFL.txt", path: filepath.Join(alicornRoot, "assets", "fonts", "OFL-Atkinson-Hyperlegible-Next.txt")},
		{name: "Atkinson-Hyperlegible-Mono-OFL.txt", path: filepath.Join(alicornRoot, "assets", "fonts", "OFL-Atkinson-Hyperlegible-Mono.txt")},
		{name: "Runa-LICENSE.txt", path: filepath.Join(alicornRoot, "third_party", "Runa", "LICENSE")},
		{name: "Caliber-LICENSE-APACHE.txt", path: filepath.Join(caliberRoot, "LICENSE-APACHE")},
		{name: "Caliber-LICENSE-MIT.txt", path: filepath.Join(caliberRoot, "LICENSE-MIT")},
		{name: "AccessKit-LICENSE-APACHE.txt", path: accessKitApache},
		{name: "AccessKit-LICENSE-MIT.txt", path: accessKitMIT},
		{name: "Odin-LICENSE.txt", path: odinLicense},
		{name: "AliKit-LICENSE.txt", path: filepath.Join(root, "third_party", "alicorn-kit", "LICENSE")},
		{name: "Scratchpad-THIRD-PARTY-NOTICES.md", path: filepath.Join(root, "THIRD_PARTY_NOTICES.md")},
		{name: "Twemoji-LICENSE-GRAPHICS.txt", path: filepath.Join(alicornRoot, "assets", "fonts", "emoji", "LICENSE-GRAPHICS")},
		{name: "Twemoji-COLR-LICENSE.txt", path: filepath.Join(alicornRoot, "assets", "fonts", "emoji", "LICENSE-BUILD")},
	}
	if runtime.GOOS == "linux" {
		// Alicorn's Windows and macOS packagers add these themselves.
		accessKit := filepath.Join(alicornRoot, ".deps", "accesskit", "accesskit-c-"+accessKitVersion)
		wgpuApache, wgpuMIT := wgpuNativeLicenses(alicornRoot)
		licenseSources = append(licenseSources,
			licenseSource{name: "wgpu-native-LICENSE-APACHE.txt", path: wgpuApache},
			licenseSource{name: "wgpu-native-LICENSE-MIT.txt", path: wgpuMIT},
			licenseSource{name: "AccessKit-LICENSE.chromium.txt", path: filepath.Join(accessKit, "LICENSE.chromium")},
			licenseSource{name: "AccessKit-AUTHORS.txt", path: filepath.Join(accessKit, "AUTHORS")},
			licenseSource{name: "odin-accesskit-LICENSE.txt", path: filepath.Join(alicornRoot, ".deps", "odin-accesskit", "LICENSE")},
			licenseSource{name: "Reicon-LICENSE.txt", path: filepath.Join(alicornRoot, "assets", "icons", "reicon", "LICENSE")},
		)
	}
	if runtime.GOOS == "windows" {
		licenseSources = append(licenseSources, licenseSource{
			name: "Windows-Caption-LICENSE.txt",
			path: filepath.Join(alicornRoot, "third_party", "windows_caption", "LICENSE"),
		})
		cc, err := commandOutput(root, goExe, "env", "CC")
		if err != nil {
			return nil, nil, err
		}
		compiler, err := exec.LookPath(strings.TrimSpace(string(cc)))
		if err != nil {
			return nil, nil, err
		}
		sources, err := mingwLicenseSources(compiler)
		if err != nil {
			return nil, nil, err
		}
		licenseSources = append(licenseSources, sources...)
	}
	if runtime.GOOS != "windows" {
		licenseSources = append(licenseSources, licenseSource{name: "SDL-LICENSE.txt", path: builtSDLLicense})
	} else {
		licenseSources = append(licenseSources, licenseSource{name: "SDL-LICENSE.txt", path: sdlLicense})
	}
	goroot, err := commandOutput(root, goExe, "env", "GOROOT")
	if err != nil {
		return nil, nil, fmt.Errorf("locate Go toolchain license: %w", err)
	}
	goLicense, err := goToolchainLicensePath(strings.TrimSpace(string(goroot)))
	if err != nil {
		return nil, nil, fmt.Errorf("locate Go toolchain license: %w", err)
	}
	licenseSources = append(licenseSources, licenseSource{name: "Go-LICENSE.txt", path: goLicense})
	rustRoot, err := commandOutput(root, "rustc", "--print", "sysroot")
	if err != nil {
		return nil, nil, fmt.Errorf("locate Rust's notices: %w", err)
	}
	// This one file covers the standard library and what it is built from.
	licenseSources = append(licenseSources, licenseSource{
		name: "Rust-standard-library-COPYRIGHT.html",
		path: filepath.Join(strings.TrimSpace(string(rustRoot)), "share", "doc", "rust", "COPYRIGHT-library.html"),
	})
	crateNotices := filepath.Join(buildDir, rustCrateNoticesName)
	if err := stageRustCrateNotices(root, caliberRoot, runtime.GOOS, runtime.GOARCH, crateNotices); err != nil {
		return nil, nil, err
	}
	licenseSources = append(licenseSources, licenseSource{name: rustCrateNoticesName, path: crateNotices})

	modules, err := goRuntimeModules(root, goExe)
	if err != nil {
		return nil, nil, err
	}
	moduleLicenses := make([]goModuleLicense, 0, len(modules))
	for _, module := range modules {
		files, err := moduleLicenseFiles(module.dir)
		if err != nil {
			return nil, nil, fmt.Errorf("find license for Go module %s@%s: %w", module.path, module.version, err)
		}
		entry := goModuleLicense{Path: module.path, Version: module.version}
		for _, source := range files {
			name := "Go-" + safeFilePart(module.path) + "-" + safeFilePart(module.version) + "-" + source
			licenseSources = append(licenseSources, licenseSource{name: name, path: filepath.Join(module.dir, source)})
			entry.Licenses = append(entry.Licenses, "licenses/"+name)
		}
		moduleLicenses = append(moduleLicenses, entry)
	}

	licenseDir := filepath.Join(buildDir, "licenses")
	if err := os.MkdirAll(licenseDir, 0o755); err != nil {
		return nil, nil, err
	}
	resources := make([]string, 0, len(licenseSources))
	seen := make(map[string]bool, len(licenseSources))
	for _, source := range licenseSources {
		if seen[source.name] {
			return nil, nil, fmt.Errorf("duplicate packaged license name %q", source.name)
		}
		seen[source.name] = true
		data, err := os.ReadFile(source.path)
		if err != nil {
			return nil, nil, fmt.Errorf("read required license %s: %w", source.path, err)
		}
		if len(data) == 0 {
			return nil, nil, fmt.Errorf("required license is empty: %s", source.path)
		}
		if err := os.WriteFile(filepath.Join(licenseDir, source.name), data, 0o644); err != nil {
			return nil, nil, err
		}
		resources = append(resources, "licenses/"+source.name)
	}
	sort.Strings(resources)
	sort.Slice(moduleLicenses, func(i, j int) bool { return moduleLicenses[i].Path < moduleLicenses[j].Path })
	return moduleLicenses, resources, nil
}

func goToolchainLicensePath(goroot string) (string, error) {
	for _, path := range []string{
		filepath.Join(goroot, "LICENSE"),
		filepath.Join(filepath.Dir(goroot), "LICENSE"),
	} {
		info, err := os.Stat(path)
		if err == nil && info.Mode().IsRegular() && info.Size() > 0 {
			return path, nil
		}
		if err != nil && !os.IsNotExist(err) {
			return "", err
		}
	}
	return "", fmt.Errorf("LICENSE not found in %s or its parent", goroot)
}

func odinToolchainLicensePath(odinExe string) (string, error) {
	resolvedExe, err := filepath.EvalSymlinks(odinExe)
	if err != nil {
		return "", fmt.Errorf("resolve Odin executable %s: %w", odinExe, err)
	}

	resolvedDir := filepath.Dir(resolvedExe)
	candidates := []string{filepath.Join(resolvedDir, "LICENSE")}
	if filepath.Base(resolvedDir) == "bin" {
		candidates = append(candidates, filepath.Join(filepath.Dir(resolvedDir), "LICENSE"))
	}
	if originalDir := filepath.Dir(odinExe); originalDir != resolvedDir {
		candidates = append(candidates, filepath.Join(originalDir, "LICENSE"))
	}

	for _, path := range candidates {
		info, err := os.Stat(path)
		if err == nil && info.Mode().IsRegular() && info.Size() > 0 {
			return path, nil
		}
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return "", fmt.Errorf("inspect Odin license %s: %w", path, err)
		}
	}
	return "", fmt.Errorf("LICENSE not found for Odin executable %s (checked %s)", odinExe, strings.Join(candidates, ", "))
}

func goRuntimeModules(root, goExe string) ([]moduleRecord, error) {
	format := `{{if .Module}}{{.Module.Path}}|{{.Module.Version}}|{{.Module.Dir}}{{end}}`
	// Ask about the library that ships, with the tags it is built with.
	output, err := commandOutput(filepath.Join(root, "bridge", "caliber"), goExe, "list", "-deps", "-f", format, "-tags", backendBuildTags(true), "./cshared")
	if err != nil {
		return nil, fmt.Errorf("enumerate Go runtime dependencies for license notices: %w", err)
	}
	byModule := make(map[string]moduleRecord)
	for _, line := range strings.Split(string(output), "\n") {
		parts := strings.SplitN(strings.TrimSpace(line), "|", 3)
		if len(parts) != 3 || parts[0] == "" || parts[1] == "" || parts[0] == "scratchpad" {
			continue
		}
		key := parts[0] + "@" + parts[1]
		byModule[key] = moduleRecord{path: parts[0], version: parts[1], dir: parts[2]}
	}
	modules := make([]moduleRecord, 0, len(byModule))
	for _, module := range byModule {
		modules = append(modules, module)
	}
	sort.Slice(modules, func(i, j int) bool {
		if modules[i].path == modules[j].path {
			return modules[i].version < modules[j].version
		}
		return modules[i].path < modules[j].path
	})
	return modules, nil
}

// nativePackageResources omits licenses that Alicorn's platform packagers
// place in the app's resource directory from explicit arguments. macOS rejects
// duplicate basenames when it copies generic resources into that directory.
func nativePackageResources(goos string, resources []string) []string {
	if goos != "darwin" {
		return resources
	}
	packagerOwned := map[string]bool{
		"licenses/SDL-LICENSE.txt":              true,
		"licenses/AccessKit-LICENSE-APACHE.txt": true,
		"licenses/AccessKit-LICENSE-MIT.txt":    true,
	}
	filtered := make([]string, 0, len(resources))
	for _, resource := range resources {
		if !packagerOwned[resource] {
			filtered = append(filtered, resource)
		}
	}
	return filtered
}

func moduleLicenseFiles(moduleDir string) ([]string, error) {
	entries, err := os.ReadDir(moduleDir)
	if err != nil {
		return nil, err
	}
	var files []string
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		name := entry.Name()
		upper := strings.ToUpper(name)
		if strings.HasPrefix(upper, "LICENSE") || strings.HasPrefix(upper, "COPYING") || strings.HasPrefix(upper, "NOTICE") {
			files = append(files, name)
		}
	}
	sort.Strings(files)
	if len(files) == 0 {
		return nil, errors.New("no top-level LICENSE, COPYING, or NOTICE file")
	}
	return files, nil
}

func buildPinnedSDL(root, buildDir string) (runtimeLibrary, license string, err error) {
	sdlRoot := filepath.Join(buildDir, "sdl-"+pinnedSDLVersion)
	archive := filepath.Join(sdlRoot, "SDL3-"+pinnedSDLVersion+".tar.gz")
	source := filepath.Join(sdlRoot, "source")
	cmakeBuild := filepath.Join(sdlRoot, "build")
	prefix := filepath.Join(sdlRoot, "prefix")
	if err := os.MkdirAll(sdlRoot, 0o755); err != nil {
		return "", "", err
	}
	if _, err := os.Stat(archive); errors.Is(err, os.ErrNotExist) {
		if err := runCommand(root, nil, "download pinned SDL source", "curl", "-fL", "--retry", "3", "--connect-timeout", "20", "--max-time", "180", pinnedSDLSource, "-o", archive); err != nil {
			return "", "", err
		}
	} else if err != nil {
		return "", "", err
	}
	actualHash, err := fileSHA256(archive)
	if err != nil {
		return "", "", err
	}
	if actualHash != pinnedSDLSourceSHA256 {
		return "", "", fmt.Errorf("pinned SDL source checksum mismatch: got %s", actualHash)
	}
	if _, err := os.Stat(filepath.Join(source, "CMakeLists.txt")); errors.Is(err, os.ErrNotExist) {
		if err := os.MkdirAll(source, 0o755); err != nil {
			return "", "", err
		}
		if err := runCommand(root, nil, "extract pinned SDL source", "tar", "-xzf", archive, "--strip-components=1", "-C", source); err != nil {
			return "", "", err
		}
	} else if err != nil {
		return "", "", err
	}
	version, err := readSDLSourceVersion(filepath.Join(source, "include", "SDL3", "SDL_version.h"))
	if err != nil {
		return "", "", err
	}
	if version != pinnedSDLVersion {
		return "", "", fmt.Errorf("pinned SDL source declares version %s, expected %s", version, pinnedSDLVersion)
	}
	configure := []string{
		"-S", source, "-B", cmakeBuild,
		"-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_INSTALL_PREFIX=" + prefix,
		"-DSDL_SHARED=ON", "-DSDL_STATIC=OFF", "-DSDL_TEST_LIBRARY=OFF",
		"-DSDL_TESTS=OFF", "-DSDL_INSTALL_TESTS=OFF", "-DSDL_DISABLE_INSTALL_DOCS=ON",
		"-DSDL_FRAMEWORK=OFF", "-DSDL_RPATH=OFF",
	}
	if runtime.GOOS == "darwin" {
		configure = append(configure, "-DCMAKE_OSX_ARCHITECTURES=arm64", "-DCMAKE_OSX_DEPLOYMENT_TARGET=13.0")
	} else {
		configure = append(configure, "-DCMAKE_INSTALL_LIBDIR=lib")
	}
	buildEnv := nativeCompilerEnv(runtime.GOOS, os.Environ())
	if err := runCommand(root, buildEnv, "configure pinned shared SDL", "cmake", configure...); err != nil {
		return "", "", err
	}
	if err := runCommand(root, buildEnv, "build pinned shared SDL", "cmake", "--build", cmakeBuild, "--parallel", "--config", "Release", "--target", "SDL3-shared"); err != nil {
		return "", "", err
	}
	if err := runCommand(root, nil, "install pinned shared SDL", "cmake", "--install", cmakeBuild, "--config", "Release"); err != nil {
		return "", "", err
	}
	runtimeLibrary = filepath.Join(prefix, "lib", "libSDL3.dylib")
	if runtime.GOOS == "linux" {
		runtimeLibrary = filepath.Join(prefix, "lib", "libSDL3.so.0")
		config, err := os.ReadFile(filepath.Join(cmakeBuild, "include-config-release", "build_config", "SDL_build_config.h"))
		if err != nil {
			return "", "", err
		}
		if err := checkLinuxSDLConfig(string(config)); err != nil {
			return "", "", err
		}
	}
	if _, err := os.Stat(runtimeLibrary); err != nil {
		return "", "", fmt.Errorf("pinned SDL runtime was not installed at %s: %w", runtimeLibrary, err)
	}
	license = filepath.Join(source, "LICENSE.txt")
	if _, err := os.Stat(license); err != nil {
		return "", "", fmt.Errorf("pinned SDL source has no license file: %w", err)
	}
	return runtimeLibrary, license, nil
}

// checkLinuxSDLConfig rejects an SDL without one of the desktop's display
// systems. SDL leaves a driver out, without an error, when its headers are
// missing from the machine that builds it.
func checkLinuxSDLConfig(config string) error {
	for _, feature := range []string{"SDL_VIDEO_DRIVER_X11", "SDL_VIDEO_DRIVER_WAYLAND", "HAVE_DBUS_DBUS_H"} {
		if !regexp.MustCompile(`(?m)^#define ` + feature + ` 1\s*$`).MatchString(config) {
			return fmt.Errorf("SDL was built without %s; install its Linux development packages", feature)
		}
	}
	return nil
}

func readSDLSourceVersion(path string) (string, error) {
	header, err := os.ReadFile(path)
	if err != nil {
		return "", fmt.Errorf("read SDL version header: %w", err)
	}
	pattern := regexp.MustCompile(`(?m)^#define SDL_(MAJOR|MINOR|MICRO)_VERSION\s+([0-9]+)\s*$`)
	parts := map[string]string{}
	for _, match := range pattern.FindAllSubmatch(header, -1) {
		parts[string(match[1])] = string(match[2])
	}
	if parts["MAJOR"] == "" || parts["MINOR"] == "" || parts["MICRO"] == "" {
		return "", errors.New("SDL version header is missing a major, minor, or micro version")
	}
	return parts["MAJOR"] + "." + parts["MINOR"] + "." + parts["MICRO"], nil
}

func safeFilePart(value string) string {
	replacer := strings.NewReplacer("/", "-", "\\", "-", ".", "-", "@", "-", " ", "-")
	value = replacer.Replace(value)
	var builder strings.Builder
	for _, r := range value {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			builder.WriteRune(r)
		}
	}
	return strings.Trim(builder.String(), "-_")
}

func assembleConsumerPackage(root, alicornRoot, odinExe, executable, buildDir, appDir, metadataPath string, manifest scratchpadBuildManifest, version, sdlRuntime, sdlLinkage, sdlVersion string) (string, error) {
	sdlLicense := filepath.Join(buildDir, "licenses", "SDL-LICENSE.txt")
	accessKitApache := filepath.Join(buildDir, "licenses", "AccessKit-LICENSE-APACHE.txt")
	accessKitMIT := filepath.Join(buildDir, "licenses", "AccessKit-LICENSE-MIT.txt")
	wgpuApache, wgpuMIT := wgpuNativeLicenses(alicornRoot)
	if runtime.GOOS == "windows" {
		powershell := "powershell.exe"
		if found, err := exec.LookPath("pwsh.exe"); err == nil {
			powershell = found
		}
		args := []string{
			"-NoProfile", "-ExecutionPolicy", "Bypass", "-File", filepath.Join(alicornRoot, "tools", "package_app.ps1"),
			"-Executable", executable, "-Metadata", metadataPath, "-SDLLinkage", sdlLinkage,
			"-SDLLicense", sdlLicense,
			"-AccessKitLicenseApache", accessKitApache, "-AccessKitLicenseMIT", accessKitMIT,
			"-OutputDirectory", appDir,
			"-WgpuLinkage", "Shared", "-WgpuArtifact", filepath.Join(buildDir, webGPULibraryName()),
			"-WgpuLicenseApache", wgpuApache, "-WgpuLicenseMIT", wgpuMIT,
		}
		if sdlLinkage == "shared" {
			args = append(args, "-SDLRuntime", filepath.Join(buildDir, "SDL3.dll"))
		} else {
			args = append(args, "-SDLVersion", sdlVersion)
		}
		if err := runCommand(root, nil, "Alicorn Windows dependency package audit", powershell, args...); err != nil {
			return "", err
		}
		packagedExe := filepath.Join(appDir, "Scratchpad.exe")
		if err := verifyWindowsGuiSubsystem(packagedExe); err != nil {
			return "", err
		}
		return packagedExe, nil
	}

	args := []string{
		filepath.Join(alicornRoot, "tools", "package_macos.py"),
		"--executable", executable, "--metadata", metadataPath, "--linkage", "shared",
		"--sdl-version", pinnedSDLVersion, "--sdl-runtime", sdlRuntime, "--sdl-license", sdlLicense,
		"--accesskit-license-apache", accessKitApache, "--accesskit-license-mit", accessKitMIT,
		"--wgpu-runtime", filepath.Join(buildDir, webGPULibraryName()),
		"--wgpu-license-apache", wgpuApache, "--wgpu-license-mit", wgpuMIT,
		"--output", appDir,
	}
	if err := runCommand(root, nil, "Alicorn macOS dependency package audit", "python3", args...); err != nil {
		return "", err
	}
	bundle := filepath.Join(appDir, "Scratchpad.app")
	packageManifest := filepath.Join(appDir, "alicorn-package.json")
	if err := copyPackageFile(packageManifest, filepath.Join(bundle, "Contents", "Resources", "alicorn-package.json")); err != nil {
		return "", err
	}
	return filepath.Join(bundle, "Contents", "MacOS", "Scratchpad"), nil
}

func verifyWindowsGuiSubsystem(executable string) error {
	image, err := pe.Open(executable)
	if err != nil {
		return fmt.Errorf("inspect Windows package executable: %w", err)
	}
	defer image.Close()
	subsystem := uint16(0)
	switch header := image.OptionalHeader.(type) {
	case *pe.OptionalHeader32:
		subsystem = header.Subsystem
	case *pe.OptionalHeader64:
		subsystem = header.Subsystem
	default:
		return errors.New("Windows package executable has an unsupported PE optional header")
	}
	if subsystem != 2 {
		return fmt.Errorf("Windows consumer executable uses PE subsystem %d, want Windows GUI (2)", subsystem)
	}
	return nil
}

func signAndVerifyMacBundle(bundle string) error {
	images, err := macPackageImagePaths(bundle)
	if err != nil {
		return err
	}
	// Sign nested code first. Refresh its hashes and all resources before
	// sealing the app. A subsequent --deep sign would invalidate those hashes.
	for _, image := range images[1:] {
		if err := runCommand(".", nil, "sign bundled macOS library", "codesign", "--force", "--sign", "-", "--timestamp=none", image); err != nil {
			return err
		}
	}
	if err := refreshMacPackageHashes(bundle); err != nil {
		return err
	}
	if err := runCommand(".", nil, "seal macOS app signature", "codesign", "--force", "--sign", "-", "--timestamp=none", bundle); err != nil {
		return err
	}
	if err := runCommand(".", nil, "verify macOS app signature", "codesign", "--verify", "--deep", "--strict", "--verbose=2", bundle); err != nil {
		return err
	}
	return verifyMacPackageHashes(bundle)
}

func writePackageBuildManifest(appDir string, manifest scratchpadBuildManifest) error {
	path := filepath.Join(appDir, "scratchpad-build-manifest.json")
	if runtime.GOOS == "darwin" {
		path = filepath.Join(appDir, "Scratchpad.app", "Contents", "Resources", "scratchpad-build-manifest.json")
	}
	data, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		return err
	}
	if err := os.WriteFile(path, append(data, '\n'), 0o644); err != nil {
		return err
	}
	readme := "Scratchpad consumer package. See scratchpad-build-manifest.json and alicorn-package.json for build identity, dependencies, audit results, and licenses.\n"
	readmePath := filepath.Join(appDir, "README-RELEASE.txt")
	if runtime.GOOS == "darwin" {
		readmePath = filepath.Join(appDir, "Scratchpad.app", "Contents", "Resources", "README-RELEASE.txt")
	}
	return os.WriteFile(readmePath, []byte(readme), 0o644)
}

func consumerPackageSmoke(root, executable, tempParent string) (retErr error) {
	smokeRoot, err := os.MkdirTemp(tempParent, ".relocated-smoke-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(smokeRoot)
	workDir := filepath.Join(smokeRoot, "unrelated-working-directory")
	configDir := filepath.Join(smokeRoot, "config")
	if err := os.MkdirAll(workDir, 0o755); err != nil {
		return err
	}
	if err := os.MkdirAll(configDir, 0o755); err != nil {
		return err
	}
	// These would let the package find a library it does not carry.
	env := os.Environ()
	for _, key := range []string{"SCRATCHPAD_BACKEND_LIBRARY", "LD_LIBRARY_PATH", "LD_PRELOAD", "DYLD_LIBRARY_PATH", "DYLD_FALLBACK_LIBRARY_PATH", "ODIN_ROOT"} {
		env = unsetEnv(env, key)
	}
	env = setEnv(env, "SCRATCHPAD_ALICORN_SMOKE", "1")
	env = setEnv(env, "SCRATCHPAD_ALICORN_WORKSPACE", workDir)
	env = setEnv(env, "SCRATCHPAD_DISABLE_RECOVERY", "1")
	env = setEnv(env, "SCRATCHPAD_DISABLE_SESSION", "1")
	if runtime.GOOS == "windows" {
		systemRoot := os.Getenv("SystemRoot")
		if systemRoot == "" {
			return errors.New("cannot isolate the package smoke's PATH: SystemRoot is unset")
		}
		env = setEnv(env, "PATH", filepath.Join(systemRoot, "System32")+string(os.PathListSeparator)+systemRoot)
		env = setEnv(env, "APPDATA", configDir)
		env = setEnv(env, "LOCALAPPDATA", configDir)
		env = setEnv(env, "USERPROFILE", smokeRoot)
	} else {
		env = setEnv(env, "HOME", smokeRoot)
		env = setEnv(env, "XDG_CONFIG_HOME", configDir)
	}
	env = setEnv(env, "SCRATCHPAD_CONFIG_DIR", configDir)
	logRoot := filepath.Join(configDir, "Scratchpad", "logs")
	env = setEnv(env, "SCRATCHPAD_DIAGNOSTICS_DIR", logRoot)
	if err := verifyIsolatedProfile(env, smokeRoot); err != nil {
		return err
	}
	unchanged, err := guardRealProfile()
	if err != nil {
		return err
	}
	defer func() { retErr = errors.Join(retErr, unchanged()) }()
	if err := runCommandWithTimeout(workDir, env, 30*time.Second, executable); err != nil {
		if name, log := latestSessionLog(logRoot); log != "" {
			return fmt.Errorf("consumer launch from unrelated directory: %w\nsession log (%s):\n%s", err, name, log)
		}
		return fmt.Errorf("consumer launch from unrelated directory: %w", err)
	}
	name, log := latestSessionLog(logRoot)
	if err := checkConsumerLog(log); err != nil {
		return fmt.Errorf("%w\nsession log (%s):\n%s", err, name, log)
	}
	return nil
}

func latestSessionLog(directory string) (string, string) {
	logs, err := filepath.Glob(filepath.Join(directory, "session-*.log"))
	if err != nil || len(logs) == 0 {
		return "", ""
	}
	latest := logs[len(logs)-1] // Glob returns names in timestamp order.
	data, err := os.ReadFile(latest)
	if err != nil {
		return "", ""
	}
	return latest, strings.TrimSpace(string(data))
}

// checkConsumerLog looks for what the exit code does not tell: that WebGPU had
// an adapter, and that the accessibility bridge started.
func checkConsumerLog(log string) error {
	if !strings.Contains(log, "[alicorn-webgpu] adapter backend=") {
		return errors.New("the packaged application did not report a WebGPU adapter")
	}
	if strings.Contains(log, "native semantics are unavailable") {
		return errors.New("the packaged application started without its accessibility bridge")
	}
	return nil
}

func zipDirectory(sourceDir, destination, topLevel string) error {
	file, err := os.Create(destination)
	if err != nil {
		return err
	}
	writer := zip.NewWriter(file)
	walkErr := filepath.WalkDir(sourceDir, func(path string, entry os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(sourceDir, path)
		if err != nil {
			return err
		}
		name := topLevel
		if rel != "." {
			name = filepath.ToSlash(filepath.Join(topLevel, rel))
		}
		if info.IsDir() {
			name += "/"
		}
		header, err := zip.FileInfoHeader(info)
		if err != nil {
			return err
		}
		header.Name = name
		if !info.IsDir() {
			header.Method = zip.Deflate
		}
		output, err := writer.CreateHeader(header)
		if err != nil {
			return err
		}
		if info.IsDir() {
			return nil
		}
		input, err := os.Open(path)
		if err != nil {
			return err
		}
		_, copyErr := io.Copy(output, input)
		closeErr := input.Close()
		if copyErr != nil {
			return copyErr
		}
		return closeErr
	})
	writerErr := writer.Close()
	fileErr := file.Close()
	if walkErr != nil {
		return walkErr
	}
	if writerErr != nil {
		return writerErr
	}
	return fileErr
}

func unzipArchive(source, destination string) error {
	reader, err := zip.OpenReader(source)
	if err != nil {
		return err
	}
	defer reader.Close()
	root, err := filepath.Abs(destination)
	if err != nil {
		return err
	}
	for _, item := range reader.File {
		clean := filepath.Clean(filepath.FromSlash(item.Name))
		if filepath.IsAbs(clean) || clean == ".." || strings.HasPrefix(clean, ".."+string(filepath.Separator)) {
			return fmt.Errorf("unsafe path in package archive: %s", item.Name)
		}
		path := filepath.Join(root, clean)
		if item.FileInfo().IsDir() {
			if err := os.MkdirAll(path, 0o755); err != nil {
				return err
			}
			continue
		}
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			return err
		}
		input, err := item.Open()
		if err != nil {
			return err
		}
		mode := item.Mode().Perm()
		if mode == 0 {
			mode = 0o644
		}
		output, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, mode)
		if err != nil {
			input.Close()
			return err
		}
		_, copyErr := io.Copy(output, input)
		closeOutErr := output.Close()
		closeInErr := input.Close()
		if copyErr != nil {
			return copyErr
		}
		if closeOutErr != nil {
			return closeOutErr
		}
		if closeInErr != nil {
			return closeInErr
		}
	}
	return nil
}

func windowsArchiveSmoke(root, archive string, tempParent string) error {
	extractDir, err := os.MkdirTemp(tempParent, ".zip-smoke-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(extractDir)
	if err := unzipArchive(archive, extractDir); err != nil {
		return err
	}
	executable := filepath.Join(extractDir, "Scratchpad", "Scratchpad.exe")
	if err := verifyWindowsGuiSubsystem(executable); err != nil {
		return err
	}
	return consumerPackageSmoke(root, executable, tempParent)
}

func macArchiveSmoke(root, archive string, tempParent string) error {
	extractDir, err := os.MkdirTemp(tempParent, ".zip-smoke-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(extractDir)
	if err := runCommand(root, nil, "extract macOS app ZIP for relocation smoke", "ditto", "-x", "-k", archive, extractDir); err != nil {
		return err
	}
	bundle := filepath.Join(extractDir, "Scratchpad.app")
	if err := runCommand(root, nil, "verify extracted macOS app signature", "codesign", "--verify", "--deep", "--strict", "--verbose=2", bundle); err != nil {
		return err
	}
	if err := verifyMacPackageHashes(bundle); err != nil {
		return err
	}
	return consumerPackageSmoke(root, filepath.Join(bundle, "Contents", "MacOS", "Scratchpad"), tempParent)
}

func fileSHA256(path string) (string, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer file.Close()
	hash := sha256.New()
	if _, err := io.Copy(hash, file); err != nil {
		return "", err
	}
	return hex.EncodeToString(hash.Sum(nil)), nil
}

func copyPackageFile(source, destination string) error {
	data, err := os.ReadFile(source)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(destination), 0o755); err != nil {
		return err
	}
	return os.WriteFile(destination, data, 0o644)
}

func makeReleaseManifest(manifest scratchpadBuildManifest, artifacts []releaseArtifact) releaseManifest {
	return releaseManifest{
		Schema: manifest.Schema, Application: manifest.Application, Source: manifest.Source,
		Target: manifest.Target, Dependencies: manifest.Dependencies, Licenses: manifest.Licenses,
		Validation: manifest.Validation, Artifacts: artifacts,
	}
}

func readSDLPackageMetadata(path string) (releaseSDL, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return releaseSDL{}, err
	}
	// Windows PowerShell starts the file with a byte order mark.
	data = bytes.TrimPrefix(data, []byte("\xef\xbb\xbf"))
	var packageManifest struct {
		Host struct {
			SDLVersion string `json:"sdlVersion"`
			SDLLinkage string `json:"sdlLinkage"`
		} `json:"host"`
	}
	if err := json.Unmarshal(data, &packageManifest); err != nil {
		return releaseSDL{}, fmt.Errorf("decode Alicorn native package manifest: %w", err)
	}
	if packageManifest.Host.SDLVersion == "" || packageManifest.Host.SDLLinkage == "" {
		return releaseSDL{}, errors.New("Alicorn package manifest is missing its SDL version or linkage")
	}
	return releaseSDL{Version: packageManifest.Host.SDLVersion, Linkage: packageManifest.Host.SDLLinkage}, nil
}

func wgpuNativeLicenses(alicornRoot string) (apache, mit string) {
	directory := filepath.Join(alicornRoot, "dependencies", "licenses", "wgpu-native-v"+wgpuNativeVersion)
	return filepath.Join(directory, "LICENSE-APACHE.txt"), filepath.Join(directory, "LICENSE-MIT.txt")
}

// requiredPackageNotices are the notices every package carries, whichever tool
// put them there.
func requiredPackageNotices(goos string) []string {
	names := []string{
		"Scratchpad-LICENSE.txt", "Scratchpad-THIRD-PARTY-NOTICES.md",
		"Alicorn-LICENSE.txt", "AliKit-LICENSE.txt", "Reicon-LICENSE.txt", "Runa-LICENSE.txt",
		"Atkinson-Hyperlegible-Next-OFL.txt", "Atkinson-Hyperlegible-Mono-OFL.txt",
		"Twemoji-LICENSE-GRAPHICS.txt", "Twemoji-COLR-LICENSE.txt",
		"SDL-LICENSE.txt", "wgpu-native-LICENSE-APACHE.txt", "wgpu-native-LICENSE-MIT.txt",
		"AccessKit-LICENSE-APACHE.txt", "AccessKit-LICENSE-MIT.txt", "AccessKit-LICENSE.chromium.txt",
		"AccessKit-AUTHORS.txt", "odin-accesskit-LICENSE.txt",
		"Caliber-LICENSE-APACHE.txt", "Caliber-LICENSE-MIT.txt",
		"Go-LICENSE.txt", "Odin-LICENSE.txt", "Rust-standard-library-COPYRIGHT.html", rustCrateNoticesName,
	}
	if goos == "windows" {
		names = append(names, "Windows-Caption-LICENSE.txt", "MinGW-w64-runtime-COPYING.txt", "winpthreads-COPYING.txt", "GCC-RUNTIME-EXCEPTION.txt")
	}
	return names
}

func verifyPackagedNotices(appDir, goos string) error {
	present := map[string]bool{}
	err := filepath.WalkDir(appDir, func(path string, entry os.DirEntry, err error) error {
		if err != nil || entry.IsDir() {
			return err
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		present[entry.Name()] = present[entry.Name()] || info.Size() > 0
		return nil
	})
	if err != nil {
		return err
	}
	var missing []string
	for _, name := range requiredPackageNotices(goos) {
		if !present[name] {
			missing = append(missing, name)
		}
	}
	if len(missing) > 0 {
		return fmt.Errorf("the package is missing notices: %s", strings.Join(missing, ", "))
	}
	return nil
}
