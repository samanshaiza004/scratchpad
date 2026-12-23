package main

import "core:fmt"
import "core:mem"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"

// Committed text, IME preedit and its recovery.

editor_pair_closer_for_opener :: proc(opener: u8) -> u8 {
	switch opener {
	case '(': return ')'
	case '[': return ']'
	case '{': return '}'
	case '"': return '"'
	case '\'': return '\''
	case '`': return '`'
	}
	return 0
}

editor_text_input :: proc(
	app: ^App,
	rt: ^alicorn.Runtime,
	owner: alicorn.Node_ID,
	event: alicorn.Hosted_Text_Input_Event,
) {
	previous_temp := context.temp_allocator
	context.temp_allocator = scratchpad_runtime_scratch_allocator(rt)
	defer context.temp_allocator = previous_temp
	if app == nil { return }
	if app.command_palette_open && owner != app.command_palette_component.query_node {
		if event.kind == .Commit {
			_ = command_palette_capture_initial_text(app, rt, event.text)
		} else if event.kind == .Cancel {
			if editor_preedit_cancel_for_owner(app, owner) {
				sync_menu_states(app)
				if rt != nil { sync_runtime_actions(app, rt) }
			}
		}
		// Preedit and cancellation events from the old target must not leak into
		// the document while the modal palette is taking focus.
		return
	}
	defer pinned_edit_selection_sync(app)
	if event.kind == .Cancel {
		cleared := editor_preedit_cancel_for_owner(app, owner)
		if cleared {
			sync_menu_states(app)
			if rt != nil {
				sync_runtime_actions(app, rt)
				alicorn.invalidate_root(rt, "Scratchpad IME composition canceled")
			}
		}
		return
	}
	pinned_owner := app.pinned.editing && owner == app.pinned.owner
	if !app.backend.started || owner == 0 || (!pinned_owner && owner != app.editor_scroll_owner) { return }
	document_id := app.backend.state.active
	if pinned_owner { document_id = app.pinned.edit_document_id }
	document, found := find_document(&app.backend.state, document_id)
	if !found { return }
	view_index, view_ok := app_editor_view_ensure(app, document.id)
	if !view_ok { set_error(app, "Could not retain the source document's optimistic editor view."); return }
	view := &app.editor_views[view_index]
	if view.document_instance_id != 0 && view.document_instance_id != document.instance_id {
		set_error(app, "The source document changed before text input could be applied. Re-focus its editor and retry.")
		if rt != nil { alicorn.invalidate_root(rt, "Scratchpad rejected text input for a stale document instance") }
		return
	}
	view.document_instance_id = document.instance_id
	if view.preedit_recoverable && view.preedit_document_instance_id != 0 &&
	   view.preedit_document_instance_id != document.instance_id {
		set_error(app, "Committed input belongs to the previous document instance. Use Edit > Copy or Discard Recovery before editing this reopened document.")
		sync_menu_states(app)
		if rt != nil {
			sync_runtime_actions(app, rt)
			alicorn.invalidate_root(rt, "Scratchpad kept prior-instance IME recovery separate from reopened source")
		}
		return
	}
	if !pinned_owner { semantic_zoom_reveal_input(app, rt, view) }
	if event.kind == .Preedit {
		if view.preedit_recoverable {
			set_error(app, "A committed composition still needs recovery. Use Edit > Copy before starting another composition.")
			sync_menu_states(app)
			if rt != nil {
				sync_runtime_actions(app, rt)
				alicorn.invalidate_root(rt, "Scratchpad preserved committed IME text during a new preedit")
			}
			return
		}
		if !editor_preedit_update(view, event.text, event.selection_start_byte, event.selection_end_byte) {
			set_error(app, "Could not retain the active IME preedit text.")
		}
		sync_menu_states(app)
		if rt != nil {
			sync_runtime_actions(app, rt)
			alicorn.invalidate_root(rt, "Scratchpad IME preedit updated")
		}
		return
	}
	if event.kind != .Commit { return }
	view.pending_move = {}
	if len(event.text) == 0 {
		if view.preedit_active && !view.preedit_recoverable {
			editor_preedit_clear(view)
			sync_menu_states(app)
			if rt != nil {
				sync_runtime_actions(app, rt)
				alicorn.invalidate_root(rt, "Scratchpad IME composition ended without committed text")
			}
		}
		return
	}
	was_composition := view.preedit_active || view.preedit_recoverable
	start_byte, end_byte := min(view.selection_anchor, view.caret_byte), max(view.selection_anchor, view.caret_byte)
	if view.preedit_recoverable {
		if view.preedit_recovery_copy_only {
			if !editor_preedit_append_recovery(view, event.text) {
				set_error(app, "Committed input could not be added to the manual recovery text. Copy or discard the text already retained.")
			} else {
				set_error(app, "Committed input is being held for manual recovery. Use Edit > Copy or Discard Recovery before editing this document.")
			}
			sync_menu_states(app)
			sync_runtime_actions(app, rt)
			if rt != nil { alicorn.invalidate_root(rt, "Scratchpad kept additional committed input in manual recovery mode") }
			return
		}
		// A later text-input commit must not replace (and lose) the earlier OS
		// commit that could not be applied. Append in place to the preallocated
		// bounded recovery buffer and retry the original source span.
		if !editor_preedit_append_recovery(view, event.text) {
			set_error(app, "Committed input was refused because the recovery buffer is full. Earlier text remains available; use Edit > Copy or Discard Recovery.")
			sync_menu_states(app)
			sync_runtime_actions(app, rt)
			if rt != nil {
				_ = alicorn.text_input_target_set_suspended(rt, owner, true)
				alicorn.invalidate_root(rt, "Scratchpad refused an IME commit beyond the recovery limit")
			}
			return
		}
		if !editor_held_text_apply(app, rt, view, document.id) {
			failure_reason := app.error_message
			set_error(app, fmt.tprintf("Committed input was appended to the recovery text, but the combined edit was rejected (%s). Use Edit > Copy to recover the text.", failure_reason))
			sync_menu_states(app)
			sync_runtime_actions(app, rt)
			if rt != nil {
				if editor_preedit_recovery_is_full(view) { _ = alicorn.text_input_target_set_suspended(rt, owner, true) }
				alicorn.invalidate_root(rt, "Scratchpad retained rejected combined IME text")
			}
		}
		return
	}
	if view.preedit_active {
		// Preserve the preedit and its original source span until the optimistic
		// replacement is accepted. On rejection, committed OS text can replace
		// the preedit and remain visible for retry.
		start_byte, end_byte = view.preedit_replace_start, view.preedit_replace_end
	}
	replacement := transmute([]u8)event.text
	if !was_composition && len(replacement) == 1 {
		window, exact_window := editor_view_window(view, &app.editor_window, app.editor_window_ready, document.id, document.editor_revision)
		if exact_window && view.selection_anchor == view.caret_byte && view.auto_pair_valid &&
		   view.caret_byte == view.auto_pair_closer_byte && view.caret_byte >= window.start_byte {
			local := int(view.caret_byte-window.start_byte)
			if local < len(window.source) && window.source[local] == replacement[0] && replacement[0] == view.auto_pair_closer {
				view.caret_byte += 1
				view.selection_anchor = view.caret_byte
				view.anchor_affinity = .Trailing
				view.caret_affinity = .Trailing
				view.preferred_x_set = false
				view.auto_pair_valid = false
				editor_undo_group_break(view)
				alicorn.invalidate_root(rt, "Scratchpad skipped the matching auto-pair closer")
				return
			}
		}
		closer := editor_pair_closer_for_opener(replacement[0])
		if exact_window && closer != 0 {
			selected, selection_available := editor_selected_source_bytes(window, view.selection_anchor, view.caret_byte)
			if selection_available {
				pair_bytes, allocation_error := make([]u8, len(selected)+2, allocator=context.temp_allocator)
				if allocation_error == nil {
					pair_bytes[0], pair_bytes[len(pair_bytes)-1] = replacement[0], closer
					if len(selected) > 0 { mem.copy(rawptr(&pair_bytes[1]), rawptr(&selected[0]), len(selected)) }
					inner_start := start_byte+1
					inner_end := inner_start+u64(len(selected))
					result_anchor, result_caret := inner_start, inner_end
					if view.selection_anchor > view.caret_byte { result_anchor, result_caret = inner_end, inner_start }
					if editor_apply_local_replace_with_wire(app, rt, start_byte, end_byte, pair_bytes, {}, result_anchor, result_caret,
						recoverable_ime_commit=true) {
						view.auto_pair_closer_byte = inner_end
						view.auto_pair_closer = closer
						view.auto_pair_valid = true
						editor_preedit_clear(view)
						sync_menu_states(app)
						sync_runtime_actions(app, rt)
						return
					}
				}
			}
		}
	}
	resulting_caret := start_byte+u64(len(replacement))
	if editor_apply_local_typing_replace(app, rt, start_byte, end_byte, replacement, resulting_caret, resulting_caret,
		recoverable_ime_commit=true) {
		editor_preedit_clear(view)
		sync_menu_states(app)
		sync_runtime_actions(app, rt)
	} else {
		failure_reason := app.error_message
		retained := editor_preedit_make_recoverable(view, event.text, start_byte, end_byte)
		if retained {
			set_error(app, fmt.tprintf("The input method committed text but the edit was rejected (%s). The text remains in the editor as a retryable composition.", failure_reason))
			if rt != nil && editor_preedit_recovery_is_full(view) {
				_ = alicorn.text_input_target_set_suspended(rt, owner, true)
			}
		} else {
			set_error(app, "The input method committed text but the edit was rejected and could not be retained for retry.")
		}
		sync_menu_states(app)
		sync_runtime_actions(app, rt)
		if rt != nil { alicorn.invalidate_root(rt, "Scratchpad could not apply committed IME text") }
	}
}

