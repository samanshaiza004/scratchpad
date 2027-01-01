package main

import "core:fmt"
import "core:os"
import "core:strings"
import alicorn "alicorn:runtime"
import "alikit:terminal_view"

// A place in a file that something on screen names, such as `src/main.go:12:5`
// in the output of a compiler. What a program prints is not trusted: it is only
// read when a person asks, it can only name a file inside the workspace, and all
// it can do is show that file. A name that leads nowhere says so.

FILE_REFERENCE_MAX_BYTES :: 1024

Reference_Problem :: enum { None, Not_A_Reference, Outside_Workspace, Missing, Ambiguous }

// file_reference_parse reads the reference around a byte of a line. Line and
// column are zero when the text gives none. The path is a slice of the line.
file_reference_parse :: proc(line: string, at: int) -> (location: File_Location, ok: bool) {
	if at < 0 || at > len(line) { return }
	edge :: proc(c: u8) -> bool {
		switch c { case 0..=' ', '"', '\'', '`', '<', '>', '|', '[', ']', '{', '}', '(', ')', ',', ';', 0x7f: return true }
		return false
	}
	first, last := at, at
	for first > 0 && !edge(line[first-1]) { first -= 1 }
	for last < len(line) && !edge(line[last]) { last += 1 }
	// `file.ts(12,5)`, pressed on the name or on the numbers.
	numbers_line, numbers_column: u64
	open := last
	if first > 0 && line[first-1] == ',' || first > 0 && line[first-1] == '(' {
		for open = first-1; open > 0 && line[open] != '('; open -= 1 { if line[open] != ',' && (line[open] < '0' || line[open] > '9') { break } }
	}
	if open < len(line) && line[open] == '(' && open > 0 && !edge(line[open-1]) {
		if l, c, end := reference_numbers(line, open+1, ','); l > 0 && end < len(line) && line[end] == ')' {
			numbers_line, numbers_column = l, c
			last = open
			first = open
			for first > 0 && !edge(line[first-1]) { first -= 1 }
		}
	}
	token := strings.trim_right(line[first:last], ".:")
	if numbers_line == 0 {
		// The first colon that a number follows ends the path.
		for index in 1..<len(token) {
			if token[index] != ':' || index+1 >= len(token) || token[index+1] < '0' || token[index+1] > '9' { continue }
			l, c, end := reference_numbers(token, index+1, ':')
			if l == 0 || (end < len(token) && token[end] != ':') { continue }
			numbers_line, numbers_column = l, c
			token = token[:index]
			break
		}
	}
	token = strings.trim_prefix(token, "./")
	if token == "" || len(token) > FILE_REFERENCE_MAX_BYTES || strings.contains(token, "://") { return }
	return File_Location{path=token, line=numbers_line, column=numbers_column}, true
}

@(private="file")
reference_numbers :: proc(text: string, start: int, separator: u8) -> (first, second: u64, end: int) {
	number :: proc(text: string, start: int) -> (value: u64, end: int) {
		end = start
		for end < len(text) && text[end] >= '0' && text[end] <= '9' {
			if end-start >= 9 { return 0, end } // no file has so many lines
			value = value*10 + u64(text[end]-'0')
			end += 1
		}
		return
	}
	first, end = number(text, start)
	if first > 0 && end+1 < len(text) && text[end] == separator && text[end+1] >= '0' && text[end+1] <= '9' {
		second, end = number(text, end+1)
	}
	return
}

// file_reference_locate finds the one file in the workspace a reference means. A
// shell may have moved to another directory, so a name that is not there is also
// looked for among the open files. result is in the temporary allocator.
file_reference_locate :: proc(app: ^App, location: File_Location) -> (result: string, problem: Reference_Problem) {
	root := app.backend.state.workspace_root
	path := location.path
	if root == "" { return "", .Outside_Workspace }
	if strings.has_prefix(path, root) && len(path) > len(root) && (path[len(root)] == '/' || path[len(root)] == '\\') { path = path[len(root)+1:] }
	if !source_reference_path_valid(path) { return "", .Outside_Workspace }
	if full, joined := quick_open_workspace_path(root, path); joined && os.is_file(full) {
		// A link must not lead out of the workspace either.
		real, err := os.get_absolute_path(full, context.temp_allocator)
		real_root, root_err := os.get_absolute_path(root, context.temp_allocator)
		if err == nil && root_err == nil && strings.has_prefix(real, real_root) && len(real) > len(real_root) && os.is_path_separator(real[len(real_root)]) { return full, .None }
		return "", .Outside_Workspace
	}
	for document in app.backend.state.documents {
		if !strings.has_suffix(document.path, path) || len(document.path) <= len(path) { continue }
		before := document.path[len(document.path)-len(path)-1]
		if (before != '/' && before != '\\') || !strings.has_prefix(document.path, root) { continue }
		if result != "" { return "", .Ambiguous }
		result = document.path
	}
	return result, .None if result != "" else .Missing
}

