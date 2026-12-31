package terminal_view

import "core:testing"
import "core:strings"
import alicorn "alicorn:runtime"
import testui "alicorn:testui"
import ui "alicorn:ui"

FRAME_001_BYTES := #load("../examples/terminal_viewer/fixtures/frame_001.tvs")
FRAME_002_BYTES := #load("../examples/terminal_viewer/fixtures/frame_002.tvs")

@(test)
test_decode_recorded_tvs1_and_omitted_empty_rows :: proc(t: ^testing.T) {
	snapshot, err := decode_tvs1(FRAME_001_BYTES[:])
	if !testing.expect(t, err == .None, "the recorded TVS1 fixture should decode") { return }
	testing.expect(t, snapshot.cols == 36 && snapshot.rows == 6 && snapshot.cursor_x == 13 && snapshot.cursor_y == 2,
		"dimensions and cursor should be read from their documented little-endian fields")
	testing.expect(t, snapshot.flags&TVS1_FLAG_CURSOR_VISIBLE != 0 && snapshot.scrollback_rows == 18,
		"the fixture should preserve the cursor flag and scrollback count")
	testing.expect(t, snapshot.text == "$ alikit demo --recorded\nAlicorn terminal view\nUTF-8: λ / 界 / é\nstatus: waiting",
		"the UTF-8 viewport payload should remain intact")
	line, line_ok := row_text(snapshot, 2)
	empty, empty_ok := row_text(snapshot, 5)
	testing.expect(t, line_ok && line == "UTF-8: λ / 界 / é" && empty_ok && empty == "",
		"viewport row lookup should preserve Unicode and supply omitted trailing empty rows")
}

@(test)
test_decode_tvs1_rejects_bad_envelopes_and_encoding :: proc(t: ^testing.T) {
	short, short_error := decode_tvs1(FRAME_001_BYTES[:TVS1_HEADER_SIZE-1])
	_ = short
	testing.expect(t, short_error == .Header_Too_Short, "a short header should be rejected")

	bad_magic := make([]u8, len(FRAME_001_BYTES), context.temp_allocator)
	copy(bad_magic, FRAME_001_BYTES[:])
	bad_magic[0] = 'X'
	_, magic_error := decode_tvs1(bad_magic)
	testing.expect(t, magic_error == .Bad_Magic, "unknown snapshot magic should be rejected")

	bad_length := make([]u8, len(FRAME_001_BYTES), context.temp_allocator)
	copy(bad_length, FRAME_001_BYTES[:])
	bad_length[20] = 0
	_, length_error := decode_tvs1(bad_length)
	testing.expect(t, length_error == .Text_Length_Mismatch, "a payload length mismatch should be rejected")

	bad_utf8 := make([]u8, len(FRAME_001_BYTES), context.temp_allocator)
	copy(bad_utf8, FRAME_001_BYTES[:])
	bad_utf8[len(bad_utf8)-1] = 0xff
	_, utf8_error := decode_tvs1(bad_utf8)
	testing.expect(t, utf8_error == .Invalid_UTF8, "malformed UTF-8 should be rejected instead of repaired")
}

@(test)
test_diff_rows_reports_only_changed_viewport_text :: proc(t: ^testing.T) {
	previous, previous_error := decode_tvs1(FRAME_001_BYTES[:])
	next, next_error := decode_tvs1(FRAME_002_BYTES[:])
	if !testing.expect(t, previous_error == .None && next_error == .None, "both recorded frames should decode") { return }
	updates: [2]Row_Update
	diff := diff_rows(previous, next, updates[:])
	testing.expect(t, diff.changed_rows == 1 && diff.written_rows == 1 && !diff.full_refresh && diff.metadata_changed,
		"a one-line output update should retain row-local damage and report the moved terminal cursor")
	testing.expect(t, updates[0].row == 3 && updates[0].text == "status: ready",
		"the incremental update should identify only the changed logical row")

	changed_dimensions := next
	changed_dimensions.cols += 1
	dimension_diff := diff_rows(previous, changed_dimensions, updates[:])
	testing.expect(t, dimension_diff.full_refresh && dimension_diff.metadata_changed,
		"a resize should request a full viewport refresh")
}

Terminal_View_Test_App :: struct {
	snapshot: Snapshot,
	state:    State,
	options:  Options,
}

