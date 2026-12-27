package backend

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
	"unsafe"

	"scratchpad/application"
	"scratchpad/commands"
	"scratchpad/document"
	"scratchpad/editor"
	"scratchpad/language"
	"scratchpad/workspace"
)

const (
	lifecycleStopped = "stopped"
	lifecycleRunning = "running"
)

type Runtime struct {
	mu                            sync.Mutex
	lifecycle                     string
	caliber                       *caliberRuntime
	app                           *application.Application
	revision                      uint64
	applicationRevision           uint64
	state                         StateEnvelope
	stateLeases                   int
	resourceLeases                int
	presentationEnabled           bool
	generation                    uint64
	asyncError                    string
	workspaceSearch               *workspaceSearchSession
	semanticZoom                  *semanticZoomSession
	semanticZoomJobs              chan semanticZoomJob
	semanticZoomStop              chan struct{}
	semanticZoomGeneration        uint64
	semanticZoomSupersededThrough uint64
	// Tests may block plan construction to exercise cancellation and lock ownership.
	semanticZoomBuilder           func(context.Context, application.SemanticZoomSnapshot) (application.SemanticZoomPlan, error)
	pendingSaveAs                 *pendingSaveAsConfirmation
	nextSaveAsToken               uint64
	recoveryDir                   string
	sessionPath                   string
	recentWorkspacesPath          string
	recentWorkspacesWritesBlocked bool
	recoveryTimer                 *time.Timer
	recoveryProfileLock           *recoveryProfileLock
	startupNotice                 string
	watcher                       *workspace.OSWatcher
	gitState                      GitState
	gitDiff                       GitDiff
	gitJobs                       chan gitJob
	gitStop                       chan struct{}
	gitContext                    context.Context
	gitCancel                     context.CancelFunc
	gitGeneration                 uint64
	gitRefreshPending             bool
	stateDirOverride              string
}

type pendingSaveAsConfirmation struct {
	token      uint64
	documentID application.DocumentID
	path       string
	version    workspace.DiskVersion
}

func NewRuntime() *Runtime {
	return &Runtime{lifecycle: lifecycleStopped}
}

func restoreRuntimeRecovery(app *application.Application, dir string) string {
	if app == nil || dir == "" {
		if app != nil {
			app.SetRecoveryWritesBlocked(true)
		}
		return "Recovery storage is unavailable. Unsaved changes will not be recoverable after a crash."
	}
	app.RecoveryDir = dir
	app.SetRecoveryWritesBlocked(true)
	_, err := os.Stat(filepath.Join(dir, "manifest.json"))
	if errors.Is(err, os.ErrNotExist) {
		app.SetRecoveryWritesBlocked(false)
		return ""
	}
	if err != nil {
		return fmt.Sprintf("Could not inspect unsaved recovery data: %v. Existing recovery files were preserved.", err)
	}
	if err := app.RestoreRecovery(dir); err != nil {
		// Preserve the original snapshot for a later retry. In particular, do
		// not allow the first running frame to replace a damaged manifest.
		app.SetRecoveryWritesBlocked(true)
		return fmt.Sprintf("Could not restore unsaved recovery data: %v. Existing recovery files were preserved.", err)
	}
	recovered := 0
	for _, id := range app.Order {
		if doc := app.Documents[id]; doc != nil && doc.Dirty() {
			recovered++
		}
	}
	if recovered == 0 {
		return ""
	}
	return fmt.Sprintf("Recovered unsaved changes in %d document(s) from the previous session. Review any external-change conflicts before saving.", recovered)
}

func joinStartupNotice(current, next string) string {
	if current == "" {
		return next
	}
	if next == "" {
		return current
	}
	return current + " " + next
}

func (r *Runtime) watchWorkspace(generation uint64, app *application.Application, events <-chan workspace.WatchEvent) {
	for event := range events {
		r.mu.Lock()
		if r.lifecycle != lifecycleRunning || r.generation != generation || r.app != app {
			r.mu.Unlock()
			return
		}
		app.HandleWatchEvent(event)
		app.ReconcileStale()
		if err := r.requestGitRefreshLocked(); err != nil {
			r.asyncError = joinStartupNotice(r.asyncError, fmt.Sprintf("Could not refresh Git status: %v", err))
		}
		next := stateFromApplication(r.revision+1, app.Snapshot(), r.presentationEnabled)
		next.StartupNotice = r.startupNotice
		if !samePublishedDocuments(r.state, next) {
			if err := r.publishApplicationState(); err != nil {
				r.asyncError = err.Error()
			}
		}
		r.mu.Unlock()
	}
}

func samePublishedDocuments(left, right StateEnvelope) bool {
	if left.Active != right.Active || left.HasWorkspace != right.HasWorkspace || left.WorkspaceRoot != right.WorkspaceRoot || left.SidebarWidth != right.SidebarWidth || left.PinnedPaneWidth != right.PinnedPaneWidth || left.SessionUI != right.SessionUI || len(left.Documents) != len(right.Documents) || len(left.RecentWorkspaces) != len(right.RecentWorkspaces) {
		return false
	}
	for i := range left.RecentWorkspaces {
		if left.RecentWorkspaces[i] != right.RecentWorkspaces[i] {
			return false
		}
	}
	for i := range left.Documents {
		if left.Documents[i] != right.Documents[i] {
			return false
		}
	}
	return true
}

