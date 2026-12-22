package main

import "core:os"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

// Quick Open is a modal that finds a workspace file by typing part of its path.
// It is the smallest complete feature in Scratchpad, and reads in this order:
//
//   quick_open.odin        state, opening and closing, keys and pointer
//   quick_open_index.odin  the workspace path index, built off the UI thread
//   quick_open_match.odin  ranking paths against a query
//   quick_open_view.odin   what is on screen
//
// Go owns the workspace and lists its files; this side owns only what is shown.

// Quick_Open_State has three lifetimes. The surface fields last from opening to
// closing. The index lasts as long as its workspace, so reopening is instant.
// The ranked results are a cache of the index and the query.
Quick_Open_State :: struct {
	// Surface. Node identities are written while describing and are zero when
	// the node does not exist.
	open:                  bool,
	query:                 gui.Text_Buffer,
	selected:              int,
	query_node:            alicorn.Node_ID,
	overlay_node:          alicorn.Node_ID,
	panel_node:            alicorn.Node_ID,
	results_node:          alicorn.Node_ID,
	// Focus can only move once a node is retained, so these wait for the end of
	// the frame.
	focus_pending:         bool,
	refocus_query_pending: bool,
	restore_pending:       bool,
	previous_focus:        alicorn.Node_ID,

	// Index. The paths and the root are owned by context.allocator.
	lane:                  bridge.Workspace_Files_Lane,
	index_generation:      u64,
	index_root:            string,
	paths:                 []string,
	truncated:             bool,
	loading:               bool,
	ready:                 bool,
	error:                 string,

	// Ranked results. Their paths borrow from the index.
	results:               [dynamic]Quick_Open_Result,
	results_query:         string,
	results_generation:    u64,
	results_valid:         bool,
}

quick_open_open_surface :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || rt == nil || !app.backend.started || app.shutdown_intent != .None ||
	   app.close_document_id != "" || app.workspace_mutation_kind != .None ||
	   app.settings_surface_open || app.go_to_line_open {
		return
	}
	if !app.backend.state.has_workspace {
		request_file_dialog(app, rt, .Open_File, "Open File")
		return
	}
	if app.quick_open.open {
		quick_open_close_surface(app, rt, true)
		return
	}
	if app.command_palette_open { command_palette_close_surface(app, rt, false) }
	app.quick_open.previous_focus = alicorn.focused_node(rt)
	app.quick_open.open = true
	app.quick_open.focus_pending = true
	app.quick_open.restore_pending = false
	app.quick_open.query_node = 0
	app.quick_open.results_node = 0
	app.quick_open.selected = 0
	scratchpad_text_set(&app.quick_open.query, "")
	quick_open_results_cache_clear(app)
	find_set_message(&app.quick_open.error, "")
	quick_open_request_index(app)
	alicorn.invalidate_root(rt, "Scratchpad Quick Open opened")
}

quick_open_close_surface :: proc(app: ^App, rt: ^alicorn.Runtime, restore_focus: bool) {
	if app == nil { return }
	app.quick_open.open = false
	app.quick_open.focus_pending = false
	app.quick_open.restore_pending = restore_focus
	app.quick_open.query_node = 0
	app.quick_open.results_node = 0
	scratchpad_text_set(&app.quick_open.query, "")
	// Keep the result array alive through the current description: a row can
	// activate Quick Open while the view is still iterating that array.
	if rt != nil { alicorn.invalidate_root(rt, "Scratchpad Quick Open closed") }
}

quick_open_restore_focus_after_frame :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || rt == nil { return }
	state := &app.quick_open
	if state.open && state.focus_pending && state.query_node != 0 {
		if alicorn.focus(rt, state.query_node) {
			state.focus_pending = false
			if text, found := alicorn.text_field_value(rt, state.query_node); found {
				_ = alicorn.set_text_selection(rt, state.query_node, 0, len(text))
			}
		}
	}
	if state.open && state.refocus_query_pending && state.query_node != 0 {
		if alicorn.focus(rt, state.query_node) { state.refocus_query_pending = false }
	}
	if !state.restore_pending { return }
	state.restore_pending = false
	focus := state.previous_focus
	state.previous_focus = 0
	if focus != 0 {
		if _, found := alicorn.node_info(rt, focus); found { _ = alicorn.focus(rt, focus) }
	}
}

quick_open_workspace_path :: proc(workspace_root, relative_path: string, allocator := context.temp_allocator) -> (string, bool) {
	if workspace_root == "" || relative_path == "" { return "", false }
	parts := [2]string{workspace_root, relative_path}
	resolved, err := os.join_path(parts[:], allocator)
	return resolved, err == nil
}

quick_open_open_path :: proc(app: ^App, rt: ^alicorn.Runtime, path: string) {
	if app == nil || rt == nil || path == "" { return }
	if len(app.editor_edits) > 0 {
		if !deferred_action_enqueue(app, .Open_Path, path=path) {
			set_error(app, "Could not queue the selected file behind pending editor edits.")
			alicorn.invalidate_root(rt, "Scratchpad could not defer Quick Open selection")
		}
		return
	}
	response := bridge.backend_command(&app.backend, "open_path", path=path)
	handle_command_result(app, rt, &response)
	if response.ok { app.editor_focus_pending = true }
	bridge.backend_command_result_destroy(&response, context.allocator)
}