terminal_view_test_render :: proc(app: ^Terminal_View_Test_App, ctx: ^ui.UI) {
	if ui.column(ctx, key=ui.key_string("terminal-view-test-root"), width=-1, height=-1, grow=1, padding=8, gap=4) {
		_ = build(ctx, &app.state, app.snapshot, ui.key_string("terminal-view-test-instance"), app.options)
	}
}

@(test)
test_recorded_viewer_keys_move_selection_by_default :: proc(t: ^testing.T) {
	snapshot, err := decode_tvs1(FRAME_001_BYTES[:])
	if !testing.expect(t, err == .None, "the recorded terminal fixture should decode") { return }
	app := Terminal_View_Test_App{snapshot=snapshot}
	handle, status := testui.open(&app, terminal_view_test_render, width=560, height=280)
	if !testing.expect(t, status == .Ok, "the recorded viewer should open") {
		if handle.runtime != nil { testui.close(&handle) }
		return
	}
	defer testui.close(&handle)
	if !testing.expect(t, alicorn.focus(handle.runtime, app.state.scroll_node),
		"the recorded viewport should accept keyboard focus") { return }
	status = testui.step(&handle, testui.Input{kind=.Key, key=.Down})
	testing.expect(t, status == .Ok && app.state.selection_valid && app.state.selection.focus.row == 1,
		"the default recorded mode should keep arrow-key row selection")
}

@(test)
test_interactive_input_registers_generic_text_target_and_leaves_shell_keys_unclaimed :: proc(t: ^testing.T) {
	snapshot, err := decode_tvs1(FRAME_001_BYTES[:])
	if !testing.expect(t, err == .None, "the interactive terminal fixture should decode") { return }
	app := Terminal_View_Test_App{
		snapshot=snapshot,
		options=Options{interactive_input=true, accessible_label="Interactive terminal"},
	}
	handle, status := testui.open(&app, terminal_view_test_render, width=560, height=280)
	if !testing.expect(t, status == .Ok, "the interactive viewport should open") {
		if handle.runtime != nil { testui.close(&handle) }
		return
	}
	defer testui.close(&handle)
	info, found := alicorn.node_info(handle.runtime, app.state.scroll_node)
	if !testing.expect(t, found && info.text_input_target && info.focusable,
		"interactive mode should register the viewport as a generic text-input target") { return }
	if !testing.expect(t, alicorn.focus(handle.runtime, app.state.scroll_node),
		"the interactive viewport should accept keyboard focus") { return }
	status = testui.step(&handle, testui.Input{kind=.Key, key=.Down})
	testing.expect(t, status == .Ok && !app.state.selection_valid,
		"interactive mode should leave shell arrow keys out of the viewer's selection scope")
}

@(test)
test_cursor_metadata_and_row_presentation_follow_snapshot :: proc(t: ^testing.T) {
	first, first_error := decode_tvs1(FRAME_001_BYTES[:])
	second, second_error := decode_tvs1(FRAME_002_BYTES[:])
	if !testing.expect(t, first_error == .None && second_error == .None, "both cursor frames should decode") { return }
	app := Terminal_View_Test_App{snapshot=first}
	handle, status := testui.open(&app, terminal_view_test_render, width=560, height=280)
	if !testing.expect(t, status == .Ok, "the cursor fixture should open in TestUI") {
		if handle.runtime != nil { testui.close(&handle) }
		return
	}
	defer testui.close(&handle)

	first_cursor_row, first_found := alicorn.node_by_key(handle.runtime, alicorn.key_u64(0x10002), .Container)
	first_other_row, other_found := alicorn.node_by_key(handle.runtime, alicorn.key_u64(0x10003), .Container)
	first_cursor_presentation, cursor_presentation_found := alicorn.node_presentation(handle.runtime, first_cursor_row)
	first_other_presentation, other_presentation_found := alicorn.node_presentation(handle.runtime, first_other_row)
	status_node, status_found := alicorn.node_by_key(handle.runtime, alicorn.key_string("terminal-view-status"), .Text)
	status_presentation, status_presentation_found := alicorn.node_presentation(handle.runtime, status_node)
	testing.expect(t, first_found && other_found && cursor_presentation_found && other_presentation_found &&
		first_cursor_presentation.paints_background && first_other_presentation.paints_background &&
		first_cursor_presentation.color != first_other_presentation.color,
		"the visible terminal cursor should highlight its reported row without implying a glyph column")
	testing.expect(t, status_found && status_presentation_found &&
		strings.contains(status_presentation.text, "column 14, row 3") &&
		strings.contains(status_presentation.text, "scrollback 18 rows (count only)"),
		"the status text should expose the cursor coordinates and the scrollback count")

	app.snapshot = second
	alicorn.invalidate_root(handle.runtime, "recorded terminal cursor frame changed")
	testing.expect(t, testui.describe_once(&handle), "a new recorded snapshot should describe once")
	second_cursor_row, second_found := alicorn.node_by_key(handle.runtime, alicorn.key_u64(0x10003), .Container)
	second_other_row, second_other_found := alicorn.node_by_key(handle.runtime, alicorn.key_u64(0x10002), .Container)
	second_cursor_presentation, second_cursor_presentation_found := alicorn.node_presentation(handle.runtime, second_cursor_row)
	second_other_presentation, second_other_presentation_found := alicorn.node_presentation(handle.runtime, second_other_row)
	status_presentation, status_presentation_found = alicorn.node_presentation(handle.runtime, status_node)
	testing.expectf(t, second_found && second_other_found && second_cursor_presentation_found && second_other_presentation_found &&
		second_cursor_presentation.color != second_other_presentation.color && status_presentation_found &&
		strings.contains(status_presentation.text, "column 8, row 4"),
		"cursor update should follow frame 2 (found=%v/%v paint=%v/%v status_found=%v status=%s)",
		second_found, second_other_found, second_cursor_presentation_found, second_other_presentation_found,
		status_presentation_found, status_presentation.text)
}

