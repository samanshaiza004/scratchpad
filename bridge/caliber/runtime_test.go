package backend

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
	"unsafe"

	"scratchpad/application"
	"scratchpad/commands"
	"scratchpad/workspace"
)

type runtimeTestTrasher struct {
	paths []string
	err   error
}

func (t *runtimeTestTrasher) Trash(path string) error {
	t.paths = append(t.paths, path)
	return t.err
}

func TestLifecycleDeterminism(t *testing.T) {
	runtime := newStartedRuntime(t, "")

	startAgain := decodeResponse(t, runtime.Start(mustJSON(t, StartRequest{
		Version:   ProtocolVersion,
		RequestID: 2,
	})))
	if startAgain.OK || startAgain.Outcome.Code != "already_running" || startAgain.Lifecycle != lifecycleRunning {
		t.Fatalf("double start response = %+v", startAgain)
	}

	if runtime.CaliberAPIPointer() == nil || runtime.CaliberContextPointer() == nil {
		t.Fatal("running backend did not expose Caliber API/context pointers")
	}
	lease, err := runtime.AcquireLatestState()
	if err != nil {
		t.Fatalf("acquire state: %v", err)
	}
	if lease.Len == 0 || lease.Data == nil {
		t.Fatalf("empty state lease = %+v", lease)
	}
	leasedBytes := unsafe.Slice((*byte)(lease.Data), int(lease.Len))

	stoppedWithLease := decodeResponse(t, runtime.Stop(mustJSON(t, StopRequest{
		Version:   ProtocolVersion,
		RequestID: 3,
	})))
	if stoppedWithLease.OK || stoppedWithLease.Outcome.Code != "outstanding_state_leases" || stoppedWithLease.Lifecycle != lifecycleRunning {
		t.Fatalf("stop with lease response = %+v", stoppedWithLease)
	}
	if !bytes.Contains(leasedBytes, []byte(`"schema":1`)) {
		t.Fatalf("lease bytes not readable while stop is refused: %q", string(leasedBytes))
	}
	if err := runtime.ReleaseState(&lease); err != nil {
		t.Fatalf("release state: %v", err)
	}
	stopped := decodeResponse(t, runtime.Stop(mustJSON(t, StopRequest{
		Version:   ProtocolVersion,
		RequestID: 14,
	})))
	if !stopped.OK || stopped.Lifecycle != lifecycleStopped {
		t.Fatalf("stop after releasing lease response = %+v", stopped)
	}

	stoppedAgain := decodeResponse(t, runtime.Stop(mustJSON(t, StopRequest{
		Version:   ProtocolVersion,
		RequestID: 4,
	})))
	if stoppedAgain.OK || stoppedAgain.Outcome.Code != "already_stopped" || stoppedAgain.Lifecycle != lifecycleStopped {
		t.Fatalf("double stop response = %+v", stoppedAgain)
	}

	afterStop := decodeResponse(t, runtime.Pump())
	if afterStop.OK || afterStop.Outcome.Code != "not_running" || afterStop.Lifecycle != lifecycleStopped {
		t.Fatalf("call after stop response = %+v", afterStop)
	}
}

func TestReorderDocumentsUsesAuthoritativeOrderAndPromotesPreview(t *testing.T) {
	root := t.TempDir()
	paths := []string{filepath.Join(root, "a.txt"), filepath.Join(root, "b.txt"), filepath.Join(root, "c.txt")}
	for _, path := range paths {
		writeFile(t, path, filepath.Base(path))
	}
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)

	requestID := uint64(20)
	for index, path := range paths {
		state := latestStateForTest(t, runtime)
		disposition := ""
		if index == 2 {
			disposition = "preview"
		}
		dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
			Version: ProtocolVersion, RequestID: requestID, BasedOnRevision: state.ApplicationRev,
			Command: "open_path", Path: path, Disposition: disposition,
		}))
		opened := decodeResponse(t, runtime.Pump())
		if !opened.OK {
			t.Fatalf("open %q response = %+v", path, opened)
		}
		requestID++
	}

	state := latestStateForTest(t, runtime)
	if len(state.Documents) != 3 || state.Documents[2].Path != paths[2] || !state.Documents[2].Preview {
		t.Fatalf("initial open document state = %+v", state.Documents)
	}
	ids := []string{state.Documents[0].ID, state.Documents[1].ID, state.Documents[2].ID}
	active := state.Active

	// A preview drag is an intentional promotion even when it does not change
	// the visual order.
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: requestID, BasedOnRevision: state.ApplicationRev,
		Command: "reorder_documents", DocumentOrder: ids,
	}))
	promoted := decodeResponse(t, runtime.Pump())
	if !promoted.OK {
		t.Fatalf("same-position preview reorder response = %+v", promoted)
	}
	requestID++
	state = latestStateForTest(t, runtime)
	if state.Active != active || state.Documents[2].Preview {
		t.Fatalf("preview drag should pin without changing active document: active=%q docs=%+v", state.Active, state.Documents)
	}

	newOrder := []string{ids[2], ids[0], ids[1]}
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: requestID, BasedOnRevision: state.ApplicationRev,
		Command: "reorder_documents", DocumentOrder: newOrder,
	}))
	reordered := decodeResponse(t, runtime.Pump())
	if !reordered.OK {
		t.Fatalf("reorder response = %+v", reordered)
	}
	state = latestStateForTest(t, runtime)
	if state.Active != active || len(state.Documents) != len(newOrder) {
		t.Fatalf("reordered state lost the active document or a tab: %+v", state)
	}
	for index, want := range newOrder {
		if state.Documents[index].ID != want {
			t.Fatalf("tab %d ID = %q, want %q; order=%+v", index, state.Documents[index].ID, want, state.Documents)
		}
	}

	beforeInvalid := append([]StateDocument(nil), state.Documents...)
	duplicateOrder := []string{newOrder[0], newOrder[0], newOrder[2]}
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: requestID + 1, BasedOnRevision: state.ApplicationRev,
		Command: "reorder_documents", DocumentOrder: duplicateOrder,
	}))
	invalid := decodeResponse(t, runtime.Pump())
	if invalid.OK {
		t.Fatal("duplicate document IDs should not be accepted")
	}
	state = latestStateForTest(t, runtime)
	for index := range beforeInvalid {
		if state.Documents[index].ID != beforeInvalid[index].ID {
			t.Fatalf("invalid reorder mutated authoritative order: before=%+v after=%+v", beforeInvalid, state.Documents)
		}
	}
}

func TestTrashDirtyUsesTypedDecisionWithoutChangingFilesystemOrDocuments(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "note.txt")
	writeFile(t, path, "note")
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)
	trasher := &runtimeTestTrasher{}
	runtime.app.SetTrasher(trasher)

	state := latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 2, BasedOnRevision: state.ApplicationRev,
		Command: "open_path", Path: path,
	}))
	opened := decodeResponse(t, runtime.Pump())
	if !opened.OK {
		t.Fatalf("open response = %+v", opened)
	}
	state = latestStateForTest(t, runtime)
	document := state.Documents[0]
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 3, BasedOnRevision: state.ApplicationRev,
		Command: "replace_document", DocumentID: document.ID, EditorRevision: document.EditorRevision,
		StartByte: 4, EndByte: 4, Replacement: []int{'!'},
	}))
	edited := decodeResponse(t, runtime.Pump())
	if !edited.OK {
		t.Fatalf("edit response = %+v", edited)
	}
	state = latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 4, BasedOnRevision: state.ApplicationRev,
		Command: "trash_path", Path: "note.txt",
	}))
	trash := decodeResponse(t, runtime.Pump())
	if trash.OK || trash.Outcome.Code != "trash_requires_decision" {
		t.Fatalf("dirty trash response = %+v, want typed trash_requires_decision", trash)
	}
	if len(trasher.paths) != 0 || runtime.app.Documents[runtime.app.Active] == nil {
		t.Fatal("dirty trash decision must not invoke the trash adapter or close the open document")
	}
	if _, err := os.Stat(path); err != nil {
		t.Fatalf("dirty trash decision changed the file: %v", err)
	}
}

func TestRuntimeStartsWithPlatformTrashAdapter(t *testing.T) {
	runtime := newStartedRuntime(t, "")
	defer stopRuntime(t, runtime)
	if runtime.app.Trasher == nil {
		t.Fatal("Caliber runtime must install the platform trash adapter")
	}
}

func TestSinglePreviewPromotionSurvivesNextPreviewOpen(t *testing.T) {
	root := t.TempDir()
	first := filepath.Join(root, "first.md")
	second := filepath.Join(root, "second.md")
	writeFile(t, first, "first")
	writeFile(t, second, "second")
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)

	state := latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       91,
		BasedOnRevision: state.ApplicationRev,
		Command:         "open_path",
		Path:            first,
		Disposition:     "preview",
	}))
	opened := decodeResponse(t, runtime.Pump())
	state = latestStateForTest(t, runtime)
	if !opened.OK || len(state.Documents) != 1 || !state.Documents[0].Preview {
		t.Fatalf("first preview open: response=%+v state=%+v", opened, state)
	}

	// Tearing off the only preview tab sends its current one-item order. That
	// explicit tab interaction must pin it even though the order is unchanged.
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       92,
		BasedOnRevision: state.ApplicationRev,
		Command:         "reorder_documents",
		DocumentOrder:   []string{state.Documents[0].ID},
	}))
	promoted := decodeResponse(t, runtime.Pump())
	state = latestStateForTest(t, runtime)
	if !promoted.OK || len(state.Documents) != 1 || state.Documents[0].Preview {
		t.Fatalf("single preview reorder did not pin document: response=%+v state=%+v", promoted, state)
	}

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       93,
		BasedOnRevision: state.ApplicationRev,
		Command:         "open_path",
		Path:            second,
		Disposition:     "preview",
	}))
	secondResponse := decodeResponse(t, runtime.Pump())
	state = latestStateForTest(t, runtime)
	if !secondResponse.OK || len(state.Documents) != 2 || state.Documents[0].Preview || !state.Documents[1].Preview || state.Documents[0].Path != first || state.Documents[1].Path != second {
		t.Fatalf("second preview open did not preserve promoted first document: response=%+v state=%+v", secondResponse, state)
	}
}

func TestLinkedCaliberAPIPointerSurvivesRestart(t *testing.T) {
	runtime := newStartedRuntime(t, "")
	firstAPI := runtime.CaliberAPIPointer()
	firstContext := runtime.CaliberContextPointer()
	if firstAPI == nil || firstContext == nil {
		t.Fatalf("missing Caliber pointers: api=%p context=%p", firstAPI, firstContext)
	}
	stopRuntime(t, runtime)
	if runtime.CaliberAPIPointer() != nil || runtime.CaliberContextPointer() != nil {
		t.Fatal("stopped backend still exposes Caliber pointers")
	}
	restarted := decodeResponse(t, runtime.Start(mustJSON(t, StartRequest{
		Version:   ProtocolVersion,
		RequestID: 5,
	})))
	if !restarted.OK {
		t.Fatalf("restart response = %+v", restarted)
	}
	defer stopRuntime(t, runtime)
	if secondAPI := runtime.CaliberAPIPointer(); secondAPI != firstAPI {
		t.Fatalf("Caliber API pointer changed across restart: %p -> %p", firstAPI, secondAPI)
	}
	if secondContext := runtime.CaliberContextPointer(); secondContext == nil {
		t.Fatalf("Caliber context was not recreated after previous context %p", firstContext)
	}
}