func (r *Runtime) Start(input []byte) []byte {
	r.mu.Lock()
	defer r.mu.Unlock()

	request, response, ok := decodeStartRequest(input)
	if !ok {
		return marshalResponse(response)
	}
	if r.lifecycle == lifecycleRunning {
		return marshalResponse(errorResponse(request.RequestID, r.lifecycle, "already_running", "backend is already running", false))
	}
	caliber, err := loadCaliber()
	if err != nil {
		return marshalResponse(errorResponse(request.RequestID, lifecycleStopped, "caliber_unavailable", err.Error(), true))
	}
	app := application.New(nil)
	app.SetTrasher(workspace.NewOSTrasher())
	stateDir := r.stateDirOverride
	var stateDirErr error
	disableRecovery := os.Getenv("SCRATCHPAD_DISABLE_RECOVERY") == "1"
	disableSession := os.Getenv("SCRATCHPAD_DISABLE_SESSION") == "1"
	if disableRecovery {
		// The Alicorn integration harness reuses the c-shared singleton across
		// many test cases. Keep test fixtures out of the user's real recovery
		// store and prevent one test's unsaved files from leaking into another.
		app.SetRecoveryWritesBlocked(true)
	}
	if stateDir == "" && (!disableRecovery || !disableSession) {
		stateDir, stateDirErr = application.DefaultStateDir()
	}
	var recoveryProfileLock *recoveryProfileLock
	if stateDirErr == nil && stateDir != "" && !disableRecovery {
		recoveryProfileLock, err = acquireRecoveryProfileLock(stateDir)
		if err != nil {
			caliber.close()
			code := "recovery_profile_lock_failed"
			if errors.Is(err, ErrRecoveryProfileInUse) {
				code = "recovery_profile_in_use"
			}
			return marshalResponse(errorResponse(request.RequestID, lifecycleStopped, code, err.Error(), false))
		}
	}
	recoveryDir := ""
	sessionPath := ""
	recentWorkspacesPath := ""
	recentWorkspacesLoaded := false
	recentWorkspacesWritesBlocked := false
	var persistedRecentWorkspaces []string
	startupNotice := ""
	if stateDirErr != nil {
		if !disableSession {
			startupNotice = fmt.Sprintf("Saved session storage is unavailable: %v. The previous session cannot be restored or saved.", stateDirErr)
		}
		if !disableSession || !disableRecovery {
			startupNotice = joinStartupNotice(startupNotice, fmt.Sprintf("Recent workspace storage is unavailable: %v. Recent workspaces cannot be loaded or saved.", stateDirErr))
		}
		if !disableRecovery {
			app.SetRecoveryWritesBlocked(true)
			startupNotice = joinStartupNotice(startupNotice, fmt.Sprintf("Recovery storage is unavailable: %v. Unsaved changes will not be recoverable after a crash.", stateDirErr))
		}
	} else {
		if stateDir != "" {
			recentWorkspacesPath = filepath.Join(stateDir, "recent-workspaces.json")
			paths, err := application.LoadRecentWorkspaces(recentWorkspacesPath)
			if err == nil {
				persistedRecentWorkspaces = paths
				recentWorkspacesLoaded = true
			} else if !errors.Is(err, os.ErrNotExist) {
				// Keep an unreadable or newer-version file intact. A later explicit
				// Clear Recent command can replace it with a known empty version.
				recentWorkspacesWritesBlocked = true
				startupNotice = joinStartupNotice(startupNotice, fmt.Sprintf("Could not read recent workspace history: %v. The original file was preserved. Use Clear Recent to replace it.", err))
			}
		}
		if !disableSession {
			sessionPath = filepath.Join(stateDir, "session.json")
			if request.WorkspacePath == "" {
				if _, err := os.Stat(sessionPath); err != nil {
					if !errors.Is(err, os.ErrNotExist) {
						startupNotice = joinStartupNotice(startupNotice, fmt.Sprintf("Could not inspect the previous session: %v. Available files and crash recovery remain accessible.", err))
					}
				} else if err := app.RestoreSession(sessionPath); err != nil {
					// RestoreSession may return os.ErrNotExist for an individual
					// workspace or document path. The session file itself exists, so
					// surface those skipped entries instead of treating them as a
					// normal first launch.
					startupNotice = joinStartupNotice(startupNotice, fmt.Sprintf("Could not fully restore the previous session: %v. Available files and crash recovery remain accessible.", err))
				}
			} else if session, err := application.LoadSession(sessionPath); err == nil {
				app.SetRecentWorkspaces(session.RecentWorkspaces)
			} else if !errors.Is(err, os.ErrNotExist) {
				startupNotice = joinStartupNotice(startupNotice, fmt.Sprintf("Could not read the previous session history: %v.", err))
			}
		}
		if recentWorkspacesLoaded {
			// The standalone history is authoritative, including an explicitly
			// empty list after Clear Recent. Session restoration may have loaded
			// an older embedded copy for migration, so apply this after it.
			app.SetRecentWorkspaces(persistedRecentWorkspaces)
		}
	}
	if request.WorkspacePath != "" {
		if err := app.OpenWorkspace(request.WorkspacePath); err != nil {
			_ = recoveryProfileLock.Close()
			caliber.close()
			return marshalResponse(errorResponse(request.RequestID, lifecycleStopped, "application_error", err.Error(), false))
		}
	}
	if recentWorkspacesPath != "" && !recentWorkspacesWritesBlocked && (recentWorkspacesLoaded || len(app.RecentWorkspaces()) > 0) {
		if err := application.SaveRecentWorkspaces(recentWorkspacesPath, app.RecentWorkspaces()); err != nil {
			startupNotice = joinStartupNotice(startupNotice, fmt.Sprintf("Could not save recent workspace history: %v.", err))
		}
	}
	if !disableRecovery && stateDirErr == nil {
		recoveryDir = filepath.Join(stateDir, "recovery")
		app.RecoveryDir = recoveryDir
		startupNotice = joinStartupNotice(startupNotice, restoreRuntimeRecovery(app, recoveryDir))
	}
	watcher, watcherErr := workspace.NewOSWatcher()
	if watcherErr == nil {
		if err := app.SetWatcher(watcher); err != nil {
			_ = watcher.Close()
			_ = app.SetWatcher(nil)
			watcher = nil
			startupNotice = joinStartupNotice(startupNotice, fmt.Sprintf("External file-change monitoring is unavailable: %v. Save and workspace refresh will still recheck files.", err))
		}
	} else {
		startupNotice = joinStartupNotice(startupNotice, fmt.Sprintf("External file-change monitoring is unavailable: %v. Save and workspace refresh will still recheck files.", watcherErr))
	}
	r.caliber = caliber
	r.app = app
	memProfAttach(r)
	r.watcher = watcher
	r.recoveryProfileLock = recoveryProfileLock
	r.recoveryDir = recoveryDir
	r.sessionPath = sessionPath
	r.recentWorkspacesPath = recentWorkspacesPath
	r.recentWorkspacesWritesBlocked = recentWorkspacesWritesBlocked
	r.startupNotice = startupNotice
	r.lifecycle = lifecycleRunning
	r.revision = 0
	r.applicationRevision = 0
	r.state = StateEnvelope{}
	r.stateLeases = 0
	r.resourceLeases = 0
	r.presentationEnabled = false
	r.generation++
	r.asyncError = ""
	r.workspaceSearch = nil
	r.semanticZoom = nil
	r.semanticZoomGeneration = 0
	r.semanticZoomSupersededThrough = 0
	r.pendingSaveAs = nil
	r.nextSaveAsToken = 0
	r.gitGeneration = 0
	r.gitRefreshPending = false
	r.gitState = GitState{}
	r.gitDiff = GitDiff{}
	r.startGitWorkerLocked()
	if app.HasWorkspace {
		_ = r.requestGitRefreshLocked()
	}
	if err := r.publishApplicationState(); err != nil {
		if r.watcher != nil {
			_ = r.watcher.Close()
			r.watcher = nil
		}
		r.caliber.close()
		r.caliber = nil
		r.app = nil
		_ = r.recoveryProfileLock.Close()
		r.recoveryProfileLock = nil
		r.lifecycle = lifecycleStopped
		r.stopGitWorkerLocked()
		return marshalResponse(errorResponse(request.RequestID, lifecycleStopped, "caliber_error", err.Error(), true))
	}
	if watcher != nil {
		go r.watchWorkspace(r.generation, app, app.WatchEvents())
	}
	r.semanticZoomJobs = make(chan semanticZoomJob, 1)
	r.semanticZoomStop = make(chan struct{})
	go r.runSemanticZoomWorker(r.semanticZoomJobs, r.semanticZoomStop)
	response = okResponse(request.RequestID, r.lifecycle, r.revision)
	return marshalResponse(response)
}

func (r *Runtime) Stop(input []byte) []byte {
	r.mu.Lock()
	defer r.mu.Unlock()

	request, response, ok := decodeStopRequest(input, r.lifecycle)
	if !ok {
		return marshalResponse(response)
	}
	if r.lifecycle == lifecycleStopped {
		return marshalResponse(errorResponse(request.RequestID, lifecycleStopped, "already_stopped", "backend is already stopped", false))
	}
	if r.stateLeases != 0 {
		return marshalResponse(errorResponse(request.RequestID, r.lifecycle, "outstanding_state_leases", fmt.Sprintf("cannot stop with %d outstanding state lease(s)", r.stateLeases), false))
	}
	if r.resourceLeases != 0 {
		return marshalResponse(errorResponse(request.RequestID, r.lifecycle, "outstanding_resource_leases", fmt.Sprintf("cannot stop with %d outstanding resource lease(s)", r.resourceLeases), false))
	}
	if r.app != nil && request.Session != nil {
		r.app.ApplySessionView(*request.Session)
	}
	if r.app != nil && r.recoveryDir != "" {
		settle := r.app.FlushRecovery
		if request.DiscardUnsaved {
			settle = r.app.DiscardRecovery
		}
		if err := settle(r.recoveryDir); err != nil {
			return marshalResponse(errorResponse(request.RequestID, r.lifecycle, "recovery_flush_failed", fmt.Sprintf("could not preserve unsaved recovery data: %v", err), true))
		}
	}
	if r.app != nil && r.recentWorkspacesPath != "" && !r.recentWorkspacesWritesBlocked {
		if err := application.SaveRecentWorkspaces(r.recentWorkspacesPath, r.app.RecentWorkspaces()); err != nil {
			return marshalResponse(errorResponse(request.RequestID, r.lifecycle, "recent_workspaces_save_failed", fmt.Sprintf("could not save recent workspace history: %v", err), true))
		}
	}
	if r.app != nil && r.sessionPath != "" {
		if err := r.app.SaveSession(r.sessionPath); err != nil {
			return marshalResponse(errorResponse(request.RequestID, r.lifecycle, "session_save_failed", fmt.Sprintf("could not save the current session: %v", err), true))
		}
	}
	r.cancelRecoveryTimerLocked()
	r.generation++
	r.stopGitWorkerLocked()
	r.cancelWorkspaceSearchLocked()
	r.cancelSemanticZoomLocked()
	if r.semanticZoomStop != nil {
		close(r.semanticZoomStop)
		r.semanticZoomStop = nil
		r.semanticZoomJobs = nil
	}
	if r.app != nil {
		r.app.CloseDerived()
	}
	if r.watcher != nil {
		_ = r.watcher.Close()
		r.watcher = nil
	}
	memProfDetach(r)
	r.caliber.close()
	r.caliber = nil
	r.app = nil
	unlockErr := r.recoveryProfileLock.Close()
	r.recoveryProfileLock = nil
	r.lifecycle = lifecycleStopped
	r.revision = 0
	r.applicationRevision = 0
	r.state = StateEnvelope{}
	r.stateLeases = 0
	r.resourceLeases = 0
	r.presentationEnabled = false
	r.asyncError = ""
	r.pendingSaveAs = nil
	r.recoveryDir = ""
	r.sessionPath = ""
	r.recentWorkspacesPath = ""
	r.recentWorkspacesWritesBlocked = false
	r.startupNotice = ""
	if unlockErr != nil {
		return marshalResponse(errorResponse(request.RequestID, lifecycleStopped, "recovery_profile_unlock_failed", unlockErr.Error(), true))
	}
	return marshalResponse(Response{
		Version:   ProtocolVersion,
		RequestID: request.RequestID,
		Lifecycle: lifecycleStopped,
		OK:        true,
		Outcome:   Outcome{Code: "ok"},
	})
}