@(test)
test_new_snapshot_reuses_unchanged_row_and_updates_changed_row_in_place :: proc(t: ^testing.T) {
	first, first_error := decode_tvs1(FRAME_001_BYTES[:])
	second, second_error := decode_tvs1(FRAME_002_BYTES[:])
	if !testing.expect(t, first_error == .None && second_error == .None, "both incremental frames should decode") { return }
	app := Terminal_View_Test_App{snapshot=first}
	handle, status := testui.open(&app, terminal_view_test_render, width=560, height=280)
	if !testing.expect(t, status == .Ok, "the incremental fixture should open in TestUI") {
		if handle.runtime != nil { testui.close(&handle) }
		return
	}
	defer testui.close(&handle)

	unchanged_before, unchanged_found := alicorn.node_by_key(handle.runtime, alicorn.key_u64(1), .Text)
	changed_before, changed_found := alicorn.node_by_key(handle.runtime, alicorn.key_u64(4), .Text)
	unchanged_presentation, unchanged_presentation_found := alicorn.node_presentation(handle.runtime, unchanged_before)
	changed_presentation, changed_presentation_found := alicorn.node_presentation(handle.runtime, changed_before)
	if !testing.expect(t, unchanged_found && changed_found && unchanged_presentation_found && changed_presentation_found,
		"both fixture rows should be retained before the update") { return }

	app.snapshot = second
	alicorn.invalidate_root(handle.runtime, "recorded terminal row changed")
	if !testing.expect(t, testui.describe_once(&handle), "the next complete snapshot should describe") { return }
	unchanged_after, unchanged_after_found := alicorn.node_by_key(handle.runtime, alicorn.key_u64(1), .Text)
	changed_after, changed_after_found := alicorn.node_by_key(handle.runtime, alicorn.key_u64(4), .Text)
	unchanged_after_presentation, unchanged_after_presentation_found := alicorn.node_presentation(handle.runtime, unchanged_after)
	changed_after_presentation, changed_after_presentation_found := alicorn.node_presentation(handle.runtime, changed_after)
	testing.expect(t, unchanged_after_found && changed_after_found &&
		unchanged_before == unchanged_after && changed_before == changed_after &&
		unchanged_after_presentation_found && changed_after_presentation_found &&
		unchanged_presentation.text == unchanged_after_presentation.text &&
		unchanged_presentation.paint_hash == unchanged_after_presentation.paint_hash &&
		changed_presentation.text == "status: waiting" && changed_after_presentation.text == "status: ready",
		"unchanged row identity and paint should persist while changed row text updates in place")
}

