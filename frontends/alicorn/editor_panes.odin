package main

import "core:mem"
import "core:strings"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

// Scratchpad has one editing pipeline: one document is active in the backend and
// one editor takes the keys. Other panes draw their editors through the same
// code, with this pane's state standing in for the length of the call.

// Editor_Surface is what the pipeline keeps about the editor it is working on
// that does not belong to the view: its nodes, its rows, and work owed to it.
Editor_Surface :: struct {
	editor_row_targets: [dynamic]Editor_Row_Target,
	editor_window: Editor_Window,
	editor_window_ready: bool,
	editor_request_generation: u64,
	editor_scroll_owner: alicorn.Node_ID,
	editor_restore_scroll: bool,
	editor_restore_vertical: bool,
	editor_restore_horizontal: bool,
	editor_restore_x, editor_restore_y: f32,
	editor_presented_document_id: string,
	editor_input_anchor_node: alicorn.Node_ID,
	editor_input_anchor_byte: int,
	editor_input_anchor_affinity: alicorn.Text_Affinity,
	editor_window_error: string,
	editor_window_rejected_request: bridge.Visible_Window_Request,
	editor_window_request_rejected: bool,
	editor_focus_pending: bool,
	editor_current_view_id: View_ID,
}

// Editor_Pane holds the surface of a pane group whose editor is not the current one.
Editor_Pane :: struct {
	group_id: Pane_Group_ID,
	surface: Editor_Surface,
}

Editor_Pane_Scope :: struct {
	group_id: Pane_Group_ID, // zero when the pane already holds the current surface
	surface: Editor_Surface,
	active: string,
	active_allocator: mem.Allocator,
	focused_view_id: u64,
	drawn_view_id: View_ID,
}

editor_surface_destroy :: proc(surface: ^Editor_Surface) {
	delete(surface.editor_row_targets)
	editor_window_destroy(&surface.editor_window)
	delete(surface.editor_presented_document_id, context.allocator)
	delete(surface.editor_window_error, context.allocator)
	delete(surface.editor_window_rejected_request.document_id, context.allocator)
	surface^ = {}
}

// editor_surface_forget_place makes the next description put the editor back
// where its view was, because its nodes are about to be new ones.
editor_surface_forget_place :: proc(surface: ^Editor_Surface) {
	delete(surface.editor_presented_document_id, context.allocator)
	surface.editor_presented_document_id = ""
	surface.editor_scroll_owner = 0 // focus waits for the new one
}

editor_pane_index :: proc(app: ^App, group_id: Pane_Group_ID) -> int {
	for pane, index in app.editor_panes { if pane.group_id == group_id { return index } }
	return -1
}

editor_panes_destroy :: proc(app: ^App) {
	for &pane in app.editor_panes { editor_surface_destroy(&pane.surface) }
	delete(app.editor_panes)
	app.editor_panes = {}
}

workbench_group_active_view :: proc(window: ^Workbench_State, group_id: Pane_Group_ID) -> (view: Workbench_View, found: bool) {
	group_index := workbench_group_find(window, group_id)
	if group_index < 0 { return }
	view_index := workbench_view_find(window, window.groups[group_index].active_view_id)
	if view_index < 0 { return }
	return window.views[view_index], true
}

// app_workbench_editor_group is the group that documents open in: the focused
// one, or the last one edited in while a terminal or a Git view has the focus.
app_workbench_editor_group :: proc(app: ^App) -> Pane_Group_ID {
	window := app_workbench_window(app)
	if window == nil { return {} }
	has_editor :: proc(window: ^Workbench_State, group_id: Pane_Group_ID) -> (editor, any: bool) {
		for view in window.views {
			if view.group_id != group_id { continue }
			any = true
			if view.kind == .Editor { return true, true }
		}
		return
	}
	editor, any := has_editor(window, window.focused_group_id)
	if editor || !any { return window.focused_group_id }
	if workbench_group_find(window, app.editor_surface_group_id) >= 0 {
		if previous, _ := has_editor(window, app.editor_surface_group_id); previous { return app.editor_surface_group_id }
	}
	for group in window.groups {
		if view, found := workbench_group_active_view(window, group.id); found && view.kind == .Editor { return group.id }
	}
	for view in window.views { if view.kind == .Editor { return view.group_id } }
	return window.focused_group_id
}

