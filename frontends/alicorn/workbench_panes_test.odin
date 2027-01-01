package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import alicorn "alicorn:runtime"
import "alicorn:testui"

@(test)
test_pane_tree_commands :: proc(t: ^testing.T) {
	model: Workbench_Model
	if !workbench_model_init(&model) { testing.fail(t); return }
	defer workbench_model_destroy(&model)
	window_id, a, _ := workbench_model_window_add(&model)
	window := &model.windows[0]
	views: [4]View_ID
	for &view, index in views {
		view, _ = workbench_model_view_add(&model, window_id, a, .Editor, {kind=.Document, id=fmt.tprintf("doc%d", index)})
	}
	b, _ := workbench_model_view_move_beside(&model, window_id, views[1], a, .Right)
	c, _ := workbench_model_view_move_beside(&model, window_id, views[2], b, .Down)
	d, _ := workbench_model_view_move_beside(&model, window_id, views[3], a, .Left)
	//  d | a | b
	//        | c
	testing.expect(t, workbench_state_valid(window) && len(window.groups) == 4, "four panes")
	expect :: proc(t: ^testing.T, window: ^Workbench_State, from: Pane_Group_ID, direction: Pane_Direction, want: Pane_Group_ID, loc := #caller_location) {
		got := workbench_group_neighbor(window, from, direction)
		testing.expectf(t, got == want, "%v of pane %d is %d, not %d", direction, from, want, got, loc=loc)
	}
	expect(t, window, a, .Left, d)
	expect(t, window, d, .Right, a)
	expect(t, window, d, .Left, 0)
	expect(t, window, b, .Down, c)
	expect(t, window, c, .Up, b)
	expect(t, window, c, .Left, a)

	testing.expect(t, workbench_panes_even_out(window), "even out")
	rects := workbench_group_rects(window)
	for rect in rects { testing.expectf(t, abs(rect.w-1.0/3) < 0.001, "pane %d is %v wide", rect.group_id, rect.w) }
	width :: proc(window: ^Workbench_State, id: Pane_Group_ID) -> f32 {
		for rect in workbench_group_rects(window) { if rect.group_id == id { return rect.w } }
		return 0
	}
	for id in ([]Pane_Group_ID{d, b}) {
		before := width(window, id)
		testing.expect(t, workbench_group_resize(window, id, .Horizontal, 0.05) && width(window, id) > before, "wider is wider on either side of a divider")
	}
	testing.expect(t, !workbench_group_resize(window, a, .Vertical, 0.05), "a pane with nothing above or below has no height to change")
	testing.expect(t, workbench_groups_swap(window, d, c) && workbench_state_valid(window), "swap")
	expect(t, window, b, .Down, d)

	// The only view of a pane can move to the edge of another.
	moved, ok := workbench_model_view_move_beside(&model, window_id, views[1], a, .Up)
	testing.expect(t, ok && workbench_state_valid(window) && len(window.groups) == 4, "the pane it left closes")
	expect(t, window, a, .Up, moved)
	_, alone := workbench_model_view_move_beside(&model, window_id, views[1], moved, .Left)
	testing.expect(t, !alone, "a pane is not split off from itself")
}

@(private="file")
panes_open :: proc(t: ^testing.T, h: ^App_Harness, files: []string) -> bool {
	lines := strings.builder_make(context.temp_allocator)
	for index in 0..<200 { fmt.sbprintf(&lines, "line %d\n", index) }
	contents := make([dynamic]App_Harness_File, context.temp_allocator)
	for name in files { append(&contents, App_Harness_File{name, strings.to_string(lines)}) }
	if !app_harness_open(h, t, contents[:]) { return false }
	h.app.window_chrome_metrics = {header={0, 0, 1200, SCRATCHPAD_CONTENT_TITLEBAR_HEIGHT}, content_start_x=80, content_end_x=1056, display_scale=1}
	for name in files {
		if !app_harness_open_file(h, name) { return false }
		// A preview gives its tab to the next file.
		if !floating_window_pin_preview(h.app, h.ui.runtime, h.app.backend.state.active) { return false }
	}
	_ = alicorn.focus(h.ui.runtime, h.app.editor_scroll_owner)
	return app_harness_describe(h) && app_harness_settle(h, "open")
}

