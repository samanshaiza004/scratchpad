package main

import "core:fmt"
import "core:mem"
import "core:strings"
import alicorn "alicorn:runtime"
import bridge "./bridge"

// Optimistic edits and their ordered delivery to the backend.

editor_pending_replacement_bytes :: proc(app: ^App) -> int {
	if app == nil { return 0 }
	count := 0
	for edit in app.editor_edits { count += len(edit.replacement) }
	return count
}

editor_apply_local_replace :: proc(
	app: ^App,
	rt: ^alicorn.Runtime,
	start_byte, end_byte: u64,
	replacement: []u8,
	resulting_anchor, resulting_caret: u64,
) -> bool {
	return editor_apply_local_replace_with_wire(
		app, rt, start_byte, end_byte, replacement, {}, resulting_anchor, resulting_caret,
	)
}

editor_apply_local_typing_replace :: proc(
	app: ^App,
	rt: ^alicorn.Runtime,
	start_byte, end_byte: u64,
	replacement: []u8,
	resulting_anchor, resulting_caret: u64,
	recoverable_ime_commit := false,
) -> bool {
	if app == nil { return false }
	document_id := app.backend.state.active
	if app.pinned.editing { document_id = app.pinned.edit_document_id }
	document, found := find_document(&app.backend.state, document_id)
	if !found { return false }
	view_index, view_ok := app_editor_view_ensure(app, document.id)
	if !view_ok { return false }
	group_id := editor_typing_group_id(&app.editor_views[view_index])
	return editor_apply_local_replace_with_wire(
		app, rt, start_byte, end_byte, replacement, {}, resulting_anchor, resulting_caret, group_id,
		recoverable_ime_commit=recoverable_ime_commit,
	)
}

