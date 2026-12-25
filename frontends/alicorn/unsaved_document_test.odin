package main

import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"

// An unsaved document from the first key to the closed window, through the menus,
// the save panel and the close button a person would use. Nothing here calls an
// application procedure.

@(private="file")
unsaved_expect_file :: proc(t: ^testing.T, path, expected: string, loc := #caller_location) {
	written, read_error := os.read_entire_file(path, context.temp_allocator)
	testing.expectf(t, read_error == nil && string(written) == expected, "%s should hold %q, not %q (%v)", path, expected, string(written), read_error, loc=loc)
}

// Opens a document as a person does: the File menu's shortcut, then the panel.
@(private="file")
unsaved_open_with_shortcut :: proc(h: ^App_Harness, name: string) -> bool {
	if !app_harness_expect_ok(h, "press Open File", testui.press_key(&h.ui, .O, primary=true)) { return false }
	request, waiting := testui.pending_dialog(&h.ui)
	if !testing.expect(h.t, waiting && request.kind == .Open_File, "Open File should show one open panel") {
		app_harness_report(h, "Open File showed no open panel")
		return false
	}
	return app_harness_expect_ok(h, "choose a file", testui.accept_dialog(&h.ui, fmt.tprintf("%s/%s", h.workspace, name))) &&
		app_harness_settle(h, name)
}

@(private="file")
unsaved_type :: proc(h: ^App_Harness, text: string) -> bool {
	editor, found := alicorn.node_info(h.ui.runtime, h.app.editor_scroll_owner)
	if !testing.expect(h.t, found, "the editor should be on screen") { return false }
	return app_harness_expect_ok(h, "click the editor", testui.click_at(&h.ui, editor.bounds.x+editor.bounds.w/2, editor.bounds.y+10)) &&
		app_harness_expect_ok(h, "type", testui.type_text(&h.ui, text)) && app_harness_settle(h, "typing")
}

@(private="file")
unsaved_save_as :: proc(h: ^App_Harness, path: string) -> bool {
	if !app_harness_expect_ok(h, "press Save As", testui.press_key(&h.ui, .S, primary=true, shift=true)) { return false }
	request, waiting := testui.pending_dialog(&h.ui)
	if !testing.expect(h.t, waiting && request.kind == .Save_File, "Save As should open one save panel") { return false }
	return app_harness_expect_ok(h, "choose a file", testui.accept_dialog(&h.ui, path)) && app_harness_settle(h, "Save As")
}

@(test)
test_unsaved_document_is_saved_as_a_new_file_and_closed :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"plan.txt", "one"}, {"taken.txt", "old"}}) || !app_harness_open_file(&h, "plan.txt") { return }
	original := fmt.tprintf("%s/plan.txt", h.workspace)
	target := fmt.tprintf("%s/final.txt", h.workspace)
	if !unsaved_type(&h, " two") { return }

	// The close button asks first, and Cancel goes back to the document.
	if !app_harness_expect_ok(&h, "close", testui.request_close(&h.ui)) { return }
	if !testing.expect(t, !testui.closed(&h.ui), "unsaved text should keep the window open") { return }
	if !app_harness_expect_ok(&h, "cancel closing", testui.click(&h.ui, "Cancel")) { return }

	// A canceled panel saves nothing.
	if !app_harness_expect_ok(&h, "press Save As", testui.press_key(&h.ui, .S, primary=true, shift=true)) { return }
	if !app_harness_expect_ok(&h, "cancel the panel", testui.cancel_dialog(&h.ui)) { return }
	testing.expect(t, !os.exists(target))

	if !unsaved_save_as(&h, target) { return }
	unsaved_expect_file(t, target, "one two")
	unsaved_expect_file(t, original, "one")

	testing.expect_value(t, testui.request_close(&h.ui), testui.Status.Ok)
	testing.expect(t, testui.closed(&h.ui), "a saved document should close at once")
}

// The whole life of a document through what a person uses, keeping a picture and
// an element tree of each screen that matters.
@(test)
test_document_life_leaves_evidence :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"plan.txt", "one"}}) || !unsaved_open_with_shortcut(&h, "plan.txt") { return }
	if !app_harness_capture(&h, "1-opened") || !unsaved_type(&h, " two") || !app_harness_capture(&h, "2-typed") { return }

	if !app_harness_expect_ok(&h, "close", testui.request_close(&h.ui)) { return }
	if !testing.expect(t, !testui.closed(&h.ui), "unsaved text should keep the window open") { return }
	if !app_harness_capture(&h, "3-close-asks") || !app_harness_expect_ok(&h, "cancel closing", testui.click(&h.ui, "Cancel")) { return }

	target := fmt.tprintf("%s/final.txt", h.workspace)
	if !unsaved_save_as(&h, target) || !app_harness_expect_settled(&h, "saved") || !app_harness_capture(&h, "4-saved") { return }
	unsaved_expect_file(t, target, "one two")
	unsaved_expect_file(t, fmt.tprintf("%s/plan.txt", h.workspace), "one")
	testing.expect_value(t, testui.request_close(&h.ui), testui.Status.Ok)
	testing.expect(t, testui.closed(&h.ui), "a saved document should close at once")
}

@(test)
test_save_as_over_an_existing_file_asks_first :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"plan.txt", "one"}, {"taken.txt", "old"}}) || !app_harness_open_file(&h, "plan.txt") { return }
	taken := fmt.tprintf("%s/taken.txt", h.workspace)
	if !unsaved_type(&h, " two") || !unsaved_save_as(&h, taken) { return }
	unsaved_expect_file(t, taken, "old")
	if !app_harness_expect_ok(&h, "keep the file", testui.click(&h.ui, "Cancel")) { return }
	unsaved_expect_file(t, taken, "old")

	if !unsaved_save_as(&h, taken) { return }
	if !app_harness_expect_ok(&h, "replace the file", testui.click(&h.ui, "Replace")) || !app_harness_settle(&h, "replace") { return }
	unsaved_expect_file(t, taken, "one two")
}

@(test)
test_closing_with_save_all_writes_the_file :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"plan.txt", "one"}}) || !app_harness_open_file(&h, "plan.txt") { return }
	if !unsaved_type(&h, " two") || !app_harness_expect_ok(&h, "close", testui.request_close(&h.ui)) { return }
	testing.expect(t, !testui.closed(&h.ui))
	testing.expect_value(t, testui.click(&h.ui, "Save All"), testui.Status.Ok)
	testing.expect(t, testui.closed(&h.ui), "saving everything should finish closing")
	unsaved_expect_file(t, fmt.tprintf("%s/plan.txt", h.workspace), "one two")
}
