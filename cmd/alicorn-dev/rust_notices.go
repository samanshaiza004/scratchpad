package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
)

// The package carries three Rust libraries. Each one is compiled from many
// crates, and most of their licences ask for the notice to travel with the
// binary. The revisions are those of the prebuilt libraries Alicorn pins.
const (
	accessKitVersion       = "0.23.1"
	wgpuNativeVersion      = "29.0.1.1"
	wgpuNativeRepository   = "https://github.com/gfx-rs/wgpu-native"
	wgpuNativeRevision     = "6aed50955d934ac36049ba8d002034841633ae02"
	accessKitRepository    = "https://github.com/AccessKit/accesskit-c"
	accessKitRevision      = "8b6ed37c20ed4c59390e253407983333053662ba"
	rustCrateNoticesName   = "Rust-crates-NOTICES.txt"
	rustCrateNoticesHeader = "Rust crates compiled into the native libraries of this package.\n"
)

type rustLibrary struct {
	title    string
	manifest string
	crate    string
}

type rustCrate struct {
	ID         string   `json:"id"`
	Name       string   `json:"name"`
	Version    string   `json:"version"`
	License    string   `json:"license"`
	Repository string   `json:"repository"`
	Authors    []string `json:"authors"`
	Manifest   string   `json:"manifest_path"`
}

type rustMetadata struct {
	Packages []rustCrate `json:"packages"`
	Resolve  struct {
		Nodes []struct {
			ID   string `json:"id"`
			Deps []struct {
				Package string `json:"pkg"`
				Kinds   []struct {
					Kind *string `json:"kind"`
				} `json:"dep_kinds"`
			} `json:"deps"`
		} `json:"nodes"`
	} `json:"resolve"`
}

// linkedRustCrates follows ordinary dependencies from one crate. Build scripts
// and tests do not end up in the library.
func linkedRustCrates(metadata rustMetadata, root string) ([]rustCrate, error) {
	byID := map[string]rustCrate{}
	rootID := ""
	for _, crate := range metadata.Packages {
		byID[crate.ID] = crate
		if crate.Name == root {
			rootID = crate.ID
		}
	}
	if rootID == "" {
		return nil, fmt.Errorf("Cargo metadata has no crate named %s", root)
	}
	dependencies := map[string][]string{}
	for _, node := range metadata.Resolve.Nodes {
		for _, dependency := range node.Deps {
			for _, kind := range dependency.Kinds {
				if kind.Kind == nil {
					dependencies[node.ID] = append(dependencies[node.ID], dependency.Package)
					break
				}
			}
		}
	}
	seen := map[string]bool{rootID: true}
	pending := []string{rootID}
	var crates []rustCrate
	for len(pending) > 0 {
		id := pending[0]
		pending = pending[1:]
		crate, ok := byID[id]
		if !ok {
			return nil, fmt.Errorf("Cargo metadata does not describe %s", id)
		}
		crates = append(crates, crate)
		for _, next := range dependencies[id] {
			if !seen[next] {
				seen[next] = true
				pending = append(pending, next)
			}
		}
	}
	sort.Slice(crates, func(i, j int) bool {
		if crates[i].Name != crates[j].Name {
			return crates[i].Name < crates[j].Name
		}
		return crates[i].Version < crates[j].Version
	})
	return crates, nil
}

func rustTarget(goos, goarch string) (string, error) {
	switch goos + "/" + goarch {
	case "windows/amd64":
		return "x86_64-pc-windows-msvc", nil
	case "darwin/arm64":
		return "aarch64-apple-darwin", nil
	case "linux/amd64":
		return "x86_64-unknown-linux-gnu", nil
	}
	return "", fmt.Errorf("no Rust target for %s/%s", goos, goarch)
}

// pinnedSource checks out one commit under out/, which is ignored by Git.
func pinnedSource(root, name, repository, revision string) (string, error) {
	directory := filepath.Join(root, "out", "notice-sources", name+"-"+revision[:12])
	if head, err := gitOutput(directory, "rev-parse", "HEAD"); err == nil && strings.TrimSpace(head) == revision {
		return directory, nil
	}
	if err := os.RemoveAll(directory); err != nil {
		return "", err
	}
	if err := os.MkdirAll(directory, 0o755); err != nil {
		return "", err
	}
	for _, args := range [][]string{
		{"init", "--quiet"},
		{"fetch", "--quiet", "--depth", "1", repository, revision},
		{"-c", "advice.detachedHead=false", "checkout", "--quiet", "--detach", revision},
	} {
		if _, err := gitOutput(directory, args...); err != nil {
			return "", fmt.Errorf("check out %s for its licences: %w", name, err)
		}
	}
	return directory, nil
}