editor_apply_local_replace_with_wire :: proc(
	app: ^App,
	rt: ^alicorn.Runtime,
	start_byte, end_byte: u64,
	replacement, wire_replacement: []u8,
	resulting_anchor, resulting_caret: u64,
	typing_group_id: u64 = 0,
	action_id := "",
	allow_offscreen_authoritative := false,
	reveal_after_ack := false,
	reveal_logical_line: u64 = 0,
	recoverable_ime_commit := false,
) -> bool {
	if app == nil || rt == nil || !app.backend.started || end_byte < start_byte {
		return false
	}
	if app.pinned.editing && pinned_edit_has_pending_paste(app) {
		set_error(app,"Wait for the current pinned paste to finish before editing this passage again.")
		alicorn.invalidate_root(rt,"Scratchpad serialized edits after a pinned paste")
		return false
	}
	pinned_edit := app.pinned.editing
	workspace_search_edit := app.workspace_search_edit_active && !pinned_edit
	document_id := app.backend.state.active
	if pinned_edit { document_id = app.pinned.edit_document_id }
	else if workspace_search_edit { document_id = app.workspace_search_edit_document_id }
	document, found := find_document(&app.backend.state, document_id)
	if !found { return false }
	if workspace_search_edit && (!app.workspace_search_edit_ready ||
	   document.instance_id != app.workspace_search_edit_instance_id ||
	   document.editor_revision != app.workspace_search_edit_revision ||
	   start_byte < app.workspace_search_edit_context_start || end_byte > app.workspace_search_edit_context_end) {
		set_error(app, "The edit is outside the current validated search-result source segment.")
		alicorn.invalidate_root(rt, "Scratchpad rejected a search projection edit outside its source segment")
		return false
	}
	view_index, view_ok := app_editor_view_ensure(app, document.id)
	if !view_ok {
		set_error(app, "Could not retain the source document's optimistic editor view.")
		return false
	}
	view := &app.editor_views[view_index]
	if view.document_instance_id != 0 && view.document_instance_id != document.instance_id {
		set_error(app, "The document was reopened while an edit was pending; wait for the authoritative source to reload.")
		alicorn.invalidate_root(rt, "Scratchpad deferred an edit from an older document instance")
		return false
	}
	view.document_instance_id = document.instance_id
	selection_snapshot := editor_edit_selection_snapshot(view, resulting_anchor, resulting_caret)
	if workspace_search_edit {
		selection_snapshot.after_anchor_byte = view.selection_anchor
		selection_snapshot.after_cursor_byte = view.caret_byte
	}
	pinned_end_after_edit:u64=0
	if pinned_edit {
		valid,new_end:=pinned_edit_validate_replacement(app,document.id,start_byte,end_byte,len(replacement),
			selection_snapshot.before_anchor_byte,selection_snapshot.before_cursor_byte,
			selection_snapshot.after_anchor_byte,selection_snapshot.after_cursor_byte)
		if !valid {
			set_error(app,"The edit would cross the selected pinned passage boundary; no source bytes were changed.")
			alicorn.invalidate_root(rt,"Scratchpad refused a pinned edit outside its source segment")
			return false
		}
		pinned_end_after_edit=new_end
	}
	if !pinned_edit && !workspace_search_edit { semantic_zoom_reveal_input(app, rt, view) }
	window, window_matches := editor_view_window(view, &app.editor_window, app.editor_window_ready, document.id, document.editor_revision)
	window_end: u64 = 0
	if window_matches { window_end = window.start_byte+u64(len(window.source)) }
	optimistic_projection := !workspace_search_edit && window_matches && start_byte >= window.start_byte && end_byte <= window_end
	if !optimistic_projection && !allow_offscreen_authoritative && !pinned_edit {
		set_error(app, "The bounded source window is not ready for local editing.")
		alicorn.invalidate_root(rt, "Scratchpad local replacement waited for a source window")
		return false
	}
	if (allow_offscreen_authoritative || pinned_edit) && !optimistic_projection && end_byte > document.byte_length {
		set_error(app, "The replacement range is outside the authoritative document.")
		alicorn.invalidate_root(rt, "Scratchpad rejected an out-of-document replacement")
		return false
	}
	if optimistic_projection && editor_window_is_long_line_chunk(window) && editor_count_line_breaks(replacement) > 0 {
		set_error(app, "Enter is unavailable inside a partially loaded long line; move to a complete line window first.")
		alicorn.invalidate_root(rt, "Scratchpad deferred a line break beyond the bounded long-line projection")
		return false
	}
	if editor_pending_replacement_bytes(app)+len(replacement) > int(bridge.MAX_EDIT_BYTES) {
		set_error(app, "Pending local edits reached the bounded 128 KiB queue limit.")
		alicorn.invalidate_root(rt, "Scratchpad optimistic edit queue is full")
		return false
	}
	if typing_group_id == 0 { editor_undo_group_break(view) }
	if !workspace_search_edit { workspace_search_match_clear(view) }
	local_start, local_end: int
	if optimistic_projection {
		local_start = int(start_byte-window.start_byte)
		local_end = int(end_byte-window.start_byte)
	}
	if !workspace_search_edit && view.auto_pair_valid {
		marker := view.auto_pair_closer_byte
		if start_byte <= marker && end_byte <= marker {
			delta := i64(len(replacement))-i64(end_byte-start_byte)
			if delta < 0 {
				removed := u64(-delta)
				view.auto_pair_closer_byte = marker-removed if removed <= marker else 0
			} else { view.auto_pair_closer_byte = marker+u64(delta) }
		} else if start_byte <= marker && end_byte > marker {
			view.auto_pair_valid = false
		}
	}
	removed_line_breaks: u64 = 0
	new_window: Editor_Window
	if optimistic_projection {
		removed_line_breaks = editor_count_line_breaks(window.source[local_start:local_end])
		replaced: bool
		replace_error: string
		new_window, replaced, replace_error = editor_window_replace_bytes(window, start_byte, end_byte, replacement)
		if !replaced {
			set_error(app, replace_error)
			alicorn.invalidate_root(rt, "Scratchpad could not apply a bounded optimistic replacement")
			return false
		}
	}
	owned_document_id, id_error := strings.clone(document.id, context.allocator)
	if id_error != nil {
		if optimistic_projection { editor_window_destroy(&new_window) }
		set_error(app, "Could not retain the edit's document identity.")
		return false
	}
	owned_action_id: string
	if action_id != "" {
		owned_action_id, id_error = strings.clone(action_id, context.allocator)
		if id_error != nil {
			delete(owned_document_id, context.allocator)
			if optimistic_projection { editor_window_destroy(&new_window) }
			set_error(app, "Could not retain the semantic edit intent.")
			return false
		}
	}
	replacement_copy, replacement_error := make([]u8, len(replacement), allocator=context.allocator)
	if replacement_error != nil {
		delete(owned_document_id, context.allocator)
		if len(owned_action_id) > 0 { delete(owned_action_id, context.allocator) }
		if optimistic_projection { editor_window_destroy(&new_window) }
		set_error(app, "Could not retain replacement bytes for the serial edit queue.")
		return false
	}
	if len(replacement) > 0 { mem.copy(rawptr(&replacement_copy[0]), rawptr(&replacement[0]), len(replacement)) }
	wire_copy: []u8
	if len(wire_replacement) > 0 && !editor_bytes_equal(replacement, wire_replacement) {
		wire_copy, replacement_error = make([]u8, len(wire_replacement), allocator=context.allocator)
		if replacement_error != nil {
			delete(owned_document_id, context.allocator)
			if len(owned_action_id) > 0 { delete(owned_action_id, context.allocator) }
			delete(replacement_copy, context.allocator)
			if optimistic_projection { editor_window_destroy(&new_window) }
			set_error(app, "Could not retain the authoritative replacement bytes for the serial edit queue.")
			return false
		}
		mem.copy(rawptr(&wire_copy[0]), rawptr(&wire_replacement[0]), len(wire_replacement))
	}
	if optimistic_projection {
		view.viewport_anchor_skip_next_source_change = true
		view.viewport_anchor_pending = false
		view.viewport_anchor_resolved = false
	}
	if view.authoritative_revision == 0 { view.authoritative_revision = document.editor_revision }
	edit_base_revision := view.authoritative_revision
	for pending in app.editor_edits {
		if pending.document_id == document.id && pending.base_editor_revision >= edit_base_revision {
			edit_base_revision = pending.base_editor_revision+1
		}
	}
	app.editor_edit_sequence += 1
	if app.editor_edit_sequence == 0 { app.editor_edit_sequence = 1 }
	if optimistic_projection {
		editor_wrap_heights_apply_edit(view, window, start_byte, end_byte, replacement, removed_line_breaks, editor_text_scale_effective(app))
		if view.optimistic_window_ready { editor_window_destroy(&view.optimistic_window) }
		view.optimistic_window = new_window
		view.optimistic_window_ready = true
		view.optimistic_pending_edits += 1
		view.optimistic_line_delta += i64(editor_count_line_breaks(replacement))-i64(removed_line_breaks)
	}
	append(&app.editor_edits, Editor_Edit_Intent{
		sequence=app.editor_edit_sequence,
		document_id=owned_document_id,
		document_instance_id=document.instance_id,
		pinned_edit=pinned_edit,
		workspace_search_edit=workspace_search_edit,
		pin_id=u64(app.pinned.edit_pin) if pinned_edit else 0,
		base_editor_revision=edit_base_revision,
		start_byte=start_byte,
		end_byte=end_byte,
		before_anchor_byte=selection_snapshot.before_anchor_byte,
		before_cursor_byte=selection_snapshot.before_cursor_byte,
		after_anchor_byte=selection_snapshot.after_anchor_byte,
		after_cursor_byte=selection_snapshot.after_cursor_byte,
		typing_group_id=typing_group_id,
		action_id=owned_action_id,
		replacement=replacement_copy,
		wire_replacement=wire_copy,
		optimistic_projection=optimistic_projection,
		reveal_after_ack=reveal_after_ack || (pinned_edit && !optimistic_projection),
		reveal_logical_line=reveal_logical_line,
		recoverable_ime_commit=recoverable_ime_commit,
	})
	if pinned_edit {app.pinned.edit_end_byte=pinned_end_after_edit}
	if !workspace_search_edit {
		view.selection_anchor = resulting_anchor
		view.caret_byte = resulting_caret
		view.anchor_affinity = .Trailing
		view.caret_affinity = .Trailing
		view.preferred_x_set = false
	}
	sync_menu_states(app)
	// Text and the next key can arrive in the same SDL pump, before the next
	// application build refreshes action metadata.
	sync_runtime_actions(app, rt)
	accepted, dispatch_error := editor_dispatch_next_edit(app)
	if !accepted { set_error(app, dispatch_error) } else { set_error(app, "") }
	alicorn.invalidate_root(rt, "Scratchpad source replacement was submitted")
	return true
}