func TestRuntimeRestoresCleanSessionAndRecentWorkspaces(t *testing.T) {
	t.Setenv("SCRATCHPAD_DISABLE_SESSION", "0")
	root := t.TempDir()
	workspacePath := filepath.Join(root, "workspace")
	if err := os.MkdirAll(workspacePath, 0o755); err != nil {
		t.Fatal(err)
	}
	documentPath := filepath.Join(workspacePath, "note.md")
	writeFile(t, documentPath, "first\nsecond\n")
	stateDir := filepath.Join(root, "state")

	first := NewRuntime()
	first.stateDirOverride = stateDir
	started := decodeResponse(t, first.Start(mustJSON(t, StartRequest{
		Version: ProtocolVersion, RequestID: 1, WorkspacePath: workspacePath,
	})))
	if !started.OK {
		t.Fatalf("first start: %+v", started)
	}
	state := latestStateForTest(t, first)
	dispatchForTest(t, first, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 2, BasedOnRevision: state.ApplicationRev,
		Command: "open_path", Path: documentPath,
	}))
	opened := decodeResponse(t, first.Pump())
	if !opened.OK {
		t.Fatalf("open document: %+v", opened)
	}
	state = latestStateForTest(t, first)
	documentID := application.DocumentID(state.Active)
	first.app.Documents[documentID].Editor.SetSelection(2, 8)
	first.app.Views[documentID] = application.ViewState{ScrollY: 96, ScrollInitialized: true, ScrollX: 12, ScrollXInitialized: true}
	stopped := decodeResponse(t, first.Stop(mustJSON(t, StopRequest{
		Version:   ProtocolVersion,
		RequestID: 3,
		Session: &application.SessionView{
			Active: documentID, SidebarWidth: 344, PinnedPaneWidth: 416,
			UI:        application.SessionUI{Focus: "tree", TreePath: "note.md", TreeScrollY: 312},
			Documents: []application.SessionViewDocument{{ID: documentID, Anchor: 2, Cursor: 8, Affinity: 1, ScrollX: 12, ScrollY: 96}},
			Workbench: &application.SessionWorkbench{Version: 1, Arrangement: "review", Panes: []application.SessionPane{
				{Split: "row", Position: 0.25},
				{Views: []application.SessionPaneView{{Kind: "diff"}}},
				{Views: []application.SessionPaneView{{Kind: "editor", Document: documentID, Cursor: 3}}, Focused: true},
			}},
		},
	})))
	if !stopped.OK {
		t.Fatalf("first stop: %+v", stopped)
	}

	second := NewRuntime()
	second.stateDirOverride = stateDir
	started = decodeResponse(t, second.Start(mustJSON(t, StartRequest{Version: ProtocolVersion, RequestID: 4})))
	if !started.OK {
		t.Fatalf("second start: %+v", started)
	}
	defer stopRuntime(t, second)
	state = latestStateForTest(t, second)
	if !state.HasWorkspace || state.WorkspaceRoot != workspacePath || state.Active != string(documentID) || len(state.Documents) != 1 {
		t.Fatalf("restored runtime state = %+v", state)
	}
	if len(state.RecentWorkspaces) != 1 || state.RecentWorkspaces[0] != workspacePath || state.SidebarWidth != 344 || state.PinnedPaneWidth != 416 {
		t.Fatalf("restored workspace metadata = recent %v sidebar %.1f pinned %.1f", state.RecentWorkspaces, state.SidebarWidth, state.PinnedPaneWidth)
	}
	if state.SessionUI.Focus != "tree" || state.SessionUI.TreePath != "note.md" || state.SessionUI.TreeScrollY != 312 {
		t.Fatalf("restored semantic focus = %+v", state.SessionUI)
	}
	if panes := state.SessionWorkbench; panes == nil || panes.Arrangement != "review" || len(panes.Panes) != 3 || panes.Panes[2].Views[0].Document != documentID {
		t.Fatalf("restored panes = %+v", state.SessionWorkbench)
	}
	restored := second.app.Documents[documentID]
	anchor, cursor := restored.Editor.Selection()
	view := second.app.Views[documentID]
	if anchor != 2 || cursor != 8 || restored.Editor.Affinity != 1 || view.ScrollX != 12 || view.ScrollY != 96 || !view.ScrollXInitialized || !view.ScrollInitialized {
		t.Fatalf("restored document state selection=%d:%d affinity=%d view=%+v", anchor, cursor, restored.Editor.Affinity, view)
	}
}

func TestRuntimeExplicitWorkspaceTakesPrecedenceAndKeepsRecentList(t *testing.T) {
	t.Setenv("SCRATCHPAD_DISABLE_SESSION", "0")
	root := t.TempDir()
	firstWorkspace := filepath.Join(root, "first")
	secondWorkspace := filepath.Join(root, "second")
	for _, path := range []string{firstWorkspace, secondWorkspace} {
		if err := os.MkdirAll(path, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	stateDir := filepath.Join(root, "state")
	first := NewRuntime()
	first.stateDirOverride = stateDir
	started := decodeResponse(t, first.Start(mustJSON(t, StartRequest{
		Version: ProtocolVersion, RequestID: 1, WorkspacePath: firstWorkspace,
	})))
	if !started.OK {
		t.Fatalf("first start: %+v", started)
	}
	stopRuntime(t, first)

	second := NewRuntime()
	second.stateDirOverride = stateDir
	started = decodeResponse(t, second.Start(mustJSON(t, StartRequest{
		Version: ProtocolVersion, RequestID: 2, WorkspacePath: secondWorkspace,
	})))
	if !started.OK {
		t.Fatalf("explicit-workspace restart: %+v", started)
	}
	defer stopRuntime(t, second)
	state := latestStateForTest(t, second)
	if !state.HasWorkspace || state.WorkspaceRoot != secondWorkspace || len(state.Documents) != 0 {
		t.Fatalf("explicit workspace should take precedence over restored documents: %+v", state)
	}
	if len(state.RecentWorkspaces) != 2 || state.RecentWorkspaces[0] != secondWorkspace || state.RecentWorkspaces[1] != firstWorkspace {
		t.Fatalf("recent workspaces after explicit restart = %v", state.RecentWorkspaces)
	}
}

func TestRecentWorkspacesPersistWithoutSessionAndSurviveSessionFailure(t *testing.T) {
	t.Setenv("SCRATCHPAD_DISABLE_SESSION", "1")
	t.Setenv("SCRATCHPAD_DISABLE_RECOVERY", "1")
	root := t.TempDir()
	firstWorkspace := filepath.Join(root, "first")
	secondWorkspace := filepath.Join(root, "second")
	for _, path := range []string{firstWorkspace, secondWorkspace} {
		if err := os.MkdirAll(path, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	stateDir := filepath.Join(root, "state")
	recentPath := filepath.Join(stateDir, "recent-workspaces.json")
	if err := application.SaveRecentWorkspaces(recentPath, []string{firstWorkspace}); err != nil {
		t.Fatalf("seed recent workspace history: %v", err)
	}

	first := NewRuntime()
	first.stateDirOverride = stateDir
	started := decodeResponse(t, first.Start(mustJSON(t, StartRequest{Version: ProtocolVersion, RequestID: 1})))
	if !started.OK {
		t.Fatalf("start with session restoration disabled: %+v", started)
	}
	state := latestStateForTest(t, first)
	if state.HasWorkspace || len(state.RecentWorkspaces) != 1 || state.RecentWorkspaces[0] != firstWorkspace {
		t.Fatalf("session-disabled start state = workspace %q, recents %v", state.WorkspaceRoot, state.RecentWorkspaces)
	}
	dispatchForTest(t, first, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 2, BasedOnRevision: state.ApplicationRev,
		Command: "open_path", Path: secondWorkspace,
	}))
	opened := decodeResponse(t, first.Pump())
	if !opened.OK {
		t.Fatalf("open recent workspace path: %+v", opened)
	}
	persisted, err := application.LoadRecentWorkspaces(recentPath)
	if err != nil || len(persisted) != 2 || persisted[0] != secondWorkspace || persisted[1] != firstWorkspace {
		t.Fatalf("history immediately after workspace open = %v, %v", persisted, err)
	}
	stopRuntime(t, first)

	// A damaged session must not erase the independently committed history.
	if err := os.WriteFile(filepath.Join(stateDir, "session.json"), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("SCRATCHPAD_DISABLE_SESSION", "0")
	second := NewRuntime()
	second.stateDirOverride = stateDir
	started = decodeResponse(t, second.Start(mustJSON(t, StartRequest{Version: ProtocolVersion, RequestID: 3})))
	if !started.OK {
		t.Fatalf("start with corrupt session: %+v", started)
	}
	state = latestStateForTest(t, second)
	if state.HasWorkspace || len(state.RecentWorkspaces) != 2 || state.RecentWorkspaces[0] != secondWorkspace || state.RecentWorkspaces[1] != firstWorkspace {
		t.Fatalf("corrupt-session fallback state = workspace %q, recents %v", state.WorkspaceRoot, state.RecentWorkspaces)
	}
	if !strings.Contains(state.StartupNotice, "Could not fully restore the previous session") {
		t.Fatalf("corrupt session was not surfaced in startup notice: %q", state.StartupNotice)
	}
	dispatchForTest(t, second, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 4, BasedOnRevision: state.ApplicationRev,
		Command: "clear_recent_workspaces",
	}))
	cleared := decodeResponse(t, second.Pump())
	if !cleared.OK {
		t.Fatalf("clear recent workspaces: %+v", cleared)
	}
	if paths, err := application.LoadRecentWorkspaces(recentPath); err != nil || len(paths) != 0 {
		t.Fatalf("persisted history after clear = %v, %v", paths, err)
	}
	stopRuntime(t, second)

	// Even if an older session copy reappears, the standalone cleared list wins.
	legacy := application.New(nil)
	legacy.SetRecentWorkspaces([]string{firstWorkspace})
	if err := legacy.SaveSession(filepath.Join(stateDir, "session.json")); err != nil {
		t.Fatalf("write legacy session history: %v", err)
	}
	third := NewRuntime()
	third.stateDirOverride = stateDir
	started = decodeResponse(t, third.Start(mustJSON(t, StartRequest{Version: ProtocolVersion, RequestID: 5})))
	if !started.OK {
		t.Fatalf("start after clearing history: %+v", started)
	}
	state = latestStateForTest(t, third)
	if len(state.RecentWorkspaces) != 0 {
		t.Fatalf("cleared history was resurrected from session: %v", state.RecentWorkspaces)
	}
	stopRuntime(t, third)
}

func TestRecentWorkspacesMigrateAndPreserveUnreadableHistory(t *testing.T) {
	t.Setenv("SCRATCHPAD_DISABLE_SESSION", "0")
	t.Setenv("SCRATCHPAD_DISABLE_RECOVERY", "1")
	root := t.TempDir()
	workspacePath := filepath.Join(root, "workspace")
	if err := os.MkdirAll(workspacePath, 0o755); err != nil {
		t.Fatal(err)
	}
	stateDir := filepath.Join(root, "state")
	legacy := application.New(nil)
	legacy.SetRecentWorkspaces([]string{workspacePath})
	if err := legacy.SaveSession(filepath.Join(stateDir, "session.json")); err != nil {
		t.Fatalf("save legacy session: %v", err)
	}

	// When there is no standalone history, migrate the compatible session copy.
	migrated := NewRuntime()
	migrated.stateDirOverride = stateDir
	started := decodeResponse(t, migrated.Start(mustJSON(t, StartRequest{Version: ProtocolVersion, RequestID: 1})))
	if !started.OK {
		t.Fatalf("start with legacy session history: %+v", started)
	}
	paths, err := application.LoadRecentWorkspaces(filepath.Join(stateDir, "recent-workspaces.json"))
	if err != nil || len(paths) != 1 || paths[0] != workspacePath {
		t.Fatalf("migrated recent workspace history = %v, %v", paths, err)
	}
	stopRuntime(t, migrated)

	// An invalid standalone file is preserved; valid legacy history remains a
	// fallback until the user explicitly chooses Clear Recent.
	recentPath := filepath.Join(stateDir, "recent-workspaces.json")
	corrupt := []byte(`{"version":99,"paths":[]}`)
	if err := os.WriteFile(recentPath, corrupt, 0o600); err != nil {
		t.Fatal(err)
	}
	blocked := NewRuntime()
	blocked.stateDirOverride = stateDir
	started = decodeResponse(t, blocked.Start(mustJSON(t, StartRequest{Version: ProtocolVersion, RequestID: 2})))
	if !started.OK {
		t.Fatalf("start with unsupported recent-history version: %+v", started)
	}
	state := latestStateForTest(t, blocked)
	if len(state.RecentWorkspaces) != 1 || state.RecentWorkspaces[0] != workspacePath {
		t.Fatalf("session fallback history = %v", state.RecentWorkspaces)
	}
	if !strings.Contains(state.StartupNotice, "Could not read recent workspace history") {
		t.Fatalf("unsupported recent history was not surfaced: %q", state.StartupNotice)
	}
	unchanged, err := os.ReadFile(recentPath)
	if err != nil || string(unchanged) != string(corrupt) {
		t.Fatalf("unsupported file changed during startup: %q, %v", unchanged, err)
	}
	dispatchForTest(t, blocked, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 3, BasedOnRevision: state.ApplicationRev,
		Command: "clear_recent_workspaces",
	}))
	cleared := decodeResponse(t, blocked.Pump())
	if !cleared.OK {
		t.Fatalf("clear unsupported recent history: %+v", cleared)
	}
	paths, err = application.LoadRecentWorkspaces(recentPath)
	if err != nil || len(paths) != 0 {
		t.Fatalf("explicit clear did not replace unsupported history: %v, %v", paths, err)
	}
	stopRuntime(t, blocked)
}