// app_workbench_open_group is where a file that is not on screen yet goes: the
// editor group, or the first other one that is not locked. With every pane of
// files locked it gets a pane of its own beside them.
app_workbench_open_group :: proc(app: ^App) -> (group_id: Pane_Group_ID, beside: bool) {
	window := app_workbench_window(app)
	group_id = app_workbench_editor_group(app)
	index := workbench_group_find(window, group_id)
	if index < 0 || !window.groups[index].locked { return group_id, false }
	for group in window.groups {
		if group.locked { continue }
		if view, found := workbench_group_active_view(window, group.id); found && view.kind == .Editor { return group.id, false }
	}
	return group_id, true
}

// app_workbench_lock_toggle keeps the files of the focused pane as they are, or
// lets new ones in again.
app_workbench_lock_toggle :: proc(app: ^App, rt: ^alicorn.Runtime) -> bool {
	window := app_workbench_window(app)
	if window == nil || len(window.groups) < 2 { return false }
	index := workbench_group_find(window, window.focused_group_id)
	if index < 0 { return false }
	workbench_layout_record(app)
	group := &window.groups[index]
	group.locked = !group.locked
	if group.locked {
		// The next preview would take the place of this pane's.
		for view in window.views {
			if view.kind != .Editor || view.group_id != group.id { continue }
			if document, open := find_document(&app.backend.state, view.resource.id); open && document.preview { _ = floating_window_pin_preview(app, rt, document.id) }
		}
	}
	alicorn.invalidate_root(rt, "Scratchpad pane lock changed")
	return true
}

// app_workbench_current_editor is the view that takes the keys and the document
// commands, whether or not it has the keyboard focus right now.
app_workbench_current_editor :: proc(app: ^App) -> (view: Workbench_View, found: bool) {
	window := app_workbench_window(app)
	if window == nil { return }
	view, found = workbench_group_active_view(window, app_workbench_editor_group(app))
	return view, found && view.kind == .Editor
}

// app_workbench_document_view picks the view that stands for a document when only
// the document is known.
app_workbench_document_view :: proc(app: ^App, document_id: string) -> (result: Workbench_View, found: bool) {
	window := app_workbench_window(app)
	if window == nil { return }
	if index := workbench_view_find(window, app.editor_drawn_view_id); index >= 0 && window.views[index].resource.id == document_id {
		return window.views[index], true
	}
	if view, current := app_workbench_current_editor(app); current && view.resource.id == document_id { return view, true }
	editor_group := app_workbench_editor_group(app)
	rank := -1
	for view in window.views {
		if view.kind != .Editor || view.resource.kind != .Document || view.resource.id != document_id { continue }
		score := 0
		if group_index := workbench_group_find(window, view.group_id); group_index >= 0 && window.groups[group_index].active_view_id == view.id { score += 1 }
		if view.group_id == editor_group { score += 2 }
		if score > rank { result, found, rank = view, true, score }
	}
	return
}

app_workbench_document_view_count :: proc(app: ^App, document_id: string) -> (count: int) {
	window := app_workbench_window(app)
	if window == nil { return }
	for view in window.views {
		if view.kind == .Editor && view.resource.kind == .Document && view.resource.id == document_id { count += 1 }
	}
	return
}