// AcquireLatestState records a state lease owned by the foreign client. The
// caller must release it with ReleaseState before requesting shutdown.
func (r *Runtime) AcquireLatestState() (caliberStateLease, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.lifecycle != lifecycleRunning {
		return caliberStateLease{}, errors.New("backend is not running")
	}
	lease, err := r.caliber.acquireLatestStateForTest()
	if err != nil {
		return caliberStateLease{}, err
	}
	r.stateLeases++
	return lease, nil
}

// ReleaseState releases one foreign state lease. Double release is rejected
// by the Caliber lease itself and does not decrement the accounting twice.
func (r *Runtime) ReleaseState(lease *caliberStateLease) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if lease == nil || lease.lease == nil {
		return errors.New("state lease is already released")
	}
	if r.caliber == nil {
		return errors.New("backend is not running")
	}
	r.caliber.releaseStateForTest(*lease)
	lease.Data = nil
	lease.Len = 0
	lease.lease = nil
	if r.stateLeases > 0 {
		r.stateLeases--
	}
	return nil
}

func (r *Runtime) NoteStateLeaseAcquired() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.lifecycle != lifecycleRunning {
		return errors.New("backend is not running")
	}
	r.stateLeases++
	return nil
}

func (r *Runtime) NoteStateLeaseReleased() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.stateLeases == 0 {
		return errors.New("no outstanding state lease")
	}
	r.stateLeases--
	return nil
}

// NoteResourceLeaseAcquired records the short-lived mapped-resource lease
// owned by the foreign client. The resource bytes may be copied and used only
// until the matching release notification.
func (r *Runtime) NoteResourceLeaseAcquired() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.lifecycle != lifecycleRunning {
		return errors.New("backend is not running")
	}
	r.resourceLeases++
	return nil
}

// NoteResourceLeaseReleased is deterministic: a release without a matching
// acquisition is rejected and does not underflow the accounting.
func (r *Runtime) NoteResourceLeaseReleased() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.resourceLeases == 0 {
		return errors.New("no outstanding resource lease")
	}
	r.resourceLeases--
	return nil
}

func (r *Runtime) Pump() []byte {
	r.mu.Lock()
	defer r.mu.Unlock()

	if r.lifecycle != lifecycleRunning {
		return marshalResponse(errorResponse(0, lifecycleStopped, "not_running", "backend is not running", false))
	}
	if r.recoveryDir != "" {
		r.maybeWriteRecoveryLocked()
	}
	if r.presentationEnabled && r.asyncError == "" {
		if err := r.pollDerivedLocked(); err != nil {
			r.asyncError = err.Error()
		}
	}
	commandBytes, err := r.caliber.takeCommand()
	if err != nil {
		if errors.Is(err, errNoCommand) {
			response := errorResponse(0, r.lifecycle, "no_command", "no pending Caliber command", true)
			response.Diagnostic = r.asyncError
			return marshalResponse(response)
		}
		return marshalResponse(errorResponse(0, r.lifecycle, "caliber_error", err.Error(), true))
	}
	request, response, ok := decodeCommandRequest(commandBytes, r.lifecycle)
	if !ok {
		return marshalResponse(response)
	}
	response.BasedOnRevision = request.BasedOnRevision
	if request.BasedOnRevision != 0 && request.BasedOnRevision != r.applicationRevision && !r.independentOfApplicationRevision(request) {
		response = errorResponse(request.RequestID, r.lifecycle, "stale_revision", fmt.Sprintf("based_on_revision %d does not match current application revision %d", request.BasedOnRevision, r.applicationRevision), false)
		response.BasedOnRevision = request.BasedOnRevision
		response.Revision = r.revision
		return marshalResponse(response)
	}
	if request.IncludePresentation {
		if err := r.enablePresentationLocked(request.DocumentID); err != nil {
			return marshalResponse(commandError(request, "caliber_error", err))
		}
	}
	recentWorkspacesBefore := r.app.RecentWorkspaces()
	profOn := memProfActive()
	var commandBefore memStatsValues
	if profOn {
		commandBefore = readMemStats()
	}
	response = r.applyCommand(request)
	if profOn {
		memProfRecordCommand(request.Command, commandBefore, readMemStats(), "")
	}
	if request.Command == "clear_recent_workspaces" || !sameWorkspacePathLists(recentWorkspacesBefore, r.app.RecentWorkspaces()) {
		if err := r.persistRecentWorkspaces(request.Command == "clear_recent_workspaces"); err != nil {
			r.asyncError = joinStartupNotice(r.asyncError, fmt.Sprintf("Could not save recent workspace history: %v.", err))
		}
	}
	if r.recoveryDir != "" {
		r.maybeWriteRecoveryLocked()
	}
	if r.presentationEnabled {
		r.app.PollDerived(time.Now())
		if err := r.publishPresentationReadinessIfChanged(); err != nil {
			r.asyncError = err.Error()
		}
	}
	if r.asyncError != "" {
		response.Diagnostic = r.asyncError
		r.asyncError = ""
	}
	return marshalResponse(response)
}

func sameWorkspacePathLists(left, right []string) bool {
	if len(left) != len(right) {
		return false
	}
	for index := range left {
		if left[index] != right[index] {
			return false
		}
	}
	return true
}

func (r *Runtime) persistRecentWorkspaces(allowReplace bool) error {
	if r == nil || r.app == nil || r.recentWorkspacesPath == "" {
		return nil
	}
	if r.recentWorkspacesWritesBlocked && !allowReplace {
		return nil
	}
	if err := application.SaveRecentWorkspaces(r.recentWorkspacesPath, r.app.RecentWorkspaces()); err != nil {
		return err
	}
	r.recentWorkspacesWritesBlocked = false
	return nil
}

// ReadImage is a dedicated readonly resource request. Its filesystem work runs
// outside r.mu so tab changes, input commands and publications remain usable.
// It never consumes the ordinary Caliber command queue.
func (r *Runtime) ReadImage(input []byte) []byte {
	r.mu.Lock()
	request, response, ok := decodeCommandRequest(input, r.lifecycle)
	if !ok || request.Command != "read_image" || r.lifecycle != lifecycleRunning {
		if ok {
			response = commandError(request, "image_unavailable", errors.New("image reader is not running or request is invalid"))
		}
		r.mu.Unlock()
		return marshalResponse(response)
	}
	app, generation := r.app, r.generation
	read, err := app.ImagePreviewRequest(application.DocumentID(request.DocumentID), request.ImageRevision)
	r.mu.Unlock()
	if err != nil {
		return marshalResponse(commandError(request, "image_unavailable", err))
	}
	data, err := read.Read()
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.lifecycle != lifecycleRunning || r.generation != generation || r.app != app {
		return marshalResponse(commandError(request, "image_unavailable", errors.New("image request outlived its backend session")))
	}
	current, currentErr := app.ImagePreviewRequest(application.DocumentID(request.DocumentID), request.ImageRevision)
	if currentErr != nil || current.Path != read.Path || !current.Version.Equal(read.Version) {
		return marshalResponse(commandError(request, "image_unavailable", errors.New("image document changed while reading")))
	}
	if err != nil {
		return marshalResponse(commandError(request, "image_unavailable", err))
	}
	resourceID, resourceGeneration, err := r.caliber.publishResource(data)
	if err != nil {
		return marshalResponse(commandError(request, "resource_unavailable", err))
	}
	response = okResponse(request.RequestID, r.lifecycle, r.revision)
	response.Resource = &ResourceDescriptor{ResourceID: resourceID, Generation: resourceGeneration, DocumentID: request.DocumentID, ImageRevision: request.ImageRevision, ApplicationRev: r.applicationRevision, ByteLen: uint64(len(data))}
	return marshalResponse(response)
}