func TestRuntimeMissingSavedWorkspaceDoesNotAbortLaunch(t *testing.T) {
	t.Setenv("SCRATCHPAD_DISABLE_SESSION", "0")
	t.Setenv("SCRATCHPAD_DISABLE_RECOVERY", "1")
	root := t.TempDir()
	missingWorkspace := filepath.Join(root, "deleted-workspace")
	stateDir := filepath.Join(root, "state")
	legacy := application.New(nil)
	legacy.SetRecentWorkspaces([]string{missingWorkspace})
	legacy.Workspace.Root = missingWorkspace
	legacy.HasWorkspace = true
	if err := legacy.SaveSession(filepath.Join(stateDir, "session.json")); err != nil {
		t.Fatalf("save session pointing to missing workspace: %v", err)
	}
	saved, err := application.LoadSession(filepath.Join(stateDir, "session.json"))
	if err != nil || saved.Workspace != missingWorkspace {
		t.Fatalf("saved missing-workspace fixture = %+v, %v", saved, err)
	}

	runtime := NewRuntime()
	runtime.stateDirOverride = stateDir
	started := decodeResponse(t, runtime.Start(mustJSON(t, StartRequest{Version: ProtocolVersion, RequestID: 1})))
	if !started.OK || started.Lifecycle != lifecycleRunning {
		t.Fatalf("missing workspace should not abort launch: %+v", started)
	}
	defer stopRuntime(t, runtime)
	state := latestStateForTest(t, runtime)
	if state.HasWorkspace {
		t.Fatalf("missing workspace was restored as active: %q", state.WorkspaceRoot)
	}
	if len(state.RecentWorkspaces) != 1 || state.RecentWorkspaces[0] != missingWorkspace {
		t.Fatalf("missing workspace should remain available as recent history: %v", state.RecentWorkspaces)
	}
	if !strings.Contains(state.StartupNotice, "Could not fully restore the previous session") {
		t.Fatalf("missing workspace failure was not surfaced: state=%+v", state)
	}
}

func TestLeaseAccountingRejectsCallAfterRelease(t *testing.T) {
	runtime := newStartedRuntime(t, "")
	defer stopRuntime(t, runtime)
	lease, err := runtime.AcquireLatestState()
	if err != nil {
		t.Fatalf("acquire state: %v", err)
	}
	if err := runtime.ReleaseState(&lease); err != nil {
		t.Fatalf("release state: %v", err)
	}
	if err := runtime.ReleaseState(&lease); err == nil {
		t.Fatal("double state release was accepted")
	}
	if err := runtime.NoteStateLeaseReleased(); err == nil {
		t.Fatal("double lease release was accepted")
	}
}

func TestResourceLeaseAccountingRejectsShutdownAndDoubleRelease(t *testing.T) {
	runtime := newStartedRuntime(t, "")
	resourceID, generation, err := runtime.caliber.publishResource([]byte("resource"))
	if err != nil {
		t.Fatalf("publish resource: %v", err)
	}
	if err := runtime.NoteResourceLeaseAcquired(); err != nil {
		t.Fatalf("acquire resource lease: %v", err)
	}
	refused := decodeResponse(t, runtime.Stop(mustJSON(t, StopRequest{
		Version:   ProtocolVersion,
		RequestID: 17,
	})))
	if refused.OK || refused.Outcome.Code != "outstanding_resource_leases" || refused.Lifecycle != lifecycleRunning {
		t.Fatalf("stop with resource lease response = %+v", refused)
	}
	if err := runtime.NoteResourceLeaseReleased(); err != nil {
		t.Fatalf("release resource lease: %v", err)
	}
	if err := runtime.NoteResourceLeaseReleased(); err == nil {
		t.Fatal("double resource lease release was accepted")
	}
	if err := runtime.caliber.releaseResourceOwner(resourceID, generation); err != nil {
		t.Fatalf("release resource owner: %v", err)
	}
	stopRuntime(t, runtime)
}

func TestRequestIDsAreNumericAndCorrelated(t *testing.T) {
	runtime := newStartedRuntime(t, "")
	defer stopRuntime(t, runtime)
	request := CommandRequest{Version: ProtocolVersion, RequestID: 42, Command: "snapshot"}
	dispatchForTest(t, runtime, mustJSON(t, request))
	response := decodeResponse(t, runtime.Pump())
	if !response.OK || response.RequestID != request.RequestID {
		t.Fatalf("response = %+v, want request_id %d", response, request.RequestID)
	}
}

func TestSemanticViewCommandsValidateModeAndBoundedWindow(t *testing.T) {
	valid := []byte(`{"version":1,"request_id":7,"command":"set_view_density","document_id":"doc","view_density":"outline"}`)
	request, response, ok := decodeCommandRequest(valid, lifecycleRunning)
	if !ok || response.OK || request.ViewDensity != "outline" {
		t.Fatalf("valid set_view_density decode = request %+v, response %+v, ok=%v", request, response, ok)
	}
	for _, input := range []string{
		`{"version":1,"request_id":8,"command":"set_view_density","document_id":"doc","view_density":"tiny"}`,
		`{"version":1,"request_id":9,"command":"read_view_window","document_id":"doc","projection_first":0,"projection_limit":257}`,
	} {
		_, rejected, accepted := decodeCommandRequest([]byte(input), lifecycleRunning)
		if accepted || rejected.OK {
			t.Errorf("invalid semantic view command accepted: %s", input)
		}
	}
}

func TestSemanticViewCommandsReturnRevisionTaggedSourceExcerpts(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "outline.md")
	source := "# First\n\nOpening text.\n\n## Second\n\nMore text.\n"
	writeFile(t, path, source)
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)

	state := latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 71, BasedOnRevision: state.ApplicationRev,
		Command: "open_path", Path: path,
	}))
	opened := decodeResponse(t, runtime.Pump())
	if !opened.OK {
		t.Fatalf("open document = %+v", opened)
	}
	state = latestStateForTest(t, runtime)
	if len(state.Documents) != 1 {
		t.Fatalf("opened state has %d documents", len(state.Documents))
	}
	documentID := state.Documents[0].ID
	doc := runtime.app.Documents[application.DocumentID(documentID)]
	if doc == nil {
		t.Fatal("opened document is missing")
	}
	doc.Editor.SetSelection(3, 5)
	deadline := time.Now().Add(3 * time.Second)
	for !doc.DerivedCurrent() && time.Now().Before(deadline) {
		runtime.app.PollDerived(time.Now())
		time.Sleep(time.Millisecond)
	}
	if !doc.DerivedCurrent() {
		t.Fatal("Markdown analysis did not become current")
	}

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 72, BasedOnRevision: state.ApplicationRev,
		Command: "set_view_density", DocumentID: documentID, ViewDensity: string(application.ViewDensityOutline),
	}))
	changed := decodeResponse(t, runtime.Pump())
	if !changed.OK {
		t.Fatalf("set outline mode = %+v", changed)
	}
	state = latestStateForTest(t, runtime)
	if state.Documents[0].ViewDensity != string(application.ViewDensityOutline) {
		t.Fatalf("published view density = %q", state.Documents[0].ViewDensity)
	}
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 73, BasedOnRevision: state.ApplicationRev,
		Command: "read_view_window", DocumentID: documentID, ProjectionFirst: 0, ProjectionLimit: 1,
	}))
	read := decodeResponse(t, runtime.Pump())
	window := read.SemanticViewWindow
	if !read.OK || window == nil || !window.Ready || !window.Supported || window.Mode != string(application.ViewDensityOutline) {
		t.Fatalf("semantic view response = %+v", read)
	}
	if window.Revision != state.Documents[0].EditorRevision || window.Total != 2 || len(window.Segments) != 1 {
		t.Fatalf("bounded semantic window = %+v", window)
	}
	segment := window.Segments[0]
	if segment.Status != string(application.ProjectionCurrent) || segment.SourceRevision != window.Revision || segment.Text != "# First" || segment.EndByte <= segment.StartByte {
		t.Fatalf("source-mapped outline segment = %+v", segment)
	}
	anchor, cursor := doc.Editor.Selection()
	if anchor != 3 || cursor != 5 || string(doc.Editor.Buffer.Text()) != source {
		t.Fatalf("projection changed source/editor state: selection=%d:%d source=%q", anchor, cursor, doc.Editor.Buffer.Text())
	}
}

func TestMalformedOversizedAndPathValidation(t *testing.T) {
	runtime := newStartedRuntime(t, "")
	defer stopRuntime(t, runtime)

	dispatchForTest(t, runtime, []byte("{"))
	malformed := decodeResponse(t, runtime.Pump())
	if malformed.OK || malformed.Outcome.Code != "malformed_json" {
		t.Fatalf("malformed response = %+v", malformed)
	}

	oversized := bytes.Repeat([]byte("x"), MaxInputBytes+1)
	if err := runtime.caliber.dispatch(oversized); err == nil || !strings.Contains(err.Error(), "limit_exceeded") {
		t.Fatalf("oversized Caliber dispatch error = %v", err)
	}

	dispatchForTest(t, runtime, []byte{0xff, 0xfe})
	invalidUTF8 := decodeResponse(t, runtime.Pump())
	if invalidUTF8.OK || invalidUTF8.Outcome.Code != "invalid_utf8" {
		t.Fatalf("invalid UTF-8 response = %+v", invalidUTF8)
	}

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:   ProtocolVersion,
		RequestID: 6,
		Command:   "open_path",
		Path:      "bad\ufffdpath",
	}))
	badPath := decodeResponse(t, runtime.Pump())
	if badPath.OK || badPath.Outcome.Code != "invalid_path" {
		t.Fatalf("bad path response = %+v", badPath)
	}
}

func TestVisibleLinesAreBoundedImmutableResource(t *testing.T) {
	workspace := t.TempDir()
	path := filepath.Join(workspace, "large.txt")
	content := strings.Repeat(strings.Repeat("x", 400)+"\n", 26_150)
	writeFile(t, path, content)
	if len(content) < 10*1024*1024 {
		t.Fatalf("large-window fixture is only %d bytes", len(content))
	}

	runtime := newStartedRuntime(t, workspace)
	defer stopRuntime(t, runtime)
	state := latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       18,
		BasedOnRevision: state.ApplicationRev,
		Command:         "open_path",
		Path:            path,
	}))
	opened := decodeResponse(t, runtime.Pump())
	state = latestStateForTest(t, runtime)
	if !opened.OK || len(state.Documents) != 1 {
		t.Fatalf("open response = %+v, state = %+v", opened, state)
	}
	documentID := state.Documents[0].ID
	document := runtime.app.Documents[application.DocumentID(documentID)]
	if document == nil {
		t.Fatal("opened document is missing from the application")
	}
	if state.Documents[0].LineCount != uint64(document.Editor.Buffer.LineCount()) {
		t.Fatalf("published line count = %d, document buffer line count = %d", state.Documents[0].LineCount, document.Editor.Buffer.LineCount())
	}
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       19,
		BasedOnRevision: state.ApplicationRev,
		Command:         "read_visible_lines",
		DocumentID:      documentID,
		StartLine:       10,
		MaxLines:        MaxVisibleLines,
		MaxBytes:        1024,
	}))
	response := decodeResponse(t, runtime.Pump())
	descriptor := response.Resource
	if !response.OK || descriptor == nil || descriptor.ResourceID == 0 || descriptor.Generation == 0 {
		t.Fatalf("visible resource response = %+v", response)
	}
	if descriptor.DocumentID != documentID || descriptor.ApplicationRev != state.ApplicationRev || descriptor.EditorRevision != state.Documents[0].EditorRevision {
		t.Fatalf("visible resource identity = %+v, state = %+v", descriptor, state)
	}
	if descriptor.ByteLen == 0 || descriptor.ByteLen > MaxVisibleBytes || !descriptor.Truncated {
		t.Fatalf("visible resource bounds = %+v", descriptor)
	}
	resource, err := runtime.caliber.readResourceCopy(descriptor.ResourceID, descriptor.Generation)
	if err != nil {
		t.Fatalf("map visible resource: %v", err)
	}
	if len(resource) != visibleSliceHeaderBytes+int(descriptor.ByteLen) {
		t.Fatalf("mapped resource length = %d, descriptor = %d", len(resource), descriptor.ByteLen)
	}
	if string(resource[:4]) != "SPVS" || binary.LittleEndian.Uint32(resource[4:8]) != VisibleSliceSchemaV1 {
		t.Fatalf("visible resource header = %q schema=%d", resource[:4], binary.LittleEndian.Uint32(resource[4:8]))
	}
	if got := binary.LittleEndian.Uint64(resource[8:16]); got != descriptor.ApplicationRev {
		t.Fatalf("resource application revision = %d, response = %d", got, descriptor.ApplicationRev)
	}
	if got := binary.LittleEndian.Uint64(resource[16:24]); got != descriptor.EditorRevision {
		t.Fatalf("resource editor revision = %d, response = %d", got, descriptor.EditorRevision)
	}
	if got := binary.LittleEndian.Uint64(resource[24:32]); got != descriptor.StartLine || binary.LittleEndian.Uint64(resource[32:40]) != descriptor.EndLine {
		t.Fatalf("resource line range does not match response: start=%d end=%d response=%+v", got, binary.LittleEndian.Uint64(resource[32:40]), descriptor)
	}
	if got := binary.LittleEndian.Uint32(resource[44:48]); got != uint32(descriptor.ByteLen) {
		t.Fatalf("resource payload length = %d, response = %d", got, descriptor.ByteLen)
	}
	if binary.LittleEndian.Uint32(resource[40:44])&1 == 0 {
		t.Fatal("bounded large-document resource was not marked truncated")
	}
	if len(resource) >= len(content) {
		t.Fatalf("visible resource unexpectedly contains whole document: %d >= %d", len(resource), len(content))
	}
	if !bytes.Contains(resource[visibleSliceHeaderBytes:], []byte("xxxxxxxx")) {
		t.Fatalf("visible resource did not contain line bytes")
	}
	if err := runtime.caliber.releaseResourceOwner(descriptor.ResourceID, descriptor.Generation); err != nil {
		t.Fatalf("release visible resource owner: %v", err)
	}
	if _, err := runtime.caliber.readResourceCopy(descriptor.ResourceID, descriptor.Generation); err == nil {
		t.Fatal("released visible resource remained mappable")
	}
}

