package main

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import "alicorn:testui"

// Scratchpad relies on its host to describe the window after an interaction or
// a wake. This walks the application with the stale check on: it runs every
// command that needs no native dialog or clipboard and presses the controls of
// each surface. A turn fails when describing once more would change the screen,
// which means some state changed where nothing requests a description.

@(private="file")
SCREEN_COMMANDS := [?]string{
	ACTION_WORKSPACE_ADDRESS, ACTION_WORKSPACE_RECENT, ACTION_WORKSPACE_SEARCH_OPEN, ACTION_TAB_NEXT, ACTION_TAB_PREVIOUS,
	ACTION_DOCUMENT_FORMAT, ACTION_DOCUMENT_GO_TO_LINE, ACTION_VIEW_COMMAND_PALETTE, ACTION_MARKDOWN_TOGGLE_STRONG,
	ACTION_MARKDOWN_TOGGLE_BULLETED_LIST, ACTION_MARKDOWN_INSERT_TABLE, ACTION_ITEM_TOGGLE, ACTION_WORKSPACE_REFRESH,
	ACTION_WORKSPACE_NEW_FILE, ACTION_WORKSPACE_NEW_FOLDER, ACTION_WORKSPACE_SETTINGS, ACTION_WORKSPACE_RENAME,
	ACTION_WORKSPACE_MOVE, ACTION_WORKSPACE_GO_TO_SYMBOL, ACTION_DOCUMENT_SHOW_TASKS, ACTION_DOCUMENT_SHOW_LINKS,
	ACTION_EDIT_SELECT_ALL, ACTION_PIN_SELECTION, ACTION_PINNED_FOCUS, ACTION_PINNED_MOVE_DOWN, ACTION_PINNED_MOVE_UP,
	ACTION_PINNED_REMOVE, ACTION_PINNED_TOGGLE, ACTION_EDIT_DELETE_LINE, ACTION_EDIT_DUPLICATE_LINE, ACTION_EDIT_MOVE_LINE_UP,
	ACTION_COMMENT_TOGGLE, ACTION_SELECTION_EXPAND, ACTION_EDIT_UNDO, ACTION_EDIT_REDO, ACTION_EDITOR_TOGGLE_FOLD,
	ACTION_EDITOR_FOLD_ALL, ACTION_EDITOR_UNFOLD_ALL, ACTION_SEMANTIC_LESS, ACTION_SEMANTIC_MORE, ACTION_SEMANTIC_FULL,
	ACTION_VIEW_THEME_COOL_LIGHT, ACTION_VIEW_THEME_WARM, ACTION_DOCUMENT_TOGGLE_WRAP, ACTION_FILE_QUICK_OPEN, ACTION_FILE_SAVE,
}

@(private="file")
screen_step :: proc(h: ^App_Harness, what: string, input: testui.Input) {
	status := testui.step(&h.ui, input)
	if status == .Unsupported_Input { return }
	// Opening a file from Quick Open takes one description more than a turn
	// allows: the key, the deferred open, the restored focus and scroll offset,
	// and the focus cue each ask for one. It must still settle in the next turn.
	if status == .Did_Not_Stabilize { status = testui.wake(&h.ui) }
	testing.expectf(h.t, status == .Ok, "%s: %v (%s)", what, status, testui.last_turn_diagnostic(&h.ui))
	_ = app_harness_settle(h, what, quiet=10*time.Millisecond)
}

@(private="file")
screen_key :: proc(h: ^App_Harness, what: string, key: testui.Key, count := 1) {
	for _ in 0..<count { screen_step(h, fmt.tprintf("%s, %v", what, key), {kind=.Key, key=key}) }
}

@(private="file")
screen_type :: proc(h: ^App_Harness, what, text: string) {
	for index in 0..<len(text) { screen_step(h, fmt.tprintf("%s, type %q", what, text[index:index+1]), {kind=.Text_Commit, text=text[index:index+1]}) }
}

@(private="file")
screen_command :: proc(h: ^App_Harness, action: string) {
	keys := [1]alicorn.Binding_Key{{key=.F12}}
	strokes := [1][]alicorn.Binding_Key{keys[:]}
	bindings := [1]alicorn.Command_Binding{{command=action_id_for(action), strokes=strokes[:], scope="Global", preempt_text=true}}
	saved := h.ui.bindings
	testui.set_bindings(&h.ui, alicorn.Binding_Table{bindings=bindings[:]})
	screen_key(h, action, .F12)
	screen_key(h, action, .Down)
	screen_leave(h, action)
	testui.set_bindings(&h.ui, saved)
}

