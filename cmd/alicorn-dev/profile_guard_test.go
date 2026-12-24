package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestVerifyIsolatedProfile(t *testing.T) {
	root := t.TempDir()
	if err := verifyIsolatedProfile(isolatedProfileEnv(nil, filepath.Join(root, "profile")), root); err != nil {
		t.Fatal(err)
	}
	real, err := os.UserConfigDir()
	if err != nil {
		t.Skip(err)
	}
	for _, env := range [][]string{nil, {"SCRATCHPAD_CONFIG_DIR=" + real}, {"SCRATCHPAD_CONFIG_DIR=relative"}} {
		if verifyIsolatedProfile(env, root) == nil {
			t.Errorf("verifyIsolatedProfile(%v) should refuse", env)
		}
	}
}

func TestGuardReportsAChangedProfile(t *testing.T) {
	directory := t.TempDir()
	unchanged, err := guardDirectories([]string{directory})
	if err != nil {
		t.Fatal(err)
	}
	if err := unchanged(); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(directory, "session.json"), []byte("{}"), 0o600); err != nil {
		t.Fatal(err)
	}
	if unchanged() == nil {
		t.Fatal("a new file in the profile should be reported")
	}
}