func TestVisibleLineRequestsRejectInvalidBounds(t *testing.T) {
	runtime := newStartedRuntime(t, "")
	defer stopRuntime(t, runtime)
	for requestID, request := range map[uint64]CommandRequest{
		20: {Version: ProtocolVersion, RequestID: 20, Command: "read_visible_lines", DocumentID: "doc", MaxLines: MaxVisibleLines + 1, MaxBytes: 1},
		21: {Version: ProtocolVersion, RequestID: 21, Command: "read_visible_lines", DocumentID: "doc", MaxLines: 1, MaxBytes: MaxVisibleBytes + 1},
		22: {Version: ProtocolVersion, RequestID: 22, Command: "read_visible_lines", DocumentID: "doc", MaxLines: 0, MaxBytes: 1},
	} {
		request.RequestID = requestID
		dispatchForTest(t, runtime, mustJSON(t, request))
		response := decodeResponse(t, runtime.Pump())
		if response.OK || response.Outcome.Code != "invalid_visible_range" {
			t.Fatalf("invalid visible request %+v response = %+v", request, response)
		}
	}
}

func TestReadVisibleSingleLineKeepsLineChunkMetadataEmpty(t *testing.T) {
	workspace := t.TempDir()
	path := filepath.Join(workspace, "lines.txt")
	writeFile(t, path, "abc\nsecond\n")

	runtime := newStartedRuntime(t, workspace)
	defer stopRuntime(t, runtime)
	state := latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 30, BasedOnRevision: state.ApplicationRev,
		Command: "open_path", Path: path,
	}))
	opened := decodeResponse(t, runtime.Pump())
	state = latestStateForTest(t, runtime)
	if !opened.OK || len(state.Documents) != 1 {
		t.Fatalf("open response = %+v, state = %+v", opened, state)
	}

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 31, BasedOnRevision: state.ApplicationRev,
		Command: "read_visible_lines", DocumentID: state.Documents[0].ID,
		StartLine: 0, MaxLines: 1, MaxBytes: 64,
	}))
	response := decodeResponse(t, runtime.Pump())
	if !response.OK || response.Resource == nil {
		t.Fatalf("single-line read response = %+v", response)
	}
	descriptor := response.Resource
	if descriptor.ByteLen != 4 || descriptor.LineByteLength != 0 ||
		descriptor.StartLine != 0 || descriptor.EndLine != 1 || !descriptor.Truncated {
		t.Fatalf("single-line descriptor = %+v", descriptor)
	}
	resource, err := runtime.caliber.readResourceCopy(descriptor.ResourceID, descriptor.Generation)
	if err != nil {
		t.Fatalf("map single-line resource: %v", err)
	}
	if got := string(resource[visibleSliceHeaderBytes:]); got != "abc\n" {
		t.Fatalf("single-line resource payload = %q, want %q", got, "abc\n")
	}
	if err := runtime.caliber.releaseResourceOwner(descriptor.ResourceID, descriptor.Generation); err != nil {
		t.Fatalf("release single-line resource owner: %v", err)
	}
}

func TestReadVisibleLongLineAsAnchoredBoundedChunks(t *testing.T) {
	workspace := t.TempDir()
	path := filepath.Join(workspace, "long-line.txt")
	content := bytes.Repeat([]byte("a"), 2*1024*1024)
	writeFile(t, path, string(content))

	runtime := newStartedRuntime(t, workspace)
	defer stopRuntime(t, runtime)
	state := latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 40, BasedOnRevision: state.ApplicationRev,
		Command: "open_path", Path: path,
	}))
	opened := decodeResponse(t, runtime.Pump())
	state = latestStateForTest(t, runtime)
	if !opened.OK || len(state.Documents) != 1 || state.Documents[0].LineCount != 1 {
		t.Fatalf("open long-line response = %+v, state = %+v", opened, state)
	}
	documentID := state.Documents[0].ID

	read := func(requestID, anchor uint64) ResourceDescriptor {
		t.Helper()
		dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
			Version: ProtocolVersion, RequestID: requestID, BasedOnRevision: state.ApplicationRev,
			Command: "read_visible_lines", DocumentID: documentID,
			StartLine: 0, AnchorByte: anchor, MaxLines: 1, MaxBytes: MaxVisibleBytes,
		}))
		response := decodeResponse(t, runtime.Pump())
		if !response.OK || response.Resource == nil {
			t.Fatalf("read long-line window at byte %d = %+v", anchor, response)
		}
		return *response.Resource
	}
	check := func(descriptor ResourceDescriptor, wantStart int, wantTruncated bool) []byte {
		t.Helper()
		if descriptor.StartByte != uint64(wantStart) || descriptor.LineByteLength != uint64(len(content)) || descriptor.EndLine != 1 || descriptor.ByteLen > MaxVisibleLineChunkBytes || descriptor.Truncated != wantTruncated {
			t.Fatalf("long-line resource descriptor = %+v", descriptor)
		}
		resource, err := runtime.caliber.readResourceCopy(descriptor.ResourceID, descriptor.Generation)
		if err != nil {
			t.Fatalf("map long-line resource: %v", err)
		}
		if len(resource) != visibleSliceHeaderBytes+int(descriptor.ByteLen) || string(resource[:4]) != "SPVS" {
			t.Fatalf("invalid SPVS resource length/header: %d, %+v", len(resource), descriptor)
		}
		if !bytes.Equal(resource[visibleSliceHeaderBytes:], content[wantStart:wantStart+int(descriptor.ByteLen)]) {
			t.Fatal("long-line chunk did not preserve exact source bytes")
		}
		if err := runtime.caliber.releaseResourceOwner(descriptor.ResourceID, descriptor.Generation); err != nil {
			t.Fatalf("release long-line resource owner: %v", err)
		}
		return resource[visibleSliceHeaderBytes:]
	}

	first := read(41, 0)
	firstBytes := check(first, 0, true)
	if len(firstBytes) != MaxVisibleLineChunkBytes {
		t.Fatalf("first long-line chunk length = %d", len(firstBytes))
	}
	secondStart := int(first.ByteLen) - 64
	second := read(42, uint64(secondStart))
	secondBytes := check(second, secondStart, true)
	if len(secondBytes) != MaxVisibleLineChunkBytes {
		t.Fatalf("second long-line chunk length = %d", len(secondBytes))
	}
	lastStart := len(content) - 128
	last := read(43, uint64(lastStart))
	lastBytes := check(last, lastStart, false)
	if len(lastBytes) != 128 {
		t.Fatalf("last long-line chunk length = %d, want 128", len(lastBytes))
	}
}

func TestReadVisibleLineChunkPreservesCRLFAndTerminalCarriageReturn(t *testing.T) {
	for _, test := range []struct {
		name           string
		terminator     []byte
		wantLineLength int
		wantEndOffset  int
	}{
		{name: "CRLF terminator", terminator: []byte{'\r', '\n'}, wantLineLength: MaxVisibleLineChunkBytes + 257, wantEndOffset: MaxVisibleLineChunkBytes + 257},
		{name: "terminal lone CR is content", terminator: []byte{'\r'}, wantLineLength: MaxVisibleLineChunkBytes + 258, wantEndOffset: MaxVisibleLineChunkBytes + 258},
	} {
		t.Run(test.name, func(t *testing.T) {
			workspace := t.TempDir()
			path := filepath.Join(workspace, "line.txt")
			prefix := bytes.Repeat([]byte("a"), MaxVisibleLineChunkBytes+257)
			content := append(append([]byte(nil), prefix...), test.terminator...)
			writeFile(t, path, string(content))

			runtime := newStartedRuntime(t, workspace)
			defer stopRuntime(t, runtime)
			state := latestStateForTest(t, runtime)
			dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
				Version: ProtocolVersion, RequestID: 140, BasedOnRevision: state.ApplicationRev,
				Command: "open_path", Path: path,
			}))
			opened := decodeResponse(t, runtime.Pump())
			state = latestStateForTest(t, runtime)
			if !opened.OK || len(state.Documents) != 1 {
				t.Fatalf("open response = %+v, state = %+v", opened, state)
			}

			anchor := len(prefix) - 32
			dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
				Version: ProtocolVersion, RequestID: 141, BasedOnRevision: state.ApplicationRev,
				Command: "read_visible_lines", DocumentID: state.Documents[0].ID,
				StartLine: 0, AnchorByte: uint64(anchor), MaxLines: 1, MaxBytes: MaxVisibleBytes,
			}))
			response := decodeResponse(t, runtime.Pump())
			if !response.OK || response.Resource == nil {
				t.Fatalf("read line chunk = %+v", response)
			}
			descriptor := response.Resource
			if descriptor.StartByte != uint64(anchor) || descriptor.LineByteLength != uint64(test.wantLineLength) || descriptor.EndLine != 1 || descriptor.Truncated {
				t.Fatalf("line chunk descriptor = %+v", descriptor)
			}
			resource, err := runtime.caliber.readResourceCopy(descriptor.ResourceID, descriptor.Generation)
			if err != nil {
				t.Fatalf("map line chunk resource: %v", err)
			}
			want := content[anchor:test.wantEndOffset]
			if !bytes.Equal(resource[visibleSliceHeaderBytes:], want) {
				t.Fatalf("line chunk payload = %q, want exact source bytes %q", resource[visibleSliceHeaderBytes:], want)
			}
			if err := runtime.caliber.releaseResourceOwner(descriptor.ResourceID, descriptor.Generation); err != nil {
				t.Fatalf("release line chunk resource: %v", err)
			}
		})
	}
}

func TestReplaceDocumentIsRevisionedAndAcknowledged(t *testing.T) {
	workspace := t.TempDir()
	path := filepath.Join(workspace, "edit.txt")
	writeFile(t, path, "hello\nworld\n")

	runtime := newStartedRuntime(t, workspace)
	defer stopRuntime(t, runtime)
	state := latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       30,
		BasedOnRevision: state.ApplicationRev,
		Command:         "open_path",
		Path:            path,
	}))
	opened := decodeResponse(t, runtime.Pump())
	if !opened.OK {
		t.Fatalf("open response = %+v", opened)
	}
	state = latestStateForTest(t, runtime)
	id := state.Active
	if len(state.Documents) != 1 || state.Documents[0].EditorRevision != 0 {
		t.Fatalf("opened state = %+v", state)
	}

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       31,
		BasedOnRevision: state.ApplicationRev,
		Command:         "replace_document",
		DocumentID:      string(id),
		EditorRevision:  state.Documents[0].EditorRevision,
		StartByte:       5,
		EndByte:         5,
		Replacement:     []int{' ', 'x'},
	}))
	edited := decodeResponse(t, runtime.Pump())
	if !edited.OK || edited.Edit == nil {
		t.Fatalf("edit response = %+v", edited)
	}
	if edited.RequestID != 31 || edited.Edit.DocumentID != string(id) || edited.Edit.EditorRevision != 1 || edited.Edit.StartByte != 5 || edited.Edit.NewEndByte != 7 {
		t.Fatalf("edit acknowledgement = %+v", edited.Edit)
	}
	state = latestStateForTest(t, runtime)
	if !state.Documents[0].Dirty || state.Documents[0].EditorRevision != 1 {
		t.Fatalf("edited state = %+v", state.Documents[0])
	}

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       32,
		BasedOnRevision: state.ApplicationRev,
		Command:         "replace_document",
		DocumentID:      string(id),
		EditorRevision:  0,
		StartByte:       0,
		EndByte:         0,
		Replacement:     []int{'x'},
	}))
	stale := decodeResponse(t, runtime.Pump())
	if stale.OK || stale.RequestID != 32 || stale.Outcome.Code != "stale_editor_revision" {
		t.Fatalf("stale edit response = %+v", stale)
	}

	state = latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       33,
		BasedOnRevision: state.ApplicationRev,
		Command:         "save_document",
		DocumentID:      string(id),
	}))
	saved := decodeResponse(t, runtime.Pump())
	if !saved.OK {
		t.Fatalf("save response = %+v", saved)
	}
	savedBytes, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read saved bytes: %v", err)
	}
	if got := string(savedBytes); got != "hello x\nworld\n" {
		t.Fatalf("saved bytes = %q", got)
	}
}