@(private="file")
panes_step :: proc(h: ^App_Harness, what: string, input: testui.Input) {
	status := testui.step(&h.ui, input)
	if status == .Did_Not_Stabilize { status = testui.wake(&h.ui) }
	testing.expectf(h.t, status == .Ok, "%s: %v (%s)", what, status, testui.last_turn_diagnostic(&h.ui))
	_ = app_harness_settle(h, what, quiet=20*time.Millisecond)
}

@(private="file")
panes_command :: proc(h: ^App_Harness, action: string) {
	status := testui.choose_menu(&h.ui, action_id_for(action))
	if status == .Did_Not_Stabilize { status = testui.wake(&h.ui) }
	testing.expectf(h.t, status == .Ok, "%s: %v (%s)", action, status, testui.last_turn_diagnostic(&h.ui))
	_ = app_harness_settle(h, action, quiet=20*time.Millisecond)
}

@(private="file")
panes_type :: proc(h: ^App_Harness, text: string) {
	for index in 0..<len(text) { panes_step(h, "type", {kind=.Text_Commit, text=text[index:index+1]}) }
}

@(private="file")
panes_views :: proc(h: ^App_Harness, document_id: string) -> (current, other: ^Editor_View_State) {
	for &view in h.app.editor_views {
		if view.document_id != document_id { continue }
		if view.focused { current = &view } else { other = &view }
	}
	return
}

// panes_text is the first line a view holds of the current revision.
@(private="file")
panes_text :: proc(h: ^App_Harness, view: ^Editor_View_State, revision: u64) -> string {
	for window in ([3]^Editor_Window{&view.source_window, &view.optimistic_window, &h.app.editor_window}) {
		if window == &h.app.editor_window && !view.focused { continue }
		if window.document_id == "" || window.editor_revision != revision { continue }
		if line, found := editor_window_line(window, 0); found { return string(window.source[line.source_start-window.start_byte:line.source_end-window.start_byte]) }
	}
	return ""
}

@(private="file")
find_workbench_view :: proc(window: ^Workbench_State, document_id: string) -> (Workbench_View, bool) {
	for view in window.views { if view.resource.id == document_id { return view, true } }
	return {}, false
}

@(private="file")
panes_group_bounds :: proc(h: ^App_Harness, group_id: Pane_Group_ID) -> alicorn.Rect {
	node, _ := alicorn.node_by_key(h.ui.runtime, alicorn.key_string(fmt.tprintf("workbench-group-%d", u64(group_id))), .Container)
	info, _ := alicorn.node_info(h.ui.runtime, node)
	return info.bounds
}

@(private="file")
panes_click :: proc(h: ^App_Harness, x, y: f32) {
	status := testui.click_at(&h.ui, x, y)
	testing.expectf(h.t, status == .Ok, "click: %v (%s)", status, testui.last_turn_diagnostic(&h.ui))
	_ = app_harness_settle(h, "click", quiet=20*time.Millisecond)
}

