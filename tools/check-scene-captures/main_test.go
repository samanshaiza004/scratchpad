package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestReadPPMAndDifference(t *testing.T) {
	path := filepath.Join(t.TempDir(), "two.ppm")
	if err := os.WriteFile(path, append([]byte("P6\n2 1\n255\n"), 10, 20, 30, 200, 210, 220), 0o644); err != nil {
		t.Fatal(err)
	}
	shot, err := readPPM(path)
	if err != nil {
		t.Fatal(err)
	}
	if shot.width != 2 || shot.height != 1 || distinctColours(shot) != 2 {
		t.Fatalf("read %dx%d with %d colours", shot.width, shot.height, distinctColours(shot))
	}
	changed := picture{width: 2, height: 1, rgb: []byte{11, 20, 30, 0, 0, 0}}
	if got := difference(shot, changed); got != 0.5 {
		t.Fatalf("difference = %v, want 0.5: rounding is not a change", got)
	}
}

func TestReadPPMRejectsATruncatedPicture(t *testing.T) {
	path := filepath.Join(t.TempDir(), "short.ppm")
	if err := os.WriteFile(path, []byte("P6\n4 4\n255\nabc"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := readPPM(path); err == nil {
		t.Fatal("a truncated picture should not be read")
	}
}
