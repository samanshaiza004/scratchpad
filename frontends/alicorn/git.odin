package main

import "core:strings"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

// Following the repository and opening Git views.

// Git_View_State is what Scratchpad remembers about its Git views. The repository
// itself (branch, files, commits) is Go's, in app.backend.state.git.
Git_View_State :: struct {
	sidebar_open:    bool,
	// Owned. A change of repository drops everything below that named the old one.
	repository_root: string,
	commit:          Git_Commit_Form,
	history:         Git_History_State,
	diff:            Git_Diff_State,
}

Git_Commit_Form :: struct {
	message:       gui.Text_Buffer,
	message_node:  alicorn.Node_ID,
	// The message sent, kept until Git reports whether it was accepted.
	submitted:     string,
	clear_pending: bool,
}

Git_History_State :: struct {
	selected_commit: string,
	filter:          gui.Text_Buffer,
	filter_node:     alicorn.Node_ID,
	list_node:       alicorn.Node_ID,
	refs_split:      f32,
	detail_split:    f32,
	scroll_y:        f32,
	scroll_restore:  bool,
	graph:           Git_Graph_Cache,
}

// Git_Graph_Cache says what the DAG geometry on the GPU surface was built from,
// so that it is rebuilt only when one of these changes.
Git_Graph_Cache :: struct {
	node, payload_node:          alicorn.Node_ID,
	first, last:                 int,
	payload_first, payload_last: int,
	generation:                  u64,
	visible_count:               int,
	width_milli, height_milli:   int,
	selected_index:              int,
	filter:                      string,
}

Git_Diff_State :: struct {
	text:              string,
	loaded_generation: u64,
	lines:             [dynamic]Git_Diff_Line,
	hunks:             [dynamic]int,
	selected_hunk:     int,
	untracked:         bool,
	content_width:     f32,
	scroll_node:       alicorn.Node_ID,
	scroll_x:          f32,
	scroll_y:          f32,
	scroll_restore:    bool,
}

git_workbench_is_document :: proc(app: ^App) -> bool {
	if app == nil { return true }
	view, found := app_workbench_active_view(app)
	return !found || view.kind == .Editor
}

git_workbench_sync_repository :: proc(app: ^App) {
	if app == nil { return }
	root := app.backend.state.git.root
	if root == app.git.repository_root { return }
	if len(app.git.repository_root) > 0 { delete(app.git.repository_root, context.allocator) }
	app.git.repository_root = ""
	if root != "" { app.git.repository_root, _ = strings.clone(root, context.allocator) }
	if window := app_workbench_window(app); window != nil {
		repository_identity := app_workbench_repository_identity(app)
		for view in window.views {
			if view.kind != .History && view.kind != .Diff { continue }
			if !app_workbench_view_resource_rebind(app, view.id, repository_identity) {
				set_error(app, "Could not update a Git workbench view for the active repository.")
			}
		}
	}
	if len(app.git.history.selected_commit) > 0 { delete(app.git.history.selected_commit, context.allocator) }
	app.git.history.selected_commit = ""
	_ = scratchpad_text_set(&app.git.commit.message, "")
	if len(app.git.commit.submitted) > 0 { delete(app.git.commit.submitted, context.allocator) }
	app.git.commit.submitted = ""
	app.git.commit.clear_pending = false
	git_diff_clear(app)
	app.git.history.graph.payload_node = 0
	app.git.history.graph.generation = 0
	app.git.history.scroll_y = 0
	app.git.history.scroll_restore = false
	app.git.diff.scroll_x = 0
	app.git.diff.scroll_y = 0
	app.git.diff.scroll_restore = false
}

git_workbench_select :: proc(app: ^App, rt: ^alicorn.Runtime, view: Workbench_Content_Kind) -> bool {
	if app == nil || rt == nil { return false }
	if app.workspace_search_mode && !workspace_search_deactivate(app, rt) { return false }
	kind := Workbench_View_Kind.History if view == .Git_History else Workbench_View_Kind.Diff
	view_id, ok := app_workbench_view_ensure_kind(app, kind)
	if !ok || !app_workbench_activate_view(app, rt, view_id) {
		set_error(app, "Could not activate this workbench view.")
		return false
	}
	if view == .Git_History {
		if !app.backend.state.git.available && !app.backend.state.git.loading {
			git_defer_refresh(app, rt)
		}
	}
	alicorn.invalidate_root(rt, "Scratchpad Git workbench view selected")
	return true
}

