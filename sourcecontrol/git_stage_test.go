package sourcecontrol

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestStageAppliesOnlyReviewedWholeFile(t *testing.T) {
	root := stageTestRepository(t)
	path := filepath.Join(root, "note.md")
	if err := os.WriteFile(path, []byte("reviewed content\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	review := stageTestSnapshot(t, root)
	expectation, err := review.StageReview.Expectation("note.md", "")
	if err != nil {
		t.Fatalf("stage expectation: %v", err)
	}
	if err := Stage(context.Background(), expectation); err != nil {
		t.Fatalf("stage: %v", err)
	}
	output := stageGit(t, root, "diff", "--cached", "--", "note.md")
	if !strings.Contains(output, "+reviewed content") {
		t.Fatalf("staged diff does not contain reviewed content: %q", output)
	}
}

func TestStageRejectsStaleIndexWithoutStagingReviewedPath(t *testing.T) {
	root := stageTestRepository(t)
	if err := os.WriteFile(filepath.Join(root, "note.md"), []byte("reviewed content\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	review := stageTestSnapshot(t, root)
	expectation, err := review.StageReview.Expectation("note.md", "")
	if err != nil {
		t.Fatalf("stage expectation: %v", err)
	}
	if err := os.WriteFile(filepath.Join(root, "other.txt"), []byte("external index change\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	stageGit(t, root, "add", "--", "other.txt")
	err = Stage(context.Background(), expectation)
	var refusal *StageRefusalError
	if !errors.As(err, &refusal) || refusal.Code != "stale_index" {
		t.Fatalf("stage error = %v, want stale_index refusal", err)
	}
	staged := stageGit(t, root, "diff", "--cached", "--name-only")
	if strings.Contains(staged, "note.md") || !strings.Contains(staged, "other.txt") {
		t.Fatalf("index after stale refusal = %q", staged)
	}
}

func TestStageRejectsStaleHEADWithoutStagingReviewedPath(t *testing.T) {
	root := stageTestRepository(t)
	if err := os.WriteFile(filepath.Join(root, "note.md"), []byte("reviewed content\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	review := stageTestSnapshot(t, root)
	expectation, err := review.StageReview.Expectation("note.md", "")
	if err != nil {
		t.Fatalf("stage expectation: %v", err)
	}
	stageGit(t, root, "commit", "--allow-empty", "-m", "move HEAD after review")
	err = Stage(context.Background(), expectation)
	var refusal *StageRefusalError
	if !errors.As(err, &refusal) || refusal.Code != "stale_head" {
		t.Fatalf("stage error = %v, want stale_head refusal", err)
	}
	if staged := stageGit(t, root, "diff", "--cached", "--name-only"); strings.Contains(staged, "note.md") {
		t.Fatalf("stale HEAD refusal staged note.md: %q", staged)
	}
}

func TestStageRejectsChangedPathEvenWhenPorcelainStatusMatches(t *testing.T) {
	root := stageTestRepository(t)
	path := filepath.Join(root, "note.md")
	if err := os.WriteFile(path, []byte("first edit\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	review := stageTestSnapshot(t, root)
	expectation, err := review.StageReview.Expectation("note.md", "")
	if err != nil {
		t.Fatalf("stage expectation: %v", err)
	}
	if err := os.WriteFile(path, []byte("second edit\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	err = Stage(context.Background(), expectation)
	var refusal *StageRefusalError
	if !errors.As(err, &refusal) || refusal.Code != "stale_path" {
		t.Fatalf("stage error = %v, want stale_path refusal", err)
	}
	if staged := stageGit(t, root, "diff", "--cached", "--name-only"); strings.Contains(staged, "note.md") {
		t.Fatalf("stale path refusal staged note.md: %q", staged)
	}
}

func TestStageExpectationRefusesPartiallyStagedPath(t *testing.T) {
	root := stageTestRepository(t)
	path := filepath.Join(root, "note.md")
	if err := os.WriteFile(path, []byte("staged edit\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	stageGit(t, root, "add", "--", "note.md")
	if err := os.WriteFile(path, []byte("unstaged edit\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	review := stageTestSnapshot(t, root)
	_, err := review.StageReview.Expectation("note.md", "")
	var refusal *StageRefusalError
	if !errors.As(err, &refusal) || refusal.Code != "partial_staging" {
		t.Fatalf("expectation error = %v, want partial_staging refusal", err)
	}
}

func stageTestRepository(t *testing.T) string {
	t.Helper()
	root := t.TempDir()
	stageGit(t, root, "init", "-q")
	stageGit(t, root, "config", "user.name", "Scratchpad Test")
	stageGit(t, root, "config", "user.email", "scratchpad@example.invalid")
	path := filepath.Join(root, "note.md")
	if err := os.WriteFile(path, []byte("base\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	stageGit(t, root, "add", "--", "note.md")
	stageGit(t, root, "commit", "-m", "initial")
	return root
}

func stageTestSnapshot(t *testing.T, root string) Snapshot {
	t.Helper()
	snapshot, err := Load(context.Background(), root)
	if err != nil {
		t.Fatalf("load Git snapshot: %v", err)
	}
	if !snapshot.StageReview.Ready {
		t.Fatalf("stage review not ready: %s", snapshot.StageReview.Error)
	}
	return snapshot
}

func stageGit(t *testing.T, root string, args ...string) string {
	t.Helper()
	command := exec.Command("git", append([]string{"-C", root}, args...)...)
	output, err := command.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v: %v\n%s", args, err, output)
	}
	return string(output)
}