@(test)
test_one_document_in_two_panes :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !panes_open(t, &h, {"a.txt"}) { return }
	document_id := strings.clone(h.app.backend.state.active, context.temp_allocator)
	panes_step(&h, "scroll", {kind=.Scroll, scroll={x=700, y=400, delta_y=-10}})
	first, _ := panes_views(&h, document_id)
	first.caret_byte, first.selection_anchor = 40, 40
	scrolled := first.scroll_y
	testing.expect(t, scrolled > 0, "the first view should be scrolled")

	panes_command(&h, ACTION_PANE_SPLIT_RIGHT)
	window := app_workbench_window(h.app)
	if !testing.expect(t, len(window.groups) == 2 && workbench_state_valid(window), "splitting makes a second pane") { return }
	current, other := panes_views(&h, document_id)
	if !testing.expect(t, current != nil && other != nil, "both panes show the document") { return }
	testing.expectf(t, current.scroll_y == scrolled && other.scroll_y == scrolled, "both start where the first was: %v and %v, not %v", current.scroll_y, other.scroll_y, scrolled)
	testing.expect(t, alicorn.focused_node(h.ui.runtime) == h.app.editor_scroll_owner && h.app.editor_scroll_owner != 0, "the new pane takes the focus")
	testing.expect(t, len(h.app.editor_panes) == 1 && len(h.app.editor_panes[0].surface.editor_row_targets) > 0, "the other pane shows its text")

	// Typing above the other caret carries it along.
	current.caret_byte, current.selection_anchor = 0, 0
	other.caret_byte, other.selection_anchor = 40, 40
	_ = app_harness_describe(&h)
	panes_type(&h, "new ")
	_ = app_harness_settle(&h, "typed")
	current, other = panes_views(&h, document_id)
	testing.expectf(t, current.caret_byte == 4 && other.caret_byte == 44, "carets at %d and %d", current.caret_byte, other.caret_byte)
	document, _ := find_document(&h.app.backend.state, document_id)
	testing.expectf(t, panes_text(&h, other, document.editor_revision) == "new line 0", "the other pane shows %q", panes_text(&h, other, document.editor_revision))

	// Undo in the other pane takes back what was typed in this one.
	panes_command(&h, ACTION_PANE_FOCUS_LEFT)
	now, _ := panes_views(&h, document_id)
	testing.expect(t, now.caret_byte == 44, "the focus moved to the other view")
	panes_command(&h, ACTION_EDIT_UNDO)
	_ = app_harness_settle(&h, "undo")
	now, other = panes_views(&h, document_id)
	document, _ = find_document(&h.app.backend.state, document_id)
	testing.expectf(t, panes_text(&h, other, document.editor_revision) == "line 0" && panes_text(&h, now, document.editor_revision) == "line 0",
		"undo shows in both: %q and %q", panes_text(&h, now, document.editor_revision), panes_text(&h, other, document.editor_revision))
	testing.expect(t, h.app.error_message == "", h.app.error_message)

	// A command from the palette leaves the focus where it put it.
	panes_command(&h, ACTION_VIEW_COMMAND_PALETTE)
	for letter in ([]string{"s", "p", "l", "i", "t", " ", "d", "o", "w", "n"}) { panes_step(&h, "palette", {kind=.Text_Commit, text=letter}) }
	source := app_workbench_window(h.app).focused_group_id
	panes_step(&h, "palette", {kind=.Key, key=.Return})
	window = app_workbench_window(h.app)
	testing.expect(t, len(window.groups) == 3 && workbench_group_neighbor(window, window.focused_group_id, .Up) == source, "the palette's split focuses the new pane")
	testing.expect(t, alicorn.focused_node(h.ui.runtime) == h.app.editor_scroll_owner, "and its editor has the keys")
	panes_command(&h, ACTION_DOCUMENT_CLOSE)

	// Closing one view leaves the document open.
	panes_command(&h, ACTION_DOCUMENT_CLOSE)
	testing.expect(t, len(app_workbench_window(h.app).groups) == 1 && document_is_open(&h.app.backend.state, document_id), "the document outlives one view")
	_, gone := panes_views(&h, document_id)
	testing.expect(t, gone == nil && len(h.app.editor_panes) == 0, "the closed view leaves nothing behind")
	app_harness_expect_idle(&h, "after closing a pane")
	panes_command(&h, ACTION_DOCUMENT_CLOSE)
	testing.expect(t, h.app.close_document_id == document_id || !document_is_open(&h.app.backend.state, document_id), "the last view closes the document, or asks")
}

