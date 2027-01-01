package application

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func openSessionFixture(t *testing.T, names ...string) (*Application, []DocumentID) {
	t.Helper()
	root := t.TempDir()
	a := New(nil)
	var ids []DocumentID
	for _, name := range names {
		path := filepath.Join(root, name)
		if err := os.WriteFile(path, []byte("häuser und gärten\nzwei\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := a.OpenDocument(path); err != nil {
			t.Fatal(err)
		}
		ids = append(ids, a.Active)
	}
	return a, ids
}

func TestSessionWorkbenchRoundTrip(t *testing.T) {
	a, ids := openSessionFixture(t, "a.txt", "b.txt")
	panes := []SessionPane{
		{Split: "row", Position: 0.4},
		{Views: []SessionPaneView{{Kind: "editor", Document: ids[0], Anchor: 1, Cursor: 5, ScrollY: 40}}},
		{Split: "column", Position: 0.7},
		{Views: []SessionPaneView{{Kind: "editor", Document: ids[0], Cursor: 9}, {Kind: "editor", Document: ids[1]}}, Active: 1, Focused: true, Locked: true},
		{Views: []SessionPaneView{{Kind: "terminal", Terminal: 2}}},
	}
	saved := []SessionArrangement{{Name: "git", Panes: []SessionPane{{Views: []SessionPaneView{{Kind: "history"}, {Kind: "diff"}}}}}}
	a.ApplySessionView(SessionView{Workbench: &SessionWorkbench{Version: 1, Arrangement: "code", Panes: panes, Saved: saved}})
	path := filepath.Join(t.TempDir(), "session.json")
	if err := a.SaveSession(path); err != nil {
		t.Fatal(err)
	}
	b := New(nil)
	if err := b.RestoreSession(path); err != nil {
		t.Fatal(err)
	}
	got := b.SessionWorkbench
	if got == nil || got.Arrangement != "code" || !reflect.DeepEqual(got.Panes, panes) || !reflect.DeepEqual(got.Saved, saved) {
		t.Fatalf("restored workbench = %+v", got)
	}
}

func TestSessionWorkbenchLeavesOutWhatIsGone(t *testing.T) {
	a, ids := openSessionFixture(t, "a.txt", "gone.txt")
	a.ApplySessionView(SessionView{Workbench: &SessionWorkbench{Version: 1, Panes: []SessionPane{
		{Split: "row", Position: 0.5},
		{Views: []SessionPaneView{{Kind: "editor", Document: ids[1]}}},
		{Views: []SessionPaneView{{Kind: "editor", Document: ids[1]}, {Kind: "editor", Document: ids[0], Anchor: 2, Cursor: 4000}}, Active: 1},
	}}})
	path := filepath.Join(t.TempDir(), "session.json")
	if err := a.SaveSession(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(a.Documents[ids[1]].Path); err != nil {
		t.Fatal(err)
	}
	b := New(nil)
	if err := b.RestoreSession(path); err == nil || !strings.Contains(err.Error(), "gone.txt") {
		t.Fatalf("a missing file must be reported, got %v", err)
	}
	panes := b.SessionWorkbench.Panes
	if len(panes) != 3 || len(panes[1].Views) != 0 || len(panes[2].Views) != 1 || panes[2].Active != 0 {
		t.Fatalf("panes = %+v", panes)
	}
	view := panes[2].Views[0]
	if view.Anchor != 1 || view.Cursor != b.Documents[view.Document].Editor.Buffer.ByteLen() {
		t.Fatalf("a caret must land on a character the file has: %+v", view)
	}
}

func TestUnreadableSessionWorkbenchKeepsTheSession(t *testing.T) {
	leaf := SessionPane{Views: []SessionPaneView{{Kind: "history"}}}
	split := SessionPane{Split: "row", Position: 0.5}
	many := make([]SessionPane, maxSessionPanes+1)
	for name, workbench := range map[string]SessionWorkbench{
		"newer version":     {Version: 2, Panes: []SessionPane{leaf}},
		"no panes":          {Version: 1},
		"split without end": {Version: 1, Panes: []SessionPane{split, leaf}},
		"pane too many":     {Version: 1, Panes: []SessionPane{leaf, leaf}},
		"unknown split":     {Version: 1, Panes: []SessionPane{{Split: "stack"}, leaf, leaf}},
		"too large":         {Version: 1, Panes: many},
	} {
		path := filepath.Join(t.TempDir(), "session.json")
		data, err := json.Marshal(Session{Version: sessionVersion, SidebarWidth: 344, Workbench: &workbench})
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, data, 0o600); err != nil {
			t.Fatal(err)
		}
		app := New(nil)
		if err := app.RestoreSession(path); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if app.SessionWorkbench != nil || app.SidebarWidth != 344 {
			t.Fatalf("%s: workbench=%+v sidebar=%v", name, app.SessionWorkbench, app.SidebarWidth)
		}
	}
}

func TestSessionPaneDropsUnknownViewsAndBoundsPositions(t *testing.T) {
	open := func(id DocumentID) (DocumentID, bool) { return id, true }
	panes, ok := restoredSessionPanes([]SessionPane{
		{Split: "column", Position: 40},
		{Views: []SessionPaneView{{Kind: "hologram"}, {Kind: "terminal", Terminal: 99}, {Kind: "diff"}}, Active: 2},
		{},
	}, open)
	if !ok || panes[0].Position != 0.9 || len(panes[1].Views) != 1 || panes[1].Active != 0 || panes[1].Views[0].Kind != "diff" {
		t.Fatalf("panes = %+v ok=%v", panes, ok)
	}
}
