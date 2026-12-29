package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
)

// alicornConfig is what Alicorn's build contract says a build needs. See
// docs/build-contract.md in the Alicorn checkout.
type alicornConfig struct {
	SchemaVersion int `json:"schemaVersion"`
	Odin          struct {
		// CheckArguments are the collections and defines, without linker flags.
		CheckArguments []string `json:"checkArguments"`
		LinkerFlags    string   `json:"linkerFlags"`
	} `json:"odin"`
	RuntimeFiles []alicornFile `json:"runtimeFiles"`
	Licenses     []alicornFile `json:"licenses"`
}

type alicornFile struct {
	Component string `json:"component"`
	Name      string `json:"name"`
	Source    string `json:"source"`
}

// env carries the PKG_CONFIG_PATH of the SDL3 that the frontend links.
func loadAlicornConfig(alicornRoot, odinExe string, env []string) (alicornConfig, error) {
	var config alicornConfig
	command := exec.Command(filepath.Join(alicornRoot, "tools", "build.sh"), "--print-config", "--webgpu", "--odin", odinExe)
	if runtime.GOOS == "windows" {
		powershell, err := findPowerShell()
		if err != nil {
			return config, err
		}
		command = exec.Command(powershell, "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
			"-File", filepath.Join(alicornRoot, "tools", "build.ps1"), "-PrintConfig", "-WebGPU", "-Odin", odinExe)
	}
	command.Env = env
	command.Stderr = os.Stderr
	output, err := command.Output()
	if err != nil {
		return config, fmt.Errorf("read Alicorn's build requirements: %w", err)
	}
	if err := json.Unmarshal(output, &config); err != nil {
		return config, fmt.Errorf("parse Alicorn's build requirements: %w", err)
	}
	if config.SchemaVersion != 1 {
		return config, fmt.Errorf("Alicorn's build contract has version %d; expected 1", config.SchemaVersion)
	}
	return config, nil
}

// runtimeFile returns where a component's library is installed.
func (config alicornConfig) runtimeFile(component string) string {
	for _, file := range config.RuntimeFiles {
		if file.Component == component {
			return file.Source
		}
	}
	return ""
}

// stageRuntimeFiles copies the libraries the frontend loads beside it. macOS and
// Linux find SDL where it is installed, and a package brings its own.
func (config alicornConfig) stageRuntimeFiles(out string, withSDL bool) error {
	for _, file := range config.RuntimeFiles {
		if file.Component == "SDL3" && !withSDL {
			continue
		}
		if file.Source == "" {
			return errors.New("Alicorn needs " + file.Name + ", which was not found")
		}
		if err := copyFile(file.Source, filepath.Join(out, file.Name)); err != nil {
			return fmt.Errorf("stage %s: %w", file.Component, err)
		}
	}
	return nil
}
