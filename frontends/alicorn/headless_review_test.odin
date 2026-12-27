package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"
import gui "alicorn:ui"

// Defects that a review without a window found, each driven as a person met it.
// See docs/validation/headless-review-2026-12-24.md.

@(private="file")
review_key :: proc(h: ^App_Harness, key: testui.Key, primary := false, shift := false) -> bool {
	return app_harness_expect_ok(h, fmt.tprintf("press %v", key), testui.press_key(&h.ui, key, primary=primary, shift=shift)) &&
		app_harness_settle(h, "a key")
}

// Waits after each letter, as edits that are acknowledged one at a time do.
@(private="file")
review_type :: proc(h: ^App_Harness, text: string) -> bool {
	for character in text {
		if !app_harness_expect_ok(h, "type", testui.type_text(&h.ui, fmt.tprintf("%c", character))) || !app_harness_settle(h, "typing") { return false }
	}
	return true
}

// Clicks past the end of a line, which puts the caret there.
@(private="file")
review_click_line_end :: proc(h: ^App_Harness, line: int) -> bool {
	for target in h.app.editor_row_targets {
		if int(target.logical_line) != line { continue }
		row, found := alicorn.node_info(h.ui.runtime, target.node)
		editor, _ := alicorn.node_info(h.ui.runtime, h.app.editor_scroll_owner)
		if !testing.expect(h.t, found, "the line should be on screen") { return false }
		return app_harness_expect_ok(h, "click the end of a line",
			testui.click_at(&h.ui, editor.bounds.x+editor.bounds.w-60, row.bounds.y+row.bounds.h/2)) && app_harness_settle(h, "a click")
	}
	testing.expectf(h.t, false, "line %d should be on screen", line)
	return false
}

@(private="file")
review_view :: proc(h: ^App_Harness) -> ^Editor_View_State {
	index := editor_view_find(h.app.editor_views[:], h.app.backend.state.active)
	return &h.app.editor_views[index] if index >= 0 else nil
}

@(private="file")
review_expect_saved :: proc(h: ^App_Harness, name, expected: string, loc := #caller_location) {
	if !review_key(h, .S, primary=true) { return }
	written, _ := os.read_entire_file(fmt.tprintf("%s/%s", h.workspace, name), context.temp_allocator)
	testing.expectf(h.t, string(written) == expected, "%s should hold %q, not %q", name, expected, string(written), loc=loc)
}

@(private="file")
review_expect_editor_focus :: proc(h: ^App_Harness, after: string, loc := #caller_location) {
	focused := alicorn.focused_node(h.ui.runtime)
	testing.expectf(h.t, focused != 0 && focused == h.app.editor_scroll_owner, "the keyboard should be in the editor after %s", after, loc=loc)
}

@(private="file")
review_find :: proc(h: ^App_Harness, query: string) -> bool {
	return app_harness_expect_ok(h, "open Find", testui.press_key(&h.ui, .F, primary=true)) && app_harness_settle(h, "Find") &&
		app_harness_expect_ok(h, "type a query", testui.type_text(&h.ui, query)) && app_harness_settle(h, "a query")
}

@(private="file")
review_replacement :: proc(h: ^App_Harness, text: string) -> bool {
	return testing.expect(h.t, alicorn.focus(h.ui.runtime, h.app.find_replace_node), "Replace should take focus") && app_harness_describe(h) &&
		app_harness_expect_ok(h, "type a replacement", testui.type_text(&h.ui, text)) && app_harness_settle(h, "a replacement")
}

@(test)
test_typing_in_the_document_while_find_is_open_keeps_the_caret :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"cats.txt", "cat one\ncat two\ncat three"}}) || !app_harness_open_file(&h, "cats.txt") { return }
	if !review_find(&h, "cat") || !review_click_line_end(&h, 0) || !review_type(&h, "XYZ") { return }
	testing.expect_value(t, len(h.app.find_presentation.matches), 3)
	review_expect_saved(&h, "cats.txt", "cat oneXYZ\ncat two\ncat three")
	testing.expect(t, gui.clipboard_set(gui.Application_Context(h.ui.runtime), "12"), "the clipboard should hold text")
	if !review_key(&h, .V, primary=true) || !review_type(&h, "3") { return }
	review_expect_saved(&h, "cats.txt", "cat oneXYZ123\ncat two\ncat three")
	// Closing Find leaves the caret where the person has since put it.
	if !review_key(&h, .Escape) || !review_type(&h, "!") { return }
	review_expect_saved(&h, "cats.txt", "cat oneXYZ123!\ncat two\ncat three")
}

