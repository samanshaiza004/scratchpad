package backend

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"

	"scratchpad/application"
	"scratchpad/sourcecontrol"
)

type gitJob struct {
	runtimeGeneration uint64
	gitGeneration     uint64
	workspaceRoot     string
	repositoryRoot    string
	command           string
	path              string
	originalPath      string
	message           string
	requestID         uint64
	stageExpectation  *sourcecontrol.StageExpectation
	kind              string
	revision          string
	untracked         bool
}

func (r *Runtime) startGitWorkerLocked() {
	r.gitContext, r.gitCancel = context.WithCancel(context.Background())
	r.gitJobs = make(chan gitJob, 16)
	r.gitStop = make(chan struct{})
	go r.runGitWorker(r.gitContext, r.gitJobs, r.gitStop)
}

func (r *Runtime) stopGitWorkerLocked() {
	if r.gitCancel != nil {
		r.gitCancel()
		r.gitCancel = nil
	}
	if r.gitStop != nil {
		close(r.gitStop)
		r.gitStop = nil
	}
	r.gitJobs = nil
	r.gitContext = nil
	r.gitState = GitState{}
	r.gitDiff = GitDiff{}
	r.gitRefreshPending = false
}

func (r *Runtime) enqueueGitJobLocked(job gitJob) error {
	if r.gitJobs == nil || r.gitContext == nil {
		return errors.New("Git worker is unavailable")
	}
	if r.app == nil || !r.app.HasWorkspace {
		return errors.New("no workspace is open")
	}
	workspaceRoot := r.app.Workspace.Root
	if workspaceRoot == "" {
		return errors.New("workspace root is unavailable")
	}
	r.gitGeneration++
	if r.gitGeneration == 0 {
		r.gitGeneration++
	}
	job.runtimeGeneration = r.generation
	job.gitGeneration = r.gitGeneration
	job.workspaceRoot = workspaceRoot
	job.repositoryRoot = workspaceRoot
	if r.gitState.Available && r.gitState.Root != "" {
		job.repositoryRoot = r.gitState.Root
	}
	select {
	case r.gitJobs <- job:
		return nil
	default:
		return errors.New("Git operation queue is full; wait for the current operation and retry")
	}
}

func (r *Runtime) requestGitRefreshLocked() error {
	if r.gitState.Loading {
		r.gitRefreshPending = true
		return nil
	}
	r.gitState.Loading = true
	r.gitState.Error = ""
	if err := r.enqueueGitJobLocked(gitJob{command: "refresh"}); err != nil {
		r.gitState.Loading = false
		r.gitState.Error = err.Error()
		return err
	}
	return nil
}

func (r *Runtime) runGitWorker(ctx context.Context, jobs <-chan gitJob, stop <-chan struct{}) {
	for {
		select {
		case <-stop:
			return
		case <-ctx.Done():
			return
		case job := <-jobs:
			if !r.gitJobCurrent(job) {
				continue
			}
			runCtx, cancel := context.WithCancel(ctx)
			var snapshot sourcecontrol.Snapshot
			var diff sourcecontrol.Diff
			var detail sourcecontrol.CommitDetail
			var history []sourcecontrol.Commit
			var err error
			stageApplied, stageReconciled := false, false
			if job.command == "stage" {
				if job.stageExpectation == nil {
					err = errors.New("Git stage request is missing its reviewed-state guard")
				} else {
					err = sourcecontrol.Stage(runCtx, *job.stageExpectation)
					stageApplied = err == nil
				}
			} else if job.command == "unstage" || job.command == "commit" {
				err = sourcecontrol.Mutate(runCtx, job.repositoryRoot, job.command, job.path, job.originalPath, job.message)
			}
			if job.command == "stage" {
				var refreshErr error
				snapshot, refreshErr = sourcecontrol.Load(runCtx, job.workspaceRoot)
				stageReconciled = refreshErr == nil
				if refreshErr != nil {
					if err == nil {
						err = fmt.Errorf("Git stage completed, but status refresh failed: %w", refreshErr)
					} else {
						err = fmt.Errorf("%w; status refresh also failed: %v", err, refreshErr)
					}
				}
			} else if err == nil {
				switch job.command {
				case "refresh", "unstage", "commit":
					snapshot, err = sourcecontrol.Load(runCtx, job.workspaceRoot)
				case "history":
					history, err = sourcecontrol.LoadHistory(runCtx, job.repositoryRoot, job.revision)
				case "diff":
					diff, err = sourcecontrol.ReadDiff(runCtx, job.repositoryRoot, job.kind, job.revision, job.path, job.untracked)
				case "detail":
					detail, err = sourcecontrol.ReadCommitDetail(runCtx, job.repositoryRoot, job.revision)
				default:
					err = errors.New("unknown Git worker operation")
				}
			}
			cancel()
			r.finishGitJob(job, snapshot, diff, detail, history, err, stageApplied, stageReconciled)
		}
	}
}