editor_insert_newline :: proc(app: ^App, rt: ^alicorn.Runtime) -> bool {
	if app == nil || rt == nil { return false }
	pinned_owner := app.pinned.editing && app.pinned.owner != 0 && alicorn.focused_node(rt) == app.pinned.owner
	if app.editor_scroll_owner == 0 && !pinned_owner { return false }
	document_id := app.backend.state.active
	if pinned_owner { document_id = app.pinned.edit_document_id }
	document, found := find_document(&app.backend.state, document_id)
	if !found { return true }
	view_index, view_ok := app_editor_view_ensure(app, document.id)
	if !view_ok { return true }
	view := &app.editor_views[view_index]
	if !pinned_owner { semantic_zoom_reveal_input(app, rt, view) }
	window, window_matches := editor_view_window(view, &app.editor_window, app.editor_window_ready, document.id, document.editor_revision)
	if !window_matches {
		set_error(app, "The bounded source window is not ready for Enter.")
		alicorn.invalidate_root(rt, "Scratchpad Enter waited for the bounded source window")
		return true
	}
	start_byte := min(view.selection_anchor, view.caret_byte)
	end_byte := max(view.selection_anchor, view.caret_byte)
	line, line_found := editor_line_for_source(window, start_byte)
	if !line_found {
		set_error(app, "The source line needed for Enter is outside the loaded window.")
		return true
	}
	action_id := ""
	if !pinned_owner && document.language == "markdown" && view.selection_anchor == view.caret_byte {
		projection, projection_ok := editor_markdown_enter_projection(window, line, view.caret_byte)
		if !projection_ok {
			set_error(app, "Could not project Markdown Enter into the bounded source window.")
			return true
		}
		start_byte, end_byte = projection.start_byte, projection.end_byte
		replacement := projection.replacement
		defer delete(replacement, context.temp_allocator)
		caret := start_byte+u64(len(replacement))
		action_id = ACTION_MARKDOWN_ENTER
		_ = editor_apply_local_replace_with_wire(
			app, rt, start_byte, end_byte, replacement, []u8{'\n'}, caret, caret, 0, action_id,
		)
		return true
	}
	replacement, projection_ok := editor_enter_projection(window, line)
	if !projection_ok {
		set_error(app, "Could not project Scratchpad's Enter indentation into the visible editor window.")
		return true
	}
	caret := start_byte+u64(len(replacement))
	_ = editor_apply_local_replace_with_wire(
		app,
		rt,
		start_byte,
		end_byte,
		replacement,
		[]u8{'\n'},
		caret,
		caret,
	)
	return true
}

editor_remove_edit :: proc(app: ^App, index: int) {
	if app == nil || index < 0 || index >= len(app.editor_edits) { return }
	editor_edit_intent_destroy(&app.editor_edits[index])
	ordered_remove(&app.editor_edits, index)
}