git_workbench_open_beside :: proc(app: ^App, rt: ^alicorn.Runtime, view: Workbench_Content_Kind) -> bool {
	if app == nil || rt == nil || view == .Document { return false }
	if app.workspace_search_mode && !workspace_search_deactivate(app, rt) { return false }
	kind := Workbench_View_Kind.History if view == .Git_History else Workbench_View_Kind.Diff
	if !app_workbench_open_kind_beside(app, rt, kind) {
		set_error(app, "Could not open this workbench view beside the current pane.")
		return false
	}
	if view == .Git_History {
		if !app.backend.state.git.available && !app.backend.state.git.loading {
			git_defer_refresh(app, rt)
		}
	}
	alicorn.invalidate_root(rt, "Scratchpad opened a workbench view beside the current view")
	return true
}

git_open_diff :: proc(app: ^App, rt: ^alicorn.Runtime, kind, path, revision: string, untracked := false, beside := false) {
	if app == nil || rt == nil { return }
	if beside {
		if !git_workbench_open_beside(app, rt, .Git_Diff) { return }
	} else {
		if !git_workbench_select(app, rt, .Git_Diff) { return }
	}
	active_view, active_found := app_workbench_active_view(app)
	if !active_found || active_view.kind != .Diff { return }
	if app.git.diff.scroll_node != 0 {
		_ = alicorn.scroll_region_set_offset(rt, app.git.diff.scroll_node, 0, "Scratchpad opened a new Git diff")
	}
	git_diff_clear(app)
	app.git.diff.untracked = untracked
	response := bridge.backend_command(&app.backend, "git_diff_request", path=path,
		git_kind=kind, git_revision=revision, git_untracked=untracked)
	if !response.ok { set_error(app, response.message) }
	bridge.backend_command_result_destroy(&response, context.allocator)
	alicorn.invalidate_root(rt, "Scratchpad Git diff requested")
}

git_defer_refresh :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if !frame_deferred_action_schedule(app, .Git_Refresh) {
		set_error(app, "Could not queue the Git refresh until the current view finishes rendering.")
		alicorn.invalidate_root(rt, "Scratchpad could not queue a Git refresh")
	}
}

git_refresh :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || rt == nil { return }
	response := bridge.backend_command(&app.backend, "git_refresh")
	if !response.ok { set_error(app, response.message) }
	bridge.backend_command_result_destroy(&response, context.allocator)
	alicorn.invalidate_root(rt, "Scratchpad Git state refreshed")
}

git_defer_select_commit :: proc(app: ^App, rt: ^alicorn.Runtime, hash: string) {
	if !frame_deferred_action_schedule(app, .Git_Select_Commit, value=hash) {
		set_error(app, "Could not queue the selected Git commit.")
		alicorn.invalidate_root(rt, "Scratchpad could not queue Git commit selection")
	}
}

git_defer_workbench_open_beside :: proc(
	app: ^App,
	rt: ^alicorn.Runtime,
	view: Workbench_Content_Kind,
) {
	if !frame_deferred_action_schedule(app, .Workbench_Open_Beside,
		workbench_content_kind=view) {
		set_error(app, "Could not queue the pane split until the current view finishes rendering.")
		alicorn.invalidate_root(rt, "Scratchpad could not queue a pane split")
	}
}

git_defer_open_diff :: proc(
	app: ^App,
	rt: ^alicorn.Runtime,
	kind, path, revision: string,
	untracked := false,
	beside := false,
) -> bool {
	if !frame_deferred_action_schedule(app, .Git_Open_Diff, value=revision,
		document_id=app_workbench_repository_identity(app),
		path=path, git_kind=kind, git_untracked=untracked, git_beside=beside) {
		set_error(app, "Could not queue the Git diff until the current view finishes rendering.")
		alicorn.invalidate_root(rt, "Scratchpad could not queue a Git diff")
		return false
	}
	return true
}

git_deferred_diff_matches_repository :: proc(app: ^App, captured_repository: string) -> bool {
	return app != nil && captured_repository != "" && captured_repository == app_workbench_repository_identity(app)
}