// quick_open_execute opens a result. From inside a description it defers the
// backend command until the frame is complete.
quick_open_execute :: proc(app: ^App, rt: ^alicorn.Runtime, path: string, from_build := false) -> bool {
	if app == nil || rt == nil || path == "" { return false }
	resolved_path, path_ok := quick_open_workspace_path(
		app.backend.state.workspace_root,
		path,
		context.temp_allocator,
	)
	if !path_ok {
		find_set_message(&app.quick_open.error, "Could not resolve the selected file path under the current workspace.")
		alicorn.invalidate_root(rt, "Scratchpad could not resolve a Quick Open workspace path")
		return false
	}
	defer delete(resolved_path, context.temp_allocator)
	if app.workspace_search_mode {
		if !workspace_search_deactivate(app, rt) { return false }
		app.editor_focus_pending = true
	}
	quick_open_close_surface(app, rt, false)
	if from_build {
		if !frame_deferred_action_schedule(app, .Open_Path, resolved_path) {
			set_error(app, "Could not queue the selected Quick Open file until this frame completes.")
			return false
		}
	} else {
		quick_open_open_path(app, rt, resolved_path)
	}
	return true
}

quick_open_move_selection :: proc(
	app: ^App,
	rt: ^alicorn.Runtime,
	direction: int,
	during_description := false,
) -> bool {
	if app == nil || rt == nil || !app.quick_open.open { return false }
	results, results_ok := quick_open_results_get(app)
	if !results_ok { return true }
	if len(results) > 0 {
		view := alicorn.Roving_View{count=len(results)}
		current := alicorn.roving_clamp(view, app.quick_open.selected)
		if current < 0 { current = 0 }
		move := alicorn.Roving_Move.Down if direction >= 0 else .Up
		if proposed := alicorn.roving_propose(view, current, move); proposed >= 0 {
			app.quick_open.selected = proposed
		}
		if app.quick_open.results_node != 0 {
			_ = alicorn.virtual_list_ensure_visible(rt, app.quick_open.results_node, app.quick_open.selected, "Scratchpad Quick Open selection visibility")
		}
	}
	if !during_description { alicorn.invalidate_root(rt, "Scratchpad Quick Open selection moved") }
	return true
}

quick_open_execute_selected :: proc(app: ^App, rt: ^alicorn.Runtime, from_build := false) -> bool {
	if app == nil || rt == nil || !app.quick_open.open { return false }
	results, results_ok := quick_open_results_get(app)
	if !results_ok { return true }
	app.quick_open.selected = alicorn.roving_clamp(
		alicorn.Roving_View{count=len(results)},
		app.quick_open.selected,
	)
	if app.quick_open.selected < 0 { app.quick_open.selected = 0; return true }
	return quick_open_execute(app, rt, results[app.quick_open.selected].path, from_build)
}

quick_open_text_change :: proc(
	state: rawptr,
	rt: ^alicorn.Runtime,
	change: alicorn.Text_Change,
	invalidate := true,
) {
	app := cast(^App)state
	if app == nil || rt == nil || !app.quick_open.open || change.node != app.quick_open.query_node || !change.changed { return }
	scratchpad_text_set(&app.quick_open.query, change.text)
	quick_open_results_cache_clear(app)
	app.quick_open.selected = 0
	if app.quick_open.error == QUICK_OPEN_RESULTS_ERROR {
		find_set_message(&app.quick_open.error, "")
	}
	if invalidate { alicorn.invalidate_root(rt, "Scratchpad Quick Open query changed") }
}

quick_open_scope_text_change :: proc(state: rawptr, rt: ^alicorn.Runtime, change: alicorn.Text_Change) -> bool {
	app := cast(^App)state
	if app == nil || !app.quick_open.open || change.node != app.quick_open.query_node || !change.changed { return false }
	quick_open_text_change(state, rt, change, invalidate=false)
	return true
}

quick_open_pointer :: proc(app: ^App, rt: ^alicorn.Runtime, event: alicorn.Pointer_Event, target: alicorn.Node_ID) -> bool {
	if app == nil || rt == nil || !app.quick_open.open { return false }
	if event.kind == .Down && event.button == alicorn.POINTER_BUTTON_PRIMARY && target == app.quick_open.overlay_node {
		panel, found := alicorn.node_info(rt, app.quick_open.panel_node)
		inside := found && event.x >= panel.bounds.x && event.x < panel.bounds.x+panel.bounds.w && event.y >= panel.bounds.y && event.y < panel.bounds.y+panel.bounds.h
		if !inside { quick_open_close_surface(app, rt, true) }
		return true
	}
	return true
}

quick_open_handle_key :: proc(app: ^App, rt: ^alicorn.Runtime, key: alicorn.Application_Key, from_build := false) -> bool {
	if app == nil || rt == nil || !app.quick_open.open { return false }
	#partial switch key {
	case .Escape:
		quick_open_close_surface(app, rt, true)
		return true
	case .Return:
		if !app.quick_open.loading || app.quick_open.ready { return quick_open_execute_selected(app, rt, from_build) }
		return true
	case .Up:
		return quick_open_move_selection(app, rt, -1, from_build)
	case .Down:
		return quick_open_move_selection(app, rt, 1, from_build)
	case:
		return true
	}
}

quick_open_destroy :: proc(app: ^App) {
	if app == nil { return }
	quick_open_cache_clear(app)
	scratchpad_text_set(&app.quick_open.query, "")
	find_set_message(&app.quick_open.error, "")
}