func TestReplaceDocumentRejectsStaleDocumentInstance(t *testing.T) {
	workspace := t.TempDir()
	path := filepath.Join(workspace, "edit.txt")
	writeFile(t, path, "hello")

	runtime := newStartedRuntime(t, workspace)
	defer stopRuntime(t, runtime)
	state := latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 40, BasedOnRevision: state.ApplicationRev,
		Command: "open_path", Path: path,
	}))
	opened := decodeResponse(t, runtime.Pump())
	if !opened.OK {
		t.Fatalf("open response = %+v", opened)
	}
	state = latestStateForTest(t, runtime)
	if len(state.Documents) != 1 || state.Documents[0].InstanceID == 0 {
		t.Fatalf("opened document identity = %+v", state.Documents)
	}
	document := state.Documents[0]
	staleInstance := document.InstanceID + 1
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 41, BasedOnRevision: state.ApplicationRev,
		Command: "replace_document", DocumentID: document.ID, SourceInstance: staleInstance,
		EditorRevision: document.EditorRevision, StartByte: 0, EndByte: 5, Replacement: []int{'n', 'e', 'w'},
	}))
	rejected := decodeResponse(t, runtime.Pump())
	if rejected.OK || rejected.Outcome.Code != "stale_document_instance" {
		t.Fatalf("stale-instance edit response = %+v, want stale_document_instance", rejected)
	}
	visible := runtime.app.Documents[application.DocumentID(document.ID)].Editor.Buffer.Text()
	if string(visible) != "hello" {
		t.Fatalf("stale-instance edit changed source to %q", visible)
	}
	if _, err := runtime.readVisibleLines(CommandRequest{
		DocumentID: document.ID, SourceInstance: staleInstance, StartLine: 0, MaxLines: 1, MaxBytes: 4096,
	}); err == nil {
		t.Fatal("visible-window read from a stale document instance unexpectedly succeeded")
	}
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 42, BasedOnRevision: state.ApplicationRev,
		Command: "replace_document", DocumentID: document.ID, SourceInstance: document.InstanceID,
		EditorRevision: document.EditorRevision, StartByte: 0, EndByte: 5, Replacement: []int{'w', 'o', 'r', 'l', 'd'},
	}))
	accepted := decodeResponse(t, runtime.Pump())
	if !accepted.OK || accepted.Edit == nil || accepted.Edit.SourceInstance != document.InstanceID {
		t.Fatalf("edit acknowledgement did not return the authoritative document instance: %+v", accepted)
	}
}

func TestReplaceDocumentAcknowledgementSurvivesUndoBranchAtOldRevision(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "branch.txt")
	writeFile(t, path, "one beta gamma")
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)

	state := latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 401,
		BasedOnRevision: state.ApplicationRev,
		Command:         "open_path", Path: path,
	}))
	opened := decodeResponse(t, runtime.Pump())
	if !opened.OK {
		t.Fatalf("open response = %+v", opened)
	}
	state = latestStateForTest(t, runtime)
	id := state.Active
	if len(state.Documents) != 1 || state.Documents[0].EditorRevision != 0 {
		t.Fatalf("opened state = %+v", state)
	}

	applyDelete := func(requestID, revision uint64, start, end, before, after uint64) Response {
		t.Helper()
		state := latestStateForTest(t, runtime)
		if state.Documents[0].EditorRevision != revision {
			t.Fatalf("pre-edit state revision = %d, want %d", state.Documents[0].EditorRevision, revision)
		}
		dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
			Version: ProtocolVersion, RequestID: requestID,
			BasedOnRevision:   state.ApplicationRev,
			Command:           "replace_document",
			DocumentID:        string(id),
			EditorRevision:    revision,
			StartByte:         start,
			EndByte:           end,
			HasSelectionState: true,
			BeforeAnchorByte:  before,
			BeforeCursorByte:  before,
			AfterAnchorByte:   after,
			AfterCursorByte:   after,
		}))
		return decodeResponse(t, runtime.Pump())
	}

	first := applyDelete(402, 0, 9, 14, 14, 9)
	if !first.OK || first.Edit == nil || first.Edit.EditorRevision != 1 {
		t.Fatalf("first delete response = %+v", first)
	}
	second := applyDelete(403, 1, 4, 9, 9, 4)
	if !second.OK || second.Edit == nil || second.Edit.EditorRevision != 2 {
		t.Fatalf("second delete response = %+v", second)
	}

	for index, wantRevision := range []uint64{1, 0} {
		state = latestStateForTest(t, runtime)
		dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
			Version: ProtocolVersion, RequestID: uint64(404 + index),
			BasedOnRevision: state.ApplicationRev,
			Command:         string(commands.EditUndo), DocumentID: string(id),
		}))
		undone := decodeResponse(t, runtime.Pump())
		if !undone.OK {
			t.Fatalf("undo %d response = %+v", index+1, undone)
		}
		state = latestStateForTest(t, runtime)
		if got := state.Documents[0].EditorRevision; got != wantRevision {
			t.Fatalf("undo %d editor revision = %d, want %d", index+1, got, wantRevision)
		}
	}
	if got := string(runtime.app.Documents[application.DocumentID(id)].Editor.Buffer.Text()); got != "one beta gamma" {
		t.Fatalf("source after undo branch point = %q", got)
	}

	branch := applyDelete(406, 0, 9, 14, 14, 9)
	if !branch.OK || branch.Edit == nil {
		t.Fatalf("branched delete response = %+v", branch)
	}
	if branch.Edit.DocumentID != string(id) || branch.Edit.EditorRevision != 3 ||
		branch.Edit.StartByte != 9 || branch.Edit.OldEndByte != 14 || branch.Edit.NewEndByte != 9 ||
		len(branch.Edit.AppliedReplacement) != 0 {
		t.Fatalf("branched delete acknowledgement = %+v", branch.Edit)
	}
	state = latestStateForTest(t, runtime)
	if state.Documents[0].EditorRevision != 3 || string(runtime.app.Documents[application.DocumentID(id)].Editor.Buffer.Text()) != "one beta " {
		t.Fatalf("branch state = %+v, source=%q", state.Documents[0], runtime.app.Documents[application.DocumentID(id)].Editor.Buffer.Text())
	}

	state = latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 407,
		BasedOnRevision:   state.ApplicationRev,
		Command:           "replace_document",
		DocumentID:        string(id),
		EditorRevision:    3,
		StartByte:         9,
		EndByte:           9,
		Replacement:       []int{'!'},
		HasSelectionState: true,
		BeforeAnchorByte:  9,
		BeforeCursorByte:  9,
		AfterAnchorByte:   10,
		AfterCursorByte:   10,
	}))
	fourth := decodeResponse(t, runtime.Pump())
	if !fourth.OK || fourth.Edit == nil || fourth.Edit.EditorRevision != 4 || fourth.Edit.StartByte != 9 || fourth.Edit.NewEndByte != 10 {
		t.Fatalf("edit after branch response = %+v", fourth)
	}
	state = latestStateForTest(t, runtime)
	if state.Documents[0].EditorRevision != 4 || string(runtime.app.Documents[application.DocumentID(id)].Editor.Buffer.Text()) != "one beta !" {
		t.Fatalf("post-branch state = %+v, source=%q", state.Documents[0], runtime.app.Documents[application.DocumentID(id)].Editor.Buffer.Text())
	}
}

func TestReplaceDocumentEnterAcknowledgesScratchpadIndentAndLineEnding(t *testing.T) {
	workspace := t.TempDir()
	path := filepath.Join(workspace, "enter.txt")
	writeFile(t, path, "  α\r\n  β")

	runtime := newStartedRuntime(t, workspace)
	defer stopRuntime(t, runtime)
	state := latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       70,
		BasedOnRevision: state.ApplicationRev,
		Command:         "open_path",
		Path:            path,
	}))
	opened := decodeResponse(t, runtime.Pump())
	if !opened.OK {
		t.Fatalf("open response = %+v", opened)
	}
	state = latestStateForTest(t, runtime)
	id := state.Active
	start := uint64(len([]byte("  α")))
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:           ProtocolVersion,
		RequestID:         71,
		BasedOnRevision:   state.ApplicationRev,
		Command:           "replace_document",
		DocumentID:        string(id),
		EditorRevision:    state.Documents[0].EditorRevision,
		StartByte:         start,
		EndByte:           start,
		Replacement:       []int{'\n'},
		HasSelectionState: true,
		BeforeAnchorByte:  start,
		BeforeCursorByte:  start,
		AfterAnchorByte:   start + uint64(len([]byte("\r\n  "))),
		AfterCursorByte:   start + uint64(len([]byte("\r\n  "))),
	}))
	response := decodeResponse(t, runtime.Pump())
	if !response.OK || response.Edit == nil {
		t.Fatalf("Enter response = %+v", response)
	}
	applied := make([]byte, len(response.Edit.AppliedReplacement))
	for i, value := range response.Edit.AppliedReplacement {
		applied[i] = byte(value)
	}
	if want := []byte("\r\n  "); !bytes.Equal(applied, want) {
		t.Fatalf("applied Enter replacement = %q, want %q", applied, want)
	}
	if response.Edit.NewEndByte != start+uint64(len([]byte("\r\n  "))) {
		t.Fatalf("Enter new end = %d", response.Edit.NewEndByte)
	}
	state = latestStateForTest(t, runtime)
	if got := state.Documents[0].LineCount; got != 3 {
		t.Fatalf("line count after Enter = %d, want 3", got)
	}
	if got := string(runtime.app.Documents[application.DocumentID(id)].Editor.Buffer.Text()); got != "  α\r\n  \r\n  β" {
		t.Fatalf("authoritative Enter text = %q", got)
	}
	state = latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 72,
		BasedOnRevision: state.ApplicationRev,
		Command:         string(commands.EditUndo), DocumentID: string(id),
	}))
	undo := decodeResponse(t, runtime.Pump())
	if !undo.OK || undo.EditorSelection == nil || undo.EditorSelection.AnchorByte != start || undo.EditorSelection.CursorByte != start {
		t.Fatalf("Enter undo selection = %+v response=%+v", undo.EditorSelection, undo)
	}
	state = latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 73,
		BasedOnRevision: state.ApplicationRev,
		Command:         string(commands.EditRedo), DocumentID: string(id),
	}))
	redo := decodeResponse(t, runtime.Pump())
	if !redo.OK || redo.EditorSelection == nil || redo.EditorSelection.AnchorByte != start+uint64(len([]byte("\r\n  "))) || redo.EditorSelection.CursorByte != start+uint64(len([]byte("\r\n  "))) {
		t.Fatalf("Enter redo selection = %+v response=%+v", redo.EditorSelection, redo)
	}
}

func TestReplaceDocumentAckUsesAppliedSpliceWhenCaretIsAfterDeletion(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "indent.txt")
	source := "hello worXldsecondthird\r\n  \r\n  \r\n      fourth"
	writeFile(t, path, source)
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)

	state := latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 1,
		BasedOnRevision: state.ApplicationRev,
		Command:         "open_path", Path: path,
	}))
	opened := decodeResponse(t, runtime.Pump())
	if !opened.OK {
		t.Fatalf("open response = %+v", opened)
	}
	state = latestStateForTest(t, runtime)
	if len(state.Documents) != 1 {
		t.Fatalf("opened documents = %+v", state.Documents)
	}
	start := uint64(len([]byte("hello worXldsecondthird\r\n  \r\n  \r\n")))
	end := start + 4
	caretBefore := start + 6
	caretAfter := start + 2
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 2,
		BasedOnRevision:   state.ApplicationRev,
		Command:           "replace_document",
		DocumentID:        string(state.Active),
		EditorRevision:    state.Documents[0].EditorRevision,
		StartByte:         start,
		EndByte:           end,
		HasSelectionState: true,
		BeforeAnchorByte:  caretBefore,
		BeforeCursorByte:  caretBefore,
		AfterAnchorByte:   caretAfter,
		AfterCursorByte:   caretAfter,
	}))
	response := decodeResponse(t, runtime.Pump())
	if !response.OK || response.Edit == nil {
		t.Fatalf("delete response = %+v", response)
	}
	if response.Edit.StartByte != start || response.Edit.OldEndByte != end || response.Edit.NewEndByte != start || len(response.Edit.AppliedReplacement) != 0 {
		t.Fatalf("delete splice acknowledgement = %+v, want empty replacement over %d:%d", response.Edit, start, end)
	}
	if got := string(runtime.app.Documents[application.DocumentID(state.Active)].Editor.Buffer.Text()); got != "hello worXldsecondthird\r\n  \r\n  \r\n  fourth" {
		t.Fatalf("deleted indentation source = %q", got)
	}
}