editor_discard_matching_document_intents :: proc(
	app: ^App,
	document_id: string,
	instance_id: u64 = 0,
	match_instance := false,
) {
	if app == nil { return }
	borrowed_id := rawptr(raw_data(document_id))
	borrowed_intent_index := -1
	for edit, index in app.editor_edits {
		instance_matches := !match_instance || edit.document_instance_id == instance_id
		if edit.document_id == document_id && instance_matches && rawptr(raw_data(edit.document_id)) == borrowed_id {
			borrowed_intent_index = index
			break
		}
	}
	for index := len(app.editor_edits)-1; index >= 0; index -= 1 {
		edit := &app.editor_edits[index]
		instance_matches := !match_instance || edit.document_instance_id == instance_id
		is_borrowed_id := borrowed_intent_index >= 0 && rawptr(raw_data(edit.document_id)) == borrowed_id
		if edit.document_id == document_id && instance_matches && !is_borrowed_id {
			editor_remove_edit(app, index)
		}
	}
	if borrowed_intent_index >= 0 {
		for index := len(app.editor_edits)-1; index >= 0; index -= 1 {
			edit := &app.editor_edits[index]
			instance_matches := !match_instance || edit.document_instance_id == instance_id
			if edit.document_id == document_id && instance_matches && rawptr(raw_data(edit.document_id)) == borrowed_id {
				editor_remove_edit(app, index)
				break
			}
		}
	}
}

editor_discard_document_edits :: proc(app: ^App, document_id: string) {
	if app == nil { return }
	view_index := editor_view_find(app.editor_views[:], document_id)
	if view_index >= 0 {
		view := &app.editor_views[view_index]
		view.optimistic_pending_edits = 0
		view.optimistic_line_delta = 0
		view.position_reconcile_pending = true
		if view.optimistic_window_ready {
			editor_window_destroy(&view.optimistic_window)
			view.optimistic_window_ready = false
		}
		if document, found := find_document(&app.backend.state, document_id); found {
			view.authoritative_revision = document.editor_revision
			editor_wrap_heights_reset(view, int(document.line_count), editor_text_scale_effective(app))
		}
	}
	if app.editor_window_ready && app.editor_window.document_id == document_id {
		if document, found := find_document(&app.backend.state, document_id); !found || document.editor_revision != app.editor_window.editor_revision {
			editor_window_destroy(&app.editor_window)
			app.editor_window_ready = false
		} else if view_index >= 0 {
			_ = editor_view_reconcile_positions(&app.editor_views[view_index], &app.editor_window)
		}
	}
	// Callers may pass an ID borrowed from an intent. Keep that owned string
	// until every matching intent has been removed.
	editor_discard_matching_document_intents(app, document_id)
}

editor_discard_document_instance_edits :: proc(app: ^App, document_id: string, instance_id: u64) {
	if app == nil { return }
	for &view in app.editor_views {
		if view.document_id == document_id &&
		   (view.document_instance_id == 0 || view.document_instance_id == instance_id) {
			editor_view_request_rejection_clear(&view)
		}
	}
	if view_index := editor_view_find(app.editor_views[:], document_id); view_index >= 0 {
		view := &app.editor_views[view_index]
		if view.document_instance_id == 0 || view.document_instance_id == instance_id {
			view.optimistic_pending_edits = 0
			view.optimistic_line_delta = 0
			view.position_reconcile_pending = true
			if view.optimistic_window_ready {
				editor_window_destroy(&view.optimistic_window)
				view.optimistic_window_ready = false
			}
			if document, found := find_document(&app.backend.state, document_id); found && document.instance_id == instance_id {
				view.authoritative_revision = document.editor_revision
				editor_wrap_heights_reset(view, int(document.line_count), editor_text_scale_effective(app))
			}
		}
	}
	if app.editor_window_ready && app.editor_window.document_id == document_id &&
	   (app.editor_window.document_instance_id == 0 || app.editor_window.document_instance_id == instance_id) {
		editor_window_destroy(&app.editor_window)
		app.editor_window_ready = false
	}
	if app.editor_window_request_rejected && app.editor_window_rejected_request.document_id == document_id &&
	   (app.editor_window_rejected_request.document_instance_id == 0 ||
	    app.editor_window_rejected_request.document_instance_id == instance_id) {
		editor_window_rejection_clear(app)
	}
	// Deleting an intent can free the argument's storage, so release queue-owned
	// IDs only after all instance-scoped cleanup is complete.
	editor_discard_matching_document_intents(app, document_id, instance_id, match_instance=true)
}

editor_preserve_rejected_ime_intent :: proc(
	app: ^App,
	failed: ^Editor_Edit_Intent,
	force_copy_only := false,
) -> bool {
	if app == nil || failed == nil || !failed.recoverable_ime_commit || len(failed.replacement) == 0 { return false }
	view_index := editor_view_find(app.editor_views[:], failed.document_id)
	if view_index < 0 { return false }
	view := &app.editor_views[view_index]
	if view.preedit_recoverable {
		if view.preedit_document_instance_id != 0 && view.preedit_document_instance_id != failed.document_instance_id {
			return false
		}
		if !editor_preedit_append_recovery(view, string(failed.replacement)) { return false }
	} else if !editor_preedit_make_recoverable(
		view,
		string(failed.replacement),
		failed.start_byte,
		failed.end_byte,
		document_instance_id=failed.document_instance_id,
	) {
		return false
	}
	failed_index := -1
	for edit, index in app.editor_edits {
		if edit.sequence == failed.sequence { failed_index = index; break }
	}
	if failed_index < 0 { return true }
	if force_copy_only { view.preedit_recovery_copy_only = true }
	for index in failed_index+1..<len(app.editor_edits) {
		next := &app.editor_edits[index]
		if next.document_id != failed.document_id || next.document_instance_id != failed.document_instance_id { break }
		if view.preedit_recovery_copy_only {
			if len(next.replacement) > 0 && !editor_preedit_append_recovery(view, string(next.replacement)) { return false }
			continue
		}
		if !editor_preedit_apply_recovery_edit(view, next.start_byte, next.end_byte, next.replacement) {
			// Preserve the payload for explicit manual copy, but do not offer to
			// replay a flattened string at a source range it no longer represents.
			view.preedit_recovery_copy_only = true
			if len(next.replacement) > 0 && !editor_preedit_append_recovery(view, string(next.replacement)) { return false }
		}
	}
	return true
}