func (r *Runtime) gitJobCurrent(job gitJob) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.lifecycle != lifecycleRunning || r.generation != job.runtimeGeneration ||
		r.app == nil || !r.app.HasWorkspace || r.app.Workspace.Root != job.workspaceRoot {
		return false
	}
	if job.command == "diff" {
		return r.gitState.DiffGeneration == job.gitGeneration
	}
	if job.command == "detail" {
		return r.gitState.DetailGeneration == job.gitGeneration
	}
	if job.command == "history" {
		return r.gitState.HistoryGeneration == job.gitGeneration
	}
	return true
}

func (r *Runtime) finishGitJob(job gitJob, snapshot sourcecontrol.Snapshot, diff sourcecontrol.Diff, detail sourcecontrol.CommitDetail, history []sourcecontrol.Commit, err error, stageApplied, stageReconciled bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.lifecycle != lifecycleRunning || r.generation != job.runtimeGeneration ||
		r.app == nil || !r.app.HasWorkspace ||
		r.app.Workspace.Root != job.workspaceRoot {
		return
	}
	if job.command == "diff" {
		if r.gitState.DiffGeneration != job.gitGeneration {
			return
		}
		r.gitState.DiffLoading = false
		if err != nil {
			r.gitState.DiffReady = false
			r.gitState.DiffError = err.Error()
		} else {
			r.gitDiff = GitDiff{Text: diff.Text, Truncated: diff.Truncated}
			r.gitState.DiffReady = true
			r.gitState.DiffError = ""
		}
	} else if job.command == "history" {
		if r.gitState.HistoryGeneration != job.gitGeneration {
			return
		}
		r.gitState.HistoryLoading = false
		if err != nil {
			r.gitState.HistoryError = err.Error()
		} else {
			r.gitState.Commits = make([]GitCommit, len(history))
			for i, commit := range history {
				r.gitState.Commits[i] = GitCommit{Hash: commit.Hash, Parents: append([]string(nil), commit.Parents...),
					Author: commit.Author, Date: commit.Date, Subject: commit.Subject, Refs: commit.Refs}
			}
			r.gitState.HistoryError = ""
			r.gitState.Generation++
			if r.gitState.Generation == 0 {
				r.gitState.Generation = 1
			}
		}
	} else if job.command == "detail" {
		if r.gitState.DetailGeneration != job.gitGeneration {
			return
		}
		r.gitState.DetailLoading = false
		if err != nil {
			r.gitState.DetailReady = false
			r.gitState.DetailError = err.Error()
		} else {
			r.gitState.Detail = gitCommitDetailFromSource(detail)
			r.gitState.DetailReady = true
			r.gitState.DetailError = ""
		}
	} else if job.command == "stage" {
		previous := r.gitState
		pendingRefresh := r.gitRefreshPending
		r.gitRefreshPending = false
		if stageReconciled {
			r.gitState = gitStateFromSnapshot(snapshot)
			r.gitState.Generation = previous.Generation + 1
			if r.gitState.Generation == 0 {
				r.gitState.Generation = 1
			}
			preserveGitAuxiliaryState(&r.gitState, previous)
		} else {
			r.gitState = previous
		}
		r.gitState.Loading = false
		result := &GitStageResult{RequestID: job.requestID, Path: job.path, OK: stageApplied, Reconciled: stageReconciled}
		if stageApplied {
			result.Code = "staged"
			if stageReconciled {
				result.Message = "The reviewed file was staged and Git status was refreshed."
			} else {
				result.Code = "staged_refresh_failed"
				result.Message = "The file was staged, but Git status could not be refreshed. Refresh status before the next Git operation."
			}
			r.gitState.Error = ""
			if !stageReconciled {
				r.gitState.Error = result.Message
			}
		} else {
			result.Code, result.Message = stageResultCode(err)
			if result.Message == "" {
				result.Message = "The file was not staged. Review Git status and retry."
			}
			if stageReconciled {
				result.Message += " Git status was refreshed; review the updated state before retrying."
			}
			r.gitState.Error = result.Message
		}
		r.gitState.LastStage = result
		if pendingRefresh {
			if refreshErr := r.requestGitRefreshLocked(); refreshErr != nil {
				r.gitState.Error = refreshErr.Error()
			}
		}
	} else {
		previous := r.gitState
		pendingRefresh := r.gitRefreshPending
		r.gitRefreshPending = false
		if err != nil {
			if errors.Is(err, sourcecontrol.ErrNotRepository) {
				r.gitState = GitState{Error: "This workspace is not inside a Git repository."}
			} else {
				previous.Loading = false
				previous.Error = err.Error()
				r.gitState = previous
			}
		} else {
			r.gitState = gitStateFromSnapshot(snapshot)
			r.gitState.Generation = previous.Generation + 1
			if r.gitState.Generation == 0 {
				r.gitState.Generation = 1
			}
		}
		preserveGitAuxiliaryState(&r.gitState, previous)
		if pendingRefresh {
			if refreshErr := r.requestGitRefreshLocked(); refreshErr != nil {
				r.gitState.Error = refreshErr.Error()
			}
		}
	}
	if err := r.publishApplicationState(); err != nil {
		r.asyncError = fmt.Sprintf("could not publish Git state: %v", err)
	}
}