editor_preedit_cancel_for_owner :: proc(app: ^App, owner: alicorn.Node_ID) -> bool {
	if app == nil || owner == 0 || !app.backend.started { return false }
	document_id := ""
	if app.pinned.editing && owner == app.pinned.owner {
		document_id = app.pinned.edit_document_id
	} else if owner == app.editor_scroll_owner {
		document_id = app.backend.state.active
	} else {
		return false
	}
	if view_index := editor_view_find(app.editor_views[:], document_id); view_index >= 0 {
		view := &app.editor_views[view_index]
		// SDL may send an empty TEXT_EDITING cancel after a committed event.
		// Clear only this native owner's transient preedit and retain committed
		// text held for recovery.
		if view.preedit_active && !view.preedit_recoverable {
			editor_preedit_clear(view)
			return true
		}
	}
	return false
}

editor_document_has_recoverable_preedit :: proc(app: ^App, document_id: string) -> bool {
	if app == nil || document_id == "" { return false }
	if index := editor_view_find(app.editor_views[:], document_id); index >= 0 {
		return app.editor_views[index].preedit_active && app.editor_views[index].preedit_recoverable
	}
	return false
}

// Puts text that an earlier edit could not take into the document again.
editor_held_text_apply :: proc(app: ^App, rt: ^alicorn.Runtime, view: ^Editor_View_State, document_id: string) -> bool {
	replacement := view.preedit_text
	resulting_caret := view.preedit_replace_start+u64(len(replacement))
	if !editor_apply_local_typing_replace(app, rt, view.preedit_replace_start, view.preedit_replace_end, replacement,
		resulting_caret, resulting_caret, recoverable_ime_commit=true) { return false }
	editor_preedit_clear(view)
	editor_resume_text_input_target(app, rt, document_id)
	sync_menu_states(app)
	sync_runtime_actions(app, rt)
	return true
}