// editor_panes_sync gives the pipeline the surface of the group that is current
// now, and puts away the one it had.
editor_panes_sync :: proc(app: ^App, rt: ^alicorn.Runtime) {
	window := app_workbench_window(app)
	if window == nil { return }
	if window.zoomed_group_id != 0 && (window.zoomed_group_id != window.focused_group_id || len(window.groups) < 2) { window.zoomed_group_id = {} }
	if len(window.groups) == 1 { window.groups[0].locked = false } // alone, there is nowhere else to open files
	if stamp := workbench_mount_stamp(window); stamp != app.workbench_mount_stamp {
		// Panes were split, joined or zoomed: their contents get new nodes.
		if app.workbench_mount_stamp != 0 {
			if app.editor_scroll_owner != 0 && rt != nil && alicorn.focused_node(rt) == app.editor_scroll_owner { app.editor_focus_pending = true }
			editor_surface_forget_place(&app.editor_surface)
			for &pane in app.editor_panes { editor_surface_forget_place(&pane.surface) }
			app_workbench_views_remount(app, rt)
		}
		app.workbench_mount_stamp = stamp
	}
	group_id := app_workbench_editor_group(app)
	if group_id != app.editor_surface_group_id {
		focus_pending := app.editor_focus_pending
		app.editor_focus_pending = false
		previous := app.editor_surface_group_id
		if previous != 0 {
			if workbench_group_find(window, previous) >= 0 {
				if _, err := append(&app.editor_panes, Editor_Pane{group_id=previous, surface=app.editor_surface}); err != nil {
					editor_surface_destroy(&app.editor_surface)
				}
				if view, found := workbench_group_active_view(window, previous); found && view.kind == .Editor && rt != nil {
					// The next preview would otherwise take this pane's document away.
					if document, open := find_document(&app.backend.state, view.resource.id); open && document.preview {
						_ = floating_window_pin_preview(app, rt, document.id)
					}
				}
			} else {
				editor_surface_destroy(&app.editor_surface)
			}
			app.editor_surface = {}
		}
		if index := editor_pane_index(app, group_id); index >= 0 {
			app.editor_surface = app.editor_panes[index].surface
			unordered_remove(&app.editor_panes, index)
		}
		app.editor_focus_pending = focus_pending
		app.editor_surface_group_id = group_id
	}
	for index := len(app.editor_panes)-1; index >= 0; index -= 1 {
		if workbench_group_find(window, app.editor_panes[index].group_id) >= 0 { continue }
		editor_surface_destroy(&app.editor_panes[index].surface)
		unordered_remove(&app.editor_panes, index)
	}
	if view, found := app_workbench_current_editor(app); found && view.id != app.editor_current_view_id {
		// Each view has an editor node of its own. The keys go along to the next one.
		if app.editor_current_view_id != 0 && app.editor_scroll_owner != 0 && rt != nil &&
		   alicorn.focused_node(rt) == app.editor_scroll_owner { app.editor_focus_pending = true }
		app.editor_current_view_id = view.id
	}
	if view, found := app_workbench_current_editor(app); found && editor_view_find_by_id(app.editor_views[:], u64(view.id)) >= 0 {
		_ = editor_view_set_focused(app.editor_views[:], u64(view.id))
		if !app.editor_window_ready {
			// The pane has its text already. A press in it acts on that text.
			state := &app.editor_views[editor_view_find_by_id(app.editor_views[:], u64(view.id))]
			source := &state.source_window
			ready := state.source_window_ready
			if state.optimistic_pending_edits > 0 && state.optimistic_window_ready { source, ready = &state.optimistic_window, true }
			if ready {
				if window_copy, copied, _ := editor_window_clone(source); copied {
					app.editor_window, app.editor_window_ready = window_copy, true
				}
			}
		}
	}
}

// app_workbench_group_focus makes a group the focused one. An editor in it becomes
// the current editor at once, so the press that chose the pane also acts in it.
app_workbench_group_focus :: proc(app: ^App, rt: ^alicorn.Runtime, group_id: Pane_Group_ID) -> bool {
	window := app_workbench_window(app)
	if window == nil || workbench_group_find(window, group_id) < 0 { return false }
	if window.focused_group_id == group_id { return true }
	if app.workspace_search_mode && !workspace_search_deactivate(app, rt) { return false }
	window.focused_group_id = group_id
	editor_panes_sync(app, rt)
	if view, found := workbench_group_active_view(window, group_id); found && view.kind == .Editor &&
	   app.backend.started && app.backend.state.active != view.resource.id && !floating_window_contains(app, view.resource.id) {
		select_document(app, rt, view.resource.id)
	}
	if rt != nil { alicorn.invalidate_root(rt, "Scratchpad pane focused") }
	return true
}

// editor_pane_enter lets the pipeline work on a view that is not the current one.
editor_pane_enter :: proc(app: ^App, view: Workbench_View) -> (scope: Editor_Pane_Scope, ok: bool) {
	active, active_error := strings.clone(view.resource.id, app.backend.state_allocator)
	if active_error != nil { return {}, false }
	scope.active, scope.active_allocator = app.backend.state.active, app.backend.state_allocator
	app.backend.state.active = active
	if view.group_id != app.editor_surface_group_id {
		scope.group_id = view.group_id
		scope.surface = app.editor_surface
		app.editor_surface = {}
		if index := editor_pane_index(app, view.group_id); index >= 0 {
			app.editor_surface = app.editor_panes[index].surface
			unordered_remove(&app.editor_panes, index)
		}
	}
	for state in app.editor_views { if state.focused { scope.focused_view_id = state.view_id; break } }
	_ = editor_view_set_focused(app.editor_views[:], u64(view.id))
	scope.drawn_view_id = app.editor_drawn_view_id
	app.editor_drawn_view_id = view.id
	return scope, true
}

