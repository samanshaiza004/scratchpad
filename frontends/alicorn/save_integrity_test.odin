package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

SAVE_INTEGRITY_LINES :: 400

@(private="file")
save_integrity_source :: proc(tag: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "package p%d\n", tag)
	for line in 0..<SAVE_INTEGRITY_LINES { fmt.sbprintf(&b, "func f%d(v int) int {{ return v * %d }}\n", line, line) }
	return strings.to_string(b)
}

@(private="file")
save_integrity_type :: proc(h: ^App_Harness, text: string) {
	editor_text_input(h.app, gui.Application_Context(h.ui.runtime), h.app.editor_scroll_owner, alicorn.Hosted_Text_Input_Event{kind=.Commit, text=text})
}

@(private="file")
save_integrity_view :: proc(h: ^App_Harness) -> ^Editor_View_State {
	return &h.app.editor_views[editor_view_find(h.app.editor_views[:], h.app.backend.state.active)]
}

// Changes application state the way finished background work does: the backend
// moves on, and the frontend has not read the new state yet.
@(private="file")
save_integrity_advance_application :: proc(h: ^App_Harness) -> bool {
	first, second := h.app.backend.state.documents[0].id, h.app.backend.state.documents[1].id
	order := [2]string{second, first}
	// The backend may already be ahead of the state the frontend holds.
	for ahead in u64(0)..<32 {
		result := bridge.backend_command(&h.app.backend, "reorder_documents", document_order=order[:],
			based_on_revision=h.app.backend.state.application_rev+ahead, read_latest_after=false)
		ok := result.ok
		bridge.backend_command_result_destroy(&result, context.allocator)
		if ok { return true }
	}
	return testing.expect(h.t, false, "the documents should be reordered")
}

@(private="file")
save_integrity_expect :: proc(h: ^App_Harness, what, name, expected: string) -> bool {
	view := save_integrity_view(h)
	document, _ := find_document(&h.app.backend.state, h.app.backend.state.active)
	written, read_error := os.read_entire_file(fmt.tprintf("%s/%s", h.workspace, name), context.temp_allocator)
	at := 0
	for at < min(len(written), len(expected)) && written[at] == expected[at] { at += 1 }
	return testing.expectf(h.t, read_error == nil && string(written) == expected && !document.dirty &&
		len(h.app.editor_edits) == 0 && !view.preedit_active && int(document.byte_length) == len(expected),
		"%s: the file has %d bytes and should have %d (first difference at %d); %d bytes in the document, modified %v, %d edits waiting, %d bytes held, message %q",
		what, len(written), len(expected), at, document.byte_length, document.dirty, len(h.app.editor_edits), len(view.preedit_text), h.app.error_message)
}

// Background work changes application state between keys, and between the last
// key and Save. Every key has to reach the document, and the file has to hold
// them all.
@(test)
test_typing_then_saving_at_once_writes_every_character :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	source := save_integrity_source(1)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"typed.go", source}, {"other.go", save_integrity_source(2)}}, SCRATCHPAD_INTERACTION_UPDATE_POLICY, SCRATCHPAD_WAKE_UPDATE_POLICY) { return }
	if !app_harness_open_file(&h, "other.go") || !app_harness_open_file(&h, "typed.go") { return }
	view := save_integrity_view(&h)
	start := strings.index(source, "\n")+1
	view.caret_byte, view.selection_anchor = u64(start), u64(start)

	typed := strings.builder_make(context.temp_allocator)
	for round in 0..<8 {
		for key in 0..<20 {
			character := fmt.tprintf("%c", 'a'+(round+key)%26)
			save_integrity_type(&h, character)
			strings.write_string(&typed, character)
			if key%5 == 4 && !save_integrity_advance_application(&h) { return }
			// Vary how far the workers get before the next key.
			switch (round+key)%4 {
			case 1: if !app_harness_deliver_wakes(&h) { return }
			case 2: time.sleep(time.Duration((round*key)%5)*time.Millisecond); if !app_harness_deliver_wakes(&h) { return }
			case 3: time.sleep(time.Millisecond)
			}
		}
		if round%2 == 1 && (!editor_flush_pending_edits(h.app) || !save_integrity_advance_application(&h)) { return }
		dispatch_action(h.app, h.ui.runtime, ACTION_FILE_SAVE)
		if !app_harness_settle(&h, "typing and saving") { return }
		expected := fmt.tprintf("%s%s%s", source[:start], strings.to_string(typed), source[start:])
		if !save_integrity_expect(&h, fmt.tprintf("round %d", round+1), "typed.go", expected) { return }
	}
}

