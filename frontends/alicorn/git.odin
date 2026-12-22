package main

import "core:strings"
import alicorn "alicorn:runtime"
import bridge "./bridge"

// Following the repository and opening Git views.

git_workbench_is_document :: proc(app: ^App) -> bool {
	if app == nil { return true }
	view, found := app_workbench_active_view(app)
	return !found || view.kind == .Editor
}

git_workbench_sync_repository :: proc(app: ^App) {
	if app == nil { return }
	root := app.backend.state.git.root
	if root == app.git_repository_root { return }
	if len(app.git_repository_root) > 0 { delete(app.git_repository_root, context.allocator) }
	app.git_repository_root = ""
	if root != "" { app.git_repository_root, _ = strings.clone(root, context.allocator) }
	if window := app_workbench_window(app); window != nil {
		repository_identity := app_workbench_repository_identity(app)
		for view in window.views {
			if view.kind != .History && view.kind != .Diff { continue }
			if !app_workbench_view_resource_rebind(app, view.id, repository_identity) {
				set_error(app, "Could not update a Git workbench view for the active repository.")
			}
		}
	}
	if len(app.git_selected_commit) > 0 { delete(app.git_selected_commit, context.allocator) }
	app.git_selected_commit = ""
	_ = scratchpad_text_set(&app.git_commit_message, "")
	if len(app.git_commit_submitted_message) > 0 { delete(app.git_commit_submitted_message, context.allocator) }
	app.git_commit_submitted_message = ""
	app.git_commit_clear_pending = false
	git_diff_clear(app)
	app.git_history_graph_payload_node = 0
	app.git_history_graph_generation = 0
	app.git_history_scroll_y = 0
	app.git_history_scroll_restore = false
	app.git_diff_scroll_x = 0
	app.git_diff_scroll_y = 0
	app.git_diff_scroll_restore = false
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
	if app.git_diff_scroll_owner != 0 {
		_ = alicorn.scroll_region_set_offset(rt, app.git_diff_scroll_owner, 0, "Scratchpad opened a new Git diff")
	}
	git_diff_clear(app)
	app.git_diff_untracked = untracked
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