editor_preserve_rejected_ime_chain :: proc(app: ^App, failed: ^Editor_Edit_Intent) -> bool {
	if app == nil || failed == nil { return false }
	if failed.recoverable_ime_commit {
		return editor_preserve_rejected_ime_intent(app, failed)
	}
	// A normal edit may be rejected while a committed IME edit is queued behind
	// it. That later replacement is based on the optimistic source produced by
	// the failed head, so preserve it for manual copy instead of replaying it at
	// a potentially incorrect source range.
	failed_index := -1
	for edit, index in app.editor_edits {
		if edit.sequence == failed.sequence { failed_index = index; break }
	}
	if failed_index < 0 { return false }
	for index in failed_index+1..<len(app.editor_edits) {
		edit := &app.editor_edits[index]
		if edit.document_id != failed.document_id || edit.document_instance_id != failed.document_instance_id { break }
		if edit.recoverable_ime_commit && len(edit.replacement) > 0 {
			return editor_preserve_rejected_ime_intent(app, edit, force_copy_only=true)
		}
	}
	return false
}

editor_edit_ack_identity_matches :: proc(intent: ^Editor_Edit_Intent, result: ^bridge.Editor_Edit_Lane_Result) -> bool {
	if intent == nil || result == nil || intent.sequence != result.sequence || intent.document_id != result.document_id {
		return false
	}
	if intent.document_instance_id != 0 && intent.document_instance_id != result.source_instance { return false }
	// Failed edits and no-op commands have no EditAck. For an applied edit, the
	// backend must return the instance it actually mutated; the request's copied
	// identity alone is not sufficient evidence for accepting the response.
	if result.command.ok && result.command.command_outcome != "no_op" {
		return result.command.edit.document_id == intent.document_id &&
		       (intent.document_instance_id == 0 || result.command.edit.source_instance == intent.document_instance_id)
	}
	return true
}

editor_recover_failed_edit_chain :: proc(app: ^App, intent: ^Editor_Edit_Intent) -> bool {
	if app == nil || intent == nil { return false }
	preserved_ime := editor_preserve_rejected_ime_chain(app, intent)
	if intent.document_instance_id != 0 {
		editor_discard_document_instance_edits(app, intent.document_id, intent.document_instance_id)
	} else {
		editor_discard_document_edits(app, intent.document_id)
	}
	return preserved_ime
}

editor_dispatch_next_edit :: proc(app: ^App) -> (accepted: bool, message: string) {
	if app == nil || len(app.editor_edits) == 0 { return true, "" }
	if !app.backend.started || app.editor_edit_lane.thread == nil { return false, "serial editor edit worker is not running" }
	if !bridge.editor_edit_lane_can_submit(&app.editor_edit_lane) { return true, "" }
	edit := &app.editor_edits[0]
	document, found := find_document(&app.backend.state, edit.document_id)
	if !found {
		missing_instance := edit.document_instance_id
		preserved_ime := editor_preserve_rejected_ime_chain(app, edit)
		if missing_instance != 0 {
			editor_discard_document_instance_edits(app, edit.document_id, missing_instance)
		} else {
			editor_discard_document_edits(app, edit.document_id)
		}
		if preserved_ime {
			set_error(app, "The edited document was closed before its input was accepted; committed text remains available for recovery.")
		} else {
			set_error(app, "The edited document is no longer open.")
		}
		// Removing a stale head must not strand unrelated edits behind it.
		_, _ = editor_dispatch_next_edit(app)
		if preserved_ime {
			return false, "the edited document closed before input was accepted; committed text remains available for recovery"
		}
		return false, "the edited document is no longer open"
	}
	if edit.document_instance_id != 0 && document.instance_id != edit.document_instance_id {
		_ = editor_preserve_rejected_ime_chain(app, edit)
		editor_discard_document_instance_edits(app, edit.document_id, edit.document_instance_id)
		set_error(app, "The document was reopened before its queued edit could be applied; committed text was kept for recovery when possible.")
		return editor_dispatch_next_edit(app)
	}
	view_index, view_ok := app_editor_view_ensure(app, edit.document_id)
	if !view_ok { return false, "could not retain the document's authoritative editor revision" }
	view := &app.editor_views[view_index]
	if view.authoritative_revision == 0 { view.authoritative_revision = document.editor_revision }
	wire_replacement := edit.replacement
	if len(edit.wire_replacement) > 0 { wire_replacement = edit.wire_replacement }
	command:="replace_document"
	if edit.pinned_edit {command="pinned_replace"}
	return bridge.editor_edit_lane_submit(
		&app.editor_edit_lane,
		edit.sequence,
		edit.document_id,
		edit.document_instance_id,
		app.backend.state.application_rev,
		view.authoritative_revision,
		edit.start_byte,
		edit.end_byte,
		wire_replacement,
		edit.before_anchor_byte,
		edit.before_cursor_byte,
		edit.after_anchor_byte,
		edit.after_cursor_byte,
		edit.typing_group_id,
		edit.action_id,
		command=command,
		pin_id=edit.pin_id,
		pin_epoch=app.pinned.snapshot.epoch if edit.pinned_edit else 0,
		pin_revision=app.pinned.snapshot.revision if edit.pinned_edit else 0,
	)
}