func TestSemanticUndoRedoRestoresGoSelectionAndRejectsPreUndoEditRevision(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "undo.txt")
	writeFile(t, path, "one\ntwo\nthree")
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)

	state := latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       101,
		BasedOnRevision: state.ApplicationRev,
		Command:         "open_path",
		Path:            path,
	}))
	opened := decodeResponse(t, runtime.Pump())
	if !opened.OK {
		t.Fatalf("open response = %+v", opened)
	}
	state = latestStateForTest(t, runtime)
	id := state.Active
	if len(state.Documents) != 1 || state.Documents[0].ByteLength != 13 || state.Documents[0].CanUndo || state.Documents[0].CanRedo {
		t.Fatalf("initial document metadata = %+v", state.Documents)
	}

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       102,
		BasedOnRevision: state.ApplicationRev,
		Command:         "replace_document",
		DocumentID:      string(id),
		EditorRevision:  state.Documents[0].EditorRevision,
		StartByte:       0,
		EndByte:         8,
		Replacement:     []int{'X'},
	}))
	edit := decodeResponse(t, runtime.Pump())
	if !edit.OK || edit.Edit == nil || edit.Edit.EditorRevision != 1 {
		t.Fatalf("replace response = %+v", edit)
	}
	afterEdit := latestStateForTest(t, runtime)
	if got := runtime.app.Documents[application.DocumentID(id)].Editor.Buffer.Text(); string(got) != "Xthree" {
		t.Fatalf("authoritative edited bytes = %q, want %q", got, "Xthree")
	}
	if doc := afterEdit.Documents[0]; !doc.Dirty || !doc.CanUndo || doc.CanRedo || doc.ByteLength != 6 {
		t.Fatalf("edited metadata = %+v", doc)
	}

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       103,
		BasedOnRevision: afterEdit.ApplicationRev,
		Command:         string(commands.EditUndo),
		DocumentID:      string(id),
	}))
	undo := decodeResponse(t, runtime.Pump())
	if !undo.OK || undo.EditorSelection == nil || undo.EditorSelection.DocumentID != string(id) || undo.EditorSelection.EditorRevision != 0 || undo.EditorSelection.AnchorByte != 0 || undo.EditorSelection.CursorByte != 8 || undo.EditorSelection.CursorLine != 2 {
		t.Fatalf("undo response selection = %+v response=%+v", undo.EditorSelection, undo)
	}
	afterUndo := latestStateForTest(t, runtime)
	if got := runtime.app.Documents[application.DocumentID(id)].Editor.Buffer.Text(); string(got) != "one\ntwo\nthree" {
		t.Fatalf("authoritative undo bytes = %q, want original", got)
	}
	if doc := afterUndo.Documents[0]; doc.Dirty || doc.EditorRevision != 0 || !doc.CanRedo || doc.CanUndo || doc.ByteLength != 13 {
		t.Fatalf("undo metadata = %+v", doc)
	}
	if afterUndo.ApplicationRev == afterEdit.ApplicationRev {
		t.Fatalf("application revision did not advance after undo: %d", afterUndo.ApplicationRev)
	}

	// This is a delayed edit packet captured against the state before undo. The
	// editor revision has returned to zero, but the monotonic application
	// revision prevents the old request from being mistaken for current work.
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       104,
		BasedOnRevision: afterEdit.ApplicationRev,
		Command:         "replace_document",
		DocumentID:      string(id),
		EditorRevision:  1,
		StartByte:       0,
		EndByte:         0,
		Replacement:     []int{'!'},
	}))
	stale := decodeResponse(t, runtime.Pump())
	if stale.OK || stale.Outcome.Code != "stale_revision" {
		t.Fatalf("pre-undo edit result = %+v, want stale_revision", stale)
	}
	if got := runtime.app.Documents[application.DocumentID(id)].Editor.Buffer.Text(); string(got) != "one\ntwo\nthree" {
		t.Fatalf("stale edit changed restored bytes: %q", got)
	}

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       105,
		BasedOnRevision: afterUndo.ApplicationRev,
		Command:         string(commands.EditRedo),
	}))
	redo := decodeResponse(t, runtime.Pump())
	if !redo.OK || redo.EditorSelection == nil || redo.EditorSelection.EditorRevision != 1 || redo.EditorSelection.AnchorByte != 1 || redo.EditorSelection.CursorByte != 1 || redo.EditorSelection.CursorLine != 0 {
		t.Fatalf("redo response selection = %+v response=%+v", redo.EditorSelection, redo)
	}
	afterRedo := latestStateForTest(t, runtime)
	if got := runtime.app.Documents[application.DocumentID(id)].Editor.Buffer.Text(); string(got) != "Xthree" {
		t.Fatalf("authoritative redo bytes = %q, want edited bytes", got)
	}
	if doc := afterRedo.Documents[0]; !doc.Dirty || doc.EditorRevision != 1 || !doc.CanUndo || doc.CanRedo || doc.ByteLength != 6 {
		t.Fatalf("redo metadata = %+v", doc)
	}
}

func TestReplaceDocumentUndoRedoRestoresTransactionSelectionSnapshots(t *testing.T) {
	tests := []struct {
		name                       string
		start, end                 uint64
		beforeAnchor, beforeCursor uint64
		afterAnchor, afterCursor   uint64
		undoAnchor, undoCursor     uint64
		redoAnchor, redoCursor     uint64
	}{
		{
			name:  "collapsed word delete",
			start: 6, end: 11,
			beforeAnchor: 11, beforeCursor: 11,
			afterAnchor: 6, afterCursor: 6,
			undoAnchor: 11, undoCursor: 11,
			redoAnchor: 6, redoCursor: 6,
		},
		{
			name:  "directional selection delete",
			start: 6, end: 11,
			beforeAnchor: 11, beforeCursor: 6,
			afterAnchor: 6, afterCursor: 6,
			undoAnchor: 11, undoCursor: 6,
			redoAnchor: 6, redoCursor: 6,
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			root := t.TempDir()
			path := filepath.Join(root, "selection.txt")
			writeFile(t, path, "hello world")
			runtime := newStartedRuntime(t, root)
			defer stopRuntime(t, runtime)

			state := latestStateForTest(t, runtime)
			dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
				Version: ProtocolVersion, RequestID: 1,
				BasedOnRevision: state.ApplicationRev,
				Command:         "open_path", Path: path,
			}))
			opened := decodeResponse(t, runtime.Pump())
			if !opened.OK {
				t.Fatalf("open response = %+v", opened)
			}
			state = latestStateForTest(t, runtime)
			id := state.Active
			if len(state.Documents) != 1 {
				t.Fatalf("opened docs = %+v", state.Documents)
			}

			dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
				Version: ProtocolVersion, RequestID: 2,
				BasedOnRevision: state.ApplicationRev,
				Command:         "replace_document", DocumentID: string(id),
				EditorRevision: state.Documents[0].EditorRevision,
				StartByte:      test.start, EndByte: test.end, Replacement: []int{},
				HasSelectionState: true,
				BeforeAnchorByte:  test.beforeAnchor, BeforeCursorByte: test.beforeCursor,
				AfterAnchorByte: test.afterAnchor, AfterCursorByte: test.afterCursor,
			}))
			edit := decodeResponse(t, runtime.Pump())
			if !edit.OK || edit.Edit == nil {
				t.Fatalf("edit response = %+v", edit)
			}
			if got := string(runtime.app.Documents[application.DocumentID(id)].Editor.Buffer.Text()); got != "hello " {
				t.Fatalf("edited source = %q, want %q", got, "hello ")
			}
			state = latestStateForTest(t, runtime)

			dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
				Version: ProtocolVersion, RequestID: 3,
				BasedOnRevision: state.ApplicationRev,
				Command:         string(commands.EditUndo), DocumentID: string(id),
			}))
			undo := decodeResponse(t, runtime.Pump())
			if !undo.OK || undo.EditorSelection == nil {
				t.Fatalf("undo response = %+v", undo)
			}
			if got := string(runtime.app.Documents[application.DocumentID(id)].Editor.Buffer.Text()); got != "hello world" {
				t.Fatalf("undo source = %q, want original", got)
			}
			if got := undo.EditorSelection; got.AnchorByte != test.undoAnchor || got.CursorByte != test.undoCursor {
				t.Fatalf("undo selection = %d:%d, want %d:%d", got.AnchorByte, got.CursorByte, test.undoAnchor, test.undoCursor)
			}
			state = latestStateForTest(t, runtime)

			dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
				Version: ProtocolVersion, RequestID: 4,
				BasedOnRevision: state.ApplicationRev,
				Command:         string(commands.EditRedo), DocumentID: string(id),
			}))
			redo := decodeResponse(t, runtime.Pump())
			if !redo.OK || redo.EditorSelection == nil {
				t.Fatalf("redo response = %+v", redo)
			}
			if got := string(runtime.app.Documents[application.DocumentID(id)].Editor.Buffer.Text()); got != "hello " {
				t.Fatalf("redo source = %q, want deleted word", got)
			}
			if got := redo.EditorSelection; got.AnchorByte != test.redoAnchor || got.CursorByte != test.redoCursor {
				t.Fatalf("redo selection = %d:%d, want %d:%d", got.AnchorByte, got.CursorByte, test.redoAnchor, test.redoCursor)
			}
		})
	}
}

func TestReplaceDocumentRejectsInvalidPackets(t *testing.T) {
	runtime := newStartedRuntime(t, "")
	defer stopRuntime(t, runtime)
	requests := []CommandRequest{
		{Version: ProtocolVersion, RequestID: 34, Command: "replace_document", DocumentID: "doc", StartByte: 2, EndByte: 1},
		{Version: ProtocolVersion, RequestID: 35, Command: "replace_document", DocumentID: "doc", Replacement: []int{256}},
		{Version: ProtocolVersion, RequestID: 36, Command: "replace_document", DocumentID: "doc", Replacement: make([]int, MaxEditBytes+1)},
	}
	for _, request := range requests {
		dispatchForTest(t, runtime, mustJSON(t, request))
		response := decodeResponse(t, runtime.Pump())
		if response.OK {
			t.Fatalf("invalid edit request %+v was accepted", request)
		}
	}
}

func TestDirectoryListingCanIncludeIgnoredFilesWithoutPrivateMetadata(t *testing.T) {
	root := t.TempDir()
	writeFile(t, filepath.Join(root, ".gitignore"), "out/\n")
	writeFile(t, filepath.Join(root, "out", "compiled.txt"), "generated")
	writeFile(t, filepath.Join(root, ".git", "internal"), "metadata")
	writeFile(t, filepath.Join(root, ".scratchpad", "recovery.txt"), "metadata")
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)
	state := latestStateForTest(t, runtime)

	list := func(requestID uint64, relative string, includeIgnored bool) *Response {
		t.Helper()
		dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
			Version: ProtocolVersion, RequestID: requestID,
			BasedOnRevision: state.ApplicationRev,
			Command:         "list_directory", RelativePath: relative, IncludeIgnored: includeIgnored,
		}))
		response := decodeResponse(t, runtime.Pump())
		if !response.OK || response.DirectoryListing == nil {
			t.Fatalf("list %q (include ignored %t) = %+v", relative, includeIgnored, response)
		}
		state = latestStateForTest(t, runtime)
		return &response
	}

	visible := list(1, "", false).DirectoryListing.Entries
	if len(visible) != 1 || visible[0].Name != ".gitignore" {
		t.Fatalf("default listing = %+v, want only .gitignore", visible)
	}
	withIgnored := list(2, "", true).DirectoryListing.Entries
	if len(withIgnored) != 2 || withIgnored[0].Name != "out" || withIgnored[1].Name != ".gitignore" {
		t.Fatalf("include-ignored listing = %+v, want out and .gitignore", withIgnored)
	}
	ignoredChildren := list(3, "out", true).DirectoryListing.Entries
	if len(ignoredChildren) != 1 || ignoredChildren[0].Name != "compiled.txt" {
		t.Fatalf("ignored directory listing = %+v, want compiled.txt", ignoredChildren)
	}
}