// Call before writing a document to disk. Held text is on screen but not in the
// document, so saving without it would leave out what the reader can see.
editor_held_text_settle_before_save :: proc(app: ^App, rt: ^alicorn.Runtime, document_id: string) -> bool {
	if !editor_document_has_recoverable_preedit(app, document_id) { return true }
	view := &app.editor_views[editor_view_find(app.editor_views[:], document_id)]
	document, found := find_document(&app.backend.state, document_id)
	if found && rt != nil && !view.preedit_recovery_copy_only && !app.pinned.editing && app.backend.state.active == document_id &&
	   (view.preedit_document_instance_id == 0 || view.preedit_document_instance_id == document.instance_id) &&
	   editor_held_text_apply(app, rt, view, document_id) {
		return true
	}
	set_error(app, "Not saved: some typed text is not in the document yet. Save again, or use Edit > Copy or Discard Recovery first.")
	if rt != nil { alicorn.invalidate_root(rt, "Scratchpad stopped a save that would leave out held text") }
	return false
}

editor_register_text_input_target :: proc(ui: ^gui.UI, owner: alicorn.Node_ID, view: ^Editor_View_State) -> bool {
	if ui == nil || owner == 0 || editor_preedit_recovery_is_full(view) { return false }
	return alicorn.text_input_target(ui, owner)
}

