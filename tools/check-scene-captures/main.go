// check-scene-captures runs the built SDL_GPU application once per scene, takes
// the GPU readback Alicorn's diagnostics write, and checks each picture.
//
// Fonts and drivers differ between machines, so no picture is compared with a
// stored one. The checks ask what must hold anywhere: something was drawn, each
// scene looks different from the plain workspace behind it, and each theme looks
// different from the others.
//
// The application needs a desktop session and a GPU.
package main

import (
	"bufio"
	"flag"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

// The scenes are the names frontends/alicorn/scene_fixture.odin accepts.
var scenes = []string{
	"start", "workspace", "markdown", "editing", "command-palette", "quick-open",
	"settings", "git-diff", "git-history", "detached", "large-text",
}

const (
	minimumWidth, minimumHeight = 640, 500
	minimumColours              = 24
	// Shares of pixels that must differ.
	sceneDifference = 0.01
	themeDifference = 0.10
	captureTimeout  = 60 * time.Second
)

type picture struct {
	width, height int
	rgb           []byte
}

func main() {
	exe := flag.String("exe", filepath.Join("out", "alicorn", "scratchpad-alicorn"+exeSuffix()), "built application")
	out := flag.String("out", filepath.Join("out", "scenes"), "where to leave the pictures")
	themes := flag.String("themes", "warm,cool-light,charcoal-ink,catppuccin-mocha", "themes to capture")
	only := flag.String("scenes", strings.Join(scenes, ","), "scenes to capture")
	flag.Parse()
	if err := run(*exe, *out, strings.Split(*themes, ","), strings.Split(*only, ",")); err != nil {
		fmt.Fprintln(os.Stderr, "check-scene-captures:", err)
		os.Exit(1)
	}
}

func exeSuffix() string {
	if os.PathSeparator == '\\' {
		return ".exe"
	}
	return ""
}

func run(exe, out string, themes, wanted []string) error {
	exe, err := filepath.Abs(exe)
	if err != nil {
		return err
	}
	if _, err := os.Stat(exe); err != nil {
		return fmt.Errorf("build the application first: %w", err)
	}
	out, err = filepath.Abs(out)
	if err != nil {
		return err
	}
	workspace, err := os.MkdirTemp("", "scratchpad-scenes-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(workspace)
	// A throwaway profile: the person's saved preferences neither change the
	// pictures nor are changed by taking them.
	profile, err := os.MkdirTemp("", "scratchpad-scene-profile-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(profile)
	for _, name := range []string{"SCRATCHPAD_CONFIG_DIR", "APPDATA", "LOCALAPPDATA", "XDG_CONFIG_HOME"} {
		if err := os.Setenv(name, profile); err != nil {
			return err
		}
	}
	if err := writeWorkspace(workspace); err != nil {
		return fmt.Errorf("prepare the workspace: %w", err)
	}

	var failures []string
	fail := func(format string, args ...any) {
		failures = append(failures, fmt.Sprintf(format, args...))
	}
	taken := map[string]picture{}
	for _, theme := range themes {
		for _, scene := range wanted {
			shot, err := capture(exe, filepath.Join(out, theme, scene), workspace, theme, scene)
			if err != nil {
				fail("%s %s: %v", theme, scene, err)
				continue
			}
			taken[theme+"/"+scene] = shot
			colours := distinctColours(shot)
			fmt.Printf("%-13s %-16s %dx%d %d colours\n", theme, scene, shot.width, shot.height, colours)
			if shot.width < minimumWidth || shot.height < minimumHeight {
				fail("%s %s: picture is %dx%d", theme, scene, shot.width, shot.height)
			}
			if colours < minimumColours {
				fail("%s %s: only %d colours; nothing readable was drawn", theme, scene, colours)
			}
		}
	}
	for _, theme := range themes {
		base, ok := taken[theme+"/workspace"]
		if !ok {
			continue
		}
		for _, scene := range wanted {
			shot, ok := taken[theme+"/"+scene]
			// The detached editor is a second window; the first one barely changes.
			if !ok || scene == "workspace" || scene == "detached" {
				continue
			}
			if share := difference(base, shot); share < sceneDifference {
				fail("%s %s: differs from the plain workspace in only %.2f%% of pixels; did it open?", theme, scene, share*100)
			}
		}
	}
	for _, scene := range wanted {
		for index, theme := range themes {
			for _, earlier := range themes[:index] {
				first, a := taken[earlier+"/"+scene]
				other, b := taken[theme+"/"+scene]
				if a && b && difference(first, other) < themeDifference {
					fail("%s: %s looks like %s; was the theme applied?", scene, theme, earlier)
				}
			}
		}
	}
	if len(failures) > 0 {
		return fmt.Errorf("%d check(s) failed:\n  %s", len(failures), strings.Join(failures, "\n  "))
	}
	fmt.Printf("%d scene captures passed. Pictures are in %s\n", len(taken), out)
	return nil
}

func writeWorkspace(root string) error {
	files := map[string]string{
		"notes.md":  "# Notes\n\n- [ ] first task\n- [x] second task\n\nSome prose with a [link](other.md).\n",
		"other.md":  "# Other\n",
		"README.md": "# Fixture workspace\n",
		"counter.go": `package counter

import "fmt"

// Item is one thing to count.
type Item struct {
	Name  string
	Count int
}

func Total(items []Item, limit int) int {
	total := 0
	for _, item := range items {
		if item.Count > 42 {
			continue
		}
		total += item.Count // keep the sum
	}
	fmt.Println("ready", total, true)
	return total
}
`,
	}
	for index := range 200 {
		name := fmt.Sprintf("src/package-%02d/file-%03d.odin", index/20, index)
		files[name] = fmt.Sprintf("package p%02d\n\nvalue_%03d :: %d\n", index/20, index, index)
	}
	for name, content := range files {
		path := filepath.Join(root, filepath.FromSlash(name))
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			return err
		}
		if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
			return err
		}
	}
	for _, args := range [][]string{
		{"init", "--quiet", "--initial-branch=main"},
		{"add", "."},
		{"commit", "--quiet", "-m", "add the fixture workspace"},
	} {
		if err := git(root, args...); err != nil {
			return err
		}
	}
	// One uncommitted change, so Source Control and the diff have something.
	return os.WriteFile(filepath.Join(root, "notes.md"),
		[]byte("# Notes\n\n- [x] first task\n- [x] second task\n- [ ] third task\n"), 0o644)
}

func git(root string, args ...string) error {
	command := exec.Command("git", append([]string{
		"-C", root,
		"-c", "user.name=Scene Fixture", "-c", "user.email=fixture@example.invalid",
		"-c", "commit.gpgsign=false", "-c", "core.autocrlf=false",
	}, args...)...)
	if output, err := command.CombinedOutput(); err != nil {
		return fmt.Errorf("git %s: %w: %s", strings.Join(args, " "), err, output)
	}
	return nil
}

func capture(exe, directory, workspace, theme, scene string) (picture, error) {
	if err := os.RemoveAll(directory); err != nil {
		return picture{}, err
	}
	if err := os.MkdirAll(directory, 0o755); err != nil {
		return picture{}, err
	}
	command := exec.Command(exe, "--capture-after=5", "--capture-dir="+directory)
	command.Env = append(os.Environ(),
		"SCRATCHPAD_SCENE_FIXTURE="+scene,
		"SCRATCHPAD_SCENE_THEME="+theme,
		"SCRATCHPAD_DISABLE_SESSION=1",
		"SCRATCHPAD_DISABLE_RECOVERY=1",
	)
	if scene != "start" {
		command.Env = append(command.Env, "SCRATCHPAD_ALICORN_WORKSPACE="+workspace)
	}
	log, err := os.Create(filepath.Join(directory, "output.txt"))
	if err != nil {
		return picture{}, err
	}
	defer log.Close()
	command.Stdout, command.Stderr = log, log

	name := "screenshot.ppm"
	if scene == "detached" {
		name = "secondary-screenshot.ppm"
	}
	shot, err := runUntilPictured(command, directory, name)
	if err != nil {
		return picture{}, fmt.Errorf("%w; see %s", err, directory)
	}
	return shot, writePNG(filepath.Join(directory, "scene.png"), shot)
}

// runUntilPictured stops the application once it has written the whole picture.
// The application would otherwise stay open.
func runUntilPictured(command *exec.Cmd, directory, name string) (picture, error) {
	if err := command.Start(); err != nil {
		return picture{}, err
	}
	exited := make(chan error, 1)
	go func() { exited <- command.Wait() }()
	stop := func() {
		_ = command.Process.Kill()
		<-exited
	}
	deadline := time.After(captureTimeout)
	poll := time.NewTicker(200 * time.Millisecond)
	defer poll.Stop()
	for {
		select {
		case err := <-exited:
			return picture{}, fmt.Errorf("the application exited before writing %s (%v)", name, err)
		case <-deadline:
			stop()
			return picture{}, fmt.Errorf("no %s within %s", name, captureTimeout)
		case <-poll.C:
			// A picture still being written does not read.
			if shot, err := findPicture(directory, name); err == nil {
				stop()
				return shot, nil
			}
		}
	}
}

func findPicture(directory, name string) (picture, error) {
	var found string
	err := filepath.WalkDir(directory, func(path string, entry fs.DirEntry, err error) error {
		if err == nil && entry.Name() == name {
			found = path
		}
		return err
	})
	if err != nil {
		return picture{}, err
	}
	if found == "" {
		return picture{}, fs.ErrNotExist
	}
	return readPPM(found)
}

func readPPM(path string) (picture, error) {
	file, err := os.Open(path)
	if err != nil {
		return picture{}, err
	}
	defer file.Close()
	reader := bufio.NewReader(file)
	var magic string
	var shot picture
	var depth int
	if _, err := fmt.Fscan(reader, &magic, &shot.width, &shot.height, &depth); err != nil {
		return picture{}, fmt.Errorf("%s: %w", path, err)
	}
	if magic != "P6" || depth != 255 || shot.width <= 0 || shot.height <= 0 || shot.width > 16384 || shot.height > 16384 {
		return picture{}, fmt.Errorf("%s: not an 8-bit binary PPM", path)
	}
	if _, err := reader.ReadByte(); err != nil {
		return picture{}, err
	}
	shot.rgb = make([]byte, shot.width*shot.height*3)
	if _, err := io.ReadFull(reader, shot.rgb); err != nil {
		return picture{}, fmt.Errorf("%s: %w", path, err)
	}
	return shot, nil
}

func writePNG(path string, shot picture) error {
	img := image.NewNRGBA(image.Rect(0, 0, shot.width, shot.height))
	for y := range shot.height {
		for x := range shot.width {
			at := (y*shot.width + x) * 3
			img.SetNRGBA(x, y, color.NRGBA{shot.rgb[at], shot.rgb[at+1], shot.rgb[at+2], 255})
		}
	}
	file, err := os.Create(path)
	if err != nil {
		return err
	}
	if err := png.Encode(file, img); err != nil {
		file.Close()
		return err
	}
	return file.Close()
}

func distinctColours(shot picture) int {
	seen := map[[3]byte]bool{}
	for at := 0; at+2 < len(shot.rgb); at += 3 {
		seen[[3]byte(shot.rgb[at:at+3])] = true
	}
	return len(seen)
}

// difference is the share of pixels that differ by more than rounding. Pictures
// of different sizes differ entirely.
func difference(a, b picture) float64 {
	if a.width != b.width || a.height != b.height {
		return 1
	}
	changed := 0
	for at := 0; at+2 < len(a.rgb); at += 3 {
		for channel := range 3 {
			delta := int(a.rgb[at+channel]) - int(b.rgb[at+channel])
			if delta > 2 || delta < -2 {
				changed++
				break
			}
		}
	}
	return float64(changed) / float64(a.width*a.height)
}