// Escape leaves whatever the last step opened.
@(private="file")
screen_leave :: proc(h: ^App_Harness, what: string, keep_settings := false) {
	a := h.app
	for _ in 0..<3 {
		if !(a.command_palette_open || a.quick_open.open || a.symbol_picker_open || a.go_to_line_open || a.recent_workspaces_open ||
		     a.workspace_mutation_kind != .None || a.workspace_address_open || a.close_document_id != "" || a.shutdown_intent != .None ||
		     a.save_as_confirmation_open || a.editor_font_picker_open || (a.settings_surface_open && !keep_settings) ||
		     alicorn.context_menu_is_open(h.ui.runtime)) { return }
		screen_key(h, fmt.tprintf("%s, leave", what), .Escape)
	}
}

// Presses every control that is on screen now.
@(private="file")
screen_press_all :: proc(h: ^App_Harness, what: string, keep_settings := false, limit := 60) {
	Control :: struct { id: alicorn.Semantic_ID, name: string, action: alicorn.Semantic_Action }
	controls := make([dynamic]Control, context.temp_allocator)
	snapshot := alicorn.semantic_snapshot(h.ui.runtime)
	for node in snapshot.nodes {
		if strings.contains(node.label, "Trash") || len(controls) >= limit { continue }
		action := alicorn.Semantic_Action.Press if .Press in node.actions else .Select // tabs are only selectable
		if action in node.actions { append(&controls, Control{node.id, strings.clone(node.label, context.temp_allocator), action}) }
	}
	alicorn.semantic_snapshot_destroy(&snapshot)
	for control in controls {
		name := fmt.tprintf("%s, %v %q", what, control.action, control.name)
		screen_step(h, name, {kind=.Semantic_Action, semantic_id=control.id, semantic_action=control.action})
		screen_leave(h, name, keep_settings)
	}
}

@(private="file")
screen_drag :: proc(h: ^App_Harness, what: string, from, to: [2]f32) {
	screen_step(h, what, {kind=.Pointer, pointer={kind=.Down, x=from.x, y=from.y, button=alicorn.POINTER_BUTTON_PRIMARY, click_count=1}})
	for index in 1..=6 {
		at := from+(to-from)*f32(index)/6
		screen_step(h, what, {kind=.Pointer, pointer={kind=.Move, x=at.x, y=at.y, button=alicorn.POINTER_BUTTON_PRIMARY}})
	}
	screen_step(h, what, {kind=.Pointer, pointer={kind=.Up, x=to.x, y=to.y, button=alicorn.POINTER_BUTTON_PRIMARY, click_count=1}})
}

@(private="file")
screen_open :: proc(t: ^testing.T, h: ^App_Harness) -> bool {
	code := strings.builder_make(context.temp_allocator)
	strings.write_string(&code, "package sample\n\n")
	for index in 0..<40 {
		// Every third function has a doc comment that wraps.
		if index%3 == 0 { fmt.sbprintf(&code, "// result%d %s\n", index, strings.repeat("explains itself at some length ", 12, context.temp_allocator)) }
		fmt.sbprintf(&code, "func result%d() int {{\n\tvalue := %d\n\treturn value\n}}\n\n", index, index)
	}
	files := [?]App_Harness_File{
		{"notes.md", "# Notes\n\n- [ ] A task\n- [x] Another\n\nA [link](https://example.com) and a result.\n\n## Second\n\nMore text.\n"},
		{"sample.go", strings.to_string(code)},
		{"other.md", "# Other\n\nA result here too.\n"},
	}
	if !app_harness_open(h, t, files[:], SCRATCHPAD_INTERACTION_UPDATE_POLICY, SCRATCHPAD_WAKE_UPDATE_POLICY, check_stale=true) { return false }
	// The document tabs are part of the title bar.
	h.app.window_chrome_metrics = {
		header={0, 0, 1200, SCRATCHPAD_CONTENT_TITLEBAR_HEIGHT}, content_start_x=80, content_end_x=1056, display_scale=1,
	}
	return app_harness_describe(h) && app_harness_open_file(h, "sample.go") && app_harness_open_file(h, "notes.md")
}

