package main

import alicorn "alicorn:runtime"
import bridge "./bridge"

// Adopting a selection the backend asks for.

editor_apply_backend_selection :: proc(
	app: ^App,
	rt: ^alicorn.Runtime,
	selection: bridge.Editor_Selection,
	selection_only := false,
) {
	if app == nil || selection.document_id == "" { return }
	document, found := find_document(&app.backend.state, selection.document_id)
	if !found || selection.anchor_byte > document.byte_length || selection.cursor_byte > document.byte_length { return }
	if app.pinned.editing && selection.document_id == app.pinned.edit_document_id &&
	   (selection.anchor_byte < app.pinned.edit_start_byte ||
	    selection.anchor_byte > app.pinned.edit_end_byte ||
	    selection.cursor_byte < app.pinned.edit_start_byte ||
	    selection.cursor_byte > app.pinned.edit_end_byte) {
		// Navigation results from workspace search or other source commands may
		// target the same document but a different range. Leave the scoped edit
		// mode before applying such a selection.
		pinned_edit_finish(app, rt, false)
	}
	view_index, view_ok := app_editor_view_ensure(app, selection.document_id)
	if !view_ok { set_error(app, "Could not restore the document selection after a command."); return }
	view := &app.editor_views[view_index]
	editor_undo_group_break(view)
	if view.workspace_search_match_active && selection.editor_revision != view.workspace_search_match_revision {
		workspace_search_match_clear(view)
	}
	if !selection_only {
		editor_preedit_clear(view)
		// Paste already rebases the measured line identities with its accepted
		// source edit. Keep those heights when restoring that same selection;
		// undo/redo and other unprojected revisions still need a fresh index.
		source, source_matches := editor_view_window(view, &app.editor_window,
			app.editor_window_ready, selection.document_id, selection.editor_revision)
		if view.authoritative_revision != selection.editor_revision || !source_matches ||
		   source.editor_revision != selection.editor_revision {
			editor_wrap_heights_reset(view, int(document.line_count), editor_text_scale_effective(app))
		}
		view.authoritative_revision = selection.editor_revision
	}
	selection_changed := view.selection_anchor != selection.anchor_byte || view.caret_byte != selection.cursor_byte ||
		view.anchor_affinity != .Leading || view.caret_affinity != .Trailing
	selection_scope: alicorn.Application_Mutation_Scope
	if selection_changed {
		when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED {
			selection_scope = alicorn.application_mutation_begin(
				rt, "active editor selection", .Description, app.selection_diagnostic_revision,
				"backend command selection result",
			)
		}
	}
	view.selection_anchor = selection.anchor_byte
	view.caret_byte = selection.cursor_byte
	view.anchor_affinity = .Leading
	view.caret_affinity = .Trailing
	if selection_changed {
		when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED {
			application_selection_diagnostic_revision_advance(app)
		}
	}
	view.preferred_x_set = false
	view.pending_document_edge = .None
	view.pending_document_edge_shift = false
	line_needs_reveal := !selection_only || !editor_line_fully_visible(
		rt, app.editor_scroll_owner, app.editor_row_targets[:], selection.cursor_line,
	)
	if line_needs_reveal {
		_ = editor_reveal_request_set(
			&app.editor_views[view_index],
			selection.document_id,
			selection.editor_revision,
			selection.cursor_byte,
			selection.cursor_byte,
			selection.cursor_line,
			.Nearest,
		)
	} else if selection_only {
		editor_reveal_request_clear(&app.editor_views[view_index].reveal_request)
	}
	reason := "Scratchpad restored selection after Undo/Redo" if !selection_only else "Scratchpad applied selection-only command result"
	alicorn.invalidate_root(rt, reason)
	if selection_changed {
		when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED {
			alicorn.application_mutation_end(rt, &selection_scope, app.selection_diagnostic_revision)
		}
	}
}

editor_line_fully_visible :: proc(
	rt: ^alicorn.Runtime,
	owner: alicorn.Node_ID,
	rows: []Editor_Row_Target,
	logical_line: u64,
) -> bool {
	if rt == nil || owner == 0 { return false }
	viewport, viewport_found := alicorn.node_info(rt, owner)
	if !viewport_found || viewport.scroll_viewport_height <= 0 { return false }
	top := viewport.bounds.y
	bottom := top+viewport.scroll_viewport_height
	for target in rows {
		if target.logical_line != logical_line { continue }
		row, row_found := alicorn.node_info(rt, target.node)
		if row_found && row.bounds.h > 0 && row.bounds.y >= top && row.bounds.y+row.bounds.h <= bottom {
			return true
		}
	}
	return false
}
