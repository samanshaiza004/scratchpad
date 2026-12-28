package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"

// What a person keeps after Save As: one tab, the caret, the keyboard focus, and
// the history. The file on disk is covered by unsaved_document_test.odin.

@(private="file")
save_as_press :: proc(h: ^App_Harness, path: string) -> bool {
	if !app_harness_expect_ok(h, "press Save As", testui.press_key(&h.ui, .S, primary=true, shift=true)) { return false }
	return app_harness_expect_ok(h, "choose a file", testui.accept_dialog(&h.ui, path)) && app_harness_settle(h, "Save As")
}

@(private="file")
save_as_click_editor :: proc(h: ^App_Harness) -> bool {
	editor, found := alicorn.node_info(h.ui.runtime, h.app.editor_scroll_owner)
	if !testing.expect(h.t, found, "the editor should be on screen") { return false }
	return app_harness_expect_ok(h, "click the editor", testui.click_at(&h.ui, editor.bounds.x+editor.bounds.w/2, editor.bounds.y+10))
}

@(private="file")
save_as_type :: proc(h: ^App_Harness, text: string) -> bool {
	return app_harness_expect_ok(h, "type", testui.type_text(&h.ui, text)) && app_harness_settle(h, "typing")
}

@(private="file")
save_as_saved :: proc(h: ^App_Harness, path, expected: string, loc := #caller_location) {
	if !app_harness_expect_ok(h, "save", testui.press_key(&h.ui, .S, primary=true)) || !app_harness_settle(h, "save") { return }
	save_as_file(h, path, expected, loc)
}

@(private="file")
save_as_file :: proc(h: ^App_Harness, path, expected: string, loc := #caller_location) {
	written, read_error := os.read_entire_file(path, context.temp_allocator)
	testing.expectf(h.t, read_error == nil && string(written) == expected, "%s should hold %q, not %q", path, expected, string(written), loc=loc)
}

// The documents of the tab bar, in order.
@(private="file")
save_as_tabs :: proc(h: ^App_Harness) -> []string {
	names := make([dynamic]string, context.temp_allocator)
	for window in h.app.workbench_model.windows {
		for view in window.views {
			if view.kind != .Editor { continue }
			document, found := find_document(&h.app.backend.state, view.resource.id)
			append(&names, document_title(document.path) if found else "missing")
		}
	}
	return names[:]
}

@(private="file")
save_as_expect_tabs :: proc(h: ^App_Harness, expected: []string, loc := #caller_location) {
	actual := save_as_tabs(h)
	same := len(actual) == len(expected)
	if same { for name, index in expected { if actual[index] != name { same = false } } }
	testing.expectf(h.t, same, "the tabs should be %v, not %v", expected, actual, loc=loc)
}

@(test)
test_save_as_keeps_the_tab_the_focus_and_the_history :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"plan.txt", "one"}, {"notes.txt", "other"}, {"taken.txt", "old"}}) { return }
	if !app_harness_open_file(&h, "plan.txt") || !app_harness_open_file(&h, "notes.txt") || !app_harness_open_file(&h, "plan.txt") { return }
	original := fmt.tprintf("%s/plan.txt", h.workspace)
	final := fmt.tprintf("%s/final.txt", h.workspace)
	taken := fmt.tprintf("%s/taken.txt", h.workspace)
	save_as_expect_tabs(&h, {"plan.txt", "notes.txt"})
	if !save_as_click_editor(&h) || !save_as_type(&h, " two") { return }
	view_id := h.app.editor_views[editor_view_find(h.app.editor_views[:], h.app.backend.state.active)].view_id

	// Typing goes on where it stopped, with no click in between.
	if !save_as_press(&h, final) || !save_as_type(&h, " three") { return }
	save_as_expect_tabs(&h, {"final.txt", "notes.txt"})
	view := editor_view_find(h.app.editor_views[:], h.app.backend.state.active)
	testing.expect(t, view >= 0 && h.app.editor_views[view].view_id == view_id, "the document should keep its view")
	save_as_saved(&h, final, "one two three")
	save_as_file(&h, original, "one")

	// The history reaches back past the Save As, and forward again.
	for _ in 0..<2 {
		if !app_harness_expect_ok(&h, "undo", testui.press_key(&h.ui, .Z, primary=true)) || !app_harness_settle(&h, "undo") { return }
	}
	save_as_saved(&h, final, "one")
	for _ in 0..<2 {
		if !app_harness_expect_ok(&h, "redo", testui.press_key(&h.ui, .Z, primary=true, shift=true)) || !app_harness_settle(&h, "redo") { return }
	}
	save_as_saved(&h, final, "one two three")

	// Replacing a file asks first, and keeps the same things.
	if !save_as_press(&h, taken) { return }
	if !app_harness_expect_ok(&h, "replace", testui.click(&h.ui, "Replace")) || !app_harness_settle(&h, "replace") { return }
	if !save_as_type(&h, "!") { return }
	save_as_expect_tabs(&h, {"taken.txt", "notes.txt"})
	save_as_saved(&h, taken, "one two three!")

	// A panel that is canceled, and a save that fails, change nothing.
	if !app_harness_expect_ok(&h, "press Save As", testui.press_key(&h.ui, .S, primary=true, shift=true)) { return }
	if !app_harness_expect_ok(&h, "cancel", testui.cancel_dialog(&h.ui)) || !save_as_type(&h, "?") { return }
	save_as_saved(&h, taken, "one two three!?")
	if !save_as_press(&h, fmt.tprintf("%s/no-such-folder/plan.txt", h.workspace)) { return }
	testing.expect(t, h.app.error_message != "", "a failed Save As should say so")
	save_as_expect_tabs(&h, {"taken.txt", "notes.txt"})
	if !save_as_type(&h, "#") { return }
	save_as_saved(&h, taken, "one two three!?#")
}

// The panel stays open as long as the person likes, and the document it was opened
// for is the one that is saved.
@(test)
test_save_as_follows_its_document_when_another_is_active :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"plan.txt", "one"}, {"notes.txt", "other"}}) { return }
	if !app_harness_open_file(&h, "notes.txt") || !app_harness_open_file(&h, "plan.txt") { return }
	final := fmt.tprintf("%s/final.txt", h.workspace)
	if !app_harness_expect_ok(&h, "press Save As", testui.press_key(&h.ui, .S, primary=true, shift=true)) { return }
	request, _ := testui.pending_dialog(&h.ui)
	testing.expectf(t, strings.has_suffix(request.initial_location, "plan.txt"), "the panel should suggest the document, not %q", request.initial_location)
	if !app_harness_open_file(&h, "notes.txt") { return }
	if !app_harness_expect_ok(&h, "choose a file", testui.accept_dialog(&h.ui, final)) || !app_harness_settle(&h, "Save As") { return }
	save_as_expect_tabs(&h, {"notes.txt", "final.txt"})
	save_as_file(&h, final, "one")
	active, _ := find_document(&h.app.backend.state, h.app.backend.state.active)
	testing.expect_value(t, document_title(active.path), "notes.txt")
	if !save_as_click_editor(&h) || !save_as_type(&h, "!") { return }
	save_as_saved(&h, fmt.tprintf("%s/notes.txt", h.workspace), "other!")
}
