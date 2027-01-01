package application

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"math"
	"os"
	"path/filepath"
	"time"

	"scratchpad/document"
	"scratchpad/editor"
	"scratchpad/language"
	"scratchpad/workspace"
)

// SessionUI contains application meanings, never runtime node IDs or tokens.
type SessionUI struct {
	Focus       string  `json:"focus,omitempty"`
	TreePath    string  `json:"tree_path,omitempty"`
	TreeIsDir   bool    `json:"tree_is_dir,omitempty"`
	TreeScrollY float32 `json:"tree_scroll_y,omitempty"`
}

func validSessionUI(ui SessionUI) SessionUI {
	if ui.Focus != "editor" && ui.Focus != "tree" {
		return SessionUI{}
	}
	if len(ui.TreePath) > 32*1024 || ui.TreeScrollY < 0 || math.IsNaN(float64(ui.TreeScrollY)) || math.IsInf(float64(ui.TreeScrollY), 0) {
		return SessionUI{}
	}
	return ui
}

type Session struct {
	UI               SessionUI         `json:"ui,omitempty"`
	Version          int               `json:"version"`
	Workspace        string            `json:"workspace,omitempty"`
	Documents        []SessionDocument `json:"documents,omitempty"`
	Active           DocumentID        `json:"active,omitempty"`
	Recent           []string          `json:"recent,omitempty"`
	RecentWorkspaces []string          `json:"recent_workspaces,omitempty"`
	SidebarWidth     float32           `json:"sidebar_width,omitempty"`
	PinnedPaneWidth  float32           `json:"pinned_pane_width,omitempty"`
	Workbench        *SessionWorkbench `json:"workbench,omitempty"`
}

type SessionDocument struct {
	ID       DocumentID      `json:"id"`
	Path     string          `json:"path"`
	Cursor   int             `json:"cursor"`
	Anchor   int             `json:"anchor"`
	Affinity editor.Affinity `json:"affinity"`
	View     ViewState       `json:"view"`
	Preview  bool            `json:"preview,omitempty"`
}

// SessionView is the bounded frontend-owned portion of the current view that
// must be joined with application-owned document metadata before a clean save.
type SessionView struct {
	UI              SessionUI             `json:"ui,omitempty"`
	Active          DocumentID            `json:"active,omitempty"`
	SidebarWidth    float32               `json:"sidebar_width,omitempty"`
	PinnedPaneWidth float32               `json:"pinned_pane_width,omitempty"`
	Documents       []SessionViewDocument `json:"documents,omitempty"`
	Workbench       *SessionWorkbench     `json:"workbench,omitempty"`
}

type SessionViewDocument struct {
	ID       DocumentID `json:"id"`
	Anchor   int        `json:"anchor"`
	Cursor   int        `json:"cursor"`
	Affinity uint8      `json:"affinity"`
	ScrollX  float32    `json:"scroll_x"`
	ScrollY  float32    `json:"scroll_y"`
}

const (
	sessionVersion  = 2
	maxSessionBytes = 1 << 20
	maxSessionDocs  = 4096
)

type recoveryManifest struct {
	Documents []recoveryDocument `json:"documents"`
}

type recoveryDocument struct {
	ID          DocumentID            `json:"id"`
	Path        string                `json:"path"`
	BytesFile   string                `json:"bytes_file"`
	BaseVersion workspace.DiskVersion `json:"base_version"`
	Revision    uint64                `json:"revision"`
	Mode        fs.FileMode           `json:"mode"`
	Format      document.FileFormat   `json:"format"`
	Cursor      int                   `json:"cursor"`
	Anchor      int                   `json:"anchor"`
	Affinity    editor.Affinity       `json:"affinity"`
	View        ViewState             `json:"view"`
}

// ConfigDirEnv moves everything Scratchpad saves for a person. The frontend
// reads the same variable for preferences, themes and logs.
const ConfigDirEnv = "SCRATCHPAD_CONFIG_DIR"

func DefaultStateDir() (string, error) {
	root := os.Getenv(ConfigDirEnv)
	if root == "" {
		var err error
		if root, err = os.UserConfigDir(); err != nil {
			return "", err
		}
	}
	return filepath.Join(root, "scratchpad"), nil
}