@(test)
test_replace_moves_on_when_the_replacement_contains_the_query :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"cats.txt", "cat one\ncat two\ncat three"}}) || !app_harness_open_file(&h, "cats.txt") { return }
	if !review_find(&h, "cat") || !review_replacement(&h, "concat") { return }
	for _ in 0..<3 { if !review_key(&h, .Return) { return } }
	review_expect_saved(&h, "cats.txt", "concat one\nconcat two\nconcat three")
}

@(test)
test_closing_find_after_the_document_shrank_leaves_a_usable_caret :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"long.txt", "needle needle needle needle"}}) || !app_harness_open_file(&h, "long.txt") { return }
	if !review_click_line_end(&h, 0) || !review_find(&h, "needle") || !review_replacement(&h, "x") { return }
	if !app_harness_expect_ok(&h, "replace all", testui.click(&h.ui, "Replace all matches")) || !app_harness_settle(&h, "Replace All") { return }
	if !review_key(&h, .Escape) { return }
	document, _ := find_document(&h.app.backend.state, h.app.backend.state.active)
	view := review_view(&h)
	testing.expectf(t, view.caret_byte <= document.byte_length && view.selection_anchor <= document.byte_length,
		"the caret (%d) should be inside a document of %d bytes", view.caret_byte, document.byte_length)
	if !review_type(&h, "!") { return }
	testing.expect(t, !view.preedit_recoverable, "typed text should be accepted")
}

@(test)
test_go_to_line_reaches_text_that_is_not_loaded :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	text := strings.builder_make(context.temp_allocator)
	for line in 1..=3000 { fmt.sbprintf(&text, "line %d\n", line) }
	if !app_harness_open(&h, t, {{"long.txt", strings.to_string(text)}}) || !app_harness_open_file(&h, "long.txt") { return }
	for line in ([]int{1000, 2990, 1}) {
		if !review_key(&h, .G, primary=true) ||
		   !app_harness_expect_ok(&h, "type a line", testui.type_text(&h.ui, fmt.tprintf("%d", line))) || !review_key(&h, .Return) { return }
		view := review_view(&h)
		testing.expectf(t, !view.pending_goto_line, "line %d should be reached", line)
		document, _ := find_document(&h.app.backend.state, h.app.backend.state.active)
		window, _ := editor_view_window(view, &h.app.editor_window, h.app.editor_window_ready, document.id, document.editor_revision)
		at, found := editor_line_for_source(window, view.caret_byte)
		testing.expectf(t, found && int(at.logical_line) == line-1, "the caret should be on line %d", line)
		visible := false
		for target in h.app.editor_row_targets { if int(target.logical_line) == line-1 { visible = true } }
		testing.expectf(t, visible, "line %d should be on screen", line)
		review_expect_editor_focus(&h, "Go to Line")
	}
}

@(test)
test_opening_a_document_puts_the_keyboard_in_it :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"first.txt", "one"}, {"second.txt", "two"}, {"third.txt", "three"}}) { return }
	open_file :: proc(h: ^App_Harness, name: string) -> bool {
		return app_harness_expect_ok(h, "press Open File", testui.press_key(&h.ui, .O, primary=true)) &&
			app_harness_expect_ok(h, "choose a file", testui.accept_dialog(&h.ui, fmt.tprintf("%s/%s", h.workspace, name))) &&
			app_harness_settle(h, name)
	}
	if !open_file(&h, "first.txt") { return }
	review_expect_editor_focus(&h, "Open File")
	if !open_file(&h, "second.txt") { return }
	review_expect_editor_focus(&h, "Open File over another document")
	if !review_key(&h, .P, primary=true) || !review_type(&h, "third") || !review_key(&h, .Return) { return }
	review_expect_editor_focus(&h, "Quick Open over another document")
	if !review_type(&h, "!") { return }
	review_expect_saved(&h, "third.txt", "!three")
}

