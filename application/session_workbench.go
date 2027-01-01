package application

import (
	"math"
)

// SessionWorkbench is how the panes were arranged. It names documents, kinds of
// view and terminals by number, never frontend identities, and it starts
// nothing: a pane whose file is gone is left out, and a shell comes back ended.
//
// It carries a version of its own. A layout this build cannot read costs the
// layout, not the session it came with.
type SessionWorkbench struct {
	Version     int    `json:"version"`
	Arrangement string `json:"arrangement,omitempty"`
	// Panes is the tree in order: a split is followed by its first side and then
	// its second.
	Panes []SessionPane `json:"panes"`
	// Saved holds the other arrangements the way each was left.
	Saved []SessionArrangement `json:"saved,omitempty"`
}

type SessionArrangement struct {
	Name  string        `json:"name"`
	Panes []SessionPane `json:"panes"`
}

// SessionPane is a split when Split is set, and a pane with tabs otherwise.
type SessionPane struct {
	Split    string            `json:"split,omitempty"` // "row" or "column"
	Position float32           `json:"position,omitempty"`
	Views    []SessionPaneView `json:"views,omitempty"`
	Active   int               `json:"active,omitempty"`
	Focused  bool              `json:"focused,omitempty"`
	Zoomed   bool              `json:"zoomed,omitempty"`
	Locked   bool              `json:"locked,omitempty"`
}

type SessionPaneView struct {
	Kind     string     `json:"kind"` // "editor", "history", "diff" or "terminal"
	Document DocumentID `json:"document,omitempty"`
	Terminal int        `json:"terminal,omitempty"`
	Anchor   int        `json:"anchor,omitempty"`
	Cursor   int        `json:"cursor,omitempty"`
	Affinity uint8      `json:"affinity,omitempty"`
	ScrollX  float32    `json:"scroll_x,omitempty"`
	ScrollY  float32    `json:"scroll_y,omitempty"`
}

const (
	sessionWorkbenchVersion = 1
	maxSessionPanes         = 255
	maxSessionPaneViews     = maxSessionDocs
	maxSessionArrangements  = 8
	maxSessionTerminals     = 16
)

// restoredSessionWorkbench is the part of a saved layout that still means
// something. document maps a saved document to the one that is open now.
func restoredSessionWorkbench(saved *SessionWorkbench, document func(DocumentID) (DocumentID, bool)) *SessionWorkbench {
	if saved == nil || saved.Version != sessionWorkbenchVersion || len(saved.Arrangement) > 32 {
		return nil
	}
	panes, ok := restoredSessionPanes(saved.Panes, document)
	if !ok {
		return nil
	}
	result := &SessionWorkbench{Version: sessionWorkbenchVersion, Arrangement: saved.Arrangement, Panes: panes}
	for _, arrangement := range saved.Saved {
		if len(result.Saved) == maxSessionArrangements {
			break
		}
		if arrangement.Name == "" || len(arrangement.Name) > 32 {
			continue
		}
		if panes, ok := restoredSessionPanes(arrangement.Panes, document); ok {
			result.Saved = append(result.Saved, SessionArrangement{Name: arrangement.Name, Panes: panes})
		}
	}
	return result
}

func restoredSessionPanes(saved []SessionPane, document func(DocumentID) (DocumentID, bool)) ([]SessionPane, bool) {
	if len(saved) == 0 || len(saved) > maxSessionPanes {
		return nil, false
	}
	panes := make([]SessionPane, 0, len(saved))
	wanted, views := 1, 0
	for _, pane := range saved {
		if wanted == 0 {
			return nil, false // more panes than the splits have sides
		}
		switch pane.Split {
		case "row", "column":
			if math.IsNaN(float64(pane.Position)) {
				return nil, false
			}
			position := min(max(pane.Position, 0.1), 0.9)
			panes = append(panes, SessionPane{Split: pane.Split, Position: position})
			wanted++
			continue
		case "":
			wanted--
		default:
			return nil, false
		}
		views += len(pane.Views)
		if views > maxSessionPaneViews {
			return nil, false
		}
		// An empty pane stays in the list, so the tree keeps its shape. The
		// frontend closes it once the rest is in place.
		kept := SessionPane{Focused: pane.Focused, Zoomed: pane.Zoomed, Locked: pane.Locked}
		for index, view := range pane.Views {
			next, ok := restoredSessionPaneView(view, document)
			if !ok {
				continue
			}
			if index == pane.Active {
				kept.Active = len(kept.Views)
			}
			kept.Views = append(kept.Views, next)
		}
		panes = append(panes, kept)
	}
	return panes, wanted == 0
}

func restoredSessionPaneView(view SessionPaneView, document func(DocumentID) (DocumentID, bool)) (SessionPaneView, bool) {
	switch view.Kind {
	case "editor":
		id, open := document(view.Document)
		if !open {
			return SessionPaneView{}, false
		}
		view.Document, view.Terminal = id, 0
		if !validScroll(view.ScrollX) || !validScroll(view.ScrollY) {
			view.ScrollX, view.ScrollY = 0, 0
		}
		return view, true
	case "history", "diff":
		return SessionPaneView{Kind: view.Kind}, true
	case "terminal":
		return SessionPaneView{Kind: view.Kind, Terminal: view.Terminal}, view.Terminal >= 1 && view.Terminal <= maxSessionTerminals
	}
	return SessionPaneView{}, false
}

func validScroll(value float32) bool {
	return value >= 0 && !math.IsNaN(float64(value)) && !math.IsInf(float64(value), 0)
}

// settleSessionWorkbench moves each saved caret to a place its document has now.
// The file may have changed since, and recovery may have replaced its text.
func (a *Application) settleSessionWorkbench() {
	if a.SessionWorkbench == nil {
		return
	}
	for pane := range a.SessionWorkbench.Panes {
		views := a.SessionWorkbench.Panes[pane].Views
		for index := range views {
			doc := a.Documents[views[index].Document]
			if views[index].Kind != "editor" || doc == nil || doc.Editor == nil {
				continue
			}
			anchor, cursor := doc.Editor.Selection()
			affinity := doc.Editor.Affinity
			doc.Editor.SetSelection(views[index].Anchor, views[index].Cursor)
			views[index].Anchor, views[index].Cursor = doc.Editor.Selection()
			doc.Editor.SetSelection(anchor, cursor)
			doc.Editor.SetAffinity(affinity)
		}
	}
}