editor_reconcile_applied_replacement :: proc(
	app: ^App,
	view: ^Editor_View_State,
	intent: ^Editor_Edit_Intent,
	applied: []u8,
) -> bool {
	if app == nil || view == nil || intent == nil || !view.optimistic_window_ready { return false }
	if editor_bytes_equal(intent.replacement, applied) { return true }
	old_end := intent.start_byte+u64(len(intent.replacement))
	window, replaced, _ := editor_window_replace_bytes(
		&view.optimistic_window,
		intent.start_byte,
		old_end,
		applied,
	)
	if !replaced { return false }
	view.optimistic_line_delta += i64(editor_count_line_breaks(applied))-i64(editor_count_line_breaks(intent.replacement))
	editor_window_destroy(&view.optimistic_window)
	view.optimistic_window = window
	for index in 1..<len(app.editor_edits) {
		app.editor_edits[index].start_byte = editor_rebase_replacement_position(
			app.editor_edits[index].start_byte,
			intent.start_byte,
			intent.replacement,
			applied,
		)
		app.editor_edits[index].end_byte = editor_rebase_replacement_position(
			app.editor_edits[index].end_byte,
			intent.start_byte,
			intent.replacement,
			applied,
		)
		app.editor_edits[index].before_anchor_byte = editor_rebase_replacement_position(app.editor_edits[index].before_anchor_byte, intent.start_byte, intent.replacement, applied)
		app.editor_edits[index].before_cursor_byte = editor_rebase_replacement_position(app.editor_edits[index].before_cursor_byte, intent.start_byte, intent.replacement, applied)
		app.editor_edits[index].after_anchor_byte = editor_rebase_replacement_position(app.editor_edits[index].after_anchor_byte, intent.start_byte, intent.replacement, applied)
		app.editor_edits[index].after_cursor_byte = editor_rebase_replacement_position(app.editor_edits[index].after_cursor_byte, intent.start_byte, intent.replacement, applied)
	}
	view.selection_anchor = editor_rebase_replacement_position(view.selection_anchor, intent.start_byte, intent.replacement, applied)
	view.caret_byte = editor_rebase_replacement_position(view.caret_byte, intent.start_byte, intent.replacement, applied)
	return true
}

