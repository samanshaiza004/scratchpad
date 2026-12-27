package backend

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"scratchpad/application"
)

func TestRuntimeRecoveryRestoresDirtyBytesAndSurfacesDiskConflict(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "notes.txt")
	if err := os.WriteFile(path, []byte("base\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	source := application.New(nil)
	if err := source.OpenDocument(path); err != nil {
		t.Fatal(err)
	}
	if err := source.Documents[source.Active].ReplaceText([]byte("local unsaved\n")); err != nil {
		t.Fatal(err)
	}
	recoveryDir := filepath.Join(root, "state", "recovery")
	if err := source.WriteRecovery(recoveryDir); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("external version\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	restored := application.New(nil)
	notice := restoreRuntimeRecovery(restored, recoveryDir)
	if !strings.Contains(notice, "Recovered unsaved changes in 1 document") {
		t.Fatalf("recovery notice = %q", notice)
	}
	if got := restored.Status(restored.Active); got != application.StatusConflict {
		t.Fatalf("restored status = %v, want conflict", got)
	}
	if got := string(restored.Documents[restored.Active].Editor.Buffer.Text()); got != "local unsaved\n" {
		t.Fatalf("recovered bytes = %q", got)
	}
	if _, ok := restored.Conflict(restored.Active); !ok {
		t.Fatal("recovery did not retain the changed disk version as a conflict")
	}
}

func TestRuntimeRecoveryFailurePreservesSnapshotForRetry(t *testing.T) {
	recoveryDir := filepath.Join(t.TempDir(), "recovery")
	if err := os.MkdirAll(recoveryDir, 0o700); err != nil {
		t.Fatal(err)
	}
	manifest := []byte("{not valid json")
	manifestPath := filepath.Join(recoveryDir, "manifest.json")
	if err := os.WriteFile(manifestPath, manifest, 0o600); err != nil {
		t.Fatal(err)
	}

	app := application.New(nil)
	notice := restoreRuntimeRecovery(app, recoveryDir)
	if !strings.Contains(notice, "Existing recovery files were preserved") {
		t.Fatalf("restore failure notice = %q", notice)
	}
	app.MaybeWriteRecovery(recoveryDir)
	if err := app.FlushRecovery(recoveryDir); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(manifestPath)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != string(manifest) {
		t.Fatalf("failed recovery manifest was overwritten: %q", got)
	}
}

func TestRecoveryProfileLockPreventsConcurrentRuntimeFromClearingSnapshot(t *testing.T) {
	t.Setenv("SCRATCHPAD_DISABLE_RECOVERY", "0")
	t.Setenv("SCRATCHPAD_DISABLE_SESSION", "1")
	root := t.TempDir()
	path := filepath.Join(root, "note.txt")
	if err := os.WriteFile(path, []byte("disk base"), 0o600); err != nil {
		t.Fatal(err)
	}
	stateDir := filepath.Join(root, "state")
	first := NewRuntime()
	first.stateDirOverride = stateDir
	started := decodeResponse(t, first.Start(mustJSON(t, StartRequest{
		Version: ProtocolVersion, RequestID: 1, WorkspacePath: root,
	})))
	if !started.OK {
		t.Fatalf("first runtime start: %+v", started)
	}
	if err := first.app.OpenDocument(path); err != nil {
		t.Fatal(err)
	}
	if err := first.app.Documents[first.app.Active].ReplaceText([]byte("unsaved recoverable bytes")); err != nil {
		t.Fatal(err)
	}
	recoveryDir := filepath.Join(stateDir, "recovery")
	if err := first.app.FlushRecovery(recoveryDir); err != nil {
		t.Fatal(err)
	}
	manifestPath := filepath.Join(recoveryDir, "manifest.json")
	before, err := os.ReadFile(manifestPath)
	if err != nil {
		t.Fatal(err)
	}

	second := NewRuntime()
	second.stateDirOverride = stateDir
	response := decodeResponse(t, second.Start(mustJSON(t, StartRequest{
		Version: ProtocolVersion, RequestID: 2,
	})))
	if response.OK || response.Outcome.Code != "recovery_profile_in_use" {
		t.Fatalf("second runtime start = %+v, want recovery_profile_in_use", response)
	}
	after, err := os.ReadFile(manifestPath)
	if err != nil {
		t.Fatalf("the failed second start removed the recovery manifest: %v", err)
	}
	if string(after) != string(before) {
		t.Fatalf("the failed second start changed recovery data:\nbefore %s\nafter  %s", before, after)
	}
	stopRuntime(t, first)

	third := NewRuntime()
	third.stateDirOverride = stateDir
	started = decodeResponse(t, third.Start(mustJSON(t, StartRequest{
		Version: ProtocolVersion, RequestID: 3, WorkspacePath: root,
	})))
	if !started.OK {
		t.Fatalf("runtime restart after lock release: %+v", started)
	}
	defer stopRuntime(t, third)
	canonicalPath, err := filepath.EvalSymlinks(path)
	if err != nil {
		t.Fatal(err)
	}
	recovered := third.app.Documents[application.DocumentID(canonicalPath)]
	if recovered == nil || recovered.Editor == nil {
		t.Fatalf("runtime restart did not restore %q; notice=%q open documents=%v", path, third.startupNotice, third.app.Order)
	}
	if got := string(recovered.Editor.Buffer.Text()); got != "unsaved recoverable bytes" {
		t.Fatalf("recovered bytes after lock release = %q", got)
	}
}

func TestRuntimeRecoveryConflictActionsUseCurrentAuthoritativeState(t *testing.T) {
	for _, action := range []struct {
		name string
		want string
	}{
		{name: "reload_conflict", want: "external version\n"},
		{name: "keep_mine_conflict", want: "local unsaved\n"},
	} {
		t.Run(action.name, func(t *testing.T) {
			root := t.TempDir()
			path := filepath.Join(root, "notes.txt")
			if err := os.WriteFile(path, []byte("base\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			source := application.New(nil)
			if err := source.OpenDocument(path); err != nil {
				t.Fatal(err)
			}
			if err := source.Documents[source.Active].ReplaceText([]byte("local unsaved\n")); err != nil {
				t.Fatal(err)
			}
			stateDir := filepath.Join(root, "state")
			recoveryDir := filepath.Join(stateDir, "recovery")
			if err := source.WriteRecovery(recoveryDir); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(path, []byte("external version\n"), 0o600); err != nil {
				t.Fatal(err)
			}

			runtime := NewRuntime()
			runtime.stateDirOverride = stateDir
			started := decodeResponse(t, runtime.Start(mustJSON(t, StartRequest{
				Version: ProtocolVersion, RequestID: 1, WorkspacePath: root,
			})))
			if !started.OK {
				t.Fatalf("start response = %+v", started)
			}
			t.Cleanup(func() {
				if runtime.lifecycle == lifecycleRunning {
					stopRuntime(t, runtime)
				}
			})

			state := latestStateForTest(t, runtime)
			if !strings.Contains(state.StartupNotice, "Recovered unsaved changes") {
				t.Fatalf("startup notice = %q", state.StartupNotice)
			}
			if len(state.Documents) != 1 || state.Documents[0].Status != "conflict" {
				t.Fatalf("recovered documents = %+v", state.Documents)
			}

			request := CommandRequest{
				Version: ProtocolVersion, RequestID: 2,
				BasedOnRevision: state.ApplicationRev,
				Command:         action.name, DocumentID: state.Documents[0].ID,
			}
			encoded, err := json.Marshal(request)
			if err != nil {
				t.Fatal(err)
			}
			dispatchForTest(t, runtime, encoded)
			response := decodeResponse(t, runtime.Pump())
			if !response.OK {
				t.Fatalf("%s response = %+v", action.name, response)
			}
			if got, err := os.ReadFile(path); err != nil {
				t.Fatal(err)
			} else if string(got) != action.want {
				t.Fatalf("disk after %s = %q, want %q", action.name, got, action.want)
			}
			state = latestStateForTest(t, runtime)
			if len(state.Documents) != 1 || state.Documents[0].Status == "conflict" || state.Documents[0].Dirty {
				t.Fatalf("document state after %s = %+v", action.name, state.Documents)
			}
			manifestPath := filepath.Join(recoveryDir, "manifest.json")
			manifestBytes, err := os.ReadFile(manifestPath)
			if err == nil {
				var manifest struct {
					Documents []json.RawMessage `json:"documents"`
				}
				if err := json.Unmarshal(manifestBytes, &manifest); err != nil {
					t.Fatal(err)
				}
				if len(manifest.Documents) != 0 {
					t.Fatalf("resolved conflict left stale recovery documents: %+v", manifest.Documents)
				}
			} else if !os.IsNotExist(err) {
				t.Fatal(err)
			}
		})
	}
}

func TestRuntimeWatcherPublishesExternalConflict(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "notes.txt")
	if err := os.WriteFile(path, []byte("base\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)

	state := latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 20, BasedOnRevision: state.ApplicationRev,
		Command: "open_path", Path: path,
	}))
	opened := decodeResponse(t, runtime.Pump())
	if !opened.OK {
		t.Fatalf("open response = %+v", opened)
	}
	state = latestStateForTest(t, runtime)
	doc := state.Documents[0]
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 21, BasedOnRevision: state.ApplicationRev,
		Command: "replace_document", DocumentID: doc.ID, EditorRevision: doc.EditorRevision,
		StartByte: 4, EndByte: 4, Replacement: []int{'!', '!', '!'},
	}))
	edited := decodeResponse(t, runtime.Pump())
	if !edited.OK {
		t.Fatalf("edit response = %+v", edited)
	}
	if err := os.WriteFile(path, []byte("external\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		state = latestStateForTest(t, runtime)
		if len(state.Documents) == 1 && state.Documents[0].Status == "conflict" {
			runtime.mu.Lock()
			if got := string(runtime.app.Documents[application.DocumentID(doc.ID)].Editor.Buffer.Text()); got != "base!!!\n" {
				runtime.mu.Unlock()
				t.Fatalf("external change replaced local dirty bytes: %q", got)
			}
			runtime.mu.Unlock()
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("workspace watcher did not publish conflict state: %+v", state.Documents)
}

func TestStopDiscardsUnsavedTextOnlyWhenAsked(t *testing.T) {
	t.Setenv("SCRATCHPAD_DISABLE_RECOVERY", "0")
	t.Setenv("SCRATCHPAD_DISABLE_SESSION", "0")
	for _, discard := range []bool{false, true} {
		root := t.TempDir()
		path := filepath.Join(root, "note.txt")
		if err := os.WriteFile(path, []byte("saved"), 0o600); err != nil {
			t.Fatal(err)
		}
		start := func(workspacePath string) *Runtime {
			runtime := NewRuntime()
			runtime.stateDirOverride = filepath.Join(root, "state")
			started := decodeResponse(t, runtime.Start(mustJSON(t, StartRequest{
				Version: ProtocolVersion, RequestID: 1, WorkspacePath: workspacePath,
			})))
			if !started.OK {
				t.Fatalf("start: %+v", started)
			}
			return runtime
		}
		first := start(root)
		if err := first.app.OpenDocument(path); err != nil {
			t.Fatal(err)
		}
		if err := first.app.Documents[first.app.Active].ReplaceText([]byte("unsaved")); err != nil {
			t.Fatal(err)
		}
		// A snapshot written while editing must not outlive the discard.
		if _, err := first.app.MaybeWriteRecovery(first.recoveryDir); err != nil {
			t.Fatal(err)
		}
		stopped := decodeResponse(t, first.Stop(mustJSON(t, StopRequest{
			Version: ProtocolVersion, RequestID: 2, DiscardUnsaved: discard,
		})))
		if !stopped.OK {
			t.Fatalf("stop: %+v", stopped)
		}

		// An ordinary launch names no workspace and restores the last session.
		second := start("")
		if second.app.Active == "" {
			t.Fatal("the next start should reopen the document")
		}
		want := "unsaved"
		if discard {
			want = "saved"
		}
		if got := string(second.app.Documents[second.app.Active].Editor.Buffer.Text()); got != want {
			t.Errorf("discard=%v: the next start shows %q, want %q", discard, got, want)
		}
		stopRuntime(t, second)
	}
}

func TestDiscardKeepsRecoveryDataThatCouldNotBeRestored(t *testing.T) {
	recoveryDir := t.TempDir()
	manifestPath := filepath.Join(recoveryDir, "manifest.json")
	if err := os.WriteFile(manifestPath, []byte("not a manifest"), 0o600); err != nil {
		t.Fatal(err)
	}
	app := application.New(nil)
	if notice := restoreRuntimeRecovery(app, recoveryDir); notice == "" {
		t.Fatal("a damaged manifest should be reported")
	}
	if err := app.DiscardRecovery(recoveryDir); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(manifestPath); err != nil {
		t.Fatalf("recovery data nobody has seen was removed: %v", err)
	}
}
