package main

import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

// The Go to Line surface.

go_to_line_open_surface :: proc(app: ^App) {
	if app == nil || !app.backend.started { return }
	if _, found := find_document(&app.backend.state, app.backend.state.active); !found { return }
	app.go_to_line_open = true
	app.go_to_line_query_node = 0
	app.go_to_line_focus_pending = true
	gui.text_buffer_destroy(&app.go_to_line_query)
	find_set_message(&app.go_to_line_error, "")
	app.find_focus_pending = false
	app.editor_focus_pending = false
}

go_to_line_close :: proc(app: ^App, restore_editor: bool) {
	if app == nil { return }
	app.go_to_line_open = false
	app.go_to_line_focus_pending = false
	app.go_to_line_query_node = 0
	find_set_message(&app.go_to_line_error, "")
	if restore_editor { app.editor_focus_pending = true }
}

go_to_line_parse_decimal :: proc(text: string) -> (value: u64, ok: bool) {
	if len(text) == 0 { return 0, false }
	for character in text {
		if character < '0' || character > '9' { return 0, false }
		digit := u64(character-'0')
		if value > (0xFFFF_FFFF_FFFF_FFFF-digit)/10 { return 0, false }
		value = value*10+digit
	}
	return value, true
}

go_to_line_parse :: proc(query: string, line_count: u64) -> (line, column: u64, ok: bool) {
	start, end := 0, len(query)
	for start < end && (query[start] == ' ' || query[start] == '\t') { start += 1 }
	for end > start && (query[end-1] == ' ' || query[end-1] == '\t') { end -= 1 }
	if start == end || line_count == 0 { return 0, 0, false }
	colon := -1
	for index in start..<end {
		if query[index] == ':' {
			if colon >= 0 { return 0, 0, false }
			colon = index
		}
	}
	line_end := end if colon < 0 else colon
	parsed_line, line_ok := go_to_line_parse_decimal(query[start:line_end])
	if !line_ok || parsed_line == 0 { return 0, 0, false }
	column = 1
	if colon >= 0 {
		column, ok = go_to_line_parse_decimal(query[colon+1:end])
		if !ok || column == 0 { return 0, 0, false }
	}
	line = min(parsed_line, line_count)-1
	return line, column, true
}

go_to_line_submit :: proc(app: ^App) -> bool {
	if app == nil || !app.backend.started { return true }
	document, found := find_document(&app.backend.state, app.backend.state.active)
	if !found { app.go_to_line_error = "No active document."; return true }
	line_count := document.line_count
	if view_index := editor_view_find(app.editor_views[:], document.id); view_index >= 0 {
		view := &app.editor_views[view_index]
		if view.optimistic_pending_edits > 0 {
			if view.optimistic_line_delta < 0 {
				removed := u64(-view.optimistic_line_delta)
				line_count = line_count-removed if removed < line_count else 1
			} else { line_count += u64(view.optimistic_line_delta) }
		}
	}
	target_line, column, parsed := go_to_line_parse(app.go_to_line_query.text, line_count)
	if !parsed {
		find_set_message(&app.go_to_line_error, "Enter a line number or line:column (both start at 1).")
		return true
	}
	if !go_to_line_reveal(app, document, target_line, column, line_count) { app.go_to_line_error = "Could not retain the active document view."; return true }
	app.go_to_line_open = false
	app.go_to_line_query_node = 0
	app.go_to_line_focus_pending = false
	return true
}

// go_to_line_reveal puts the caret of the current editor at a zero-based line
// and a one-based column, and gives the editor the keys.
go_to_line_reveal :: proc(app: ^App, document: bridge.State_Document, target_line, column: u64, lines: u64 = 0) -> bool {
	line_count := lines if lines > 0 else document.line_count
	view_index, view_ok := app_editor_view_ensure(app, document.id)
	if !view_ok { return false }
	view := &app.editor_views[view_index]
	view.pending_goto_line = true
	view.pending_goto_target_line = target_line
	view.pending_goto_column = column
	view.preferred_x_set = false
	view.viewport_anchor_pending = false
	view.viewport_anchor_resolved = false
	if window, exact := editor_view_window(view, &app.editor_window, app.editor_window_ready, document.id, document.editor_revision); exact {
		if editor_view_resolve_goto_line(view, window, line_count) { view.pending_goto_target_line = target_line }
	}
	app.editor_focus_pending = true
	return true
}