@(test)
test_two_documents_side_by_side :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !panes_open(t, &h, {"a.txt", "b.txt"}) { return }
	b := strings.clone(h.app.backend.state.active, context.temp_allocator)
	panes_command(&h, ACTION_PANE_MOVE_RIGHT)
	window := app_workbench_window(h.app)
	if !testing.expect(t, len(window.groups) == 2, "moving right with no pane there makes one") { return }
	left := workbench_group_neighbor(window, window.focused_group_id, .Left)
	right := window.focused_group_id
	left_view, _ := workbench_group_active_view(window, left)
	a := strings.clone(left_view.resource.id, context.temp_allocator)
	testing.expect(t, a != b && h.app.backend.state.active == b, "each pane has its own file")
	app_harness_expect_idle(&h, "two panes at rest")

	// Scrolling a pane that is not focused scrolls it alone.
	left_bounds := panes_group_bounds(&h, left)
	right_index := editor_view_find(h.app.editor_views[:], b)
	panes_step(&h, "scroll the other pane", {kind=.Scroll, scroll={x=left_bounds.x+120, y=left_bounds.y+200, delta_y=-6}})
	left_index := editor_view_find(h.app.editor_views[:], a)
	testing.expect(t, h.app.editor_views[left_index].scroll_y > 0 && h.app.editor_views[right_index].scroll_y == 0, "only the pane under the pointer scrolls")
	testing.expect(t, window.focused_group_id == right && h.app.backend.state.active == b, "scrolling does not take the focus")

	// One press chooses the pane and places the caret in it.
	panes_click(&h, left_bounds.x+120, left_bounds.y+200)
	testing.expect(t, window.focused_group_id == left && h.app.backend.state.active == a, "a press makes its pane the current one")
	testing.expect(t, h.app.editor_views[left_index].caret_byte > 0, "the same press places the caret")
	testing.expect(t, h.app.editor_views[left_index].scroll_y > 0, "choosing a pane does not scroll it")
	panes_type(&h, "x")
	_ = app_harness_settle(&h, "typed")
	document_a, _ := find_document(&h.app.backend.state, a)
	document_b, _ := find_document(&h.app.backend.state, b)
	testing.expect(t, document_a.dirty && !document_b.dirty, "typing goes to the pane that was pressed")

	// Zoom, and back.
	panes_command(&h, ACTION_PANE_ZOOM)
	testing.expect(t, window.zoomed_group_id == left && panes_group_bounds(&h, left).w > left_bounds.w*1.5, "zoom gives a pane the whole window")
	panes_command(&h, ACTION_PANE_FOCUS_RIGHT)
	testing.expect(t, window.zoomed_group_id == 0 && window.focused_group_id == right, "walking to a covered pane shows it")
	testing.expect(t, h.app.editor_views[editor_view_find(h.app.editor_views[:], a)].scroll_y > 0, "zooming keeps a pane's place")

	// Opening a file in a pane takes the keys along to the file's own editor.
	path := fmt.tprintf("%s/c.txt", h.workspace)
	testing.expect(t, os.write_entire_file(path, transmute([]byte)string("third\n")) == nil, "write a third file")
	panes_command(&h, ACTION_PANE_FOCUS_RIGHT)
	_ = alicorn.focus(h.ui.runtime, h.app.editor_scroll_owner)
	quick_open_open_path(h.app, h.ui.runtime, path)
	_ = app_harness_describe(&h) && app_harness_settle(&h, "opened")
	opened, _ := workbench_group_active_view(window, right)
	beside, _ := find_workbench_view(window, h.app.backend.state.active)
	for view in window.views { testing.expect(t, view.group_id != right || view.id == opened.id || view.tab_order < beside.tab_order, "a new tab goes last") }
	testing.expect(t, window.focused_group_id == right && opened.resource.id == h.app.backend.state.active && opened.resource.id != b, "a file opens in the pane with the keys")
	testing.expect(t, h.app.editor_scroll_owner != 0 && alicorn.focused_node(h.ui.runtime) == h.app.editor_scroll_owner, "and has the keys itself")
	panes_command(&h, ACTION_DOCUMENT_CLOSE)
	testing.expect(t, h.app.backend.state.active == b && alicorn.focused_node(h.ui.runtime) == h.app.editor_scroll_owner, "closing it gives them back")

	// Dividers follow commands.
	before := panes_group_bounds(&h, right).w
	panes_command(&h, ACTION_PANE_WIDER)
	testing.expectf(t, panes_group_bounds(&h, right).w > before+10, "wider: %v became %v", before, panes_group_bounds(&h, right).w)
	panes_command(&h, ACTION_PANE_EVEN_OUT)
	testing.expect(t, abs(panes_group_bounds(&h, right).w-panes_group_bounds(&h, left).w) < 14, "even out makes them equal")

	// Undo walks back to one pane, redo to two.
	for _ in 0..<8 { if len(app_workbench_window(h.app).groups) > 1 { panes_command(&h, ACTION_PANE_LAYOUT_UNDO) } }
	window = app_workbench_window(h.app)
	testing.expect(t, len(window.groups) == 1 && workbench_state_valid(window), "undo joins the panes again")
	testing.expect(t, document_is_open(&h.app.backend.state, a) && document_is_open(&h.app.backend.state, b), "both files stay open")
	kept, _ := find_document(&h.app.backend.state, a)
	testing.expect(t, kept.dirty, "layout undo is not text undo")
	panes_command(&h, ACTION_PANE_LAYOUT_REDO)
	testing.expect(t, len(app_workbench_window(h.app).groups) == 2, "redo splits them again")
	testing.expect(t, h.app.error_message == "", h.app.error_message)
}