@(test)
test_screen_is_current_after_every_command :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !screen_open(t, &h) { return }
	testing.expect(t, alicorn.focus(h.ui.runtime, h.app.editor_scroll_owner), "the editor should take focus")
	if !app_harness_describe(&h) { return }
	screen_type(&h, "editor", "Some words. ")
	screen_key(&h, "editor", .Down, 3)
	for document in ([]string{"notes.md", "sample.go"}) {
		if !app_harness_open_file(&h, document) { return }
		for action in SCREEN_COMMANDS { screen_command(&h, action) }
	}

	screen_command(&h, ACTION_WORKSPACE_SEARCH_OPEN)
	for name in ([]string{"other", "sample"}) {
		application_menu_command(h.app, gui.Application_Context(h.ui.runtime), action_id_for(ACTION_FILE_QUICK_OPEN))
		_ = app_harness_describe(&h)
		_ = app_harness_settle(&h, "quick open")
		screen_type(&h, "quick open", name)
		screen_key(&h, "quick open", .Return)
		document, _ := find_document(&h.app.backend.state, h.app.backend.state.active)
		testing.expectf(t, strings.contains(document.path, name), "Quick Open should open %q, not %q", name, document.path)
	}
	screen_key(&h, "find", .Find)
	screen_type(&h, "find", "result")
	screen_key(&h, "find", .Find_Next, 3)
	screen_press_all(&h, "find")
	_ = alicorn.focus(h.ui.runtime, h.app.editor_scroll_owner)
	_ = app_harness_describe(&h)
	screen_type(&h, "edit while find is open", "result ")
	screen_key(&h, "find", .Escape)
	screen_key(&h, "tabs", .Tab_Next, 2)
	screen_key(&h, "zoom", .Zoom_In, 2)
	screen_key(&h, "zoom", .Zoom_Reset)
}

@(test)
test_screen_is_current_after_every_control :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !screen_open(t, &h) { return }
	screen_press_all(&h, "workbench")
	h.app.git.sidebar_open = true
	_ = app_harness_describe(&h)
	screen_press_all(&h, "Git")
	screen_key(&h, "search", .Workspace_Search)
	screen_type(&h, "search", "result")
	_ = app_harness_settle(&h, "search")
	screen_key(&h, "search", .Down, 3)
	screen_press_all(&h, "search")
	screen_leave(&h, "search")
	application_menu_command(h.app, gui.Application_Context(h.ui.runtime), action_id_for(ACTION_WORKSPACE_SETTINGS))
	_ = app_harness_describe(&h)
	screen_press_all(&h, "settings", keep_settings=true)
	screen_leave(&h, "settings")
}

@(test)
test_screen_is_current_during_pointer_gestures :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !screen_open(t, &h) { return }
	if !app_harness_open_file(&h, "sample.go") { return }
	editor, _ := alicorn.node_info(h.ui.runtime, h.app.editor_scroll_owner)
	middle := [2]f32{editor.bounds.x+editor.bounds.w/2, editor.bounds.y+editor.bounds.h/2}
	screen_drag(&h, "select text", middle, middle+{60, 90})
	screen_drag(&h, "select past the edge", middle, {middle.x, editor.bounds.y+editor.bounds.h+60})
	for _ in 0..<8 { screen_step(&h, "scroll", {kind=.Scroll, scroll={x=middle.x, y=middle.y, delta_y=-3}}) }
	wheel := alicorn.Input_Modifiers{control=true, alt=true}
	for delta in ([]f32{1, 1, -1, -1}) {
		time.sleep(260*time.Millisecond) // a new wheel gesture
		screen_step(&h, "semantic zoom wheel", {kind=.Scroll, scroll={x=middle.x, y=middle.y, delta_y=delta, modifiers=wheel}})
	}
	// Tab reordering, a drop on the editor, and a drag that is canceled.
	tabs: [dynamic; 8][2]f32
	snapshot := alicorn.semantic_snapshot(h.ui.runtime)
	for node in snapshot.nodes {
		if (node.id.namespace == WORKBENCH_TAB_SEMANTIC_NAMESPACE || node.id.namespace == TAB_SEMANTIC_NAMESPACE) && len(tabs) < cap(tabs) { append(&tabs, [2]f32{node.bounds.x+min(node.bounds.w/2, 30), node.bounds.y+node.bounds.h/2}) }
	}
	alicorn.semantic_snapshot_destroy(&snapshot)
	if !testing.expect(t, len(tabs) >= 2, "two document tabs should be on screen") { return }
	screen_drag(&h, "reorder tabs", tabs[0], tabs[1]+{40, 0})
	screen_drag(&h, "drop a tab on the editor", tabs[0], middle)
	screen_step(&h, "cancel a drag", {kind=.Pointer, pointer={kind=.Down, x=tabs[0].x, y=tabs[0].y, button=alicorn.POINTER_BUTTON_PRIMARY, click_count=1}})
	screen_step(&h, "cancel a drag", {kind=.Pointer, pointer={kind=.Move, x=tabs[1].x, y=tabs[1].y, button=alicorn.POINTER_BUTTON_PRIMARY}})
	screen_key(&h, "cancel a drag", .Escape)
	for index in 0..<12 {
		at := [2]f32{100, 80+f32(index)*22}
		status := testui.click_at(&h.ui, at.x, at.y)
		testing.expectf(t, status == .Ok, "click %v: %v (%s)", at, status, testui.last_turn_diagnostic(&h.ui))
		_ = app_harness_settle(&h, "click", quiet=20*time.Millisecond)
	}
	screen_leave(&h, "clicks")
}

