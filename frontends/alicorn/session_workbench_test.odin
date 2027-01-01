package main

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "bridge"

@(private="file")
session_open :: proc(t: ^testing.T, h: ^App_Harness, files: []string) -> bool {
	lines := strings.builder_make(context.temp_allocator)
	for index in 0..<200 { fmt.sbprintf(&lines, "line %d\n", index) }
	contents := make([dynamic]App_Harness_File, context.temp_allocator)
	for name in files { append(&contents, App_Harness_File{name, strings.to_string(lines)}) }
	if !app_harness_open(h, t, contents[:]) { return false }
	for name in files {
		if !app_harness_open_file(h, name) || !floating_window_pin_preview(h.app, h.ui.runtime, h.app.backend.state.active) { return false }
	}
	return app_harness_settle(h, "open")
}

// session_reload hands the application the panes as the next start would.
@(private="file")
session_reload :: proc(t: ^testing.T, h: ^App_Harness, panes: bridge.Session_Workbench) -> bool {
	encoded, encode_error := json.marshal(panes, allocator=context.temp_allocator)
	if !testing.expect(t, encode_error == nil, "the layout is written") { return false }
	state := &h.app.backend.state
	bridge.session_workbench_destroy(&state.session_workbench, context.allocator)
	if !testing.expect(t, json.unmarshal(encoded, &state.session_workbench, allocator=context.allocator) == nil, "and read back") { return false }
	h.app.workbench_session_restored = false
	return app_harness_describe(h) && app_harness_settle(h, "restored")
}

@(test)
test_panes_come_back_after_a_restart :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !session_open(t, &h, {"a.txt", "b.txt"}) { return }
	app, rt := h.app, h.ui.runtime
	b := strings.clone(app.backend.state.active, context.temp_allocator)
	testing.expect(t, app.workbench_session_restored, "a first start has nothing to wait for")

	// b | b, with a place of its own in each, over an ended shell.
	_ = app_workbench_split(app, rt, .Right)
	_ = app_harness_describe(&h) && app_harness_settle(&h, "split")
	for &view in app.editor_views {
		if view.document_id != b { continue }
		place := u64(7) if view.focused else u64(21)
		view.caret_byte, view.selection_anchor = place, place
		if !view.focused { view.scroll_y = 440 }
	}
	shell := scratchpad_terminal_create(app, start=false)
	shell.number = 3
	_ = terminal_session_show(app, rt, shell, app_workbench_window(app).focused_group_id, Pane_Direction.Down, 0.7)
	window := app_workbench_window(app)
	editor_group := workbench_group_neighbor(window, window.focused_group_id, .Up)
	window.focused_group_id = editor_group
	saved := session_workbench_capture(app, context.temp_allocator)
	testing.expectf(t, len(saved.panes) == 5 && saved.panes[0].split == "row" && saved.panes[2].split == "column", "saved %v", saved.panes)

	// The next start has one pane with a tab for each document.
	_ = app_workbench_view_remove(app, scratchpad_terminal_view(app, shell.session_id))
	scratchpad_terminals_destroy(app)
	app_workbench_arrange(app, rt, .Code, fresh=true)
	_ = app_harness_describe(&h) && app_harness_settle(&h, "one pane")
	testing.expect(t, len(app_workbench_window(app).groups) == 1, "one pane to start with")
	if !session_reload(t, &h, saved) { return }

	window = app_workbench_window(app)
	// A build without the terminal leaves its pane out.
	panes := 3 if SCRATCHPAD_TERMINAL_ENABLED else 2
	testing.expectf(t, workbench_state_valid(window) && len(window.groups) == panes, "%d panes are back, not %d", len(window.groups), panes)
	testing.expect(t, app_workbench_document_view_count(app, b) == 2, "with both views of the file")
	current, _ := app_workbench_current_editor(app)
	for &view in app.editor_views {
		if view.document_id != b { continue }
		if view.view_id == u64(current.id) { testing.expectf(t, view.caret_byte == 7, "the focused view's caret is at %d", view.caret_byte) }
		else { testing.expectf(t, view.caret_byte == 21 && view.scroll_y == 440, "the other view is at %d, %v", view.caret_byte, view.scroll_y) }
	}
	if SCRATCHPAD_TERMINAL_ENABLED && testing.expect(t, len(app.terminals) == 1, "the terminal is back") {
		testing.expect(t, app.terminals[0].number == 3 && !app.terminals[0].started && !app.terminals[0].start_requested && !app.terminals[0].hidden, "and no shell was started for it")
	}
	testing.expect(t, len(app.backend.state.documents) == 2 && app.error_message == "", "nothing else changed")
	app_harness_expect_idle(&h, "restored panes at rest")
}

@(test)
test_a_saved_layout_that_no_longer_fits_leaves_usable_panes :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !session_open(t, &h, {"a.txt"}) { return }
	id := strings.clone(h.app.backend.state.active, context.temp_allocator)
	editor := bridge.Session_Pane{views={{kind="editor", document=id, cursor=999_999}}}
	gone := bridge.Session_Pane{views={{kind="editor", document="/gone.txt"}}, focused=true}
	split := bridge.Session_Pane{split="row", position=0.5}
	Case :: struct { name: string, version: int, panes: []bridge.Session_Pane }
	for test in ([]Case{
		{"a missing file in the focused pane", 1, {split, editor, gone}},
		{"nothing but missing files", 1, {split, gone, gone}},
		{"a split without a second side", 1, {split, editor}},
		{"more panes than splits", 1, {editor, editor}},
		{"no panes", 1, {}},
		{"a layout from a newer version", 2, {split, editor, editor}},
	}) {
		if !session_reload(t, &h, {version=test.version, arrangement="nonsense", panes=test.panes}) { return }
		window := app_workbench_window(h.app)
		view, found := app_workbench_current_editor(h.app)
		testing.expectf(t, workbench_state_valid(window) && len(window.groups) == 1 && found && view.resource.id == id, "%s: %d panes", test.name, len(window.groups))
		index := editor_view_find_by_id(h.app.editor_views[:], u64(view.id))
		testing.expectf(t, index >= 0 && h.app.editor_views[index].caret_byte <= h.app.backend.state.documents[0].byte_length, "%s: the caret is in the file", test.name)
	}
}