@(test)
test_dropping_a_tab_on_an_edge_splits :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !panes_open(t, &h, {"a.txt", "b.txt"}) { return }
	b := strings.clone(h.app.backend.state.active, context.temp_allocator)
	from: [2]f32
	snapshot := alicorn.semantic_snapshot(h.ui.runtime)
	for node in snapshot.nodes { if node.id == document_tab_semantic_id(b) { from = {node.bounds.x+20, node.bounds.y+node.bounds.h/2} } }
	alicorn.semantic_snapshot_destroy(&snapshot)
	if !testing.expect(t, from != {}, "the tab should be on screen") { return }
	pane := panes_group_bounds(&h, app_workbench_window(h.app).focused_group_id)
	to := [2]f32{pane.x+pane.w*0.5, pane.y+pane.h-20}
	button := alicorn.POINTER_BUTTON_PRIMARY
	panes_step(&h, "press", {kind=.Pointer, pointer={kind=.Down, x=from.x, y=from.y, button=button, click_count=1}})
	for index in 1..=6 {
		at := from+(to-from)*f32(index)/6
		panes_step(&h, "drag", {kind=.Pointer, pointer={kind=.Move, x=at.x, y=at.y, button=button}})
	}
	panes_step(&h, "hover", {kind=.Pointer, pointer={kind=.Move, x=to.x+1, y=to.y, button=button}})
	_, direction, edge := workbench_edge_from_semantic_id(h.app.workspace_drag_target)
	testing.expectf(t, edge && direction == .Down, "the lower edge should be the target, not %v", h.app.workspace_drag_target)
	panes_step(&h, "drop", {kind=.Pointer, pointer={kind=.Up, x=to.x+1, y=to.y, button=button, click_count=1}})
	window := app_workbench_window(h.app)
	if !testing.expect(t, len(window.groups) == 2, "the drop splits the pane") { return }
	view, _ := workbench_group_active_view(window, window.focused_group_id)
	testing.expect(t, view.resource.id == b && workbench_group_neighbor(window, window.focused_group_id, .Up) != 0, "the tab is in the lower pane")
}

