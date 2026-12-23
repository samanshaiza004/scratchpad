package main

import "core:strings"
import alicorn "alicorn:runtime"
import bridge "./bridge"

// Cut, copy and paste.

editor_clipboard_command :: proc(app: ^App, rt: ^alicorn.Runtime, action_id: string) {
	if app == nil || rt == nil || !app.backend.started { return }
	pinned_owner := app.pinned.editing && app.pinned.owner != 0 && alicorn.focused_node(rt) == app.pinned.owner
	selection_document_id := app.backend.state.active
	if pinned_owner { selection_document_id = app.pinned.edit_document_id }
	if action_id==ACTION_EDIT_CUT && app.pinned.editing && pinned_edit_has_pending_paste(app) {
		set_error(app,"Wait for the current pinned paste to finish before using Cut.")
		alicorn.invalidate_root(rt,"Scratchpad refused Cut while a pinned paste is pending")
		return
	}
	if index := editor_view_find(app.editor_views[:], selection_document_id); index >= 0 {
		view := &app.editor_views[index]
		if action_id != ACTION_EDIT_COPY && !pinned_owner { semantic_zoom_reveal_input(app, rt, view) }
		if view.preedit_active {
			switch action_id {
			case ACTION_EDIT_COPY:
				if view.preedit_recoverable {
					_ = editor_copy_recoverable_preedit(app, rt, selection_document_id)
					return
				}
				if len(view.preedit_text) == 0 { return }
				if !editor_source_bytes_valid_utf8(view.preedit_text) {
					set_error(app, "The active text composition is not valid UTF-8; it was not copied.")
					alicorn.invalidate_root(rt, "Scratchpad refused invalid IME text for the UTF-8 clipboard")
					return
				}
				if !alicorn.ClipboardSetText(app.services.clipboard_text, string(view.preedit_text)) {
					set_error(app, "Could not copy the active text composition to the system clipboard.")
					alicorn.invalidate_root(rt, "Scratchpad clipboard write failed during IME composition")
					return
				}
				return
			case ACTION_EDIT_CUT, ACTION_EDIT_PASTE, ACTION_EDIT_SELECT_ALL:
				set_error(app, "Finish or cancel the active text composition before using Cut, Paste, or Select All.")
				alicorn.invalidate_root(rt, "Scratchpad clipboard command refused during IME composition")
				return
			}
		}
	}
	if action_id == ACTION_EDIT_PASTE && len(app.editor_edits) > 0 && !pinned_owner {
		if !deferred_action_enqueue(app, .Action, value=action_id) {
			set_error(app, "Could not queue Paste behind pending editor edits.")
		}
		alicorn.invalidate_root(rt, "Scratchpad queued Paste behind pending editor edits")
		return
	}
	document, view, window, ready := active_editor_context(app)
	if pinned_owner {
		document, ready = find_document(&app.backend.state, app.pinned.edit_document_id)
		if ready {
			if view_index := editor_view_find(app.editor_views[:], document.id); view_index >= 0 {
				view = &app.editor_views[view_index]
				window, ready = editor_view_window(view, &app.editor_window, app.editor_window_ready, document.id, document.editor_revision)
			} else { ready = false }
		}
	}
	semantic_copy := !pinned_owner && action_id == ACTION_EDIT_COPY && semantic_zoom_active(view)
	if view == nil || (!ready && !semantic_copy) || (ready && window == nil) {
		set_error(app, "The active document's bounded source window is not ready for this Edit command.")
		alicorn.invalidate_root(rt, "Scratchpad Edit command needs a bounded source window")
		return
	}
	switch action_id {
	case ACTION_EDIT_SELECT_ALL:
		if pinned_owner {
			view.selection_anchor = app.pinned.edit_start_byte
			view.caret_byte = app.pinned.edit_end_byte
			view.anchor_affinity = .Leading
			view.caret_affinity = .Trailing
			view.preferred_x_set = false
			pinned_edit_selection_sync(app)
		} else {
			editor_select_all(view, editor_current_byte_length(app, document))
		}
		alicorn.invalidate_root(rt, "Scratchpad Select All updated the local editor selection")
	case ACTION_EDIT_COPY, ACTION_EDIT_CUT:
		start_byte := min(view.selection_anchor, view.caret_byte)
		end_byte := max(view.selection_anchor, view.caret_byte)
		if start_byte == end_byte { return }
		bytes, available := editor_selected_source_bytes(window, view.selection_anchor, view.caret_byte)
		if action_id == ACTION_EDIT_COPY && semantic_zoom_active(view) {
			crosses_hidden: bool
			bytes, available, crosses_hidden = semantic_zoom_selection_source_bytes(
				app, document, view, view.selection_anchor, view.caret_byte,
			)
			if crosses_hidden {
				set_error(app, "Expand collapsed content before copying across it; Copy was not performed.")
				alicorn.invalidate_root(rt, "Scratchpad refused Copy across hidden semantic source")
				return
			}
		}
		if !available {
			if action_id == ACTION_EDIT_COPY && semantic_zoom_active(view) {
				set_error(app, "The full selection is outside a current semantic source window; Copy was not performed.")
			} else {
				set_error(app, "The full selection is outside the loaded source window; copy and cut were not performed.")
			}
			alicorn.invalidate_root(rt, "Scratchpad refused a partial bounded-window clipboard operation")
			return
		}
		if !editor_source_bytes_valid_utf8(bytes) {
			set_error(app, "The selected source contains invalid UTF-8 bytes; copy and cut were not performed.")
			alicorn.invalidate_root(rt, "Scratchpad refused to send invalid source bytes to the UTF-8 clipboard")
			return
		}
		if action_id == ACTION_EDIT_CUT && editor_pending_replacement_bytes(app) > int(bridge.MAX_EDIT_BYTES) {
			set_error(app, "Pending local edits reached the bounded 128 KiB queue limit; Cut was not performed.")
			alicorn.invalidate_root(rt, "Scratchpad refused Cut before clipboard write because the edit queue is full")
			return
		}
		if action_id==ACTION_EDIT_CUT && app.pinned.editing {
			if valid,_:=pinned_edit_validate_replacement(app,document.id,start_byte,end_byte,0,
				view.selection_anchor,view.caret_byte,start_byte,start_byte);!valid {
				set_error(app,"Cut would cross the selected pinned passage boundary; the clipboard and source were left unchanged.")
				alicorn.invalidate_root(rt,"Scratchpad refused a pinned cut outside its source segment")
				return
			}
		}
		if !alicorn.ClipboardSetText(app.services.clipboard_text, string(bytes)) {
			set_error(app, "Could not copy text to the system clipboard.")
			alicorn.invalidate_root(rt, "Scratchpad clipboard write failed")
			return
		}
		if action_id == ACTION_EDIT_CUT && !editor_apply_local_replace(app, rt, start_byte, end_byte, {}, start_byte, start_byte) {
			set_error(app, "The selected text was copied, but Cut could not queue the document edit. The document was not changed.")
			alicorn.invalidate_root(rt, "Scratchpad document Cut failed after clipboard copy")
		}
	case ACTION_EDIT_PASTE:
		text, clipboard_ok := alicorn.ClipboardGetText(app.services.clipboard_text, allocator=context.allocator)
		if !clipboard_ok {
			set_error(app, "Could not read text from the system clipboard.")
			alicorn.invalidate_root(rt, "Scratchpad clipboard read failed")
			return
		}
		defer delete(text, context.allocator)
		if len(text) == 0 { return }
		if len(text) > int(bridge.MAX_EDIT_BYTES) {
			set_error(app, "Clipboard text exceeds the 128 KiB per-edit limit.")
			alicorn.invalidate_root(rt, "Scratchpad rejected oversized clipboard text")
			return
		}
		start_byte := min(view.selection_anchor, view.caret_byte)
		end_byte := max(view.selection_anchor, view.caret_byte)
		window_end := window.start_byte+u64(len(window.source))
		if start_byte < window.start_byte || end_byte > window_end {
			set_error(app, "The replacement range is outside the loaded source window; paste was not performed.")
			alicorn.invalidate_root(rt, "Scratchpad refused a paste across the bounded source-window edge")
			return
		}
		if app.pinned.editing {
			if !editor_apply_local_replace_with_wire(app,rt,start_byte,end_byte,transmute([]u8)text,{},start_byte+u64(len(text)),start_byte+u64(len(text)),
				action_id=PINNED_PASTE_ACTION_ID) {
				set_error(app,"Paste was not applied inside the selected pinned passage.")
			}
			return
		}
		wire_replacement, conversion_ok := string_bytes_to_wire(text)
		if !conversion_ok {
			set_error(app, "Could not prepare clipboard text for Scratchpad.")
			alicorn.invalidate_root(rt, "Scratchpad could not encode clipboard bytes")
			return
		}
		document_id, id_error := strings.clone(document.id, context.temp_allocator)
		if id_error != nil {
			set_error(app, "Could not retain the active document identity for Paste.")
			return
		}
		document_revision := document.editor_revision
		before_anchor, before_cursor := view.selection_anchor, view.caret_byte
		response := bridge.backend_command(
			&app.backend,
			"paste_document",
			document_id=document_id,
			source_instance=document.instance_id,
			editor_revision=document_revision,
			start_byte=start_byte,
			end_byte=end_byte,
			replacement=wire_replacement,
			has_selection_state=true,
			before_anchor_byte=before_anchor,
			before_cursor_byte=before_cursor,
		)
		if response.ok && response.command_outcome != "no_op" &&
		   response.edit.document_id == document_id && response.edit.editor_revision > document_revision &&
		   response.edit.start_byte == start_byte && response.edit.old_end_byte == end_byte {
			applied := transmute([]u8)text
			if len(response.edit.applied_replacement) > 0 {
				applied = response.edit.applied_replacement
			}
			if response.edit.new_end_byte == start_byte+u64(len(applied)) {
				next_window, projected, _ := editor_window_replace_bytes(window, start_byte, end_byte, applied)
				view_index := editor_view_find(app.editor_views[:], document_id)
				if projected && view_index >= 0 {
					view = &app.editor_views[view_index]
					removed := window.source[int(start_byte-window.start_byte):int(end_byte-window.start_byte)]
					// Capture the old geometry before invalidating the edited line's
					// height. The viewport may start deep inside that wrapped line.
					scroll := alicorn.scroll_region_state(rt, app.editor_scroll_owner)
					if scroll.id != 0 && view.wrap_height_index_ready {
						metrics := alicorn.virtual_list_variable_metrics(&view.wrap_height_index, scroll.offset_y, scroll.viewport_height)
						if anchor, found := editor_window_line(window, u64(metrics.first)); found {
							mapped_byte := editor_rebase_replacement_position(anchor.source_start, start_byte, removed, applied)
							if mapped, mapped_found := editor_line_for_source(&next_window, mapped_byte); mapped_found {
								view.viewport_anchor_byte = mapped.source_start
								view.viewport_anchor_line = mapped.logical_line
								view.viewport_anchor_revision = response.edit.editor_revision
								view.viewport_anchor_offset = scroll.offset_y-alicorn.virtual_list_height_index_item_top(&view.wrap_height_index, metrics.first)
								view.viewport_anchor_pending = true
								view.viewport_anchor_resolved = true
							}
						}
					}
					editor_wrap_heights_apply_edit(
						view, window, start_byte, end_byte, applied,
						editor_count_line_breaks(removed), editor_text_scale_effective(app),
					)
					if view.optimistic_window_ready {
						editor_window_destroy(&view.optimistic_window)
					}
					next_window.editor_revision = response.edit.editor_revision
					next_window.application_rev = app.backend.state.application_rev
					view.optimistic_window = next_window
					view.optimistic_window_ready = true
					view.optimistic_pending_edits = 0
					view.optimistic_line_delta = 0
					view.authoritative_revision = response.edit.editor_revision
				} else if projected {
					editor_window_destroy(&next_window)
				}
			}
		}
		handle_command_result(app, rt, &response)
		if response.ok && response.source_refresh_needed && response.editor_selection.document_id == document_id {
			if view_index := editor_view_find(app.editor_views[:], document_id); view_index >= 0 {
				app.editor_views[view_index].authoritative_revision = response.editor_selection.editor_revision
			}
			editor_apply_backend_selection(app, rt, response.editor_selection)
			app.find_presentation.editor_revision = 0
		}
		bridge.backend_command_result_destroy(&response, context.allocator)
		delete(document_id, context.temp_allocator)
	}
}

editor_current_byte_length :: proc(app: ^App, document: bridge.State_Document) -> u64 {
	length := document.byte_length
	if app == nil { return length }
	for edit in app.editor_edits {
		if edit.document_id != document.id || edit.end_byte < edit.start_byte { continue }
		removed := edit.end_byte-edit.start_byte
		inserted := u64(len(edit.replacement))
		if inserted >= removed {
			delta := inserted-removed
			if length > u64(0xFFFF_FFFF_FFFF_FFFF)-delta { length = u64(0xFFFF_FFFF_FFFF_FFFF) } else { length += delta }
		} else {
			delta := removed-inserted
			length = length-delta if length >= delta else 0
		}
	}
	return length
}