// maybeWriteRecoveryLocked keeps the one-second recovery throttle compatible
// with the event-driven idle loop. If an edit arrives during the throttle (or
// while an older snapshot is still being written), schedule another async
// snapshot attempt instead of relying on another command or frame.
func (r *Runtime) maybeWriteRecoveryLocked() {
	if r.app == nil || r.recoveryDir == "" {
		return
	}
	delay, err := r.app.MaybeWriteRecovery(r.recoveryDir)
	if err != nil {
		r.asyncError = err.Error()
	}
	if delay <= 0 {
		r.cancelRecoveryTimerLocked()
		return
	}
	// Keep the existing timer rather than replacing it on every Pump call. If an
	// authoritative transition moves the recovery deadline, the callback
	// re-enters this method and recalculates before starting another snapshot.
	if r.recoveryTimer != nil {
		return
	}
	generation, app := r.generation, r.app
	var timer *time.Timer
	timer = time.AfterFunc(delay, func() {
		r.mu.Lock()
		defer r.mu.Unlock()
		if r.recoveryTimer != timer {
			return
		}
		r.recoveryTimer = nil
		if r.lifecycle != lifecycleRunning || r.generation != generation || r.app != app {
			return
		}
		// Re-enter the asynchronous path. If an older write is still running,
		// MaybeWriteRecovery schedules a bounded retry instead of blocking this
		// runtime lock on filesystem work.
		r.maybeWriteRecoveryLocked()
	})
	r.recoveryTimer = timer
}

func (r *Runtime) cancelRecoveryTimerLocked() {
	if r.recoveryTimer != nil {
		r.recoveryTimer.Stop()
		r.recoveryTimer = nil
	}
}

func (r *Runtime) enablePresentationLocked(documentID string) error {
	if r.presentationEnabled || r.app == nil {
		return nil
	}
	doc := r.app.Documents[application.DocumentID(documentID)]
	if doc == nil || (doc.RootLanguage != string(language.Markdown) && !application.AnalysisSupported(language.ID(doc.RootLanguage))) {
		return nil
	}
	r.presentationEnabled = true
	generation, app := r.generation, r.app
	app.SetWake(func() {
		r.handleDerivedWake(generation, app)
	})
	return nil
}

func (r *Runtime) handleDerivedWake(generation uint64, app *application.Application) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.lifecycle != lifecycleRunning || r.generation != generation || r.app != app || !r.presentationEnabled {
		return
	}
	if err := r.pollDerivedLocked(); err != nil {
		r.asyncError = err.Error()
	}
}

// pollDerivedLocked is called only while the runtime lifecycle mutex is held.
// Projection results can update shell presentation state, but they never
// advance ApplicationRev, so an editor command based on the source remains
// valid while a derived result arrives.
func (r *Runtime) pollDerivedLocked() error {
	if r.app == nil || !r.presentationEnabled {
		return nil
	}
	r.app.PollDerived(time.Now())
	return r.publishPresentationReadinessIfChanged()
}

func (r *Runtime) publishPresentationReadinessIfChanged() error {
	if r.app == nil || !r.presentationEnabled {
		return nil
	}
	next := stateFromApplication(r.revision+1, r.app.Snapshot(), true)
	if samePresentationReadiness(r.state, next) {
		return nil
	}
	return r.publishApplicationState()
}

func samePresentationReadiness(left, right StateEnvelope) bool {
	if len(left.Documents) != len(right.Documents) {
		return false
	}
	byID := make(map[string]StateDocument, len(left.Documents))
	for _, doc := range left.Documents {
		byID[doc.ID] = doc
	}
	for _, doc := range right.Documents {
		previous, ok := byID[doc.ID]
		if !ok || previous.InstanceID != doc.InstanceID || previous.PresentationReady != doc.PresentationReady || previous.PresentationRevision != doc.PresentationRevision {
			return false
		}
	}
	return true
}

func (r *Runtime) CaliberAPIPointer() unsafe.Pointer {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.lifecycle != lifecycleRunning {
		return nil
	}
	return r.caliber.apiPointer()
}

func (r *Runtime) CaliberContextPointer() unsafe.Pointer {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.lifecycle != lifecycleRunning {
		return nil
	}
	return r.caliber.contextPointer()
}

// independentOfApplicationRevision reports whether a command stays valid when
// unrelated application state has moved on since the frontend sent it. Parsing,
// Git and file watching all advance the application revision by themselves, so
// refusing these commands would lose typed text or skip a save.
func (r *Runtime) independentOfApplicationRevision(request CommandRequest) bool {
	switch request.Command {
	case "list_workspace_files", "browse_directory":
		// Path-only reads of the current workspace.
		return true
	case "save_document", "save_as_document":
		// These write whatever the document holds now.
		return true
	case "replace_document", "paste_document":
		// The command checks the document's instance and editor revision itself.
		// An editor revision is never reused for different bytes; undo and redo
		// return to a revision only together with its bytes.
		return request.SourceInstance != 0
	case "pinned_replace":
		document := r.app.Documents[application.DocumentID(request.DocumentID)]
		return document != nil && document.InstanceID() == request.SourceInstance && document.Revision() == request.EditorRevision
	}
	return false
}

