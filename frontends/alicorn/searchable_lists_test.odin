package main

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import "alicorn:testui"

// Quick Open, Go to Symbol, the command palette and the font picker are separate
// surfaces with separate data. What they share is what a person expects: Enter
// acts on the highlighted row, so that row must be on screen.

@(private="file")
Searchable :: enum { Quick_Open, Symbol, Palette, Font }

@(private="file")
SEARCHABLE_LIST_KEYS := [Searchable]string{
	.Quick_Open = "scratchpad-quick-open-results",
	.Symbol     = "scratchpad-symbol-picker-results",
	.Palette    = "alikit-command-palette-results",
	.Font       = "scratchpad-editor-font-picker-results",
}

// A letter that leaves each list long enough to scroll.
@(private="file")
SEARCHABLE_QUERIES := [Searchable]string{.Quick_Open="n", .Symbol="h", .Palette="e", .Font="m"}

@(private="file")
searchable_open :: proc(h: ^App_Harness, list: Searchable) -> bool {
	switch list {
	case .Quick_Open: _ = testui.choose_menu(&h.ui, action_id_for(ACTION_FILE_QUICK_OPEN))
	case .Symbol:     _ = app_harness_key(h, APP_HARNESS_GO_TO_SYMBOL)
	case .Palette:    _ = testui.choose_menu(&h.ui, action_id_for(ACTION_VIEW_COMMAND_PALETTE))
	case .Font:
		_ = testui.choose_menu(&h.ui, action_id_for(ACTION_WORKSPACE_SETTINGS))
		// The fonts of the computer running the test are not the subject.
		for index in 0..<40 {
			append(&h.app.editor_font_catalog, System_Font_Family{
				family=strings.clone(fmt.tprintf("Family %02d", index)),
				unsupported_reason=strings.clone("No regular face") if index == 0 else "",
			})
		}
		h.app.editor_font_catalog_ready = true
		scratchpad_editor_font_picker_open(h.app)
	}
	return app_harness_describe(h) && app_harness_settle(h, fmt.tprint("open", list)) && app_harness_describe(h)
}

@(private="file")
searchable_list_node :: proc(h: ^App_Harness, list: Searchable) -> (alicorn.Node_ID, bool) {
	return alicorn.node_by_key(h.ui.runtime, gui.key_string(SEARCHABLE_LIST_KEYS[list]), .Scroll_Region)
}

// The highlighted row's name, if the whole row is on screen.
@(private="file")
searchable_highlight :: proc(h: ^App_Harness, list: Searchable) -> (name: string, visible: bool) {
	rt := h.ui.runtime
	node, found := searchable_list_node(h, list)
	if !found { return }
	view := alicorn.scroll_region_state(rt, node).viewport_bounds
	snapshot := alicorn.semantic_snapshot(rt)
	defer alicorn.semantic_snapshot_destroy(&snapshot)
	for semantic in snapshot.nodes {
		if .Selected not_in semantic.states { continue }
		row, _ := alicorn.node_info(rt, semantic.visual_node)
		inside := false
		for parent := row.parent; parent != 0 && !inside; {
			inside = parent == node
			info, _ := alicorn.node_info(rt, parent)
			parent = info.parent
		}
		if !inside { continue }
		return strings.clone(semantic.label, context.temp_allocator),
			row.bounds.y >= view.y-0.5 && row.bounds.y+row.bounds.h <= view.y+view.h+0.5
	}
	return
}

@(private="file")
searchable_expect_highlight :: proc(h: ^App_Harness, list: Searchable, when_: string, loc := #caller_location) -> string {
	name, visible := searchable_highlight(h, list)
	testing.expectf(h.t, visible, "%v, %s: the highlighted row should be on screen (%q)", list, when_, name, loc=loc)
	return name
}

@(test)
test_every_searchable_list_keeps_its_highlighted_row_on_screen :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	text := strings.builder_make(context.temp_allocator)
	for index in 0..<40 { fmt.sbprintf(&text, "# Heading %02d\n\ntext\n\n", index) }
	files: [40]App_Harness_File
	for &file, index in files { file = {fmt.tprintf("note-%02d.md", index), strings.to_string(text)} }
	if !app_harness_open(&h, t, files[:]) || !app_harness_open_file(&h, "note-00.md") { return }

	for list in Searchable {
		if !searchable_open(&h, list) { return }
		_ = searchable_expect_highlight(&h, list, "opened")
		for _ in 0..<21 { if !app_harness_key(&h, .Down) { return } }
		far := searchable_expect_highlight(&h, list, "after moving down")

		testing.expect_value(t, testui.type_text(&h.ui, SEARCHABLE_QUERIES[list]), testui.Status.Ok)
		first := searchable_expect_highlight(&h, list, "after typing")
		testing.expectf(t, first != far, "%v: a new search should highlight its first result, not keep %q", list, far)

		if !app_harness_key(&h, .Backspace) { return }
		node, found := searchable_list_node(&h, list)
		if !testing.expectf(t, found, "%v: the list should be there", list) { return }
		testing.expect(t, alicorn.scroll_region_set_offset(h.ui.runtime, node, 600, "as the wheel would"))
		if !app_harness_describe(&h) { return }
		_, visible := searchable_highlight(&h, list)
		testing.expectf(t, !visible, "%v: the person can scroll away from the highlighted row", list)
		testing.expect_value(t, testui.type_text(&h.ui, SEARCHABLE_QUERIES[list]), testui.Status.Ok)
		_ = searchable_expect_highlight(&h, list, "typing after scrolling away")
		if !app_harness_key(&h, .Escape) || !app_harness_describe(&h) { return }
	}
}

// "Open File…" also matches "fi", and used to stay highlighted because it was
// the first command before anything was typed.
@(test)
test_the_command_palette_highlights_the_best_match :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"a.md", "a\n"}}) || !searchable_open(&h, .Palette) { return }
	for letter in ([]string{"f", "i"}) { testing.expect_value(t, testui.type_text(&h.ui, letter), testui.Status.Ok) }
	_, filtered, _ := command_palette_prepare_items(h.app, context.temp_allocator)
	highlighted := searchable_expect_highlight(&h, .Palette, "typed fi")
	testing.expectf(t, filtered[0].title != "Open File…" && strings.has_prefix(highlighted, filtered[0].title),
		"the best match is %q, but %q is highlighted", filtered[0].title, highlighted)
}