@(test)
test_save_as_keeps_the_caret_and_the_keyboard :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"draft.txt", "one\ntwo\nthree"}, {"taken.txt", "old"}}) || !app_harness_open_file(&h, "draft.txt") { return }
	for name, index in ([]string{"final.txt", "taken.txt"}) {
		if !review_click_line_end(&h, 1) || !review_type(&h, "!") { return }
		caret := review_view(&h).caret_byte
		if !app_harness_expect_ok(&h, "press Save As", testui.press_key(&h.ui, .S, primary=true, shift=true)) ||
		   !app_harness_expect_ok(&h, "choose a file", testui.accept_dialog(&h.ui, fmt.tprintf("%s/%s", h.workspace, name))) ||
		   !app_harness_settle(&h, "Save As") { return }
		// A name that is taken asks first.
		if index == 1 && (!app_harness_expect_ok(&h, "replace", testui.click(&h.ui, "Replace")) || !app_harness_settle(&h, "replacing")) { return }
		testing.expect_value(t, review_view(&h).caret_byte, caret)
		review_expect_editor_focus(&h, "Save As")
		window := app_workbench_window(h.app)
		for view in window.views {
			testing.expectf(t, document_is_open(&h.app.backend.state, view.resource.id), "no tab should stay behind for %s", view.resource.id)
		}
		testing.expect_value(t, len(window.views), 1)
	}
	if !review_type(&h, "?") { return }
	review_expect_saved(&h, "taken.txt", "one\ntwo!!?\nthree")
}

@(test)
test_one_picker_is_open_at_a_time :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"notes.md", "# Notes\n\ntext"}}) || !app_harness_open_file(&h, "notes.md") { return }
	open_count :: proc(app: ^App) -> int {
		return int(app.quick_open.open) + int(app.go_to_line_open) + int(app.command_palette_open) + int(app.symbol_picker_open)
	}
	if !review_key(&h, .P, primary=true) || !review_key(&h, .G, primary=true) { return }
	testing.expect(t, h.app.go_to_line_open && open_count(h.app) == 1, "Go to Line should replace Quick Open")
	if !review_key(&h, .Escape) { return }
	testing.expect_value(t, open_count(h.app), 0)
	if !review_key(&h, .P, primary=true, shift=true) || !review_key(&h, .G, primary=true) { return }
	testing.expect(t, h.app.go_to_line_open && open_count(h.app) == 1, "Go to Line should replace the command palette")
	if !review_key(&h, .Escape) { return }
	if !app_harness_key(&h, APP_HARNESS_GO_TO_SYMBOL) || !app_harness_settle(&h, "symbols") || !review_key(&h, .P, primary=true) { return }
	testing.expect(t, h.app.quick_open.open && open_count(h.app) == 1, "Quick Open should replace Go to Symbol")
	if !review_key(&h, .Escape) { return }
	testing.expect_value(t, open_count(h.app), 0)
	review_expect_editor_focus(&h, "closing the pickers")
}

@(test)
test_the_command_palette_runs_what_it_lists :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"notes.txt", "one"}, {"other.txt", "two"}}) || !app_harness_open_file(&h, "notes.txt") { return }
	results := command_palette_collect_results(h.app, context.temp_allocator)
	for menu in h.app.menus {
		for item in menu.items {
			if item.kind != .Command || item.command == action_id_for(ACTION_VIEW_COMMAND_PALETTE) { continue }
			listed := false
			for result in results { if action_id_for(result.action_id) == item.command { listed = true } }
			testing.expectf(t, listed, "the palette should list %q, which the %s menu has", item.label, menu.label)
		}
	}
	// With the keyboard in the document, these act on that document.
	if !review_click_line_end(&h, 0) { return }
	commands := []struct{query: string, kind: Workspace_Mutation_Kind}{{"rename", .Rename}, {"move to trash", .Trash}, {"workspace.move", .Move}}
	for command in commands {
		if !review_key(&h, .P, primary=true, shift=true) || !review_type(&h, command.query) || !review_key(&h, .Return) { return }
		testing.expectf(t, h.app.workspace_mutation_kind == command.kind && h.app.workspace_mutation_source == "notes.txt",
			"%q should open its dialog for notes.txt, not %v for %q (%s)", command.query, h.app.workspace_mutation_kind, h.app.workspace_mutation_source, h.app.error_message)
		if !review_key(&h, .Escape) { return }
	}
}

@(test)
test_matching_ignores_the_case_of_every_letter :: proc(t: ^testing.T) {
	testing.expect(t, command_palette_field_score("übersicht", "Übersicht.md") >= 0)
	testing.expect(t, command_palette_field_score("CAFÉ", "Café menu.md") >= 0)
	testing.expect(t, command_palette_field_score("привет", "ПРИВЕТ") >= 0)
	testing.expect(t, command_palette_field_score("übersicht", "Ubersicht.md") < 0)
	testing.expect_value(t, command_palette_field_score("über", "Über"), command_palette_field_score("über", "über"))
}