func TestSmokeRoundTrip(t *testing.T) {
	workspace := t.TempDir()
	writeFile(t, filepath.Join(workspace, "b.txt"), "b")
	writeFile(t, filepath.Join(workspace, "a.txt"), "a")
	for i := 0; i < 5; i++ {
		writeFile(t, filepath.Join(workspace, "many", string(rune('a'+i))+".txt"), "x")
	}

	runtime := newStartedRuntime(t, workspace)
	defer stopRuntime(t, runtime)
	state := latestStateForTest(t, runtime)

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       7,
		BasedOnRevision: state.ApplicationRev,
		Command:         "snapshot",
	}))
	initial := decodeResponse(t, runtime.Pump())
	state = latestStateForTest(t, runtime)
	if !initial.OK || !state.HasWorkspace {
		t.Fatalf("snapshot response = %+v", initial)
	}
	if initial.Revision != 2 {
		t.Fatalf("snapshot revision = %d, want 2", initial.Revision)
	}

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       8,
		BasedOnRevision: state.ApplicationRev,
		Command:         "list_directory",
		RelativePath:    "",
		Limit:           1,
	}))
	listing := decodeResponse(t, runtime.Pump())
	if !listing.OK || listing.DirectoryListing == nil {
		t.Fatalf("listing response = %+v", listing)
	}
	if !listing.DirectoryListing.Truncated || len(listing.DirectoryListing.Entries) != 1 {
		t.Fatalf("listing bound not applied: %+v", listing.DirectoryListing)
	}

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       9,
		BasedOnRevision: state.ApplicationRev,
		Command:         "open_path",
		Path:            filepath.Join(workspace, "a.txt"),
	}))
	open := decodeResponse(t, runtime.Pump())
	state = latestStateForTest(t, runtime)
	if !open.OK || len(state.Documents) != 1 {
		t.Fatalf("open response = %+v", open)
	}
	if state.Documents[0].Path != filepath.Join(workspace, "a.txt") {
		t.Fatalf("opened document = %+v", state.Documents[0])
	}
	// Background Git refreshes can publish a newer global snapshot between the
	// command response and this state read. The observed state must include at
	// least the command's publication, but need not have the exact same revision.
	if state.Revision < open.Revision {
		t.Fatalf("state revision %d is older than open response revision %d", state.Revision, open.Revision)
	}
	id := application.DocumentID(state.Documents[0].ID)
	doc := runtime.app.Documents[id]
	doc.Editor.SetCursor(doc.Editor.Buffer.ByteLen())
	if err := doc.Insert([]byte(" changed")); err != nil {
		t.Fatalf("make document dirty: %v", err)
	}
	state = latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       15,
		BasedOnRevision: state.ApplicationRev,
		Command:         "close_document",
		DocumentID:      string(id),
		Discard:         false,
	}))
	dirtyClose := decodeResponse(t, runtime.Pump())
	if dirtyClose.OK || dirtyClose.Outcome.Code != "close_requires_decision" {
		t.Fatalf("dirty close response = %+v", dirtyClose)
	}
	if dirtyClose.CloseDecision == nil || dirtyClose.CloseDecision.DocumentID != string(id) ||
		!dirtyClose.CloseDecision.Dirty || !dirtyClose.CloseDecision.CanSave || !dirtyClose.CloseDecision.CanDiscard {
		t.Fatalf("dirty close decision = %+v", dirtyClose.CloseDecision)
	}
	state = latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       16,
		BasedOnRevision: state.ApplicationRev,
		Command:         "close_document",
		DocumentID:      string(id),
		Discard:         true,
	}))
	discardClose := decodeResponse(t, runtime.Pump())
	if !discardClose.OK {
		t.Fatalf("discard close response = %+v", discardClose)
	}
}

func TestWorkspaceRefreshReturnsFreshListingAndReconcilesStaleDocument(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "note.txt")
	writeFile(t, path, "before\n")

	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)
	state := latestStateForTest(t, runtime)

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       80,
		BasedOnRevision: state.ApplicationRev,
		Command:         "open_path",
		Path:            path,
	}))
	opened := decodeResponse(t, runtime.Pump())
	if !opened.OK {
		t.Fatalf("open response = %+v", opened)
	}
	state = latestStateForTest(t, runtime)
	id := application.DocumentID(state.Active)

	writeFile(t, path, "after\n")
	// The workspace watcher mutates Application under runtime.mu. Inject this
	// advisory event through the same serialized boundary so the test cannot
	// race the watcher while it updates the Stale map.
	runtime.mu.Lock()
	runtime.app.HandleWatchEvent(workspace.WatchEvent{Name: path})
	runtime.mu.Unlock()
	newPath := filepath.Join(root, "new.txt")
	writeFile(t, newPath, "new\n")

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       81,
		BasedOnRevision: state.ApplicationRev,
		Command:         "refresh_workspace",
	}))
	refreshed := decodeResponse(t, runtime.Pump())
	if !refreshed.OK || refreshed.DirectoryListing == nil {
		t.Fatalf("refresh response = %+v", refreshed)
	}
	if refreshed.DirectoryListing.RelativePath != "" || len(refreshed.DirectoryListing.Entries) != 2 {
		t.Fatalf("refresh listing = %+v", refreshed.DirectoryListing)
	}
	runtime.mu.Lock()
	got := string(runtime.app.Documents[id].Editor.Buffer.Text())
	runtime.mu.Unlock()
	if got != "after\n" {
		t.Fatalf("refresh did not reconcile stale document: %q", got)
	}
}

func TestSemanticWorkspaceMutationsAndCurrentFindRoundTrip(t *testing.T) {
	root := t.TempDir()
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)
	state := latestStateForTest(t, runtime)

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       90,
		BasedOnRevision: state.ApplicationRev,
		Command:         "create_folder",
		Path:            "notes",
	}))
	createdFolder := decodeResponse(t, runtime.Pump())
	if !createdFolder.OK {
		t.Fatalf("create folder response = %+v", createdFolder)
	}
	state = latestStateForTest(t, runtime)

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       91,
		BasedOnRevision: state.ApplicationRev,
		Command:         "create_file",
		Path:            "notes/today.txt",
	}))
	createdFile := decodeResponse(t, runtime.Pump())
	if !createdFile.OK {
		t.Fatalf("create file response = %+v", createdFile)
	}
	state = latestStateForTest(t, runtime)
	if state.Active == "" || len(state.Documents) != 1 {
		t.Fatalf("created file state = %+v", state)
	}
	doc := runtime.app.Documents[application.DocumentID(state.Active)]
	if err := doc.Insert([]byte("alpha\nbeta\nalpha\n")); err != nil {
		t.Fatalf("seed created document: %v", err)
	}

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       92,
		BasedOnRevision: state.ApplicationRev,
		Command:         "find_current",
		DocumentID:      state.Active,
		Query:           "alpha",
		MaxMatches:      1,
	}))
	found := decodeResponse(t, runtime.Pump())
	if !found.OK || len(found.Matches) != 1 || !found.MatchesTruncated {
		t.Fatalf("bounded current find response = %+v", found)
	}
	if found.Matches[0].Start != 0 || found.Matches[0].End != 5 || found.Matches[0].Line != 0 {
		t.Fatalf("current find match = %+v", found.Matches[0])
	}
	state = latestStateForTest(t, runtime)

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       93,
		BasedOnRevision: state.ApplicationRev,
		Command:         "rename_path",
		Path:            "notes/today.txt",
		Name:            "renamed.txt",
	}))
	renamed := decodeResponse(t, runtime.Pump())
	if !renamed.OK {
		t.Fatalf("rename response = %+v", renamed)
	}
	state = latestStateForTest(t, runtime)

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       94,
		BasedOnRevision: state.ApplicationRev,
		Command:         "move_path",
		Path:            "notes/renamed.txt",
		RelativePath:    "moved.txt",
	}))
	moved := decodeResponse(t, runtime.Pump())
	if !moved.OK {
		t.Fatalf("move response = %+v", moved)
	}
	state = latestStateForTest(t, runtime)
	if _, err := os.Stat(filepath.Join(root, "moved.txt")); err != nil {
		t.Fatalf("moved file missing: %v", err)
	}
	if len(state.Documents) != 1 || state.Documents[0].Path != filepath.Join(root, "moved.txt") {
		t.Fatalf("moved document state = %+v", state.Documents)
	}
}

func TestStaleRevision(t *testing.T) {
	runtime := newStartedRuntime(t, "")
	defer stopRuntime(t, runtime)

	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       10,
		BasedOnRevision: 999,
		Command:         "snapshot",
	}))
	response := decodeResponse(t, runtime.Pump())
	if response.OK || response.Outcome.Code != "stale_revision" {
		t.Fatalf("stale revision response = %+v", response)
	}
	if response.Revision != 1 {
		t.Fatalf("stale response did not include current state: %+v", response)
	}
}

func BenchmarkRoundTrip(b *testing.B) {
	runtime := newStartedRuntime(b, "")
	defer stopRuntime(b, runtime)
	request := mustJSON(b, CommandRequest{
		Version:         ProtocolVersion,
		RequestID:       11,
		BasedOnRevision: 0,
		Command:         "snapshot",
	})
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		dispatchForTest(b, runtime, request)
		response := decodeResponse(b, runtime.Pump())
		if !response.OK {
			b.Fatalf("round trip failed: %+v", response)
		}
	}
}

func newStartedRuntime(tb testing.TB, workspace string) *Runtime {
	tb.Helper()
	runtime := NewRuntime()
	runtime.stateDirOverride = filepath.Join(tb.TempDir(), "scratchpad-state")
	start := decodeResponse(tb, runtime.Start(mustJSON(tb, StartRequest{
		Version:       ProtocolVersion,
		RequestID:     12,
		WorkspacePath: workspace,
	})))
	if !start.OK || start.Lifecycle != lifecycleRunning || start.Revision != 1 {
		tb.Fatalf("start response = %+v", start)
	}
	_ = latestStateForTest(tb, runtime)
	return runtime
}

func stopRuntime(tb testing.TB, runtime *Runtime) {
	tb.Helper()
	response := decodeResponse(tb, runtime.Stop(mustJSON(tb, StopRequest{
		Version:   ProtocolVersion,
		RequestID: 13,
	})))
	if !response.OK {
		tb.Fatalf("stop response = %+v", response)
	}
}

func writeFile(tb testing.TB, path, content string) {
	tb.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		tb.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		tb.Fatal(err)
	}
}

func dispatchForTest(tb testing.TB, runtime *Runtime, data []byte) {
	tb.Helper()
	if err := runtime.caliber.dispatch(data); err != nil {
		tb.Fatalf("dispatch through Caliber function table: %v", err)
	}
}

func latestStateForTest(tb testing.TB, runtime *Runtime) StateEnvelope {
	tb.Helper()
	data, revision, schema, err := runtime.caliber.readLatestStateCopy()
	if err != nil {
		tb.Fatalf("read state through Caliber function table: %v", err)
	}
	if schema != StateSchemaV1 {
		tb.Fatalf("state schema = %d, want %d", schema, StateSchemaV1)
	}
	var state StateEnvelope
	if err := json.Unmarshal(data, &state); err != nil {
		tb.Fatalf("decode state revision %d: %v", revision, err)
	}
	if state.Revision != revision {
		tb.Fatalf("state revision = %d, Caliber revision = %d", state.Revision, revision)
	}
	return state
}

func mustJSON(tb testing.TB, value any) []byte {
	tb.Helper()
	data, err := json.Marshal(value)
	if err != nil {
		tb.Fatal(err)
	}
	return data
}

func decodeResponse(tb testing.TB, data []byte) Response {
	tb.Helper()
	var response Response
	if err := json.Unmarshal(data, &response); err != nil {
		tb.Fatalf("decode response %q: %v", strings.TrimSpace(string(data)), err)
	}
	return response
}

