package application

import (
	"path/filepath"
	"testing"
)

func TestConfigDirEnvMovesTheStateDirectory(t *testing.T) {
	root := t.TempDir()
	t.Setenv(ConfigDirEnv, root)
	got, err := DefaultStateDir()
	if err != nil || got != filepath.Join(root, "scratchpad") {
		t.Fatalf("DefaultStateDir() = %q, %v; want it under %q", got, err, root)
	}
}