@(private="file")
screen_focus_editor :: proc(h: ^App_Harness) {
	_ = alicorn.focus(h.ui.runtime, h.app.editor_scroll_owner)
	_ = app_harness_describe(h)
}

@(private="file")
screen_caret :: proc(h: ^App_Harness, anchor, caret: u64) {
	view := &h.app.editor_views[editor_view_find(h.app.editor_views[:], h.app.backend.state.active)]
	view.selection_anchor, view.caret_byte = anchor, caret
	_ = app_harness_describe(h)
}

// Folded, zoomed, pinned and search-result source: these surfaces load and
// measure text while they are being described.
@(test)
test_screen_is_current_in_source_projections :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !screen_open(t, &h) || !app_harness_open_file(&h, "sample.go") { return }

	screen_focus_editor(&h)
	screen_command(&h, ACTION_DOCUMENT_TOGGLE_WRAP) // from automatic to always on
	screen_focus_editor(&h)
	screen_command(&h, ACTION_EDITOR_FOLD_ALL)
	folded := &h.app.editor_views[editor_view_find(h.app.editor_views[:], h.app.backend.state.active)]
	testing.expect(t, manual_folding_projection_active(folded), "the source should be folded")
	screen_key(&h, "find", .Find)
	screen_type(&h, "find in folds", "value := 3")
	screen_key(&h, "find in folds", .Find_Next, 3)
	screen_key(&h, "find in folds", .Escape)
	screen_focus_editor(&h)
	screen_command(&h, ACTION_EDITOR_FOLD_ALL)
	screen_focus_editor(&h)
	screen_key(&h, "folded source", .Down, 6)
	screen_type(&h, "folded source", "ab")
	screen_command(&h, ACTION_EDITOR_UNFOLD_ALL)

	screen_focus_editor(&h)
	screen_command(&h, ACTION_SEMANTIC_LESS)
	screen_command(&h, ACTION_SEMANTIC_LESS)
	zoomed := &h.app.editor_views[editor_view_find(h.app.editor_views[:], h.app.backend.state.active)]
	testing.expect(t, semantic_zoom_active(zoomed), "the source should be zoomed out")
	screen_focus_editor(&h)
	screen_type(&h, "zoomed source", "cd")
	screen_command(&h, ACTION_SEMANTIC_LESS)
	screen_key(&h, "zoomed source", .Find)
	screen_type(&h, "find in zoomed source", "result")
	screen_key(&h, "find in zoomed source", .Find_Next, 3)
	screen_key(&h, "find in zoomed source", .Escape)
	screen_command(&h, ACTION_SEMANTIC_FULL)

	for passage in ([][2]u64{{16, 400}, {900, 1100}}) {
		screen_focus_editor(&h)
		screen_caret(&h, passage[0], passage[1])
		application_menu_command(h.app, gui.Application_Context(h.ui.runtime), action_id_for(ACTION_PIN_SELECTION))
		_ = app_harness_describe(&h)
		_ = app_harness_settle(&h, "pin")
	}
	testing.expect(t, h.app.pinned.visible && len(h.app.pinned.snapshot.ranges) == 2, "both passages should be pinned")
	screen_key(&h, "pins", .Down, 4)
	screen_key(&h, "pins", .Up, 1)
	application_menu_command(h.app, gui.Application_Context(h.ui.runtime), action_id_for(ACTION_PINNED_FOCUS))
	_ = app_harness_describe(&h)
	pins, _ := alicorn.node_info(h.ui.runtime, h.app.pinned.owner)
	at := [2]f32{pins.bounds.x+120, pins.bounds.y+90}
	screen_key(&h, "edit a pin", .Tab_Next)
	testing.expect(t, h.app.pinned.editing, "the selected pin should be editable")
	screen_drag(&h, "select in a pin", at, at+{60, 40})
	screen_type(&h, "edit a pin", "x")
	screen_key(&h, "edit a pin", .Escape)
	for _ in 0..<4 { screen_step(&h, "scroll pins", {kind=.Scroll, scroll={x=at.x, y=at.y, delta_y=-3}}) }
	screen_press_all(&h, "pins", limit=30)
	h.app.pinned.visible = true
	_ = app_harness_describe(&h)
	for action in ([]string{ACTION_PINNED_MOVE_DOWN, ACTION_PINNED_MOVE_UP, ACTION_PINNED_REMOVE, ACTION_PINNED_REMOVE, ACTION_PINNED_TOGGLE}) {
		application_menu_command(h.app, gui.Application_Context(h.ui.runtime), action_id_for(action))
		_ = app_harness_describe(&h)
		_ = app_harness_settle(&h, action)
	}

	screen_key(&h, "search", .Workspace_Search)
	screen_type(&h, "search", "result")
	_ = app_harness_settle(&h, "search")
	screen_key(&h, "search", .Down, 2)
	screen_key(&h, "search result", .Return)
	testing.expect(t, h.app.workspace_search_edit_active, "the selected search result should be editable")
	screen_type(&h, "search result", "y")
	screen_key(&h, "search result", .Escape)
	screen_leave(&h, "search")

	split, found := alicorn.split_state(h.ui.runtime, h.app.workspace_editor_split_node)
	testing.expect(t, found, "the sidebar should be resizable")
	edge := [2]f32{split.bounds.x+split.position, split.bounds.y+split.bounds.h/2}
	screen_drag(&h, "resize the sidebar", edge, edge+{90, 0})
	resized, _ := alicorn.split_state(h.ui.runtime, h.app.workspace_editor_split_node)
	testing.expect(t, resized.position > split.position+40, "dragging the edge should widen the sidebar")
	screen_drag(&h, "resize the sidebar back", edge+{90, 0}, edge)
}

