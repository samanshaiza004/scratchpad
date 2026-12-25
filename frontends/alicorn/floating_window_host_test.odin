package main

import "core:fmt"
import "core:sync"
import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"

// A document in its own window. Both windows show the same application state, and
// neither is told about a change made in the other: every turn here describes both
// again and fails when either was left showing something old.

@(test)
test_floating_document_and_main_window_stay_current :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"plan.txt", "one\n"}, {"notes.txt", "two\n"}}) { return }
	if !app_harness_open_file(&h, "notes.txt") || !app_harness_open_file(&h, "plan.txt") { return }
	if !testing.expect(t, floating_window_open(h.app, h.ui.runtime, h.app.backend.state.active)) { return }
	if !app_harness_describe(&h) || !app_harness_settle(&h, "float the document") { return }
	floating := testui.secondary_window(&h.ui)
	if !testing.expect(t, floating != nil, "the document should have a window") { return }
	floating_ok :: proc(h: ^App_Harness, floating: ^testui.Test_Window, what: string, status: testui.Status) -> bool {
		return testing.expectf(h.t, status == .Ok, "%s: %v (%s)", what, status, testui.last_turn_diagnostic(floating)) && app_harness_settle(h, what)
	}

	// Text size and theme belong to both windows.
	for command in ([?]string{ACTION_VIEW_EDITOR_ZOOM_IN, ACTION_VIEW_THEME_CHARCOAL_INK}) {
		if !app_harness_expect_ok(&h, command, testui.choose_menu(&h.ui, action_id_for(command))) || !app_harness_settle(&h, command) { return }
	}
	application_font_scale := editor_text_scale_effective(h.app)
	if !floating_ok(&h, floating, "zoom from the floating window", testui.press_key(floating, .Zoom_In)) { return }
	testing.expect(t, editor_text_scale_effective(h.app) > application_font_scale, "the floating window should change the shared text size")

	// Typing goes through the backend, whose publications wake the main window.
	editor, found := alicorn.node_info(floating.runtime, h.app.floating_window.editor_scroll_owner)
	if !testing.expect(t, found, "the floating editor should be on screen") { return }
	if !floating_ok(&h, floating, "click the floating editor", testui.click_at(floating, editor.bounds.x+editor.bounds.w/2, editor.bounds.y+10)) { return }
	if !floating_ok(&h, floating, "type", testui.type_text(floating, " more")) { return }
	document, _ := find_document(&h.app.backend.state, h.app.floating_window.document_id)
	testing.expect(t, document.dirty, "the typed text should reach the document")
	when ODIN_OS != .Windows {
		if !floating_ok(&h, floating, "save", testui.click(floating, "Save")) { return }
	}

	// Closing the window gives the document back to the tabs.
	if !floating_ok(&h, floating, "close", testui.request_close(floating)) { return }
	testing.expect(t, testui.closed(floating) && h.app.floating_window == nil)
	app_harness_expect_idle(&h, fmt.tprint("after the window closed"))
}
