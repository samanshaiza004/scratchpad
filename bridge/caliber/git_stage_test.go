package backend

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	"scratchpad/application"
)

func TestGitStageRefusesOpenDirtyDocument(t *testing.T) {
	root := gitStageTestRepository(t)
	note := filepath.Join(root, "note.md")
	if err := os.WriteFile(note, []byte("working tree change\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)
	state := waitForGitStageState(t, runtime)

	runtime.mu.Lock()
	if err := runtime.app.OpenDocument(note); err != nil {
		runtime.mu.Unlock()
		t.Fatalf("open document: %v", err)
	}
	id := runtime.app.Active
	doc := runtime.app.Documents[id]
	_, err := runtime.app.ReplaceDocument(application.PresentationCommand{
		Kind: application.PresentationReplaceDocument, DocumentID: id,
		EditorRevision: doc.Revision(), StartByte: 0, EndByte: 0,
		Replacement: []byte("unsaved buffer text\n"),
	})
	runtime.mu.Unlock()
	if err != nil {
		t.Fatalf("make document dirty: %v", err)
	}

	response := dispatchGitStageForTest(t, runtime, state, 41, "note.md")
	if response.OK || response.Outcome.Code != "open_document_dirty" {
		t.Fatalf("dirty document stage response = %+v", response)
	}
	if staged := gitStageTestCommand(t, root, "diff", "--cached", "--name-only"); staged != "" {
		t.Fatalf("dirty document stage modified index: %q", staged)
	}
}

func TestGitStageRejectsStaleReviewedGeneration(t *testing.T) {
	root := gitStageTestRepository(t)
	if err := os.WriteFile(filepath.Join(root, "note.md"), []byte("working tree change\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)
	state := waitForGitStageState(t, runtime)
	request := CommandRequest{
		Version: ProtocolVersion, RequestID: 44, BasedOnRevision: state.ApplicationRev,
		Command: "git_stage", Path: "note.md", GitGeneration: state.Git.Generation + 1,
	}
	dispatchForTest(t, runtime, mustJSON(t, request))
	response := decodeResponse(t, runtime.Pump())
	if response.OK || response.Outcome.Code != "stale_git_state" {
		t.Fatalf("stale Git generation response = %+v", response)
	}
}

func TestGitStageRequiresReviewedGeneration(t *testing.T) {
	root := gitStageTestRepository(t)
	if err := os.WriteFile(filepath.Join(root, "note.md"), []byte("working tree change\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)
	state := waitForGitStageState(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 45, BasedOnRevision: state.ApplicationRev,
		Command: "git_stage", Path: "note.md",
	}))
	response := decodeResponse(t, runtime.Pump())
	if response.OK || response.Outcome.Code != "stale_git_state" {
		t.Fatalf("missing Git generation response = %+v", response)
	}
}

func TestGitStageReportsStaleIndexAndReconcilesStatus(t *testing.T) {
	root := gitStageTestRepository(t)
	note := filepath.Join(root, "note.md")
	if err := os.WriteFile(note, []byte("reviewed working tree change\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "other.txt"), []byte("external index change\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)
	state := waitForGitStageState(t, runtime)
	gitStageTestCommand(t, root, "add", "--", "other.txt")

	response := dispatchGitStageForTest(t, runtime, state, 42, "note.md")
	if !response.OK {
		t.Fatalf("stage request was not accepted for asynchronous validation: %+v", response)
	}
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		latest := latestStateForTest(t, runtime)
		if !latest.Git.Loading && latest.Git.LastStage != nil && latest.Git.LastStage.RequestID == 42 {
			result := latest.Git.LastStage
			if result.OK || result.Code != "stale_index" || !result.Reconciled {
				t.Fatalf("stage result = %+v, want stale_index with reconciliation", result)
			}
			if result.Message == "" {
				t.Fatal("stale stage result has no user-facing message")
			}
			if staged := gitStageTestCommand(t, root, "diff", "--cached", "--name-only"); staged != "other.txt\n" {
				t.Fatalf("index after stale stage request = %q", staged)
			}
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatal("timed out waiting for stale-index stage result")
}

func TestGitStageRefusesOpenConflictBeforeQueueing(t *testing.T) {
	root := gitStageTestRepository(t)
	note := filepath.Join(root, "note.md")
	if err := os.WriteFile(note, []byte("working tree change\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)
	state := waitForGitStageState(t, runtime)
	runtime.mu.Lock()
	if err := runtime.app.OpenDocument(note); err != nil {
		runtime.mu.Unlock()
		t.Fatalf("open document: %v", err)
	}
	runtime.app.Conflicts[runtime.app.Active] = application.Conflict{}
	runtime.mu.Unlock()

	response := dispatchGitStageForTest(t, runtime, state, 43, "note.md")
	if response.OK || response.Outcome.Code != "open_document_conflict" {
		t.Fatalf("conflicted document stage response = %+v", response)
	}
}

func waitForGitStageState(t *testing.T, runtime *Runtime) StateEnvelope {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		state := latestStateForTest(t, runtime)
		if state.Git.Available && !state.Git.Loading {
			return state
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatal("timed out waiting for Git status")
	return StateEnvelope{}
}

func dispatchGitStageForTest(t *testing.T, runtime *Runtime, state StateEnvelope, requestID uint64, path string) Response {
	t.Helper()
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: requestID, BasedOnRevision: state.ApplicationRev,
		Command: "git_stage", Path: path, GitGeneration: state.Git.Generation,
	}))
	return decodeResponse(t, runtime.Pump())
}

func gitStageTestRepository(t *testing.T) string {
	t.Helper()
	root := t.TempDir()
	gitStageTestCommand(t, root, "init", "-q")
	gitStageTestCommand(t, root, "config", "user.name", "Scratchpad Test")
	gitStageTestCommand(t, root, "config", "user.email", "scratchpad@example.invalid")
	if err := os.WriteFile(filepath.Join(root, "note.md"), []byte("base\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	gitStageTestCommand(t, root, "add", "--", "note.md")
	gitStageTestCommand(t, root, "commit", "-m", "initial")
	return root
}

func gitStageTestCommand(t *testing.T, root string, args ...string) string {
	t.Helper()
	command := exec.Command("git", append([]string{"-C", root}, args...)...)
	output, err := command.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v: %v\n%s", args, err, output)
	}
	return string(output)
}