func rustCrateNotices(libraries []rustLibrary, target, workDir string) ([]byte, error) {
	var index, texts bytes.Buffer
	index.WriteString(rustCrateNoticesHeader)
	numbers := map[[32]byte]int{}
	for _, library := range libraries {
		// Run elsewhere, so that a library's own rust-toolchain file does not
		// make rustup install another compiler.
		command := exec.Command("cargo", "metadata", "--format-version", "1", "--locked", "--filter-platform", target, "--manifest-path", library.manifest)
		command.Dir = workDir
		command.Stderr = os.Stderr
		output, err := command.Output()
		if err != nil {
			return nil, fmt.Errorf("list the crates of %s: %w", library.title, err)
		}
		var metadata rustMetadata
		if err := json.Unmarshal(output, &metadata); err != nil {
			return nil, fmt.Errorf("decode the crates of %s: %w", library.title, err)
		}
		crates, err := linkedRustCrates(metadata, library.crate)
		if err != nil {
			return nil, err
		}
		fmt.Fprintf(&index, "\n== %s ==\n\n", library.title)
		for _, crate := range crates {
			files, err := rustLicenseFiles(filepath.Dir(crate.Manifest))
			if err != nil {
				return nil, err
			}
			if crate.License == "" && len(files) == 0 {
				return nil, fmt.Errorf("crate %s %s states no licence", crate.Name, crate.Version)
			}
			var references []string
			for _, file := range files {
				data, err := os.ReadFile(file)
				if err != nil {
					return nil, err
				}
				data = bytes.TrimSpace(bytes.ReplaceAll(data, []byte("\r\n"), []byte("\n")))
				key := sha256.Sum256(data)
				number, known := numbers[key]
				if !known {
					number = len(numbers) + 1
					numbers[key] = number
					fmt.Fprintf(&texts, "\n---------------- Text %d ----------------\n\n%s\n", number, data)
				}
				references = append(references, fmt.Sprintf("%d", number))
			}
			fmt.Fprintf(&index, "%s %s (%s)", crate.Name, crate.Version, crate.License)
			if len(references) > 0 {
				fmt.Fprintf(&index, ", text %s", strings.Join(references, ", "))
			} else {
				// The crate was published without the file its licence names.
				fmt.Fprintf(&index, ", published without a licence file; by %s, %s", strings.Join(crate.Authors, ", "), crate.Repository)
			}
			index.WriteByte('\n')
		}
	}
	if len(numbers) == 0 {
		return nil, errors.New("no crate licence texts were found")
	}
	index.Write(texts.Bytes())
	return index.Bytes(), nil
}

func rustLicenseFiles(directory string) ([]string, error) {
	entries, err := os.ReadDir(directory)
	if err != nil {
		return nil, err
	}
	var files []string
	for _, entry := range entries {
		name := strings.ToUpper(entry.Name())
		if entry.Type().IsRegular() && (strings.HasPrefix(name, "LICENSE") || strings.HasPrefix(name, "LICENCE") ||
			strings.HasPrefix(name, "COPYING") || strings.HasPrefix(name, "NOTICE") || strings.HasPrefix(name, "UNLICENSE")) {
			files = append(files, filepath.Join(directory, entry.Name()))
		}
	}
	sort.Strings(files)
	return files, nil
}

func stageRustCrateNotices(root, caliberRoot, goos, goarch, destination string) error {
	target, err := rustTarget(goos, goarch)
	if err != nil {
		return err
	}
	wgpu, err := pinnedSource(root, "wgpu-native", wgpuNativeRepository, wgpuNativeRevision)
	if err != nil {
		return err
	}
	accessKit, err := pinnedSource(root, "accesskit-c", accessKitRepository, accessKitRevision)
	if err != nil {
		return err
	}
	notices, err := rustCrateNotices([]rustLibrary{
		{title: "wgpu-native " + wgpuNativeVersion, manifest: filepath.Join(wgpu, "Cargo.toml"), crate: "wgpu-native"},
		{title: "AccessKit C " + accessKitVersion, manifest: filepath.Join(accessKit, "Cargo.toml"), crate: "accesskit-c"},
		{title: "Caliber", manifest: filepath.Join(caliberRoot, "Cargo.toml"), crate: "caliber-ffi"},
	}, target, filepath.Dir(destination))
	if err != nil {
		return err
	}
	return os.WriteFile(destination, notices, 0o644)
}
