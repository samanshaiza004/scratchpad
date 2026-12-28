package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"

// The editing shortcuts a person uses in the main window, pressed in a document's
// own window.

@(private="file")
second_window_ok :: proc(h: ^App_Harness, floating: ^testui.Test_Window, what: string, status: testui.Status) -> bool {
	return testing.expectf(h.t, status == .Ok, "%s: %v (%s)", what, status, testui.last_turn_diagnostic(floating)) && app_harness_settle(h, what)
}

@(private="file")
second_window_saved_text :: proc(h: ^App_Harness, floating: ^testui.Test_Window, what, expected: string, loc := #caller_location) {
	if !second_window_ok(h, floating, what, testui.press_key(floating, .S, primary=true)) { return }
	written, read_error := os.read_entire_file(fmt.tprintf("%s/plan.txt", h.workspace), context.temp_allocator)
	testing.expectf(h.t, read_error == nil && string(written) == expected, "%s should save %q, not %q", what, expected, string(written), loc=loc)
}

@(test)
test_editing_shortcuts_work_in_the_second_window :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"plan.txt", "one\ntwo"}, {"notes.txt", "other"}}) { return }
	if !app_harness_open_file(&h, "notes.txt") || !app_harness_open_file(&h, "plan.txt") { return }
	if !testing.expect(t, floating_window_open(h.app, h.ui.runtime, h.app.backend.state.active)) { return }
	if !app_harness_describe(&h) || !app_harness_settle(&h, "float the document") { return }
	floating := testui.secondary_window(&h.ui)
	if !testing.expect(t, floating != nil, "the document should have a window") { return }
	editor, found := alicorn.node_info(floating.runtime, h.app.floating_window.editor_scroll_owner)
	if !testing.expect(t, found, "the floating editor should be on screen") { return }
	if !second_window_ok(&h, floating, "click", testui.click_at(floating, editor.bounds.x+editor.bounds.w/2, editor.bounds.y+10)) { return }

	if !second_window_ok(&h, floating, "select all", testui.press_key(floating, .A, primary=true)) { return }
	if !second_window_ok(&h, floating, "copy", testui.press_key(floating, .C, primary=true)) { return }
	testing.expect_value(t, testui.clipboard_text(&h.ui), "one\ntwo")
	if !second_window_ok(&h, floating, "cut", testui.press_key(floating, .X, primary=true)) { return }
	second_window_saved_text(&h, floating, "cut", "")
	if !second_window_ok(&h, floating, "undo", testui.press_key(floating, .Z, primary=true)) { return }
	second_window_saved_text(&h, floating, "undo", "one\ntwo")
	if !second_window_ok(&h, floating, "redo", testui.press_key(floating, .Z, primary=true, shift=true)) { return }
	second_window_saved_text(&h, floating, "redo", "")
	if !second_window_ok(&h, floating, "paste", testui.press_key(floating, .V, primary=true)) { return }
	second_window_saved_text(&h, floating, "paste", "one\ntwo")
	if !second_window_ok(&h, floating, "select all again", testui.press_key(floating, .A, primary=true)) { return }
	if !second_window_ok(&h, floating, "type over it", testui.type_text(floating, "new")) { return }
	second_window_saved_text(&h, floating, "typing over the selection", "new")
	if !second_window_ok(&h, floating, "delete the line", testui.press_key(floating, .K, primary=true, shift=true)) { return }
	second_window_saved_text(&h, floating, "deleting the line", "")
	other, _ := os.read_entire_file(fmt.tprintf("%s/notes.txt", h.workspace), context.temp_allocator)
	testing.expect_value(t, string(other), "other")
}

// A document that returns to the tabs keeps the keyboard, whether its window was
// closed or either "Return to tabs" was used.
@(test)
test_a_returned_document_takes_typing_at_once :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	// With a neighbour the main window shows that document meanwhile; without one
	// the returning document was the active one all along.
	returned_document_takes_typing(t, neighbour=true)
	returned_document_takes_typing(t, neighbour=false)
}