// A command chosen while the window is being described waits for that frame to
// finish. It must then run once, and the window must show its result without
// further input.
@(test)
test_a_command_chosen_while_describing_runs_once :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !screen_open(t, &h) { return }

	// Duplicating a line twice would add two lines.
	screen_focus_editor(&h)
	before, _ := find_document(&h.app.backend.state, h.app.backend.state.active)
	lines := before.line_count
	application_menu_command(h.app, gui.Application_Context(h.ui.runtime), action_id_for(ACTION_VIEW_COMMAND_PALETTE))
	_ = app_harness_describe(&h)
	screen_type(&h, "command palette", "Duplicate Line")
	screen_key(&h, "command palette", .Return)
	after, _ := find_document(&h.app.backend.state, h.app.backend.state.active)
	testing.expect(t, !h.app.command_palette_open && len(h.app.frame_deferred) == 0, "the palette should close and its command should run")
	testing.expectf(t, after.line_count == lines+1, "one line should be duplicated once: %d lines became %d", lines, after.line_count)

	application_menu_command(h.app, gui.Application_Context(h.ui.runtime), action_id_for(ACTION_FILE_QUICK_OPEN))
	_ = app_harness_describe(&h)
	_ = app_harness_settle(&h, "quick open")
	screen_type(&h, "quick open", "other")
	documents := len(h.app.backend.state.documents)
	screen_key(&h, "quick open", .Return)
	opened, _ := find_document(&h.app.backend.state, h.app.backend.state.active)
	testing.expect(t, !h.app.quick_open.open && len(h.app.frame_deferred) == 0, "Quick Open should close and open its file")
	testing.expect(t, len(h.app.backend.state.documents) == documents+1 && strings.contains(opened.path, "other.md"), "the file should be opened once")

	// Choosing another tab queues the change of document.
	tab: alicorn.Semantic_ID
	snapshot := alicorn.semantic_snapshot(h.ui.runtime)
	for node in snapshot.nodes {
		if node.role == .Tab && node.label == "sample.go" { tab = node.id }
	}
	alicorn.semantic_snapshot_destroy(&snapshot)
	screen_step(&h, "choose a tab", {kind=.Semantic_Action, semantic_id=tab, semantic_action=.Select})
	selected, _ := find_document(&h.app.backend.state, h.app.backend.state.active)
	testing.expect(t, len(h.app.frame_deferred) == 0 && strings.contains(selected.path, "sample.go"), "the chosen tab's document should be active")
}