func (r *Runtime) applyCommand(request CommandRequest) Response {
	if strings.HasPrefix(request.Command, "git_") {
		response := r.applyGitCommand(request)
		if response.OK && request.Command != "git_read_diff" {
			if err := r.publishApplicationState(); err != nil {
				return commandError(request, "caliber_error", err)
			}
			response.Revision = r.revision
		}
		return response
	}
	if strings.HasPrefix(request.Command, "pinned_") {
		return r.applyPinnedCommand(request)
	}
	var listing *DirectoryListing
	var workspaceFiles *WorkspaceFiles
	var workspaceBrowse *WorkspaceBrowse
	var edit *EditAck
	var closeDecision *CloseDecision
	var editorSelection *EditorSelection
	var matches []CurrentMatch
	var matchesTruncated bool
	var matchesReplaced int
	var sourceRefreshNeeded bool
	var searchPage *WorkspaceSearchPage
	var commandOutcome string
	publishState := true
	switch request.Command {
	case "ping", "snapshot":
	case "cancel_semantic_zoom":
		publishState = r.cancelSemanticZoomGenerationLocked(request.SemanticZoomGeneration)
	case "refresh_workspace":
		if !r.app.HasWorkspace {
			return commandError(request, "no_workspace", errors.New("no workspace is open"))
		}
		// Watch events normally reconcile immediately on the runtime's watcher
		// lane. A user-requested refresh also checks every open document so
		// conflict discovery remains available if native watching is unavailable.
		for _, id := range r.app.Order {
			if _, err := r.app.Reconcile(id); err != nil {
				return commandError(request, "application_error", err)
			}
		}
		entries, err := r.app.Workspace.ListWithOptions("", workspace.ListOptions{IncludeIgnored: request.IncludeIgnored})
		if err != nil {
			return commandError(request, "application_error", err)
		}
		value := directoryListing("", request.Limit, entries)
		if err := validateDirectoryListing(value); err != nil {
			return commandError(request, "invalid_path", err)
		}
		listing = &value
	case "create_file":
		if err := r.app.CreateFile(request.Path); err != nil {
			return commandError(request, "application_error", err)
		}
	case "create_folder":
		if err := r.app.CreateDirectory(request.Path); err != nil {
			return commandError(request, "application_error", err)
		}
	case "rename_path":
		if err := r.app.RenamePath(request.Path, request.Name); err != nil {
			return commandError(request, "application_error", err)
		}
	case "move_path":
		if err := r.app.MovePath(request.Path, request.RelativePath); err != nil {
			return commandError(request, "application_error", err)
		}
	case "reorder_documents":
		order := make([]application.DocumentID, len(request.DocumentOrder))
		orderChanged := len(order) != len(r.app.Order)
		for index, id := range request.DocumentOrder {
			order[index] = application.DocumentID(id)
			if index >= len(r.app.Order) || r.app.Order[index] != order[index] {
				orderChanged = true
			}
		}
		if orderChanged {
			if err := r.app.Reorder(order); err != nil {
				return commandError(request, "application_error", err)
			}
		}
		// Reordering is an explicit tab interaction, so dragging a preview tab
		// promotes it even when it is dropped back into its original position.
		previewPinned := r.app.PinPreview(r.app.Preview)
		if !orderChanged && !previewPinned {
			commandOutcome = CommandOutcomeNoOp
			publishState = false
		}
	case "trash_path":
		if err := r.app.TrashPath(request.Path, request.Discard); err != nil {
			if errors.Is(err, application.ErrDirty) {
				return commandError(request, "trash_requires_decision", err)
			}
			return commandError(request, "application_error", err)
		}
	case "open_path":
		if err := r.app.Dispatch(application.PresentationCommand{
			Kind:       application.PresentationOpenPath,
			Path:       request.Path,
			Preview:    request.Disposition == "preview",
			Background: request.Disposition == "background",
		}); err != nil {
			return commandError(request, "application_error", err)
		}
		if request.HasTargetByte {
			doc := r.app.Documents[r.app.Active]
			if doc != nil && doc.Editor != nil {
				targetByte := int(request.TargetByte)
				if targetByte > doc.Editor.Buffer.ByteLen() {
					targetByte = doc.Editor.Buffer.ByteLen()
				}
				doc.Editor.SetSelection(targetByte, targetByte)
				cursorLine, _ := doc.Editor.Buffer.LineAt(targetByte)
				editorSelection = &EditorSelection{
					DocumentID:     string(r.app.Active),
					EditorRevision: doc.Revision(),
					AnchorByte:     uint64(targetByte),
					CursorByte:     uint64(targetByte),
					CursorLine:     uint64(cursorLine),
				}
			}
		}
	case "open_workspace":
		path, err := resolveWorkspacePath(request.Path, r.app.Workspace.Root)
		if err != nil {
			return commandError(request, "workspace_open_failed", err)
		}
		destination, err := workspace.Open(path)
		if err != nil {
			return commandError(request, "workspace_open_failed", err)
		}
		if r.app.HasWorkspace && workspaceRootsEqual(r.app.Workspace.Root, destination.Root) {
			commandOutcome = CommandOutcomeNoOp
			publishState = false
			break
		}
		pinned := r.app.PinnedSnapshot()
		if len(pinned.Ranges) > 0 {
			if !request.Discard {
				return commandError(request, "workspace_switch_requires_confirmation", fmt.Errorf("switching workspaces will remove %d pinned references", len(pinned.Ranges)))
			}
			if request.PinRevision != pinned.Revision {
				return commandError(request, "stale_pinned_ranges", errors.New("pinned references changed while workspace confirmation was open; review the current references and try again"))
			}
		}
		if err := r.app.OpenWorkspace(destination.Root); err != nil {
			return commandError(request, "workspace_open_failed", err)
		}
		r.gitState = GitState{}
		r.gitDiff = GitDiff{}
		r.gitRefreshPending = false
		if err := r.requestGitRefreshLocked(); err != nil {
			r.asyncError = fmt.Sprintf("Could not refresh Git status: %v", err)
		}
	case "browse_directory":
		browse, err := browseWorkspaceDirectories(request.Path, request.BasePath)
		if err != nil {
			return commandError(request, "directory_browse_failed", err)
		}
		workspaceBrowse = browse
	case "clear_recent_workspaces":
		if !r.app.ClearRecentWorkspaces() {
			commandOutcome = CommandOutcomeNoOp
			publishState = false
		}
	case "select_document":
		if err := r.app.Dispatch(application.PresentationCommand{
			Kind:       application.PresentationSelectDocument,
			DocumentID: application.DocumentID(request.DocumentID),
		}); err != nil {
			return commandError(request, "application_error", err)
		}
	case "save_document":
		if err := r.app.Dispatch(application.PresentationCommand{
			Kind:       application.PresentationSaveDocument,
			DocumentID: application.DocumentID(request.DocumentID),
		}); err != nil {
			if errors.Is(err, application.ErrConflict) {
				if publishErr := r.publishApplicationState(); publishErr != nil {
					return commandError(request, "caliber_error", publishErr)
				}
			}
			return commandError(request, "application_error", err)
		}
	case "reload_conflict":
		documentID := application.DocumentID(request.DocumentID)
		status, err := r.app.Reconcile(documentID)
		if err != nil {
			return commandError(request, "application_error", err)
		}
		if status == application.StatusMissing {
			return commandError(request, "application_error", errors.New("file is missing on disk; recovered or local edits remain preserved"))
		}
		if err := r.app.ReloadDisk(documentID); err != nil {
			return commandError(request, "application_error", err)
		}
	case "keep_mine_conflict":
		if err := r.app.OverwriteDisk(application.DocumentID(request.DocumentID)); err != nil {
			if errors.Is(err, document.ErrDiskChanged) {
				if publishErr := r.publishApplicationState(); publishErr != nil {
					return commandError(request, "caliber_error", publishErr)
				}
			}
			return commandError(request, "application_error", err)
		}
	case "save_as_document":
		// A new Save As attempt invalidates any earlier unanswered overwrite
		// prompt. Only one native save dialog can be active in the frontend.
		r.pendingSaveAs = nil
		documentID := application.DocumentID(request.DocumentID)
		err := r.app.SaveAs(documentID, request.Path)
		if err != nil {
			var destinationExists *application.SaveAsDestinationExistsError
			if errors.As(err, &destinationExists) {
				r.nextSaveAsToken++
				if r.nextSaveAsToken == 0 {
					r.nextSaveAsToken++
				}
				r.pendingSaveAs = &pendingSaveAsConfirmation{
					token: r.nextSaveAsToken, documentID: documentID,
					path: destinationExists.Path, version: destinationExists.Version,
				}
				response := commandError(request, "save_as_destination_exists", err)
				response.Revision = r.revision
				response.SaveAsConflict = &SaveAsConflict{Token: r.nextSaveAsToken, Path: destinationExists.Path}
				return response
			}
			return commandError(request, "application_error", err)
		}
	case "confirm_save_as":
		pending := r.pendingSaveAs
		if pending == nil || pending.token != request.SaveAsToken || pending.documentID != application.DocumentID(request.DocumentID) {
			return commandError(request, "stale_save_as_confirmation", errors.New("Save As confirmation is no longer current; choose the destination again"))
		}
		r.pendingSaveAs = nil
		if err := r.app.ConfirmSaveAs(pending.documentID, pending.path, pending.version); err != nil {
			return commandError(request, "application_error", err)
		}
	case "cancel_save_as":
		if pending := r.pendingSaveAs; pending != nil && pending.token == request.SaveAsToken && pending.documentID == application.DocumentID(request.DocumentID) {
			r.pendingSaveAs = nil
		}
		publishState = false
	case "close_document":
		if err := r.app.Dispatch(application.PresentationCommand{
			Kind:       application.PresentationCloseDocument,
			DocumentID: application.DocumentID(request.DocumentID),
			Discard:    request.Discard,
		}); err != nil {
			if errors.Is(err, application.ErrDirty) {
				id := request.DocumentID
				if id == "" {
					id = string(r.app.Active)
				}
				closeDecision = &CloseDecision{
					DocumentID: id,
					Dirty:      true,
					CanSave:    true,
					CanDiscard: true,
				}
				response := commandError(request, "close_requires_decision", err)
				response.CloseDecision = closeDecision
				response.Revision = r.revision
				return response
			}
			return commandError(request, "application_error", err)
		}
	case "replace_document", "find_replace_current", "paste_document":
		if _, readOnly := r.app.FileViews[application.DocumentID(request.DocumentID)]; readOnly {
			return commandError(request, "read_only_document", application.ErrReadOnlyFileView)
		}
		if request.SourceInstance != 0 {
			document := r.app.Documents[application.DocumentID(request.DocumentID)]
			if document == nil || document.InstanceID() != request.SourceInstance {
				return commandError(request, "stale_document_instance", errors.New("document instance changed before the edit was applied"))
			}
		}
		replacement := make([]byte, len(request.Replacement))
		for i, value := range request.Replacement {
			replacement[i] = byte(value)
		}
		var appliedEdit editor.AppliedEdit
		var err error
		if request.Command == "find_replace_current" {
			beforeAnchor, beforeCursor := 0, 0
			if doc := r.app.Documents[application.DocumentID(request.DocumentID)]; doc != nil && doc.Editor != nil {
				beforeAnchor, beforeCursor = doc.Editor.Selection()
			}
			if request.HasSelectionState {
				beforeAnchor, beforeCursor = int(request.BeforeAnchorByte), int(request.BeforeCursorByte)
			}
			appliedEdit, err = r.app.ReplaceCurrentMatchWithOptions(
				application.DocumentID(request.DocumentID), request.EditorRevision,
				application.CurrentMatch{Start: int(request.StartByte), End: int(request.EndByte)},
				[]byte(request.Query), replacement, beforeAnchor, beforeCursor,
				application.FindOptions{MatchCase: request.MatchCase, WholeWord: request.WholeWord},
			)
		} else if request.Command == "paste_document" {
			appliedEdit, err = r.app.PasteDocument(
				application.DocumentID(request.DocumentID), request.EditorRevision,
				int(request.StartByte), int(request.EndByte), replacement,
				int(request.BeforeAnchorByte), int(request.BeforeCursorByte),
			)
		} else {
			appliedEdit, err = r.app.ReplaceDocument(application.PresentationCommand{
				Kind: application.PresentationReplaceDocument, DocumentID: application.DocumentID(request.DocumentID),
				ActionID:       request.ActionID,
				EditorRevision: request.EditorRevision, StartByte: int(request.StartByte), EndByte: int(request.EndByte),
				Replacement: replacement, HasSelectionState: request.HasSelectionState,
				BeforeAnchorByte: int(request.BeforeAnchorByte), BeforeCursorByte: int(request.BeforeCursorByte),
				AfterAnchorByte: int(request.AfterAnchorByte), AfterCursorByte: int(request.AfterCursorByte),
				TypingGroupID: request.TypingGroupID,
			})
		}
		if err != nil {
			if errors.Is(err, application.ErrStaleEditorRevision) {
				return commandError(request, "stale_editor_revision", err)
			}
			if errors.Is(err, application.ErrStaleFindMatch) {
				return commandError(request, "stale_find_match", err)
			}
			return commandError(request, "application_error", err)
		}
		if appliedEdit.SourceEdit.AfterRevision == appliedEdit.SourceEdit.BeforeRevision {
			publishState = false
			commandOutcome = CommandOutcomeNoOp
			break
		}
		sourceEdit := appliedEdit.SourceEdit
		sourceInstance := uint64(0)
		if document := r.app.Documents[application.DocumentID(request.DocumentID)]; document != nil {
			sourceInstance = document.InstanceID()
		}
		edit = &EditAck{DocumentID: request.DocumentID, SourceInstance: sourceInstance, EditorRevision: sourceEdit.AfterRevision,
			StartByte: uint64(sourceEdit.StartByte), OldEndByte: uint64(sourceEdit.OldEndByte), NewEndByte: uint64(sourceEdit.NewEndByte)}
		if !bytes.Equal(appliedEdit.Replacement, replacement) || bytes.ContainsAny(replacement, "\r\n") {
			edit.AppliedReplacement = make([]int, len(appliedEdit.Replacement))
			for i, value := range appliedEdit.Replacement {
				edit.AppliedReplacement[i] = int(value)
			}
		}
		if request.Command == "paste_document" {
			doc := r.app.Documents[application.DocumentID(request.DocumentID)]
			anchor, cursor := doc.Editor.Selection()
			cursorLine, _ := doc.Editor.Buffer.LineAt(cursor)
			editorSelection = &EditorSelection{
				DocumentID: request.DocumentID, EditorRevision: sourceEdit.AfterRevision,
				AnchorByte: uint64(anchor), CursorByte: uint64(cursor), CursorLine: uint64(cursorLine),
			}
			sourceRefreshNeeded = true
		}
	case "find_replace_all":
		if _, readOnly := r.app.FileViews[application.DocumentID(request.DocumentID)]; readOnly {
			return commandError(request, "read_only_document", application.ErrReadOnlyFileView)
		}
		replacement := make([]byte, len(request.Replacement))
		for i, value := range request.Replacement {
			replacement[i] = byte(value)
		}
		beforeAnchor, beforeCursor := 0, 0
		if doc := r.app.Documents[application.DocumentID(request.DocumentID)]; doc != nil && doc.Editor != nil {
			beforeAnchor, beforeCursor = doc.Editor.Selection()
		}
		if request.HasSelectionState {
			beforeAnchor, beforeCursor = int(request.BeforeAnchorByte), int(request.BeforeCursorByte)
		}
		result, err := r.app.ReplaceAllCurrentWithOptions(application.DocumentID(request.DocumentID), request.EditorRevision,
			[]byte(request.Query), replacement, beforeAnchor, beforeCursor,
			application.FindOptions{MatchCase: request.MatchCase, WholeWord: request.WholeWord})
		if err != nil {
			if errors.Is(err, application.ErrStaleEditorRevision) {
				return commandError(request, "stale_editor_revision", err)
			}
			return commandError(request, "application_error", err)
		}
		matchesReplaced = result.MatchCount
		if result.Changed {
			sourceRefreshNeeded = true
			editorSelection = &EditorSelection{DocumentID: request.DocumentID,
				EditorRevision: result.EditorRevision, AnchorByte: uint64(result.AnchorByte),
				CursorByte: uint64(result.CursorByte), CursorLine: uint64(result.CursorLine)}
		} else {
			publishState = false
			commandOutcome = CommandOutcomeNoOp
		}
	case "execute_command":
		documentID := application.DocumentID(request.DocumentID)
		if _, readOnly := r.app.FileViews[documentID]; readOnly {
			return commandError(request, "read_only_document", application.ErrReadOnlyFileView)
		}
		doc := r.app.Documents[documentID]
		if doc == nil || doc.Editor == nil {
			return commandError(request, "unknown_document", errors.New("unknown document"))
		}
		if doc.Revision() != request.EditorRevision {
			return commandError(request, "stale_editor_revision", fmt.Errorf("expected editor revision %d, current %d", request.EditorRevision, doc.Revision()))
		}
		anchor, cursor := int(request.EditorAnchorByte), int(request.EditorCursorByte)
		if anchor > doc.Editor.Buffer.ByteLen() || cursor > doc.Editor.Buffer.ByteLen() {
			return commandError(request, "invalid_editor_selection", errors.New("editor selection is outside the document"))
		}
		doc.Editor.SetSelection(anchor, cursor)
		doc.Editor.BreakUndoGroup()
		commandRequest, err := commands.NewRequest(doc, commands.ID(request.ActionID))
		if err != nil {
			return commandError(request, "command_unavailable", err)
		}
		commandRequest.Argument = request.Argument
		outcome := commands.Execute(commandRequest)
		if outcome.Status == commands.ResultFailed {
			if outcome.Err == nil {
				response := commandError(request, "command_failed", errors.New("editor command failed"))
				response.CommandOutcome = CommandOutcomeFailed
				return response
			}
			response := commandError(request, "command_failed", outcome.Err)
			response.CommandOutcome = CommandOutcomeFailed
			return response
		}
		if outcome.Status == commands.ResultUnavailable {
			message := fmt.Errorf("command %q is unavailable in the current editor context", request.ActionID)
			if outcome.Err != nil {
				message = outcome.Err
			}
			response := commandError(request, "command_unavailable", message)
			response.CommandOutcome = CommandOutcomeUnavailable
			return response
		}
		if outcome.Status == commands.ResultNoOp {
			commandOutcome = CommandOutcomeNoOp
			publishState = false
		} else if outcome.Status == commands.ResultExecuted && outcome.Changed() {
			_, err = r.app.ReplaceDocument(application.PresentationCommand{
				Kind:              application.PresentationReplaceDocument,
				DocumentID:        documentID,
				EditorRevision:    request.EditorRevision,
				StartByte:         outcome.Start,
				EndByte:           outcome.End,
				Replacement:       outcome.Replacement,
				HasSelectionState: true,
				BeforeAnchorByte:  anchor,
				BeforeCursorByte:  cursor,
				AfterAnchorByte:   outcome.Anchor,
				AfterCursorByte:   outcome.Cursor,
			})
			if err != nil {
				response := commandError(request, "command_failed", err)
				response.CommandOutcome = CommandOutcomeFailed
				return response
			}
			commandOutcome = CommandOutcomeExecutedEdit
		} else if outcome.Status == commands.ResultExecuted {
			doc.Editor.SetSelection(outcome.Anchor, outcome.Cursor)
			commandOutcome = CommandOutcomeSelectionOnly
			publishState = false
		}
		anchor, cursor = doc.Editor.Selection()
		cursorLine, ok := doc.Editor.Buffer.LineAt(cursor)
		if !ok {
			return commandError(request, "command_failed", errors.New("editor command returned a cursor outside the document"))
		}
		editorSelection = &EditorSelection{
			DocumentID:     request.DocumentID,
			EditorRevision: doc.Revision(),
			AnchorByte:     uint64(anchor),
			CursorByte:     uint64(cursor),
			CursorLine:     uint64(cursorLine),
		}
	case string(commands.EditUndo), string(commands.EditRedo):
		documentID := application.DocumentID(request.DocumentID)
		if documentID == "" {
			documentID = r.app.Active
		}
		if _, readOnly := r.app.FileViews[documentID]; readOnly {
			return commandError(request, "read_only_document", application.ErrReadOnlyFileView)
		}
		var err error
		if request.Command == string(commands.EditUndo) {
			err = r.app.UndoDocument(documentID)
		} else {
			err = r.app.RedoDocument(documentID)
		}
		if err != nil {
			return commandError(request, "application_error", err)
		}
		if documentID == "" {
			documentID = r.app.Active
		}
		doc := r.app.Documents[documentID]
		anchor, cursor := doc.Editor.Selection()
		cursorLine, ok := doc.Editor.Buffer.LineAt(cursor)
		if !ok {
			return commandError(request, "application_error", errors.New("restored editor cursor is outside the document"))
		}
		editorSelection = &EditorSelection{
			DocumentID:     string(documentID),
			EditorRevision: doc.Revision(),
			AnchorByte:     uint64(anchor),
			CursorByte:     uint64(cursor),
			CursorLine:     uint64(cursorLine),
		}
	case "find_current":
		publishState = false
		limit := request.MaxMatches
		if limit == 0 {
			limit = MaxFindMatches
		}
		found := r.app.FindCurrentLimitedWithOptions(application.DocumentID(request.DocumentID), []byte(request.Query), limit+1,
			application.FindOptions{MatchCase: request.MatchCase, WholeWord: request.WholeWord})
		if len(found) > limit {
			matchesTruncated = true
			found = found[:limit]
		}
		matches = make([]CurrentMatch, 0, len(found))
		for _, match := range found {
			matches = append(matches, CurrentMatch{
				Start:  match.Start,
				End:    match.End,
				Line:   match.Line,
				Column: match.Column,
			})
		}
	case "workspace_search_start":
		if err := r.startWorkspaceSearch(request.SearchGeneration, request.Query); err != nil {
			return commandError(request, "application_error", err)
		}
	case "workspace_search_cancel":
		publishState = r.cancelWorkspaceSearchGeneration(request.SearchGeneration)
	case "workspace_search_take_page":
		publishState = false
		var err error
		searchPage, err = r.takeWorkspaceSearchPage(request.SearchGeneration)
		if err != nil {
			return commandError(request, "stale_search_generation", err)
		}
	case "list_directory":
		if !r.app.HasWorkspace {
			return commandError(request, "no_workspace", errors.New("no workspace is open"))
		}
		entries, err := r.app.Workspace.ListWithOptions(request.RelativePath, workspace.ListOptions{IncludeIgnored: request.IncludeIgnored})
		if err != nil {
			return commandError(request, "application_error", err)
		}
		value := directoryListing(request.RelativePath, request.Limit, entries)
		if err := validateDirectoryListing(value); err != nil {
			return commandError(request, "invalid_path", err)
		}
		listing = &value
	case "list_workspace_files":
		publishState = false
		if !r.app.HasWorkspace {
			return commandError(request, "no_workspace", errors.New("no workspace is open"))
		}
		paths, truncated, err := r.app.Workspace.QuickOpenFiles(context.Background())
		if err != nil {
			return commandError(request, "application_error", err)
		}
		workspaceFiles = &WorkspaceFiles{Paths: paths, Truncated: truncated}
	case "read_visible_lines":
		response, err := r.readVisibleLines(request)
		if err != nil {
			return commandError(request, "application_error", err)
		}
		return response
	case "read_semantic_zoom":
		return r.readSemanticZoomLocked(request)
	case "read_editor_folds":
		plan, err := r.app.QueryEditorFolds(application.DocumentID(request.DocumentID), request.EditorRevision)
		if err != nil {
			code := "folds_unavailable"
			if errors.Is(err, application.ErrStaleEditorRevision) {
				code = "stale_editor_revision"
			}
			return commandError(request, code, err)
		}
		if !plan.Ready {
			if err := r.enablePresentationLocked(request.DocumentID); err != nil {
				return commandError(request, "folds_unavailable", err)
			}
		}
		response := okResponse(request.RequestID, r.lifecycle, r.revision)
		response.BasedOnRevision = request.BasedOnRevision
		response.EditorFolds = editorFoldsFromApplication(plan)
		return response
	case "set_view_density":
		if err := r.app.SetViewDensity(application.DocumentID(request.DocumentID), application.ViewDensity(request.ViewDensity)); err != nil {
			return commandError(request, "application_error", err)
		}
	case "read_view_window":
		publishState = false
		if err := r.enablePresentationLocked(request.DocumentID); err != nil {
			return commandError(request, "view_unavailable", err)
		}
		var window application.ViewWindow
		var err error
		if request.ProjectionKind == "" {
			window, err = r.app.QueryView(application.DocumentID(request.DocumentID), int(request.ProjectionFirst), int(request.ProjectionLimit))
		} else {
			window, err = r.app.QueryStructuralView(
				application.DocumentID(request.DocumentID),
				application.StructuralProjectionKind(request.ProjectionKind),
				int(request.ProjectionFirst),
				int(request.ProjectionLimit),
			)
		}
		if err != nil {
			return commandError(request, "view_unavailable", err)
		}
		response := okResponse(request.RequestID, r.lifecycle, r.revision)
		response.BasedOnRevision = request.BasedOnRevision
		response.SemanticViewWindow = semanticViewWindowFromApplication(window)
		return response
	case "read_image":
		data, err := r.app.ImagePreviewBytes(application.DocumentID(request.DocumentID), request.ImageRevision)
		if err != nil {
			return commandError(request, "image_unavailable", err)
		}
		resourceID, generation, err := r.caliber.publishResource(data)
		if err != nil {
			return commandError(request, "resource_unavailable", err)
		}
		response := okResponse(request.RequestID, r.lifecycle, r.revision)
		response.BasedOnRevision = request.BasedOnRevision
		response.Resource = &ResourceDescriptor{
			ResourceID:     resourceID,
			Generation:     generation,
			DocumentID:     request.DocumentID,
			ApplicationRev: r.applicationRevision,
			ImageRevision:  request.ImageRevision,
			ByteLen:        uint64(len(data)),
		}
		return response
	default:
		return commandError(request, "unknown_command", fmt.Errorf("unknown command %q", request.Command))
	}
	if publishState {
		if err := r.publishApplicationState(); err != nil {
			return commandError(request, "caliber_error", err)
		}
	}
	response := okResponse(request.RequestID, r.lifecycle, r.revision)
	response.BasedOnRevision = request.BasedOnRevision
	response.DirectoryListing = listing
	response.WorkspaceFiles = workspaceFiles
	response.WorkspaceBrowse = workspaceBrowse
	response.Edit = edit
	response.EditorSelection = editorSelection
	response.CommandOutcome = commandOutcome
	response.CloseDecision = closeDecision
	response.Matches = matches
	response.MatchesTruncated = matchesTruncated
	response.MatchesReplaced = matchesReplaced
	response.SourceRefreshNeeded = sourceRefreshNeeded
	response.WorkspaceSearchPage = searchPage
	return response
}