func gitCommitDetailFromSource(detail sourcecontrol.CommitDetail) GitCommitDetail {
	result := GitCommitDetail{
		Hash: detail.Hash, Parents: append([]string(nil), detail.Parents...), Author: detail.Author,
		Email: detail.Email, Date: detail.Date, Subject: detail.Subject, Body: detail.Body,
		Files: make([]GitChangedFile, len(detail.Files)),
	}
	for i, file := range detail.Files {
		result.Files[i] = GitChangedFile{Path: file.Path, Status: file.Status, Additions: file.Additions, Deletions: file.Deletions}
	}
	return result
}

func gitStateFromSnapshot(snapshot sourcecontrol.Snapshot) GitState {
	state := GitState{
		Available: snapshot.Available, Root: snapshot.Root, Branch: snapshot.Branch,
		Head: snapshot.Head, Upstream: snapshot.Upstream, Ahead: snapshot.Ahead,
		Behind: snapshot.Behind, Files: make([]GitFile, len(snapshot.Files)),
		Commits: make([]GitCommit, len(snapshot.Commits)),
		Refs:    make([]GitRef, len(snapshot.Refs)), stageReview: snapshot.StageReview,
	}
	for i, file := range snapshot.Files {
		state.Files[i] = GitFile{Path: file.Path, OriginalPath: file.OriginalPath, Status: file.Status, Staged: file.Staged,
			Unstaged: file.Unstaged, Untracked: file.Untracked, Conflict: file.Conflict}
	}
	for i, commit := range snapshot.Commits {
		state.Commits[i] = GitCommit{Hash: commit.Hash, Parents: append([]string(nil), commit.Parents...),
			Author: commit.Author, Date: commit.Date, Subject: commit.Subject, Refs: commit.Refs}
	}
	for i, ref := range snapshot.Refs {
		state.Refs[i] = GitRef{FullName: ref.FullName, Name: ref.Name, Kind: ref.Kind, Target: ref.Target, Head: ref.Head}
	}
	return state
}