editor_handle_edit_result :: proc(app: ^App, rt: ^alicorn.Runtime, result: ^bridge.Editor_Edit_Lane_Result, run_deferred := true) {
	if app == nil || result == nil { return }
	if len(app.editor_edits) == 0 {
		shutdown_note_edit_failure(app)
		set_error(app, "Scratchpad returned an editor acknowledgement that did not match the queued edit.")
		return
	}
	if !editor_edit_ack_identity_matches(&app.editor_edits[0], result) {
		failed_intent := app.editor_edits[0]
		was_pinned_edit:=failed_intent.pinned_edit
		was_search_edit := failed_intent.workspace_search_edit
		shutdown_note_edit_failure(app)
		set_error(app, "Scratchpad returned an acknowledgement for a different edit identity; reloading authoritative text.")
		editor_recover_failed_edit_chain(app, &failed_intent)
		if was_pinned_edit {pinned_edit_finish(app,rt);app.pinned.force_refresh=true}
		if was_search_edit { workspace_search_edit_failed(app, rt, Editor_Edit_Intent{workspace_search_edit=true}) }
		editor_views_prune(app)
		sync_menu_states(app)
		_, _ = editor_dispatch_next_edit(app)
		if run_deferred && len(app.editor_edits) == 0 { deferred_actions_run(app, rt) }
		if rt != nil { alicorn.invalidate_root(rt, "Scratchpad discarded edits after an out-of-order acknowledgement") }
		return
	}
	intent := app.editor_edits[0]
	if intent.document_instance_id != 0 {
		current_document, current_document_found := find_document(&app.backend.state, intent.document_id)
		if !current_document_found || current_document.instance_id != intent.document_instance_id {
			was_pinned_edit := intent.pinned_edit
			was_search_edit := intent.workspace_search_edit
			shutdown_note_edit_failure(app)
			set_error(app, "The edit acknowledgement belongs to a document that was closed or reopened; committed input was retained for recovery when possible.")
			editor_recover_failed_edit_chain(app, &app.editor_edits[0])
			if was_pinned_edit { pinned_edit_finish(app, rt); app.pinned.force_refresh = true }
			if was_search_edit { workspace_search_edit_failed(app, rt, Editor_Edit_Intent{workspace_search_edit=true}) }
			editor_views_prune(app)
			sync_menu_states(app)
			_, _ = editor_dispatch_next_edit(app)
			if run_deferred && len(app.editor_edits) == 0 { deferred_actions_run(app, rt) }
			if rt != nil { alicorn.invalidate_root(rt, "Scratchpad ignored an acknowledgement from an older document instance") }
			return
		}
	}
	if intent.pinned_edit && result.command.ok && result.command.command_outcome=="no_op" {
		if result.command.pinned_owned {pinned_edit_snapshot_take(app,&result.command)} else {app.pinned.force_refresh=true}
		if view_index:=editor_view_find(app.editor_views[:],intent.document_id);view_index>=0 {
			view:=&app.editor_views[view_index]
			if app.pinned.editing && result.command.editor_selection.document_id==intent.document_id {
				view.selection_anchor=result.command.editor_selection.anchor_byte
				view.caret_byte=result.command.editor_selection.cursor_byte
				view.authoritative_revision=result.command.editor_selection.editor_revision
			}
			pinned_edit_selection_sync(app)
		}
		editor_remove_edit(app,0)
		pinned_edit_recompute_optimistic_end(app)
		sync_menu_states(app)
		_,_ = editor_dispatch_next_edit(app)
		if run_deferred && len(app.editor_edits)==0 {deferred_actions_run(app,rt)}
		if rt!=nil {alicorn.invalidate_root(rt,"Scratchpad accepted a no-op pinned edit")}
		return
	}
	if result.command.ok && result.command.edit.document_id == intent.document_id {
		acknowledged_length := len(intent.replacement)
		if len(result.command.edit.applied_replacement) > 0 {
			acknowledged_length = len(result.command.edit.applied_replacement)
		}
		ack_matches := result.command.edit.start_byte == intent.start_byte &&
		               result.command.edit.old_end_byte == intent.end_byte &&
		               result.command.edit.new_end_byte == result.command.edit.start_byte+u64(acknowledged_length)
		if !ack_matches {
			shutdown_note_edit_failure(app)
			set_error(app, "Scratchpad returned an edit acknowledgement with inconsistent source ranges; reloading authoritative text.")
			if intent.document_instance_id != 0 {
				editor_discard_document_instance_edits(app, intent.document_id, intent.document_instance_id)
			} else { editor_discard_document_edits(app, intent.document_id) }
			if intent.pinned_edit {pinned_edit_finish(app,rt);app.pinned.force_refresh=true}
			if intent.workspace_search_edit { workspace_search_edit_failed(app, rt, Editor_Edit_Intent{workspace_search_edit=true}) }
			editor_views_prune(app)
			sync_menu_states(app)
			if run_deferred && len(app.editor_edits) == 0 { deferred_actions_run(app, rt) }
			if rt != nil { alicorn.invalidate_root(rt, "Scratchpad recovered from an inconsistent edit acknowledgement") }
			return
		}
		if view_index := editor_view_find(app.editor_views[:], intent.document_id); view_index >= 0 {
			view := &app.editor_views[view_index]
			if intent.optimistic_projection && len(result.command.edit.applied_replacement) > 0 &&
			   !editor_reconcile_applied_replacement(app, view, &app.editor_edits[0], result.command.edit.applied_replacement) {
				shutdown_note_edit_failure(app)
				set_error(app, "Could not reconcile Scratchpad's canonical Enter text; reloading authoritative text.")
				if intent.document_instance_id != 0 {
					editor_discard_document_instance_edits(app, intent.document_id, intent.document_instance_id)
				} else { editor_discard_document_edits(app, intent.document_id) }
				if intent.pinned_edit {pinned_edit_finish(app,rt);app.pinned.force_refresh=true}
				if intent.workspace_search_edit { workspace_search_edit_failed(app, rt, Editor_Edit_Intent{workspace_search_edit=true}) }
				editor_views_prune(app)
				sync_menu_states(app)
				if run_deferred && len(app.editor_edits) == 0 { deferred_actions_run(app, rt) }
				if rt != nil { alicorn.invalidate_root(rt, "Scratchpad reloaded after edit acknowledgement reconciliation failed") }
				return
			}
			if intent.optimistic_projection && view.optimistic_pending_edits > 0 { view.optimistic_pending_edits -= 1 }
			view.authoritative_revision = result.command.edit.editor_revision
			if intent.pinned_edit && app.pinned.editing && result.command.editor_selection.document_id==intent.document_id {
				view.selection_anchor=result.command.editor_selection.anchor_byte
				view.caret_byte=result.command.editor_selection.cursor_byte
				view.preferred_x_set=false
			}
			if intent.reveal_after_ack && !intent.pinned_edit {
				view.selection_anchor = result.command.edit.new_end_byte
				view.caret_byte = result.command.edit.new_end_byte
				_ = editor_reveal_request_set(
					view,
					intent.document_id,
					result.command.edit.editor_revision,
					result.command.edit.new_end_byte,
					result.command.edit.new_end_byte,
					intent.reveal_logical_line,
					.Nearest,
				)
			}
			if intent.optimistic_projection && view.optimistic_pending_edits == 0 && view.optimistic_window_ready {
				view.optimistic_window.editor_revision = result.command.edit.editor_revision
				view.optimistic_window.application_rev = app.backend.state.application_rev
				view.optimistic_line_delta = 0
			}
		}
		if intent.pinned_edit {
			pinned_edit_rebase_saved_selection(app,intent.document_id,result.command.edit.start_byte,result.command.edit.old_end_byte,result.command.edit.new_end_byte)
			if !pinned_edit_snapshot_take(app,&result.command) {app.pinned.force_refresh=true}
			pinned_edit_selection_sync(app)
			if view_index:=editor_view_find(app.editor_views[:],intent.document_id);view_index>=0 {
				view:=&app.editor_views[view_index]
				if app.pinned.editing && result.command.editor_selection.document_id==intent.document_id && view.optimistic_window_ready {
					if line,line_found:=editor_line_for_source(&view.optimistic_window,view.caret_byte);line_found {
						_ = pinned_edit_ensure_line_visible(app,rt,line.logical_line)
					}
				}
			}
		}
		workspace_search_edit_acknowledged(app, rt, intent, result.command.edit.editor_revision)
		stable_document_id: string
		stable_document_id_owned := false
		if intent.pinned_edit && !intent.optimistic_projection {
			stable_document_id_copy, copy_error := strings.clone(intent.document_id, context.allocator)
			if copy_error == nil {
				stable_document_id = stable_document_id_copy
				stable_document_id_owned = true
			}
		}
		editor_remove_edit(app, 0)
		workspace_search_edit_finish_if_ready(app, rt)
		if intent.pinned_edit {
			pinned_edit_recompute_optimistic_end(app)
			if !intent.optimistic_projection && len(app.editor_edits) == 0 && app.pinned.editing && rt != nil {
				if !stable_document_id_owned {
					app.pinned.force_refresh = true
				} else if view_index := editor_view_find(app.editor_views[:], stable_document_id); view_index >= 0 {
					view := &app.editor_views[view_index]
					if view.optimistic_window_ready {
						editor_window_destroy(&view.optimistic_window)
						view.optimistic_window_ready = false
					}
					if pinned_edit_window_load(app, result.command.editor_selection.cursor_line, result.command.editor_selection.cursor_byte) {
						_ = pinned_edit_ensure_line_visible(app, rt, result.command.editor_selection.cursor_line)
					}
				}
			}
		}
		if stable_document_id_owned { delete(stable_document_id, context.allocator) }
		sync_menu_states(app)
		_, _ = editor_dispatch_next_edit(app)
		if run_deferred && len(app.editor_edits) == 0 { deferred_actions_run(app, rt) }
		if rt != nil { alicorn.invalidate_root(rt, "Scratchpad accepted an optimistic document edit") }
		return
	}
	message := result.command.message
	if message == "" { message = result.command.code }
	stale_revision := result.command.code == "stale_editor_revision"
	failed_document_id, failed_document_id_error := strings.clone(intent.document_id, context.allocator)
	if failed_document_id_error == nil { defer delete(failed_document_id, context.allocator) }
	// Preserve an OS-committed text chain before refreshing backend state: that
	// refresh can prune a closed document's ordinary view state.
	preserved_ime := editor_preserve_rejected_ime_chain(app, &app.editor_edits[0])
	if stale_revision {
		// A conflict can arrive after another command advanced the document while
		// this frontend still holds an older publication. Refresh before using the
		// local document descriptor to schedule the authoritative window reload.
		changed, refreshed, refresh_message := bridge.backend_consume_wake(&app.backend, context.allocator)
		if refreshed && changed {
			sync_runtime_actions(app, rt)
			sync_menu_states(app)
			tree_sync_workspace(app, rt)
			editor_views_prune(app)
		} else if !refreshed {
			message = fmt.tprintf("%s (latest state refresh failed: %s)", message, refresh_message)
		}
	}
	shutdown_note_edit_failure(app)
	if intent.document_instance_id != 0 {
		editor_discard_document_instance_edits(app, intent.document_id, intent.document_instance_id)
	} else {
		editor_discard_document_edits(app, intent.document_id)
	}
	if preserved_ime {
		set_error(app, fmt.tprintf("Edit was not accepted; committed input remains available for recovery: %s", message))
	} else {
		set_error(app, fmt.tprintf("Edit was not accepted; reloading authoritative text: %s", message))
	}
	if intent.pinned_edit {pinned_edit_finish(app,rt);app.pinned.force_refresh=true}
	if intent.workspace_search_edit { workspace_search_edit_failed(app, rt, Editor_Edit_Intent{workspace_search_edit=true}) }
	if stale_revision && failed_document_id_error == nil && app.editor_window_ready && app.editor_window.document_id == failed_document_id &&
	   (intent.document_instance_id == 0 || app.editor_window.document_instance_id == intent.document_instance_id) {
		// A rejected edit proves that matching revision numbers alone are not
		// enough to trust this cached projection (Undo can reuse old revisions).
		editor_window_destroy(&app.editor_window)
		app.editor_window_ready = false
	}
	editor_views_prune(app)
	sync_menu_states(app)
	_, _ = editor_dispatch_next_edit(app)
	if run_deferred && len(app.editor_edits) == 0 { deferred_actions_run(app, rt) }
	if rt != nil { alicorn.invalidate_root(rt, "Scratchpad rejected an optimistic document edit") }
}

shutdown_note_edit_failure :: proc(app: ^App) {
	if app != nil && app.shutdown_intent != .None { app.shutdown_edit_failed = true }
}

editor_flush_pending_edits :: proc(app: ^App) -> bool {
	if app == nil { return false }
	for len(app.editor_edits) > 0 {
		result, found := bridge.editor_edit_lane_take(&app.editor_edit_lane)
		if !found {
			if !bridge.editor_edit_lane_is_active(&app.editor_edit_lane) {
				accepted, _ := editor_dispatch_next_edit(app)
				if !accepted && len(app.editor_edits) > 0 { return false }
			}
			result, found = bridge.editor_edit_lane_wait_take(&app.editor_edit_lane)
		}
		if !found { return false }
		_, _, _ = bridge.backend_consume_wake(&app.backend)
		editor_handle_edit_result(app, nil, &result)
		bridge.editor_edit_lane_result_destroy(&result, app.editor_edit_lane.allocator)
	}
	return true
}