File_Reference_Reveal :: struct {
	path: string, // owned; the file whose place is still to be shown
	line, column: u64,
}

file_reference_reveal_clear :: proc(app: ^App) {
	delete(app.reference_reveal.path, context.allocator)
	app.reference_reveal = {}
}

// file_reference_open shows the place a reference names. The file opens where
// files open, whichever pane asked, so a locked pane is left alone.
file_reference_open :: proc(app: ^App, rt: ^alicorn.Runtime, location: File_Location) -> Reference_Problem {
	path, problem := file_reference_locate(app, location)
	switch problem {
	case .None:
	case .Not_A_Reference: set_error(app, "That is not the name of a file."); return problem
	case .Outside_Workspace: set_error(app, fmt.tprintf("%s is not in this workspace.", location.path)); return problem
	case .Missing: set_error(app, fmt.tprintf("There is no %s in this workspace.", location.path)); return problem
	case .Ambiguous: set_error(app, fmt.tprintf("More than one open file is called %s.", location.path)); return problem
	}
	file_reference_reveal_clear(app)
	if location.line > 0 {
		app.reference_reveal = {path=strings.clone(path, context.allocator), line=location.line, column=max(location.column, 1)}
	}
	quick_open_open_path(app, rt, path)
	return .None
}

// file_reference_after_frame goes to the line once the file is the current one.
// Opening may have waited behind edits.
file_reference_after_frame :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app.reference_reveal.path == "" { return }
	document, found := find_document(&app.backend.state, app.backend.state.active)
	if !found || document.path != app.reference_reveal.path {
		if len(app.deferred_actions) == 0 && len(app.editor_edits) == 0 { file_reference_reveal_clear(app) }
		return
	}
	view, current := app_workbench_current_editor(app)
	if !current || view.resource.id != document.id || app.editor_current_view_id != view.id { return } // its view is made in the next description
	line, column := app.reference_reveal.line, app.reference_reveal.column
	if line > document.line_count {
		set_error(app, fmt.tprintf("%s has %d lines now, so line %d is not there.", document_title(document.path), document.line_count, line))
	}
	go_to_line_reveal(app, document, min(line, max(document.line_count, 1))-1, column)
	file_reference_reveal_clear(app)
	alicorn.invalidate_root(rt, "Scratchpad went to a file reference")
}

// terminal_reference_take answers a press with the primary modifier held.
terminal_reference_take :: proc(app: ^App, state: ^Scratchpad_Terminal, snapshot: terminal_view.Snapshot) {
	if !state.viewer.activation_pending { return }
	state.viewer.activation_pending = false
	line, ok := terminal_view.row_text(snapshot, state.viewer.activation.row)
	if !ok { return }
	location, named := file_reference_parse(line, state.viewer.activation.byte)
	if !named { return }
	_ = frame_deferred_action_schedule(app, .Open_File_Reference, location.path, source_line=location.line, source_start=location.column)
}

// terminal_reference_open_selected is the same from the keyboard: it opens what
// the selection in the focused terminal starts with.
terminal_reference_open_selected :: proc(app: ^App, rt: ^alicorn.Runtime) {
	view, found := app_workbench_active_view(app)
	if !found || view.kind != .Terminal { return }
	state := scratchpad_terminal_find(app, view.resource.instance_id)
	if state == nil || !state.viewer.selection_valid { return }
	snapshot, decode_error := terminal_snapshot_current(state)
	if decode_error != .None { return }
	from := state.viewer.selection.anchor
	if focus := state.viewer.selection.focus; focus.row < from.row || (focus.row == from.row && focus.byte < from.byte) { from = focus }
	line, ok := terminal_view.row_text(snapshot, from.row)
	location, named := file_reference_parse(line, from.byte)
	if !ok || !named { set_error(app, "The selection does not start with the name of a file."); return }
	_ = file_reference_open(app, rt, location)
}