func gitStateClone(state GitState) GitState {
	clone := state
	clone.Files = append([]GitFile(nil), state.Files...)
	clone.Commits = make([]GitCommit, len(state.Commits))
	for i, commit := range state.Commits {
		clone.Commits[i] = commit
		clone.Commits[i].Parents = append([]string(nil), commit.Parents...)
	}
	clone.Refs = append([]GitRef(nil), state.Refs...)
	clone.stageReview.Files = append([]sourcecontrol.StageFileReview(nil), state.stageReview.Files...)
	if state.LastStage != nil {
		last := *state.LastStage
		clone.LastStage = &last
	}
	clone.Detail.Parents = append([]string(nil), state.Detail.Parents...)
	clone.Detail.Files = append([]GitChangedFile(nil), state.Detail.Files...)
	return clone
}

func preserveGitAuxiliaryState(next *GitState, previous GitState) {
	if next == nil || !next.Available || next.Root != previous.Root {
		return
	}
	// A status refresh must not invalidate requests already queued against this
	// repository. Keep their generations and presentation results across refresh.
	next.HistoryGeneration = previous.HistoryGeneration
	next.HistoryLoading = previous.HistoryLoading
	next.HistoryError = previous.HistoryError
	next.DiffGeneration = previous.DiffGeneration
	next.DiffLoading = previous.DiffLoading
	next.DiffReady = previous.DiffReady
	next.DiffKind = previous.DiffKind
	next.DiffPath = previous.DiffPath
	next.DiffRevision = previous.DiffRevision
	next.DiffError = previous.DiffError
	next.DetailGeneration = previous.DetailGeneration
	next.DetailLoading = previous.DetailLoading
	next.DetailReady = previous.DetailReady
	next.DetailError = previous.DetailError
	next.Detail = previous.Detail
	next.LastStage = previous.LastStage
}

func stageResultCode(err error) (string, string) {
	var refusal *sourcecontrol.StageRefusalError
	if errors.As(err, &refusal) {
		return refusal.Code, refusal.Error()
	}
	if err == nil {
		return "git_stage_failed", "The file was not staged. Review Git status and retry."
	}
	return "git_stage_failed", err.Error()
}

func openDocumentStageRefusal(app *application.Application, root string, request CommandRequest) error {
	if app == nil {
		return errors.New("application is unavailable")
	}
	requestedID := application.DocumentID(request.DocumentID)
	matches := 0
	paths := []string{request.Path}
	if request.GitOriginalPath != "" && request.GitOriginalPath != request.Path {
		paths = append(paths, request.GitOriginalPath)
	}
	for id, doc := range app.Documents {
		if doc == nil {
			continue
		}
		matched := false
		for _, path := range paths {
			if gitPathMatchesDocument(root, path, doc.Path) {
				matched = true
				break
			}
		}
		if !matched {
			continue
		}
		matches++
		if _, conflicted := app.Conflicts[id]; conflicted {
			return &sourcecontrol.StageRefusalError{Code: "open_document_conflict", Message: "Resolve or reload the open document's external-change conflict before staging."}
		}
		if doc.Dirty() {
			return &sourcecontrol.StageRefusalError{Code: "open_document_dirty", Message: "Save the open document before staging it. Scratchpad will not stage bytes that differ from its unsaved editor buffer."}
		}
		if requestedID != "" && id == requestedID && doc.Revision() != request.EditorRevision {
			return &sourcecontrol.StageRefusalError{Code: "stale_editor_revision", Message: "The open document changed after the stage request was prepared. Refresh the document and Git status before retrying."}
		}
		if requestedID != "" && id != requestedID {
			return &sourcecontrol.StageRefusalError{Code: "stale_document", Message: "The stage request refers to a different open document. Refresh and retry."}
		}
	}
	if requestedID != "" && matches == 0 {
		return &sourcecontrol.StageRefusalError{Code: "stale_document", Message: "The stage request's document is no longer open for this path. Refresh Git status and retry."}
	}
	return nil
}

