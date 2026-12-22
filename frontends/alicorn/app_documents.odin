package main

import "core:strings"
import alicorn "alicorn:runtime"
import bridge "./bridge"

// Looking up open documents and applying command results to them.

handle_command_result :: proc(app: ^App, rt: ^alicorn.Runtime, result: ^bridge.Backend_Command_Result, prune_editor_state := true) {
	if result == nil { return }
	if len(result.close_decision.document_id) > 0 && result.close_decision.dirty {
		clear_close_prompt(app)
		app.close_document_id, _ = strings.clone(result.close_decision.document_id, context.allocator)
		set_error(app, "")
		alicorn.invalidate_root(rt, "Scratchpad requested a dirty-close decision")
		return
	}
	if result.state_changed {
		// Commands that open, close, or switch documents can arrive through
		// workspace/search flows that do not pass through the tab handler.
		// End the pin-scoped edit session before reconciling that new state.
		if app.pinned.editing &&
		   (app.backend.state.active != app.pinned.edit_document_id ||
		    !document_is_open(&app.backend.state, app.pinned.edit_document_id)) {
			pinned_edit_finish(app, rt, false)
		}
		sync_runtime_actions(app, rt)
		sync_menu_states(app)
		tree_sync_workspace(app, rt)
		if prune_editor_state { editor_views_prune(app) }
		if app.editor_window_ready && !document_is_open(&app.backend.state, app.editor_window.document_id) {
			editor_window_destroy(&app.editor_window)
			app.editor_window_ready = false
		}
		alicorn.invalidate_root(rt, "Scratchpad command published new state")
	}
	if !result.ok {
		set_error(app, result.message)
		alicorn.invalidate_root(rt, "Scratchpad command failed")
		return
	}
	set_error(app, "")
	if app.close_document_id != "" && !document_is_open(&app.backend.state, app.close_document_id) {
		clear_close_prompt(app)
		alicorn.invalidate_root(rt, "Scratchpad closed prompted document")
	}
}

editor_has_pending_active_document_edit :: proc(app: ^App) -> bool {
	if app == nil { return false }
	for edit in app.editor_edits {
		if edit.document_id == app.backend.state.active { return true }
	}
	return false
}

editor_active_preedit :: proc(app: ^App) -> bool {
	if app == nil { return false }
	document_id := app.backend.state.active
	if app.pinned.editing && app.pinned.edit_document_id != "" {
		document_id = app.pinned.edit_document_id
	}
	if document_id == "" { return false }
	if index := editor_view_find(app.editor_views[:], document_id); index >= 0 {
		return app.editor_views[index].preedit_active
	}
	return false
}

active_editor_context :: proc(app: ^App) -> (document: bridge.State_Document, view: ^Editor_View_State, window: ^Editor_Window, ok: bool) {
	if app == nil || !app.backend.started { return }
	document, ok = find_document(&app.backend.state, app.backend.state.active)
	if !ok { return }
	view_index := editor_view_find(app.editor_views[:], document.id)
	if view_index < 0 { return document, nil, nil, false }
	view = &app.editor_views[view_index]
	window, ok = editor_view_window(view, &app.editor_window, app.editor_window_ready, document.id, document.editor_revision)
	return
}

find_document :: proc(state: ^bridge.State_Envelope, id: string) -> (document: bridge.State_Document, found: bool) {
	for document in state.documents { if document.id == id { return document, true } }
	return
}

document_is_open :: proc(state: ^bridge.State_Envelope, id: string) -> bool {
	_, found := find_document(state, id)
	return found
}

editor_views_prune :: proc(app: ^App) {
	if app == nil { return }
	for index := len(app.editor_views)-1; index >= 0; index -= 1 {
		if !document_is_open(&app.backend.state, app.editor_views[index].document_id) &&
		   app.editor_views[index].optimistic_pending_edits == 0 &&
		   !app.editor_views[index].preedit_recoverable {
			view := &app.editor_views[index]
			bridge.visible_window_lane_cancel_view(editor_visible_window_lane(app), view.view_id)
			if app.workbench_model_ready {
				_ = workbench_model_view_close(&app.workbench_model, View_ID(view.view_id))
			}
			editor_view_remove(&app.editor_views, index)
		}
	}
}