// Text typed while its lines are not loaded is held on screen. Save must add it
// to the document first, or say that it did not save.
@(test)
test_save_never_leaves_out_held_text :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	source := save_integrity_source(1)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"held.go", source}}, SCRATCHPAD_INTERACTION_UPDATE_POLICY, SCRATCHPAD_WAKE_UPDATE_POLICY) { return }
	if !app_harness_open_file(&h, "held.go") { return }
	view := save_integrity_view(&h)
	view.caret_byte, view.selection_anchor = 0, 0

	// A successful edit makes the document modified, so a wrong Save shows.
	save_integrity_type(&h, "a")
	if !app_harness_settle(&h, "first key") { return }
	view = save_integrity_view(&h)
	app_window_ready, view_window_ready, optimistic_ready := h.app.editor_window_ready, view.source_window_ready, view.optimistic_window_ready
	h.app.editor_window_ready, view.source_window_ready, view.optimistic_window_ready = false, false, false
	save_integrity_type(&h, "b")
	save_integrity_type(&h, "c")
	testing.expect(t, string(view.preedit_text) == "bc" && view.preedit_recoverable, "keys typed before the lines load should be held")

	dispatch_action(h.app, h.ui.runtime, ACTION_FILE_SAVE)
	written, _ := os.read_entire_file(fmt.tprintf("%s/held.go", h.workspace), context.temp_allocator)
	testing.expect(t, string(written) == source, "Save should not write the document without the held text")
	testing.expectf(t, strings.has_prefix(h.app.error_message, "Not saved:"), "Save should say that it did not save, not %q", h.app.error_message)

	h.app.editor_window_ready, view.source_window_ready, view.optimistic_window_ready = app_window_ready, view_window_ready, optimistic_ready
	dispatch_action(h.app, h.ui.runtime, ACTION_FILE_SAVE)
	if !app_harness_settle(&h, "second save") { return }
	_ = save_integrity_expect(&h, "after the lines load", "held.go", fmt.tprintf("abc%s", source))
}

// Closing the window right after a key must always stop to ask, however far the
// workers got: the key may be waiting, just accepted, or not yet in the state.
@(test)
test_closing_right_after_typing_never_loses_text :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	source := save_integrity_source(1)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"typed.go", source}, {"other.go", save_integrity_source(2)}}, SCRATCHPAD_INTERACTION_UPDATE_POLICY, SCRATCHPAD_WAKE_UPDATE_POLICY) { return }
	if !app_harness_open_file(&h, "other.go") || !app_harness_open_file(&h, "typed.go") { return }
	view := save_integrity_view(&h)
	view.caret_byte, view.selection_anchor = 0, 0

	typed := strings.builder_make(context.temp_allocator)
	for round in 0..<40 {
		character := fmt.tprintf("%c", 'a'+round%26)
		save_integrity_type(&h, character)
		strings.write_string(&typed, character)
		if round%4 == 3 && !save_integrity_advance_application(&h) { return }
		time.sleep(time.Duration(round%10)*300*time.Microsecond)
		if round%3 == 1 && !app_harness_deliver_wakes(&h) { return }
		result := application_close_requested(h.app, gui.Application_Context(h.ui.runtime))
		if !testing.expectf(t, result == .Defer, "round %d: closing after a key should ask about the unsaved text", round) { return }
		if !app_harness_settle(&h, "close after a key") { return }
		if !testing.expectf(t, h.app.shutdown_intent == .Quit_Application, "round %d: Scratchpad quit with unsaved text", round) { return }
		shutdown_save_all(h.app, h.ui.runtime)
		if !testing.expectf(t, h.app.shutdown_intent == .None, "round %d: saving everything should finish closing: %s", round, h.app.error_message) { return }
		expected := fmt.tprintf("%s%s", strings.to_string(typed), source)
		written, _ := os.read_entire_file(fmt.tprintf("%s/typed.go", h.workspace), context.temp_allocator)
		if !testing.expectf(t, string(written) == expected, "round %d: the file has %d bytes and should have %d", round, len(written), len(expected)) { return }
	}
}