func TestFindReplaceAllIsRevisionGuardedAtomicAndKeepsSourceInGo(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "replace.txt")
	writeFile(t, path, "disk token disk token private-disk-tail")
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)

	state := latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 900,
		BasedOnRevision: state.ApplicationRev, Command: "open_path", Path: path,
	}))
	opened := decodeResponse(t, runtime.Pump())
	if !opened.OK {
		t.Fatalf("open response = %+v", opened)
	}
	state = latestStateForTest(t, runtime)
	id := state.Active

	// Establish unsaved authoritative bytes through the same bounded edit
	// contract used by the frontend.
	unsaved := "unsaved token unsaved token SECRET_SENTINEL"
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 901, BasedOnRevision: state.ApplicationRev,
		Command: "replace_document", DocumentID: string(id),
		EditorRevision: state.Documents[0].EditorRevision,
		StartByte:      0, EndByte: uint64(len("disk token disk token private-disk-tail")),
		Replacement: intBytes(unsaved),
	}))
	edit := decodeResponse(t, runtime.Pump())
	if !edit.OK || edit.Edit == nil {
		t.Fatalf("unsaved edit response = %+v", edit)
	}
	state = latestStateForTest(t, runtime)
	if state.Documents[0].EditorRevision != edit.Edit.EditorRevision {
		t.Fatalf("unsaved state revision = %d, edit revision = %d", state.Documents[0].EditorRevision, edit.Edit.EditorRevision)
	}

	beforeRevision := state.Documents[0].EditorRevision
	beforeAnchor, beforeCursor := uint64(13), uint64(6)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 902, BasedOnRevision: state.ApplicationRev,
		Command: "find_replace_all", DocumentID: string(id), EditorRevision: beforeRevision,
		Query: "unsaved", Replacement: intBytes("edited"), HasSelectionState: true,
		BeforeAnchorByte: beforeAnchor, BeforeCursorByte: beforeCursor,
	}))
	raw := runtime.Pump()
	replaced := decodeResponse(t, raw)
	if !replaced.OK || replaced.MatchesReplaced != 2 || !replaced.SourceRefreshNeeded || replaced.EditorSelection == nil {
		t.Fatalf("Replace All response = %+v", replaced)
	}
	if strings.Contains(string(raw), "SECRET_SENTINEL") || strings.Contains(string(raw), "unsaved token") {
		t.Fatalf("Replace All response transported document bytes: %s", raw)
	}
	if replaced.EditorSelection.EditorRevision != beforeRevision+1 ||
		replaced.EditorSelection.AnchorByte != 19 || replaced.EditorSelection.CursorByte != 19 ||
		replaced.EditorSelection.CursorLine != 0 {
		t.Fatalf("Replace All selection = %+v", replaced.EditorSelection)
	}
	doc := runtime.app.Documents[application.DocumentID(id)]
	wantReplaced := "edited token edited token SECRET_SENTINEL"
	if got := string(doc.Editor.Buffer.Text()); got != wantReplaced {
		t.Fatalf("Replace All source = %q, want %q", got, wantReplaced)
	}

	state = latestStateForTest(t, runtime)
	// A query is exact literal input; a miss is a successful no-op.
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 903, BasedOnRevision: state.ApplicationRev,
		Command: "find_replace_all", DocumentID: string(id), EditorRevision: doc.Revision(),
		Query: "does-not-match", Replacement: intBytes("x"),
	}))
	miss := decodeResponse(t, runtime.Pump())
	if !miss.OK || miss.MatchesReplaced != 0 || miss.SourceRefreshNeeded {
		t.Fatalf("no-match response = %+v", miss)
	}
	if got := string(doc.Editor.Buffer.Text()); got != wantReplaced {
		t.Fatalf("no-match changed source to %q", got)
	}

	state = latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 904, BasedOnRevision: state.ApplicationRev,
		Command: "find_replace_all", DocumentID: string(id), EditorRevision: beforeRevision,
		Query: "edited", Replacement: intBytes("stale"),
	}))
	stale := decodeResponse(t, runtime.Pump())
	if stale.OK || stale.Outcome.Code != "stale_editor_revision" {
		t.Fatalf("stale Replace All response = %+v", stale)
	}
	if got := string(doc.Editor.Buffer.Text()); got != wantReplaced {
		t.Fatalf("stale Replace All mutated source to %q", got)
	}

	state = latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 905, BasedOnRevision: state.ApplicationRev,
		Command: string(commands.EditUndo), DocumentID: string(id),
	}))
	undo := decodeResponse(t, runtime.Pump())
	if !undo.OK || undo.EditorSelection == nil {
		t.Fatalf("single Undo response = %+v", undo)
	}
	if got := string(doc.Editor.Buffer.Text()); got != unsaved {
		t.Fatalf("one Undo restored %q, want the entire unsaved source %q", got, unsaved)
	}
	if undo.EditorSelection.AnchorByte != beforeAnchor || undo.EditorSelection.CursorByte != beforeCursor {
		t.Fatalf("Undo selection = %d:%d, want %d:%d", undo.EditorSelection.AnchorByte, undo.EditorSelection.CursorByte, beforeAnchor, beforeCursor)
	}
}

func intBytes(value string) []int {
	result := make([]int, len(value))
	for index, item := range []byte(value) {
		result[index] = int(item)
	}
	return result
}

func TestFindReplaceCurrentUsesUnsavedSourceAndOneUndo(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "note.md")
	writeFile(t, path, "disk source")
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)

	state := latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 920, BasedOnRevision: state.ApplicationRev,
		Command: "open_path", Path: path,
	}))
	opened := decodeResponse(t, runtime.Pump())
	if !opened.OK {
		t.Fatalf("open response = %+v", opened)
	}
	state = latestStateForTest(t, runtime)
	id := state.Active
	doc := runtime.app.Documents[application.DocumentID(id)]
	unsaved := "unsaved token and token"
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 921, BasedOnRevision: state.ApplicationRev,
		Command: "replace_document", DocumentID: string(id), EditorRevision: doc.Revision(),
		StartByte: 0, EndByte: uint64(doc.Editor.Buffer.ByteLen()), Replacement: intBytes(unsaved),
	}))
	unsavedEdit := decodeResponse(t, runtime.Pump())
	if !unsavedEdit.OK || unsavedEdit.Edit == nil {
		t.Fatalf("unsaved edit response = %+v", unsavedEdit)
	}
	state = latestStateForTest(t, runtime)
	beforeRevision := doc.Revision()
	beforeAnchor, beforeCursor := 2, 5
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 922, BasedOnRevision: state.ApplicationRev,
		Command: "find_replace_current", DocumentID: string(id), EditorRevision: beforeRevision,
		StartByte: 8, EndByte: 13, Query: "token", Replacement: intBytes("word"),
		HasSelectionState: true, BeforeAnchorByte: uint64(beforeAnchor), BeforeCursorByte: uint64(beforeCursor),
	}))
	replaced := decodeResponse(t, runtime.Pump())
	if !replaced.OK || replaced.Edit == nil || replaced.Edit.EditorRevision != beforeRevision+1 {
		t.Fatalf("Replace Current response = %+v", replaced)
	}
	if got, want := string(doc.Editor.Buffer.Text()), "unsaved word and token"; got != want {
		t.Fatalf("Replace Current source = %q, want %q", got, want)
	}

	state = latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 923, BasedOnRevision: state.ApplicationRev,
		Command: "edit.undo", DocumentID: string(id),
	}))
	undo := decodeResponse(t, runtime.Pump())
	if !undo.OK || undo.EditorSelection == nil {
		t.Fatalf("Undo response = %+v", undo)
	}
	if got := string(doc.Editor.Buffer.Text()); got != unsaved {
		t.Fatalf("one Undo restored %q, want %q", got, unsaved)
	}
	if undo.EditorSelection.AnchorByte != uint64(beforeAnchor) || undo.EditorSelection.CursorByte != uint64(beforeCursor) {
		t.Fatalf("Undo selection = %d:%d, want %d:%d", undo.EditorSelection.AnchorByte, undo.EditorSelection.CursorByte, beforeAnchor, beforeCursor)
	}
}

func TestPasteDocumentCommandCreatesSmartMarkdownLinkAndOneUndo(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "note.md")
	writeFile(t, path, "disk")
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)

	state := latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 930, BasedOnRevision: state.ApplicationRev,
		Command: "open_path", Path: path,
	}))
	opened := decodeResponse(t, runtime.Pump())
	if !opened.OK {
		t.Fatalf("open response = %+v", opened)
	}
	state = latestStateForTest(t, runtime)
	id := state.Active
	doc := runtime.app.Documents[application.DocumentID(id)]
	unsaved := "Alicorn"
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 931, BasedOnRevision: state.ApplicationRev,
		Command: "replace_document", DocumentID: string(id), EditorRevision: doc.Revision(),
		StartByte: 0, EndByte: uint64(doc.Editor.Buffer.ByteLen()), Replacement: intBytes(unsaved),
	}))
	unsavedEdit := decodeResponse(t, runtime.Pump())
	if !unsavedEdit.OK {
		t.Fatalf("unsaved edit response = %+v", unsavedEdit)
	}
	state = latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 932, BasedOnRevision: state.ApplicationRev,
		Command: "paste_document", DocumentID: string(id), EditorRevision: doc.Revision(),
		StartByte: 0, EndByte: uint64(len(unsaved)), Replacement: intBytes("https://example.com"),
		HasSelectionState: true, BeforeAnchorByte: uint64(len(unsaved)), BeforeCursorByte: 0,
	}))
	pasted := decodeResponse(t, runtime.Pump())
	if !pasted.OK || pasted.Edit == nil || pasted.EditorSelection == nil {
		t.Fatalf("Paste response = %+v", pasted)
	}
	want := "[Alicorn](https://example.com)"
	if got := string(doc.Editor.Buffer.Text()); got != want {
		t.Fatalf("pasted Markdown source = %q, want %q", got, want)
	}
	if got := pasted.Edit.AppliedReplacement; stringFromInts(got) != want {
		t.Fatalf("acknowledged pasted bytes = %q, want %q", stringFromInts(got), want)
	}

	state = latestStateForTest(t, runtime)
	dispatchForTest(t, runtime, mustJSON(t, CommandRequest{
		Version: ProtocolVersion, RequestID: 933, BasedOnRevision: state.ApplicationRev,
		Command: "edit.undo", DocumentID: string(id),
	}))
	undo := decodeResponse(t, runtime.Pump())
	if !undo.OK || string(doc.Editor.Buffer.Text()) != unsaved {
		t.Fatalf("one Undo response=%+v source=%q, want %q", undo, doc.Editor.Buffer.Text(), unsaved)
	}
	if undo.EditorSelection == nil || undo.EditorSelection.AnchorByte != uint64(len(unsaved)) || undo.EditorSelection.CursorByte != 0 {
		t.Fatalf("Undo did not restore the original reverse selection: %+v", undo.EditorSelection)
	}
}

func stringFromInts(values []int) string {
	bytes := make([]byte, len(values))
	for index, value := range values {
		bytes[index] = byte(value)
	}
	return string(bytes)
}

// Background work advances the application revision between two keys. That must
// not reject text typed into a document that has not changed.
func TestEditsAndSavesSurviveUnrelatedApplicationChanges(t *testing.T) {
	root := t.TempDir()
	path, other := filepath.Join(root, "typed.txt"), filepath.Join(root, "other.txt")
	writeFile(t, path, "one")
	writeFile(t, other, "two")
	runtime := newStartedRuntime(t, root)
	defer stopRuntime(t, runtime)

	requestID := uint64(500)
	send := func(request CommandRequest) Response {
		t.Helper()
		requestID++
		request.Version, request.RequestID = ProtocolVersion, requestID
		dispatchForTest(t, runtime, mustJSON(t, request))
		return decodeResponse(t, runtime.Pump())
	}
	if opened := send(CommandRequest{Command: "open_path", Path: path}); !opened.OK {
		t.Fatalf("open response = %+v", opened)
	}
	before := latestStateForTest(t, runtime)
	document := before.Documents[0]
	edit := func(command string, revision, instance uint64, text byte) CommandRequest {
		return CommandRequest{
			BasedOnRevision: before.ApplicationRev, Command: command, DocumentID: document.ID,
			SourceInstance: instance, EditorRevision: revision, Replacement: []int{int(text)},
			HasSelectionState: true, AfterAnchorByte: 1, AfterCursorByte: 1,
		}
	}
	source := func() string {
		return string(runtime.app.Documents[application.DocumentID(document.ID)].Editor.Buffer.Text())
	}

	if opened := send(CommandRequest{Command: "open_path", Path: other}); !opened.OK {
		t.Fatalf("open response = %+v", opened)
	}
	if now := latestStateForTest(t, runtime); now.ApplicationRev == before.ApplicationRev {
		t.Fatal("opening another file should advance the application revision")
	}
	typed := send(edit("replace_document", document.EditorRevision, document.InstanceID, 'a'))
	if !typed.OK || source() != "aone" {
		t.Fatalf("typed text was rejected: %+v, source %q", typed, source())
	}
	pasted := send(edit("paste_document", typed.Edit.EditorRevision, document.InstanceID, 'b'))
	if !pasted.OK || source() != "baone" {
		t.Fatalf("pasted text was rejected: %+v, source %q", pasted, source())
	}
	if saved := send(CommandRequest{BasedOnRevision: before.ApplicationRev, Command: "save_document", DocumentID: document.ID}); !saved.OK {
		t.Fatalf("save was rejected: %+v", saved)
	}
	if written, err := os.ReadFile(path); err != nil || string(written) != "baone" {
		t.Fatalf("saved file = %q, %v", written, err)
	}

	// The document itself still guards the edit.
	for name, request := range map[string]CommandRequest{
		"older text":        edit("replace_document", document.EditorRevision, document.InstanceID, '!'),
		"another instance":  edit("replace_document", pasted.Edit.EditorRevision, document.InstanceID+1, '!'),
		"unknown instance":  edit("replace_document", pasted.Edit.EditorRevision, 0, '!'),
		"older text, paste": edit("paste_document", document.EditorRevision, document.InstanceID, '!'),
	} {
		if response := send(request); response.OK || source() != "baone" {
			t.Fatalf("%s: response = %+v, source %q", name, response, source())
		}
	}

	// Undo returns to an earlier revision number, which always means the same
	// bytes. New text gets a number that was never used, so an edit from before
	// the undo cannot match it.
	if undo := send(CommandRequest{Command: string(commands.EditUndo), DocumentID: document.ID}); !undo.OK {
		t.Fatalf("undo response = %+v", undo)
	}
	retyped := send(edit("replace_document", typed.Edit.EditorRevision, document.InstanceID, 'c'))
	if !retyped.OK || retyped.Edit.EditorRevision == pasted.Edit.EditorRevision {
		t.Fatalf("typing after undo = %+v, must not reuse revision %d", retyped, pasted.Edit.EditorRevision)
	}
	if late := send(edit("replace_document", pasted.Edit.EditorRevision, document.InstanceID, '!')); late.OK || source() != "caone" {
		t.Fatalf("an edit from before the undo was applied: %+v, source %q", late, source())
	}
}