func (a *Application) Session() Session {
	session := Session{UI: a.SessionUI, Version: sessionVersion, Active: a.Active, Recent: a.RecentPaths(), RecentWorkspaces: a.RecentWorkspaces(), SidebarWidth: a.SidebarWidth, PinnedPaneWidth: a.PinnedPaneWidth, Workbench: a.SessionWorkbench}
	if a.HasWorkspace {
		session.Workspace = a.Workspace.Root
	}
	for _, id := range a.Order {
		doc := a.Documents[id]
		anchor, cursor := doc.Editor.Selection()
		session.Documents = append(session.Documents, SessionDocument{
			ID: id, Path: doc.Path, Cursor: cursor, Anchor: anchor,
			Affinity: doc.Editor.Affinity, View: a.Views[id], Preview: a.Preview == id && !doc.Dirty(),
		})
	}
	return session
}

func (a *Application) SaveSession(path string) error {
	data, err := json.MarshalIndent(a.Session(), "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	return workspace.AtomicWriteFile(path, append(data, '\n'), 0o600)
}

func LoadSession(path string) (Session, error) {
	info, err := os.Stat(path)
	if err != nil {
		return Session{}, err
	}
	if info.Size() > maxSessionBytes {
		return Session{}, errors.New("saved session exceeds the 1 MiB limit")
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return Session{}, err
	}
	var session Session
	if err := json.Unmarshal(data, &session); err != nil {
		return Session{}, err
	}
	// Sessions written before schema versioning used the same document fields
	// without a version. Their shape is compatible: new fields have safe zero
	// values, so migrate those files in memory instead of discarding them.
	if session.Version == 0 || session.Version == 1 {
		session.Version = sessionVersion
	}
	if session.Version != sessionVersion {
		return Session{}, errors.New("saved session has an unsupported version")
	}
	if len(session.RecentWorkspaces) > maxRecentWorkspaces || len(session.Recent) > 20 {
		return Session{}, errors.New("saved session contains too many recent paths")
	}
	if len(session.Workspace) > 32*1024 {
		return Session{}, errors.New("saved session contains an invalid workspace path")
	}
	for _, path := range session.RecentWorkspaces {
		if path == "" || len(path) > 32*1024 {
			return Session{}, errors.New("saved session contains an invalid recent workspace path")
		}
	}
	if len(session.Documents) > maxSessionDocs {
		return Session{}, fmt.Errorf("saved session contains more than %d documents", maxSessionDocs)
	}
	for _, saved := range session.Documents {
		if saved.Path == "" || len(saved.Path) > 32*1024 {
			return Session{}, errors.New("saved session contains an invalid document path")
		}
	}
	return session, nil
}

func (a *Application) RestoreSession(path string) error {
	session, err := LoadSession(path)
	if err != nil {
		return err
	}
	a.SessionUI = validSessionUI(session.UI)
	a.SetRecentWorkspaces(session.RecentWorkspaces)
	if session.SidebarWidth >= 180 && session.SidebarWidth <= 2048 {
		a.SidebarWidth = session.SidebarWidth
	}
	if session.PinnedPaneWidth >= 280 && session.PinnedPaneWidth <= 2048 &&
		!math.IsNaN(float64(session.PinnedPaneWidth)) && !math.IsInf(float64(session.PinnedPaneWidth), 0) {
		a.PinnedPaneWidth = session.PinnedPaneWidth
	}
	var restoreErrors []error
	if session.Workspace != "" {
		if err := a.OpenWorkspace(session.Workspace); err != nil {
			restoreErrors = append(restoreErrors, fmt.Errorf("workspace %q: %w", session.Workspace, err))
		}
	}
	restoredIDs := make(map[DocumentID]DocumentID, len(session.Documents))
	for _, saved := range session.Documents {
		if err := a.OpenDocument(saved.Path); err != nil {
			restoreErrors = append(restoreErrors, fmt.Errorf("document %q: %w", saved.Path, err))
			continue
		}
		id := a.Active
		restoredIDs[saved.ID] = id
		doc := a.Documents[id]
		doc.Editor.SetSelection(saved.Anchor, saved.Cursor)
		doc.Editor.SetAffinity(saved.Affinity)
		a.Views[id] = saved.View
		if saved.Preview && !doc.Dirty() {
			a.Preview = id
		}
	}
	if session.Active != "" {
		if restored, found := restoredIDs[session.Active]; found {
			a.Activate(restored)
		} else {
			a.Activate(session.Active)
		}
	}
	a.recent = append([]string(nil), session.Recent...)
	a.SessionWorkbench = restoredSessionWorkbench(session.Workbench, func(id DocumentID) (DocumentID, bool) {
		restored, found := restoredIDs[id]
		return restored, found
	})
	a.settleSessionWorkbench()
	if len(restoreErrors) > 0 {
		return errors.Join(restoreErrors...)
	}
	return nil
}

// ApplySessionView imports presentation-local caret and viewport state just
// before shutdown. It accepts only IDs already owned by the application.
func (a *Application) ApplySessionView(view SessionView) {
	if a == nil {
		return
	}
	a.SessionUI = validSessionUI(view.UI)
	for _, saved := range view.Documents {
		doc := a.Documents[saved.ID]
		if doc == nil || doc.Editor == nil {
			continue
		}
		doc.Editor.SetSelection(saved.Anchor, saved.Cursor)
		if saved.Affinity <= uint8(editor.AffinityTrailing) {
			doc.Editor.SetAffinity(editor.Affinity(saved.Affinity))
		}
		previousView := a.Views[saved.ID]
		a.Views[saved.ID] = ViewState{
			Density: previousView.Density,
			ScrollX: saved.ScrollX, ScrollXInitialized: true,
			ScrollY: saved.ScrollY, ScrollInitialized: true,
			LastRevision: doc.Revision(),
		}
	}
	if view.Active != "" && a.Documents[view.Active] != nil {
		a.Active = view.Active
	}
	if view.SidebarWidth >= 180 && view.SidebarWidth <= 2048 {
		a.SidebarWidth = view.SidebarWidth
	}
	if view.PinnedPaneWidth >= 280 && view.PinnedPaneWidth <= 2048 &&
		!math.IsNaN(float64(view.PinnedPaneWidth)) && !math.IsInf(float64(view.PinnedPaneWidth), 0) {
		a.PinnedPaneWidth = view.PinnedPaneWidth
	}
	if view.Workbench != nil {
		a.SessionWorkbench = restoredSessionWorkbench(view.Workbench, func(id DocumentID) (DocumentID, bool) {
			return id, a.Documents[id] != nil
		})
	}
	a.touchPresentation()
}

type recoveryPayload struct {
	Manifest recoveryManifest
	Files    map[string][]byte
	// Snapshots are used by MaybeWriteRecovery so capturing a payload on the
	// frame path copies only immutable piece descriptors. writeRecovery
	// materializes them immediately before the asynchronous file writes.
	Snapshots map[string]document.DocumentSnapshot
}

const (
	recoveryWriteThrottle = time.Second
	recoveryRunningRetry  = 250 * time.Millisecond
)

func (a *Application) captureRecovery() recoveryPayload {
	return a.captureRecoveryPayload(true)
}

func (a *Application) captureRecoveryPayload(materialize bool) recoveryPayload {
	payload := recoveryPayload{Files: make(map[string][]byte)}
	if !materialize {
		payload.Snapshots = make(map[string]document.DocumentSnapshot)
	}
	for _, id := range a.Order {
		doc := a.Documents[id]
		if !doc.Dirty() {
			continue
		}
		name := recoveryName(id) + ".bytes"
		snapshot := doc.Snapshot()
		if materialize {
			payload.Files[name] = snapshot.Materialize()
		} else {
			payload.Snapshots[name] = snapshot
		}
		anchor, cursor := doc.Editor.Selection()
		payload.Manifest.Documents = append(payload.Manifest.Documents, recoveryDocument{
			ID: id, Path: doc.Path, BytesFile: name, BaseVersion: doc.DiskVersion,
			Revision: doc.Revision(), Mode: doc.FileMode, Format: doc.Format,
			Cursor: cursor, Anchor: anchor, Affinity: doc.Editor.Affinity, View: a.Views[id],
		})
	}
	return payload
}

func writeRecovery(dir string, payload recoveryPayload) error {
	for name, snapshot := range payload.Snapshots {
		payload.Files[name] = snapshot.Materialize()
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	if len(payload.Manifest.Documents) == 0 {
		return clearRecovery(dir)
	}
	for name, data := range payload.Files {
		if err := workspace.AtomicWriteFile(filepath.Join(dir, name), data, 0o600); err != nil {
			return err
		}
	}
	data, err := json.MarshalIndent(payload.Manifest, "", "  ")
	if err != nil {
		return err
	}
	return workspace.AtomicWriteFile(filepath.Join(dir, "manifest.json"), append(data, '\n'), 0o600)
}

func (a *Application) WriteRecovery(dir string) error {
	return writeRecovery(dir, a.captureRecovery())
}

// MaybeWriteRecovery captures immutable buffer snapshots on the UI goroutine
// and performs materialization plus filesystem work asynchronously, keeping
// large recovery copies out of the keystroke-to-frame path. A clean payload
// also goes through the throttled async path so writeRecovery can clear stale
// files; authoritative document transitions additionally call
// refreshRecoverySnapshot (see below). A positive result is the delay until a
// caller should attempt another snapshot, including when an earlier snapshot
// is still in flight and may not contain the latest edit. The returned error
// is from a completed asynchronous write, if one was observed.
func (a *Application) MaybeWriteRecovery(dir string) (time.Duration, error) {
	if dir == "" {
		return 0, nil
	}
	// A failed startup restore must remain available for a later retry or an
	// explicit discard. Do not let an empty session overwrite it on the first
	// frame after startup.
	if a.recoveryWritesBlocked {
		return 0, nil
	}
	var previousErr error
	select {
	case previousErr = <-a.recoveryDone:
		a.recoveryRunning = false
	default:
	}
	retryAfter := time.Until(a.lastRecovery.Add(recoveryWriteThrottle))
	if a.recoveryRunning {
		if retryAfter <= 0 {
			return recoveryRunningRetry, previousErr
		}
		return retryAfter, previousErr
	}
	if retryAfter > 0 {
		return retryAfter, previousErr
	}
	payload := a.captureRecoveryPayload(false)
	a.lastRecovery = time.Now()
	a.recoveryRunning = true
	go func() { a.recoveryDone <- writeRecovery(dir, payload) }()
	return 0, previousErr
}

// SetRecoveryWritesBlocked prevents automatic recovery snapshots from
// replacing a pending snapshot that could not be restored. Startup uses this
// while retaining the original recovery files for a later retry.
func (a *Application) SetRecoveryWritesBlocked(blocked bool) {
	if a != nil {
		a.recoveryWritesBlocked = blocked
	}
}

// refreshRecoverySnapshot rewrites recovery synchronously after an
// authoritative document transition so a crash cannot resurrect stale bytes
// after save, reload, or explicit discard. These are user gestures, not the
// keystroke path, so blocking disk IO here is acceptable. It drains any
// in-flight MaybeWriteRecovery snapshot first, then captures current state.
// Best-effort: recovery errors never roll back the authoritative transition.
func (a *Application) refreshRecoverySnapshot() {
	dir := a.RecoveryDir
	if dir == "" {
		return
	}
	_ = a.FlushRecovery(dir)
	a.lastRecovery = time.Now()
}

func (a *Application) FlushRecovery(dir string) error {
	if a.recoveryWritesBlocked {
		return nil
	}
	var previousErr error
	if a.recoveryRunning {
		previousErr = <-a.recoveryDone
		a.recoveryRunning = false
	}
	// The asynchronous snapshot was captured before the caller's most recent
	// edits. Once it has drained, capture the current state synchronously so a
	// shutdown flush cannot leave recovery data behind an in-flight snapshot.
	return errors.Join(previousErr, a.WriteRecovery(dir))
}

func (a *Application) RestoreRecovery(dir string) error {
	data, err := os.ReadFile(filepath.Join(dir, "manifest.json"))
	if err != nil {
		return err
	}
	var manifest recoveryManifest
	if err := json.Unmarshal(data, &manifest); err != nil {
		return err
	}
	// Read every blob before mutating the document registry. A cleanup or copy
	// interrupted after the manifest is written can leave one referenced blob
	// unavailable; in that case startup can fall back to the regular session
	// without retaining a partially restored recovery state.
	recovered := make([][]byte, len(manifest.Documents))
	for i, saved := range manifest.Documents {
		bytes, err := os.ReadFile(filepath.Join(dir, saved.BytesFile))
		if err != nil {
			return err
		}
		recovered[i] = bytes
	}
	for i, saved := range manifest.Documents {
		if err := a.restoreRecoveredDocument(saved, recovered[i]); err != nil {
			return err
		}
	}
	a.recoveryWritesBlocked = false
	a.settleSessionWorkbench()
	return nil
}

func (a *Application) restoreRecoveredDocument(saved recoveryDocument, recovered []byte) error {
	id := saved.ID
	identityMismatch := false
	pathExists := false
	if _, err := os.Stat(saved.Path); err == nil {
		pathExists = true
		// Document IDs resolve symlinks. The link may have been retargeted
		// since the recovery snapshot, so opening the path can register a
		// different ID than the one in the manifest. Keep using the current
		// document, but force a conflict below so recovered bytes cannot be
		// silently applied to the new target.
		id = documentID(saved.Path)
		identityMismatch = id != saved.ID
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if identityMismatch {
		if _, exists := a.Documents[id]; exists {
			return errors.New("cannot restore recovery: retargeted document is already open")
		}
	}
	if _, exists := a.Documents[id]; !exists {
		if pathExists {
			if err := a.OpenDocument(saved.Path); err != nil {
				return err
			}
		} else {
			doc := document.New(saved.Path, recovered, string(language.DetectPath(saved.Path)))
			doc.FileMode, doc.Format, doc.DiskVersion = saved.Mode, saved.Format, saved.BaseVersion
			doc.MarkSaved()
			if err := doc.Insert(nil); err != nil {
				return err
			}
			doc.SavedRevision = ^uint64(0)
			a.Documents[saved.ID] = doc
			a.Order = append(a.Order, saved.ID)
			a.Views[saved.ID] = saved.View
		}
	}
	doc := a.Documents[id]
	if doc == nil {
		return errors.New("recovery document identity is unavailable")
	}
	_, hasFileView := a.FileViews[id]
	if identityMismatch || hasFileView || !doc.DiskVersion.Equal(saved.BaseVersion) {
		// Recovery stores the base fingerprint, but not a second copy of the
		// base bytes. Keep the recovered bytes as the local side and retain the
		// currently loaded disk bytes as the external side. The conflict gate
		// ensures ordinary Save cannot overwrite those external changes until
		// the user explicitly resolves the situation.
		a.Conflicts[id] = Conflict{
			Disk:            append([]byte(nil), doc.Editor.Buffer.Text()...),
			DiskVersion:     doc.DiskVersion,
			DiskMode:        doc.FileMode,
			DiskUnsupported: hasFileView,
		}
		// The recovery is editable text even when the current path has since
		// become an image or unsupported binary. Keep the external file behind
		// the conflict gate, but allow the recovered bytes to be saved elsewhere.
		delete(a.FileViews, id)
	}
	if string(doc.Editor.Buffer.Text()) != string(recovered) {
		if err := doc.ReplaceText(recovered); err != nil {
			return err
		}
	}
	doc.Editor.SetSelection(saved.Anchor, saved.Cursor)
	doc.Editor.SetAffinity(saved.Affinity)
	a.Views[id] = saved.View
	a.Active = id
	return nil
}

func (a *Application) ClearRecovery(dir string) error {
	err := clearRecovery(dir)
	if err == nil {
		a.recoveryWritesBlocked = false
	}
	return err
}

func clearRecovery(dir string) error {
	entries, err := os.ReadDir(dir)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	// Remove the manifest first. If cleanup is interrupted, leaving orphaned
	// blobs is safe; leaving a manifest that references missing blobs is not.
	if err := os.Remove(filepath.Join(dir, "manifest.json")); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	for _, entry := range entries {
		if entry.Name() == "manifest.json" {
			continue
		}
		if err := os.Remove(filepath.Join(dir, entry.Name())); err != nil {
			return err
		}
	}
	return nil
}

func recoveryName(id DocumentID) string {
	digest := sha256.Sum256([]byte(id))
	return hex.EncodeToString(digest[:])
}