@(test)
test_viewport_scrolls_when_snapshot_rows_exceed_available_height :: proc(t: ^testing.T) {
	snapshot, err := decode_tvs1(FRAME_001_BYTES[:])
	if !testing.expect(t, err == .None, "the scroll fixture should decode") { return }
	app := Terminal_View_Test_App{snapshot=snapshot}
	handle, status := testui.open(&app, terminal_view_test_render, width=560, height=140)
	if !testing.expect(t, status == .Ok, "the short terminal viewport should open in TestUI") {
		if handle.runtime != nil { testui.close(&handle) }
		return
	}
	defer testui.close(&handle)
	before, found := alicorn.node_info(handle.runtime, app.state.scroll_node)
	if !testing.expect(t, found && before.scroll_content_height > before.scroll_viewport_height,
		"the short layout should constrain the six snapshot rows") { return }
	viewport := before.scroll_viewport_bounds
	status = testui.step(&handle, testui.Input{kind=.Scroll,
		scroll=alicorn.Scroll_Event{delta_y=-48, x=viewport.x+20, y=viewport.y+20}})
	after, after_found := alicorn.node_info(handle.runtime, app.state.scroll_node)
	testing.expectf(t, status == .Ok && after_found && after.scroll_offset_y > 0 && app.state.visible_first > 0,
		"wheel input should advance the virtual viewport (status=%v found=%v content=%.1f viewport=%.1f offset=%.1f range=%d..<%d)",
		status, after_found, after.scroll_content_height, after.scroll_viewport_height,
		after.scroll_offset_y, app.state.visible_first, app.state.visible_last)
}

@(test)
test_build_offers_drag_selection_on_utf8_rows :: proc(t: ^testing.T) {
	snapshot, err := decode_tvs1(FRAME_001_BYTES[:])
	if !testing.expect(t, err == .None, "the selection fixture should decode") { return }
	app := Terminal_View_Test_App{snapshot=snapshot, options=Options{interactive_input=true}}
	handle, status := testui.open(&app, terminal_view_test_render, width=560, height=280)
	if !testing.expect(t, status == .Ok, "the terminal viewer should open in TestUI") {
		if handle.runtime != nil { testui.close(&handle) }
		return
	}
	defer testui.close(&handle)

	row_group := testui.find(&handle, testui.Query{role=.Group, name="terminal row 1", match_role=true, match_name=true})
	row_button := testui.find(&handle, testui.Query{role=.Button, name="terminal row 1", match_role=true, match_name=true})
	testing.expect(t, row_group.match == .Unique && row_button.match == .None,
		"the pointer hit owner should be exposed as a non-activatable Group, not a Button")
	testui.destroy_find_result(&row_group)
	testui.destroy_find_result(&row_button)

	row, row_found := alicorn.node_by_key(handle.runtime, alicorn.key_u64(1), .Text)
	row_info, info_found := alicorn.node_info(handle.runtime, row)
	if !testing.expect(t, row_found && info_found, "the first viewport row should be a retained text node") { return }
	x_start := row_info.bounds.x+8
	x_end := row_info.bounds.x+112
	y := row_info.bounds.y+row_info.bounds.h/2
	status = testui.step(&handle, testui.Input{kind=.Pointer,
		pointer=alicorn.Pointer_Event{kind=.Down, x=x_start, y=y, button=alicorn.POINTER_BUTTON_PRIMARY, click_count=1}})
	if !testing.expectf(t, status == .Ok && app.state.drag_active,
		"pointer down should begin a captured text selection (status=%v active=%v valid=%v focus=%v capture=%d owner=%d bounds=%v point=(%.1f,%.1f) hit=%d %s)",
		status, app.state.drag_active, app.state.selection_valid, app.state.selection.focus,
		alicorn.pointer_capture_owner(handle.runtime), app.state.scroll_node,
		row_info.bounds, x_start, y, alicorn.hit_test(handle.runtime, x_start, y),
		testui.last_turn_diagnostic(&handle)) { return }
	status = testui.step(&handle, testui.Input{kind=.Pointer,
		pointer=alicorn.Pointer_Event{kind=.Move, x=x_end, y=y, button=alicorn.POINTER_BUTTON_PRIMARY}})
	if !testing.expect(t, status == .Ok, "captured pointer movement should extend the selection") { return }
	status = testui.step(&handle, testui.Input{kind=.Pointer,
		pointer=alicorn.Pointer_Event{kind=.Up, x=x_end, y=y, button=alicorn.POINTER_BUTTON_PRIMARY}})
	testing.expect(t, status == .Ok && !app.state.drag_active && app.state.selection_valid &&
		app.state.selection.anchor.row == 0 && app.state.selection.focus.row == 0 &&
		app.state.selection.anchor.byte != app.state.selection.focus.byte,
		"releasing the pointer should retain a nonempty row-local UTF-8 selection")
}