@(private="file")
returned_document_takes_typing :: proc(t: ^testing.T, neighbour: bool) {
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"plan.txt", "one"}, {"notes.txt", "other"}}) { return }
	if neighbour && !app_harness_open_file(&h, "notes.txt") { return }
	if !app_harness_open_file(&h, "plan.txt") { return }
	expected := "one"
	for way in ([]string{"close", "command", "main window"}) {
		if !testing.expect(t, floating_window_open(h.app, h.ui.runtime, h.app.backend.state.active)) { return }
		if !app_harness_describe(&h) || !app_harness_settle(&h, "float the document") { return }
		floating := testui.secondary_window(&h.ui)
		if !testing.expect(t, floating != nil, "the document should have a window") { return }
		switch way {
		case "close":       if !second_window_ok(&h, floating, way, testui.request_close(floating)) { return }
		case "command":     if !second_window_ok(&h, floating, way, testui.choose_menu(floating, action_id_for("floating.return"))) { return }
		case "main window":
			// The button is in the document's tab; the neighbour was shown instead.
			select_document(h.app, h.ui.runtime, h.app.floating_window.document_id)
			if !app_harness_describe(&h) || !app_harness_settle(&h, "choose the tab") { return }
			if !app_harness_expect_ok(&h, way, testui.click(&h.ui, "Return to tabs")) || !app_harness_settle(&h, way) { return }
		}
		if !testing.expectf(t, h.app.floating_window == nil, "%s should return the document", way) { return }
		if !app_harness_expect_ok(&h, "type", testui.type_text(&h.ui, "+")) || !app_harness_settle(&h, "typing") { return }
		if !app_harness_expect_ok(&h, "save", testui.press_key(&h.ui, .S, primary=true)) || !app_harness_settle(&h, "save") { return }
		written, _ := os.read_entire_file(fmt.tprintf("%s/plan.txt", h.workspace), context.temp_allocator)
		testing.expectf(t, len(written) == len(expected)+1, "%s: typing should reach the document, which holds %q", way, string(written))
		expected = strings.clone(string(written), context.temp_allocator)
	}
}

// The caret is at the end after Select All, so these keys do not move it. They still
// drop the selection: what is typed next must not replace the document.
@(test)
test_a_key_that_cannot_move_the_caret_drops_the_selection :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"plan.txt", "one"}}) || !app_harness_open_file(&h, "plan.txt") { return }
	editor, found := alicorn.node_info(h.ui.runtime, h.app.editor_scroll_owner)
	if !testing.expect(t, found, "the editor should be on screen") { return }
	if !app_harness_expect_ok(&h, "click", testui.click_at(&h.ui, editor.bounds.x+editor.bounds.w/2, editor.bounds.y+10)) { return }
	expected := "one"
	for key in ([]testui.Key{.End, .Document_End, .Down, .Page_Down}) {
		if !app_harness_expect_ok(&h, "select all", testui.press_key(&h.ui, .A, primary=true)) || !app_harness_settle(&h, "select all") { return }
		if !app_harness_expect_ok(&h, "move", testui.press_key(&h.ui, key)) || !app_harness_settle(&h, "move") { return }
		if !app_harness_expect_ok(&h, "type", testui.type_text(&h.ui, "+")) || !app_harness_settle(&h, "type") { return }
		if !app_harness_expect_ok(&h, "save", testui.press_key(&h.ui, .S, primary=true)) || !app_harness_settle(&h, "save") { return }
		expected = fmt.tprintf("%s+", expected)
		written, _ := os.read_entire_file(fmt.tprintf("%s/plan.txt", h.workspace), context.temp_allocator)
		testing.expectf(t, string(written) == expected, "%v: the file should hold %q, not %q", key, expected, string(written))
	}
}