func (r *Runtime) readVisibleLines(request CommandRequest) (Response, error) {
	doc, ok := r.app.Documents[application.DocumentID(request.DocumentID)]
	if !ok || doc == nil || doc.Editor == nil {
		return Response{}, errors.New("unknown document")
	}
	if request.SourceInstance != 0 && doc.InstanceID() != request.SourceInstance {
		return Response{}, errors.New("document instance changed before the visible source window was read")
	}
	buffer := doc.Editor.Buffer
	lineCount := buffer.LineCount()
	startLine := int(request.StartLine)
	resolvedAnchorByte := uint64(0)
	resolvedAnchorLine := uint64(0)
	anchorResolved := false
	if request.HasSourceAnchor {
		position, mapped := doc.Editor.MapSourcePosition(request.SourceAnchorRevision, int(request.SourceAnchorByte))
		if !mapped {
			position = min(int(request.SourceAnchorByte), buffer.ByteLen())
			if position < 0 {
				position = 0
			}
		}
		anchorLine, lineOK := buffer.LineAt(position)
		if lineOK {
			oldAnchorLine := int(request.SourceAnchorLine)
			startLine += anchorLine - oldAnchorLine
			startLine = max(0, min(startLine, lineCount-1))
			resolvedAnchorByte = uint64(position)
			resolvedAnchorLine = uint64(anchorLine)
			anchorResolved = true
		}
	}
	if startLine < 0 || startLine >= lineCount {
		return Response{}, fmt.Errorf("start_line %d is outside the document's %d lines", startLine, lineCount)
	}

	lineStart, lineEnd, lineOK := buffer.LineRange(startLine)
	if !lineOK {
		return Response{}, errors.New("requested line is unavailable")
	}
	if lineEnd > lineStart && lineEnd < buffer.ByteLen() {
		if last, exists := buffer.ByteAt(lineEnd - 1); exists && last == '\r' {
			if next, exists := buffer.ByteAt(lineEnd); exists && next == '\n' {
				lineEnd--
			}
		}
	}
	lineByteLength := lineEnd - lineStart
	useLineChunk := request.AnchorByte != 0 || lineByteLength > MaxVisibleLineChunkBytes
	var lines []byte
	var startByte, endLine int
	var truncated bool
	var describedLineByteLength int
	var err error
	if useLineChunk {
		chunkLimit := min(int(request.MaxBytes), MaxVisibleLineChunkBytes)
		anchorByte := int(request.AnchorByte)
		lines, startByte, lineByteLength, truncated, err = buffer.BoundedLineChunk(startLine, anchorByte, chunkLimit)
		describedLineByteLength = lineByteLength
		endLine = startLine + 1
	} else {
		lines, startByte, endLine, truncated, err = buffer.BoundedLines(
			startLine,
			int(request.MaxLines),
			int(request.MaxBytes),
		)
		// Only describe a line as an incomplete single-line window when the
		// byte limit cut through its content. BoundedLines also marks a result
		// truncated when maxLines stops before later lines; in that case the
		// returned first line can include its LF terminator, which is not part
		// of LineRange's logical line length.
		if truncated && endLine == startLine+1 && len(lines) < lineByteLength {
			describedLineByteLength = lineEnd - lineStart
		}
	}
	if err != nil {
		return Response{}, err
	}
	var payload []byte
	var metadataByteLen uint64
	if request.IncludePresentation {
		var presentationRevision uint64
		var ready, metadataTruncated bool
		var spans, blocks []presentationWireRecord
		presentationRevision, ready, metadataTruncated, spans, blocks = windowPresentation(doc, startByte, lines)
		payload, err = encodeVisibleSliceV2(r.applicationRevision, doc.Revision(), uint64(startLine), uint64(endLine), truncated, lines, presentationRevision, ready, metadataTruncated, spans, blocks)
		metadataByteLen = uint64(presentationTrailerHeaderBytes + (len(spans)+len(blocks))*presentationRecordBytes)
	} else {
		payload, err = encodeVisibleSlice(r.applicationRevision, doc.Revision(), uint64(startLine), uint64(endLine), truncated, lines)
	}
	if err != nil {
		return Response{}, err
	}
	resourceID, generation, err := r.caliber.publishResource(payload)
	if err != nil {
		return Response{}, err
	}
	response := okResponse(request.RequestID, r.lifecycle, r.revision)
	response.BasedOnRevision = request.BasedOnRevision
	response.Resource = &ResourceDescriptor{
		ResourceID:       resourceID,
		Generation:       generation,
		DocumentID:       request.DocumentID,
		ApplicationRev:   r.applicationRevision,
		EditorRevision:   doc.Revision(),
		StartLine:        uint64(startLine),
		EndLine:          uint64(endLine),
		ByteLen:          uint64(len(lines)),
		Truncated:        truncated,
		StartByte:        uint64(startByte),
		LineByteLength:   uint64(describedLineByteLength),
		MetadataByteLen:  metadataByteLen,
		HasSourceAnchor:  anchorResolved,
		SourceAnchorByte: resolvedAnchorByte,
		SourceAnchorLine: resolvedAnchorLine,
	}
	return response, nil
}