@(test)
test_arrangements_come_back_as_they_were_left :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !panes_open(t, &h, {"a.txt", "b.txt"}) { return }
	documents := len(h.app.backend.state.documents)
	panes_command(&h, ACTION_PANE_SPLIT_DOWN)
	panes_command(&h, ACTION_PANE_ARRANGE_GIT)
	window := app_workbench_window(h.app)
	history, history_group := app_workbench_group_find_view_kind(h.app, .History)
	diff, diff_group := app_workbench_group_find_view_kind(h.app, .Diff)
	testing.expect(t, history != 0 && diff != 0 && history_group != diff_group && len(window.groups) == 3, "Git shows files, history and a diff")
	panes_command(&h, ACTION_PANE_ARRANGE_CODE)
	history, _ = app_workbench_group_find_view_kind(h.app, .History)
	testing.expect(t, history == 0 && len(app_workbench_window(h.app).groups) == 1, "Code shows files")
	panes_command(&h, ACTION_PANE_SPLIT_RIGHT)
	panes_command(&h, ACTION_PANE_ARRANGE_REVIEW)
	view, _ := app_workbench_active_view(h.app)
	testing.expect(t, view.kind == .Diff, "Review leads with the diff")
	panes_command(&h, ACTION_PANE_ARRANGE_CODE)
	testing.expect(t, len(app_workbench_window(h.app).groups) == 2, "Code comes back split, as it was left")
	panes_command(&h, ACTION_PANE_ARRANGE_RESET)
	testing.expect(t, len(app_workbench_window(h.app).groups) == 1, "reset gives the arrangement it starts with")
	testing.expect(t, len(h.app.backend.state.documents) == documents && workbench_state_valid(app_workbench_window(h.app)), "no file was opened or closed")
}

@(test)
test_closing_a_terminal_tab_keeps_its_session :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !panes_open(t, &h, {"a.txt"}) { return }
	// A session without a shell, so the test needs no worker. It counts as running.
	first := scratchpad_terminal_create(h.app, start=false)
	first.finished, first.started = false, true
	window := app_workbench_window(h.app)
	testing.expect(t, terminal_session_show(h.app, h.ui.runtime, first, window.focused_group_id, Pane_Direction.Down), "show")
	_ = app_harness_describe(&h)
	view := scratchpad_terminal_view(h.app, first.session_id)
	testing.expect(t, view != 0 && len(app_workbench_window(h.app).groups) == 2, "the terminal has a pane")
	panes_command(&h, ACTION_DOCUMENT_CLOSE)
	testing.expect(t, scratchpad_terminal_view(h.app, first.session_id) == 0 && len(h.app.terminals) == 1 && scratchpad_terminal_hidden_count(h.app) == 1, "closing the tab hides the session")
	testing.expect(t, h.app.editor_scroll_owner != 0 && alicorn.focused_node(h.ui.runtime) == h.app.editor_scroll_owner, "and the editor gets the keys")
	panes_command(&h, ACTION_TERMINAL_SHOW_HIDDEN)
	testing.expect(t, scratchpad_terminal_view(h.app, first.session_id) != 0 && scratchpad_terminal_hidden_count(h.app) == 0, "and it can be shown again")
	panes_command(&h, ACTION_PANE_LAYOUT_UNDO)
	testing.expect(t, scratchpad_terminal_view(h.app, first.session_id) == 0 && len(h.app.terminals) == 1, "undoing the layout ends no shell")
	testing.expect(t, scratchpad_terminal_hidden_count(h.app) == 1, "a session that undo took off the screen is hidden")
	first.finished = true
	first.hidden = true
	_ = app_harness_describe(&h)
	testing.expect(t, len(h.app.terminals) == 0, "a hidden session whose shell has ended goes")
}

@(test)
test_code_lines_in_a_narrow_markdown_pane_take_one_row :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"a.md", "# Notes\n\n```sh\n./tools/alicorn.sh run with several more words that do not fit in a pane as narrow as this\n```\n"}}) { return }
	if !app_harness_open_file(&h, "a.md") { return }
	view, _ := app_workbench_current_editor(h.app)
	for _ in 0..<5 {
		if !app_harness_describe(&h) || !app_harness_settle(&h, "parsed") { return }
	}
	state := &h.app.editor_views[editor_view_find_by_id(h.app.editor_views[:], u64(view.id))]
	code := alicorn.virtual_list_height_index_item_height(&state.wrap_height_index, 3)
	plain := alicorn.virtual_list_height_index_item_height(&state.wrap_height_index, 1)
	testing.expectf(t, code == plain, "a code line does not wrap, so its row is %v tall, not %v", plain, code)
}