editor_resume_text_input_target :: proc(app: ^App, rt: ^alicorn.Runtime, document_id: string) {
	if app == nil || rt == nil || !app.backend.started { return }
	if app.pinned.editing && document_id == app.pinned.edit_document_id && app.pinned.owner != 0 {
		_ = alicorn.text_input_target_set_suspended(rt, app.pinned.owner, false)
		return
	}
	if app.backend.state.active != document_id || app.editor_scroll_owner == 0 { return }
	_ = alicorn.text_input_target_set_suspended(rt, app.editor_scroll_owner, false)
}

editor_copy_recoverable_preedit :: proc(app: ^App, rt: ^alicorn.Runtime, document_id: string) -> bool {
	if app == nil || rt == nil { return false }
	index := editor_view_find(app.editor_views[:], document_id)
	if index < 0 { return false }
	view := &app.editor_views[index]
	if !view.preedit_active || !view.preedit_recoverable || len(view.preedit_text) == 0 { return false }
	if !editor_source_bytes_valid_utf8(view.preedit_text) {
		set_error(app, "The committed recovery text is not valid UTF-8; it was not copied or discarded.")
		alicorn.invalidate_root(rt, "Scratchpad refused invalid recovery text for the UTF-8 clipboard")
		return false
	}
	if !alicorn.ClipboardSetText(app.services.clipboard_text, string(view.preedit_text)) {
		set_error(app, "Could not copy the committed recovery text. It remains available in this document.")
		alicorn.invalidate_root(rt, "Scratchpad clipboard write failed during IME recovery")
		return false
	}
	editor_preedit_clear(view)
	editor_resume_text_input_target(app, rt, document_id)
	sync_menu_states(app)
	sync_runtime_actions(app, rt)
	set_error(app, "Committed composition copied to the clipboard; the document was left unchanged.")
	alicorn.invalidate_root(rt, "Scratchpad copied committed IME recovery text")
	return true
}

editor_discard_recoverable_preedit :: proc(app: ^App, rt: ^alicorn.Runtime, document_id: string) -> bool {
	if app == nil || rt == nil { return false }
	index := editor_view_find(app.editor_views[:], document_id)
	if index < 0 { return false }
	view := &app.editor_views[index]
	if !view.preedit_active || !view.preedit_recoverable { return false }
	editor_preedit_clear(view)
	editor_resume_text_input_target(app, rt, document_id)
	sync_menu_states(app)
	sync_runtime_actions(app, rt)
	set_error(app, "Committed composition recovery text was explicitly discarded; the document source was left unchanged.")
	alicorn.invalidate_root(rt, "Scratchpad explicitly discarded committed IME recovery text")
	return true
}