func gitPathMatchesDocument(root, relative, documentPath string) bool {
	requested := filepath.Clean(filepath.Join(root, filepath.FromSlash(relative)))
	documentAbsolute, err := filepath.Abs(documentPath)
	if err != nil {
		return false
	}
	documentAbsolute = filepath.Clean(documentAbsolute)
	if samePath(requested, documentAbsolute) {
		return true
	}
	requestedInfo, requestedStatErr := os.Stat(requested)
	documentInfo, documentStatErr := os.Stat(documentAbsolute)
	if requestedStatErr == nil && documentStatErr == nil && os.SameFile(requestedInfo, documentInfo) {
		return true
	}
	requestedResolved, requestedErr := filepath.EvalSymlinks(requested)
	documentResolved, documentErr := filepath.EvalSymlinks(documentAbsolute)
	return requestedErr == nil && documentErr == nil && samePath(requestedResolved, documentResolved)
}

func samePath(left, right string) bool {
	if runtime.GOOS == "windows" {
		return strings.EqualFold(left, right)
	}
	return left == right
}

func validateGitJob(request CommandRequest) error {
	switch request.Command {
	case "git_refresh":
	case "git_detail_request":
		if len(request.GitRevision) < 7 || len(request.GitRevision) > 64 {
			return errors.New("git_revision must contain 7 to 64 hexadecimal characters")
		}
		for _, c := range request.GitRevision {
			if !strings.ContainsRune("0123456789abcdefABCDEF", c) {
				return errors.New("git_revision must be hexadecimal")
			}
		}
	case "git_history_request":
		if len(request.GitRevision) < 7 || len(request.GitRevision) > 64 {
			return errors.New("git_revision must contain 7 to 64 hexadecimal characters")
		}
		for _, c := range request.GitRevision {
			if !strings.ContainsRune("0123456789abcdefABCDEF", c) {
				return errors.New("git_revision must be hexadecimal")
			}
		}
	case "git_diff_request":
		if request.GitKind != "working" && request.GitKind != "staged" && request.GitKind != "commit" {
			return errors.New("git_kind must be working, staged, or commit")
		}
		if request.GitKind == "commit" {
			if len(request.GitRevision) < 7 || len(request.GitRevision) > 64 {
				return errors.New("git_revision must contain 7 to 64 hexadecimal characters")
			}
			for _, c := range request.GitRevision {
				if !strings.ContainsRune("0123456789abcdefABCDEF", c) {
					return errors.New("git_revision must be hexadecimal")
				}
			}
		}
		if request.Path != "" {
			if err := validateGitPath(request.Path); err != nil {
				return err
			}
		}
		if request.GitUntracked && (request.GitKind != "working" || request.Path == "") {
			return errors.New("untracked diffs require a working-tree file path")
		}
	case "git_stage", "git_unstage":
		if err := validateGitPath(request.Path); err != nil {
			return err
		}
		if request.GitOriginalPath != "" {
			return validateGitPath(request.GitOriginalPath)
		}
	case "git_commit":
		if strings.TrimSpace(request.GitMessage) == "" || len(request.GitMessage) > sourcecontrol.MaxMessageBytes || strings.ContainsRune(request.GitMessage, 0) {
			return errors.New("commit message must contain 1 to 16384 non-NUL bytes")
		}
	case "git_read_diff":
		if request.GitDiffGeneration == 0 {
			return errors.New("git_diff_generation must be nonzero")
		}
	default:
		return errors.New("unsupported Git command")
	}
	return nil
}

