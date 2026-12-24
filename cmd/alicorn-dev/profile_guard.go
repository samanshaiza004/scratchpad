package main

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
)

// realProfileDirs are where this person's Scratchpad saves. The backend and the
// frontend capitalise the folder differently, and on Windows use different ones.
func realProfileDirs() ([]string, error) {
	config, err := os.UserConfigDir()
	if err != nil {
		return nil, fmt.Errorf("find the real Scratchpad profile: %w", err)
	}
	roots := []string{config}
	if runtime.GOOS == "windows" {
		local, err := os.UserCacheDir()
		if err != nil {
			return nil, fmt.Errorf("find the real Scratchpad profile: %w", err)
		}
		roots = append(roots, local)
	}
	var dirs []string
	for _, root := range roots {
		dirs = append(dirs, filepath.Join(root, "scratchpad"), filepath.Join(root, "Scratchpad"))
	}
	return dirs, nil
}

func pathWithin(path, directory string) bool {
	relative, err := filepath.Rel(directory, path)
	return err == nil && relative != ".." && !strings.HasPrefix(relative, ".."+string(filepath.Separator))
}

// verifyIsolatedProfile refuses to launch unless the profile the application
// will use is inside the temporary root and apart from the real one.
func verifyIsolatedProfile(env []string, root string) error {
	config := ""
	for _, entry := range env {
		if value, found := strings.CutPrefix(entry, "SCRATCHPAD_CONFIG_DIR="); found {
			config = value
		}
	}
	if !filepath.IsAbs(config) || !pathWithin(config, root) {
		return fmt.Errorf("automated run refused: SCRATCHPAD_CONFIG_DIR %q is not inside %q", config, root)
	}
	real, err := realProfileDirs()
	if err != nil {
		return err
	}
	for _, directory := range real {
		used := filepath.Join(config, filepath.Base(directory))
		if pathWithin(used, directory) || pathWithin(directory, used) {
			return fmt.Errorf("automated run refused: %q is the real profile", used)
		}
	}
	return nil
}

// profileDigest hashes every saved file. Logs are left out.
func profileDigest(dirs []string) (map[string][sha256.Size]byte, error) {
	digest := map[string][sha256.Size]byte{}
	for _, directory := range dirs {
		err := filepath.WalkDir(directory, func(path string, entry fs.DirEntry, err error) error {
			if errors.Is(err, fs.ErrNotExist) {
				return nil
			}
			if err != nil {
				return err
			}
			if entry.IsDir() && entry.Name() == "logs" {
				return filepath.SkipDir
			}
			if !entry.Type().IsRegular() {
				return nil
			}
			data, err := os.ReadFile(path)
			if err != nil {
				return err
			}
			digest[path] = sha256.Sum256(data)
			return nil
		})
		if err != nil {
			return nil, fmt.Errorf("read the real Scratchpad profile: %w", err)
		}
	}
	return digest, nil
}

// guardRealProfile returns a check that the real profile is as it was.
func guardRealProfile() (func() error, error) {
	dirs, err := realProfileDirs()
	if err != nil {
		return nil, err
	}
	return guardDirectories(dirs)
}

func guardDirectories(dirs []string) (func() error, error) {
	before, err := profileDigest(dirs)
	if err != nil {
		return nil, err
	}
	return func() error {
		after, err := profileDigest(dirs)
		if err != nil {
			return err
		}
		if maps.Equal(before, after) {
			return nil
		}
		changed := map[string]bool{}
		for path, sum := range before {
			if other, found := after[path]; !found || other != sum {
				changed[path] = true
			}
		}
		for path := range after {
			if _, found := before[path]; !found {
				changed[path] = true
			}
		}
		return fmt.Errorf("the real Scratchpad profile changed during the run (close Scratchpad if it is open): %s",
			strings.Join(slices.Sorted(maps.Keys(changed)), ", "))
	}, nil
}