editor_pane_leave :: proc(app: ^App, scope: ^Editor_Pane_Scope) {
	app.editor_drawn_view_id = scope.drawn_view_id
	_ = editor_view_set_focused(app.editor_views[:], scope.focused_view_id)
	if scope.group_id != 0 {
		if _, err := append(&app.editor_panes, Editor_Pane{group_id=scope.group_id, surface=app.editor_surface}); err != nil {
			editor_surface_destroy(&app.editor_surface)
		}
		app.editor_surface = scope.surface
	}
	active_document_restore(app, scope.active, scope.active_allocator)
	scope^ = {}
}

// active_document_restore puts back the active document's id after a scope lent
// the pipeline another one. The state may have been replaced in between.
active_document_restore :: proc(app: ^App, active: string, allocator: mem.Allocator) {
	state_allocator := app.backend.state_allocator
	if active != "" && !document_is_open(&app.backend.state, active) { delete(active, allocator); return }
	if state_allocator.procedure == allocator.procedure && state_allocator.data == allocator.data {
		delete(app.backend.state.active, state_allocator)
		app.backend.state.active = active
		return
	}
	if restored, err := strings.clone(active, state_allocator); err == nil {
		delete(app.backend.state.active, state_allocator)
		app.backend.state.active = restored
	}
	delete(active, allocator)
}

// editor_pane_build draws the editor of a pane that is not the current one. It is
// the same editor: it scrolls, wraps and highlights, and a press in it makes it
// the current one.
editor_pane_build :: proc(app: ^App, ui: ^gui.UI, view: Workbench_View, document: bridge.State_Document) {
	scope, ok := editor_pane_enter(app, view)
	if !ok { gui.text(ui, "Could not show this document."); return }
	defer editor_pane_leave(app, &scope)
	clear(&app.editor_row_targets)
	app.editor_input_anchor_node = 0
	build_document_editor(app, ui, document)
}

editor_pane_status_build :: proc(app: ^App, ui: ^gui.UI, view: Workbench_View, document: bridge.State_Document) {
	scope, ok := editor_pane_enter(app, view)
	if !ok { return }
	defer editor_pane_leave(app, &scope)
	build_document_status(app, ui, document)
}

// editor_view_is_current says whether the pipeline works on this view by itself.
// It does not until the backend has made the view's document the active one.
editor_view_is_current :: proc(app: ^App, view: Workbench_View) -> bool {
	current, found := app_workbench_current_editor(app)
	return found && current.id == view.id && app.backend.state.active == view.resource.id
}

// editor_owner_is_active says whether keys sent to this node edit the active
// document. Between choosing a pane and the backend making its document the
// active one they would edit the other pane's.
editor_owner_is_active :: proc(app: ^App, owner: alicorn.Node_ID) -> bool {
	if owner == 0 || owner != app.editor_scroll_owner { return false }
	current, found := app_workbench_current_editor(app)
	return !found || current.resource.id == app.backend.state.active || floating_window_contains(app, app.backend.state.active)
}

// editor_panes_after_frame finishes what the panes' descriptions asked of layout,
// and follows the keyboard focus into a pane that got it without a press.
editor_panes_after_frame :: proc(app: ^App, rt: ^alicorn.Runtime) {
	window := app_workbench_window(app)
	if window == nil || rt == nil { return }
	focused := alicorn.focused_node(rt)
	focused_group: Pane_Group_ID
	for group in window.groups {
		view, found := workbench_group_active_view(window, group.id)
		if !found || view.kind != .Editor || editor_view_is_current(app, view) || group.id == app.editor_surface_group_id { continue }
		scope, ok := editor_pane_enter(app, view)
		if !ok { continue }
		editor_view_restore_after_frame(app, rt, app.editor_scroll_owner)
		editor_scroll_restore_after_frame(app, rt)
		editor_reveal_after_frame(app, rt)
		if focused != 0 && focused == app.editor_scroll_owner { focused_group = group.id }
		editor_pane_leave(app, &scope)
	}
	// A pane that is about to get the focus is not asked to give it back.
	if focused_group != 0 && !workbench_focus_is_moving(app) { _ = app_workbench_group_focus(app, rt, focused_group) }
}