func commandError(request CommandRequest, code string, err error) Response {
	response := errorResponse(request.RequestID, lifecycleRunning, code, err.Error(), false)
	response.BasedOnRevision = request.BasedOnRevision
	return response
}

func (r *Runtime) publishApplicationState() error {
	r.cancelStaleSemanticZoomLocked()
	snapshot := r.app.Snapshot()
	state := stateFromApplication(r.revision+1, snapshot, r.presentationEnabled)
	state.StartupNotice = r.startupNotice
	state.Git = gitStateClone(r.gitState)
	if session := r.semanticZoom; session != nil {
		state.SemanticZoomGeneration = session.generation
		state.SemanticZoomReady = session.done
	}
	state.SemanticZoomSupersededThrough = r.semanticZoomSupersededThrough
	if search := r.workspaceSearch; search != nil {
		state.WorkspaceSearchGeneration = search.generation
		state.WorkspaceSearchSequence = search.sequence
		state.WorkspaceSearchCount = search.count
		state.WorkspaceSearchPageAvailable = search.page != nil
		state.WorkspaceSearchDone = search.done
		state.WorkspaceSearchTruncated = search.truncated
	}
	if err := validateStatePaths(state); err != nil {
		return err
	}
	payload, err := json.Marshal(state)
	if err != nil {
		return err
	}
	revision, err := r.caliber.publishState(payload)
	if err != nil {
		return err
	}
	// Caliber has copied the bounded payload by this point. The foreign client
	// owns the read lease and validates the table/state schema on its side, so
	// do not perform an extra Go read/copy/unmarshal merely to echo our own
	// publication back into the runtime.
	state.Revision = revision
	r.revision = revision
	r.applicationRevision = snapshot.Revision
	r.state = state
	return nil
}

func validateDirectoryListing(listing DirectoryListing) error {
	if !utf8.ValidString(listing.RelativePath) {
		return errors.New("relative_path contains invalid UTF-8")
	}
	for _, entry := range listing.Entries {
		if !utf8.ValidString(entry.Name) || !utf8.ValidString(entry.Path) {
			return errors.New("directory entry contains invalid UTF-8")
		}
	}
	return nil
}

func validateStatePaths(state StateEnvelope) error {
	values := []string{state.WorkspaceRoot, state.Active}
	values = append(values, state.RecentWorkspaces...)
	for _, document := range state.Documents {
		values = append(values, document.ID, document.Path, document.Status, document.Language)
	}
	for _, value := range values {
		if !utf8.ValidString(value) {
			return errors.New("application state contains invalid UTF-8")
		}
	}
	return nil
}