func (r *Runtime) applyGitCommand(request CommandRequest) Response {
	if err := validateGitJob(request); err != nil {
		return commandError(request, "invalid_git_request", err)
	}
	if r.app == nil || !r.app.HasWorkspace {
		return commandError(request, "no_workspace", errors.New("no workspace is open"))
	}
	switch request.Command {
	case "git_read_diff":
		if request.GitDiffGeneration != r.gitState.DiffGeneration || !r.gitState.DiffReady {
			return commandError(request, "stale_git_diff", errors.New("requested Git diff is no longer available"))
		}
		response := okResponse(request.RequestID, r.lifecycle, r.revision)
		response.GitDiff = &GitDiff{Text: r.gitDiff.Text, Truncated: r.gitDiff.Truncated}
		return response
	case "git_refresh":
		if err := r.requestGitRefreshLocked(); err != nil {
			return commandError(request, "git_unavailable", err)
		}
	case "git_history_request":
		if !r.gitState.Available {
			return commandError(request, "git_unavailable", errors.New("Git repository status is not available"))
		}
		job := gitJob{command: "history", revision: request.GitRevision}
		if err := r.enqueueGitJobLocked(job); err != nil {
			return commandError(request, "git_unavailable", err)
		}
		r.gitState.HistoryGeneration = r.gitGeneration
		r.gitState.HistoryLoading = true
		r.gitState.HistoryError = ""
	case "git_diff_request":
		job := gitJob{command: "diff", path: request.Path, kind: request.GitKind,
			revision: request.GitRevision, untracked: request.GitUntracked}
		if err := r.enqueueGitJobLocked(job); err != nil {
			return commandError(request, "git_unavailable", err)
		}
		r.gitState.DiffGeneration = r.gitGeneration
		r.gitState.DiffLoading = true
		r.gitState.DiffReady = false
		r.gitState.DiffKind = request.GitKind
		r.gitState.DiffPath = request.Path
		r.gitState.DiffRevision = request.GitRevision
		r.gitState.DiffError = ""
		r.gitDiff = GitDiff{}
	case "git_detail_request":
		if !r.gitState.Available {
			return commandError(request, "git_unavailable", errors.New("Git repository status is not available"))
		}
		job := gitJob{command: "detail", revision: request.GitRevision}
		if err := r.enqueueGitJobLocked(job); err != nil {
			return commandError(request, "git_unavailable", err)
		}
		r.gitState.DetailGeneration = r.gitGeneration
		r.gitState.DetailLoading = true
		r.gitState.DetailReady = false
		r.gitState.DetailError = ""
		r.gitState.Detail = GitCommitDetail{}
	case "git_stage", "git_unstage", "git_commit":
		if !r.gitState.Available {
			return commandError(request, "git_unavailable", errors.New("Git repository status is not available"))
		}
		if r.gitState.Loading {
			return commandError(request, "git_busy", errors.New("wait for the current Git operation to finish"))
		}
		var stageExpectation *sourcecontrol.StageExpectation
		if request.Command == "git_stage" {
			if request.GitGeneration == 0 || request.GitGeneration != r.gitState.Generation {
				return commandError(request, "stale_git_state", errors.New("Git status changed after this stage request was prepared. Refresh and review the path again."))
			}
			expectation, err := r.gitState.stageReview.Expectation(request.Path, request.GitOriginalPath)
			if err != nil {
				var refusal *sourcecontrol.StageRefusalError
				if errors.As(err, &refusal) {
					return commandError(request, refusal.Code, refusal)
				}
				return commandError(request, "stage_review_unavailable", err)
			}
			if err := openDocumentStageRefusal(r.app, r.gitState.Root, request); err != nil {
				var refusal *sourcecontrol.StageRefusalError
				if errors.As(err, &refusal) {
					return commandError(request, refusal.Code, refusal)
				}
				return commandError(request, "stage_refused", err)
			}
			stageExpectation = &expectation
		}
		job := gitJob{command: strings.TrimPrefix(request.Command, "git_"), path: request.Path,
			originalPath: request.GitOriginalPath, message: request.GitMessage,
			requestID: request.RequestID, stageExpectation: stageExpectation}
		if err := r.enqueueGitJobLocked(job); err != nil {
			return commandError(request, "git_unavailable", err)
		}
		r.gitState.Loading = true
		r.gitState.Error = ""
		if request.Command == "git_stage" {
			r.gitState.LastStage = nil
		}
	}
	return okResponse(request.RequestID, r.lifecycle, r.revision)
}

func validateGitPath(path string) error {
	return sourcecontrol.ValidateRelativePath(path)
}