workbench_focus_is_moving :: proc(app: ^App) -> bool {
	return app.workbench_pending_view_focus_id != 0 || app.editor_focus_pending
}

editor_scroll_restore_after_frame :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if !app.editor_restore_scroll || app.editor_scroll_owner == 0 { return }
	if app.editor_restore_vertical {
		_ = alicorn.scroll_region_set_offset(rt, app.editor_scroll_owner, app.editor_restore_y, "restore per-document vertical view")
	}
	if app.editor_restore_horizontal {
		_ = alicorn.scroll_region_set_offset_x(rt, app.editor_scroll_owner, app.editor_restore_x, "restore per-document horizontal view")
	}
	app.editor_restore_scroll = false
	app.editor_restore_vertical = false
	app.editor_restore_horizontal = false
}

// editor_panes_before_publication keeps every pane's first line in place when the
// text above it is about to change.
editor_panes_before_publication :: proc(app: ^App, rt: ^alicorn.Runtime) {
	window := app_workbench_window(app)
	if window == nil { return }
	for group in window.groups {
		view, found := workbench_group_active_view(window, group.id)
		if !found || view.kind != .Editor || group.id == app.editor_surface_group_id { continue }
		scope, ok := editor_pane_enter(app, view)
		if !ok { continue }
		editor_capture_source_anchor_before_publication(app, rt)
		editor_window_rejection_clear(app)
		editor_pane_leave(app, &scope)
	}
}

// editor_other_views_apply_edit moves the carets of a document's other views with
// the text they stand in.
editor_other_views_apply_edit :: proc(app: ^App, view_id: u64, document_id: string, start, old_end, new_end: u64) {
	shift :: proc(position, start, old_end, new_end: u64) -> u64 {
		if position <= start { return position }
		if position >= old_end { return position-old_end+new_end }
		return min(position, new_end)
	}
	for &view in app.editor_views {
		if view.view_id == view_id || view.document_id != document_id { continue }
		view.selection_anchor = shift(view.selection_anchor, start, old_end, new_end)
		view.caret_byte = shift(view.caret_byte, start, old_end, new_end)
		view.auto_pair_valid = false
	}
}

// editor_view_adopt_place starts a second view of a document where the first one is.
editor_view_adopt_place :: proc(app: ^App, source_id, view_id: View_ID, document_id: string) -> bool {
	source_index := editor_view_find_by_id(app.editor_views[:], u64(source_id))
	index, ok := editor_view_ensure_for_id(&app.editor_views, u64(view_id), document_id)
	if !ok || source_index < 0 { return ok }
	source, view := &app.editor_views[source_index], &app.editor_views[index]
	view.document_instance_id = source.document_instance_id
	view.selection_anchor, view.caret_byte = source.selection_anchor, source.caret_byte
	view.anchor_affinity, view.caret_affinity = source.anchor_affinity, source.caret_affinity
	view.scroll_x, view.scroll_y = source.scroll_x, source.scroll_y
	view.restore_x_pending, view.restore_y_pending = true, true
	view.wrap_mode = source.wrap_mode
	view.authoritative_revision = source.authoritative_revision
	// The text is here already, so the new pane does not start out empty.
	text, ready := &source.source_window, source.source_window_ready
	if source.focused && app.editor_window_ready && app.editor_window.document_id == document_id { text, ready = &app.editor_window, true }
	if ready && source.optimistic_pending_edits == 0 {
		if copy, copied, _ := editor_window_clone(text); copied { view.source_window, view.source_window_ready = copy, true }
	}
	return true
}

// workbench_mount_stamp changes when panes are nested differently, which gives
// what is in them new nodes.
workbench_mount_stamp :: proc(window: ^Workbench_State) -> u64 {
	stamp := workbench_reorder_hash_mix(1469598103934665603, u64(window.root_node_id))
	stamp = workbench_reorder_hash_mix(stamp, u64(window.zoomed_group_id))
	for node in window.nodes {
		stamp = workbench_reorder_hash_mix(stamp, u64(node.id))
		stamp = workbench_reorder_hash_mix(stamp, u64(node.parent_id))
		stamp = workbench_reorder_hash_mix(stamp, u64(node.first_child_id))
	}
	return max(stamp, 1)
}
