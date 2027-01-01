package terminal_view

import "core:testing"
import alicorn "alicorn:runtime"
import testui "alicorn:testui"
import ui "alicorn:ui"

FRAME_001_BYTES := #load("../examples/terminal_viewer/fixtures/frame_001.tvs")
FRAME_002_BYTES := #load("../examples/terminal_viewer/fixtures/frame_002.tvs")

@(private)
tvs2_test_write_u16_le :: proc(data: []u8, offset: int, value: u16) {
	data[offset] = u8(value)
	data[offset+1] = u8(value >> 8)
}

@(private)
tvs2_test_write_u32_le :: proc(data: []u8, offset: int, value: u32) {
	data[offset] = u8(value)
	data[offset+1] = u8(value >> 8)
	data[offset+2] = u8(value >> 16)
	data[offset+3] = u8(value >> 24)
}

@(private)
tvs2_test_write_cell :: proc(
	data: []u8,
	index: int,
	glyph_offset: u32,
	glyph_len: u16,
	width, attributes: u8,
	foreground_rgba, background_rgba: u32,
) {
	offset := TVS2_HEADER_SIZE+index*TVS2_CELL_RECORD_SIZE
	tvs2_test_write_u32_le(data, offset, glyph_offset)
	tvs2_test_write_u16_le(data, offset+4, glyph_len)
	data[offset+6] = width
	data[offset+7] = attributes
	tvs2_test_write_u32_le(data, offset+8, foreground_rgba)
	tvs2_test_write_u32_le(data, offset+12, background_rgba)
}

@(private)
tvs2_test_frame :: proc() -> []u8 {
	cols, rows := u16(3), u16(2)
	cell_count := u32(cols)*u32(rows)
	glyphs := "A界λz!"
	glyph_start := TVS2_HEADER_SIZE+int(cell_count)*TVS2_CELL_RECORD_SIZE
	data := make([]u8, glyph_start+len(glyphs), context.temp_allocator)
	data[0], data[1], data[2], data[3] = 'T', 'V', 'S', '2'
	tvs2_test_write_u16_le(data, 4, cols)
	tvs2_test_write_u16_le(data, 6, rows)
	tvs2_test_write_u16_le(data, 8, 2)
	tvs2_test_write_u16_le(data, 10, 1)
	data[12] = TVS2_FLAG_ALTERNATE_SCREEN | TVS2_FLAG_CURSOR_VISIBLE | TVS2_FLAG_CURSOR_VIEWPORT_POSITION
	data[13] = u8(Cursor_Shape.Bar)
	tvs2_test_write_u32_le(data, 16, 27)
	tvs2_test_write_u32_le(data, 20, cell_count)
	tvs2_test_write_u32_le(data, 24, u32(len(glyphs)))
	tvs2_test_write_u32_le(data, 28, 0x44332211)
	tvs2_test_write_u32_le(data, 32, 0xffeeddcc)
	tvs2_test_write_u32_le(data, 36, 0xff030201)
	tvs2_test_write_cell(data, 0, 0, 1, 1, TVS2_ATTR_BOLD, 0xff112233, 0xff010203)
	tvs2_test_write_cell(data, 1, 1, 3, 2, TVS2_ATTR_BOLD|TVS2_ATTR_UNDERLINE, 0xffaabbcc, 0xff101112)
	tvs2_test_write_cell(data, 2, 4, 0, 0, TVS2_ATTR_BOLD|TVS2_ATTR_UNDERLINE, 0xffaabbcc, 0xff101112)
	tvs2_test_write_cell(data, 3, 4, 2, 1, TVS2_ATTR_ITALIC|TVS2_ATTR_FAINT, 0xff334455, 0xff202122)
	tvs2_test_write_cell(data, 4, 6, 1, 1, TVS2_ATTR_STRIKETHROUGH|TVS2_ATTR_BLINK|TVS2_ATTR_INVISIBLE, 0xff667788, 0xff303132)
	tvs2_test_write_cell(data, 5, 7, 1, 1, TVS2_ATTR_INVERSE, 0xff99aabb, 0xff404142)
	for i in 0..<len(glyphs) { data[glyph_start+i] = glyphs[i] }
	return data
}

@(test)
test_decode_tvs2_exposes_borrowed_row_major_cells_and_metadata :: proc(t: ^testing.T) {
	data := tvs2_test_frame()
	snapshot, err := decode_tvs2(data)
	if !testing.expect(t, err == .None, "the styled TVS2 frame should decode") { return }
	testing.expect(t, snapshot.format == .TVS2 && snapshot.cols == 3 && snapshot.rows == 2 &&
		snapshot.cursor_x == 2 && snapshot.cursor_y == 1 && snapshot.cursor_shape == .Bar &&
		snapshot.flags == 7 && snapshot.scrollback_rows == 27,
		"TVS2 dimensions, cursor, flags, and scrollback should come from their header fields")
	testing.expect(t, snapshot.cursor_color_rgba == 0x44332211 &&
		snapshot.default_foreground_rgba == 0xffeeddcc && snapshot.default_background_rgba == 0xff030201,
		"packed RGBA header colors should preserve their little-endian integer values")

	first, first_ok := cell_at(snapshot, 0, 0)
	wide, wide_ok := cell_at(snapshot, 0, 1)
	tail, tail_ok := cell_at(snapshot, 0, 2)
	last_row, last_row_ok := cell_at(snapshot, 1, 2)
	testing.expect(t, first_ok && first.glyph == "A" && first.width == 1 &&
		first.attributes == TVS2_ATTR_BOLD && first.foreground_rgba == 0xff112233 &&
		first.background_rgba == 0xff010203,
		"the first cell should expose its borrowed glyph, width, attributes, and colors")
	testing.expect(t, wide_ok && wide.glyph == "界" && wide.width == 2 &&
		wide.attributes == TVS2_ATTR_BOLD|TVS2_ATTR_UNDERLINE && tail_ok && tail.glyph == "" && tail.width == 0,
		"wide glyphs and their styled spacer tails should occupy adjacent row-major cells")
	testing.expect(t, last_row_ok && last_row.glyph == "!" && last_row.attributes == TVS2_ATTR_INVERSE,
		"cell lookup should advance by columns and then continue on the next row")
	_, negative_row_ok := cell_at(snapshot, -1, 0)
	_, outside_col_ok := cell_at(snapshot, 0, 3)
	text_row, text_row_ok := row_text(snapshot, 0)
	_, outside_text_row_ok := row_text(snapshot, 2)
	testing.expect(t, !negative_row_ok && !outside_col_ok && text_row_ok && text_row == "A界" && !outside_text_row_ok,
		"TVS2 row text should preserve graphemes and omit wide-cell spacer tails")

	glyph_start := TVS2_HEADER_SIZE+len(snapshot.cell_records)
	data[glyph_start] = 'B'
	borrowed, borrowed_ok := cell_at(snapshot, 0, 0)
	testing.expect(t, borrowed_ok && borrowed.glyph == "B",
		"cell glyph strings should borrow from the source frame")
}

@(test)
test_decode_tvs2_rejects_bad_envelopes_and_cell_consistency :: proc(t: ^testing.T) {
	data := tvs2_test_frame()
	_, short_error := decode_tvs2(data[:TVS2_HEADER_SIZE-1])
	testing.expect(t, short_error == .Header_Too_Short, "a short TVS2 header should be rejected")

	bad_magic := make([]u8, len(data), context.temp_allocator)
	copy(bad_magic, data)
	bad_magic[0] = 'X'
	_, magic_error := decode_tvs2(bad_magic)
	testing.expect(t, magic_error == .Bad_Magic, "unknown TVS2 magic should be rejected")

	bad_count := make([]u8, len(data), context.temp_allocator)
	copy(bad_count, data)
	tvs2_test_write_u32_le(bad_count, 20, 5)
	_, count_error := decode_tvs2(bad_count)
	testing.expect(t, count_error == .Cell_Count_Mismatch, "cell_count must equal cols times rows")

	_, short_payload_error := decode_tvs2(data[:len(data)-1])
	testing.expect(t, short_payload_error == .Payload_Length_Mismatch,
		"the cell table and glyph blob must occupy the exact remaining payload")

	bad_range := make([]u8, len(data), context.temp_allocator)
	copy(bad_range, data)
	tvs2_test_write_u32_le(bad_range, TVS2_HEADER_SIZE, 0xffffffff)
	_, range_error := decode_tvs2(bad_range)
	testing.expect(t, range_error == .Invalid_Glyph_Range, "glyph offset plus length must stay inside the blob")

	bad_utf8 := make([]u8, len(data), context.temp_allocator)
	copy(bad_utf8, data)
	bad_utf8[TVS2_HEADER_SIZE+6*TVS2_CELL_RECORD_SIZE] = 0xff
	_, utf8_error := decode_tvs2(bad_utf8)
	testing.expect(t, utf8_error == .Invalid_Cell_UTF8, "the glyph blob must contain valid UTF-8")

	bad_width := make([]u8, len(data), context.temp_allocator)
	copy(bad_width, data)
	bad_width[TVS2_HEADER_SIZE+6] = 3
	_, width_error := decode_tvs2(bad_width)
	testing.expect(t, width_error == .Invalid_Cell_Width, "cell widths outside zero through two should be rejected")

	bad_glyph_width := make([]u8, len(data), context.temp_allocator)
	copy(bad_glyph_width, data)
	tvs2_test_write_u16_le(bad_glyph_width, TVS2_HEADER_SIZE+4, 0)
	_, glyph_width_error := decode_tvs2(bad_glyph_width)
	testing.expect(t, glyph_width_error == .Invalid_Cell_Width_Glyph_Mismatch,
		"visible narrow and wide cells require glyph bytes, while spacer tails are empty")

	bad_tail_style := make([]u8, len(data), context.temp_allocator)
	copy(bad_tail_style, data)
	bad_tail_style[TVS2_HEADER_SIZE+2*TVS2_CELL_RECORD_SIZE+7] = TVS2_ATTR_BOLD
	_, tail_style_error := decode_tvs2(bad_tail_style)
	testing.expect(t, tail_style_error == .Invalid_Cell_Layout,
		"a wide cell's spacer tail must follow its lead and retain the same style")

	bad_wide_pair := make([]u8, len(data), context.temp_allocator)
	copy(bad_wide_pair, data)
	bad_wide_pair[TVS2_HEADER_SIZE+2*TVS2_CELL_RECORD_SIZE+6] = 1
	tvs2_test_write_u16_le(bad_wide_pair, TVS2_HEADER_SIZE+2*TVS2_CELL_RECORD_SIZE+4, 2)
	_, wide_pair_error := decode_tvs2(bad_wide_pair)
	testing.expect(t, wide_pair_error == .Invalid_Cell_Layout,
		"a width-two lead must be followed by a spacer tail in the same row")

	bad_cursor := make([]u8, len(data), context.temp_allocator)
	copy(bad_cursor, data)
	tvs2_test_write_u16_le(bad_cursor, 8, 3)
	_, cursor_error := decode_tvs2(bad_cursor)
	testing.expect(t, cursor_error == .Cursor_Out_Of_Bounds,
		"a cursor marked as having viewport coordinates must stay inside the frame")

	bad_shape := make([]u8, len(data), context.temp_allocator)
	copy(bad_shape, data)
	bad_shape[13] = 3
	_, shape_error := decode_tvs2(bad_shape)
	testing.expect(t, shape_error == .Invalid_Cursor_Shape, "unknown cursor shapes should be rejected")
}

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

	styled_before, styled_before_error := decode_tvs2(tvs2_test_frame())
	styled_bytes := tvs2_test_frame()
	styled_bytes[TVS2_HEADER_SIZE+8] = 0x44
	styled_after, styled_after_error := decode_tvs2(styled_bytes)
	if !testing.expect(t, styled_before_error == .None && styled_after_error == .None,
		"both styled snapshots should decode for the style-only diff") { return }
	style_diff := diff_rows(styled_before, styled_after, updates[:])
	testing.expect(t, style_diff.changed_rows == 1 && style_diff.written_rows == 1 &&
		updates[0].row == 0 && updates[0].text == "A界",
		"TVS2 should report a changed row when its ANSI color changes but its text stays the same")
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
test_tvs2_render_uses_fixed_cell_geometry_styled_text_and_cell_cursor :: proc(t: ^testing.T) {
	snapshot, err := decode_tvs2(tvs2_test_frame())
	if !testing.expect(t, err == .None, "the styled cell fixture should decode") { return }
	app := Terminal_View_Test_App{
		snapshot=snapshot,
		options=Options{font_size=12, cell_width=12, cell_height=18},
	}
	handle, status := testui.open(&app, terminal_view_test_render, width=560, height=280)
	if !testing.expect(t, status == .Ok, "the fixed-cell viewer should open in TestUI") {
		if handle.runtime != nil { testui.close(&handle) }
		return
	}
	defer testui.close(&handle)

	first_row, first_found := alicorn.node_by_key(handle.runtime, alicorn.key_u64(1), .Text)
	second_row, second_found := alicorn.node_by_key(handle.runtime, alicorn.key_u64(2), .Text)
	first_canvas, first_canvas_found := alicorn.node_by_key(handle.runtime, alicorn.key_string("terminal-row-0-cells"), .Custom_Surface)
	second_canvas, second_canvas_found := alicorn.node_by_key(handle.runtime, alicorn.key_string("terminal-row-1-cells"), .Custom_Surface)
	first_info, first_info_found := alicorn.node_info(handle.runtime, first_row)
	second_info, second_info_found := alicorn.node_info(handle.runtime, second_row)
	first_canvas_info, first_canvas_info_found := alicorn.node_info(handle.runtime, first_canvas)
	second_canvas_info, second_canvas_info_found := alicorn.node_info(handle.runtime, second_canvas)
	first_presentation, first_presentation_found := alicorn.node_presentation(handle.runtime, first_row)
	first_owner, first_owner_found := alicorn.node_by_key(handle.runtime, alicorn.key_u64(1), .Button)
	status_node, status_found := alicorn.node_by_key(handle.runtime, alicorn.key_string("terminal-view-status"), .Text)
	if !testing.expect(t, first_found && second_found && first_canvas_found && second_canvas_found &&
		first_info_found && second_info_found && first_canvas_info_found && second_canvas_info_found &&
		first_presentation_found && first_owner_found,
		"both text rows, cell canvases and their retained geometry should be available") { return }

	testing.expect(t, first_presentation.text == "A界" && first_info.bounds.w == 36 &&
		second_info.bounds.w == 36 && first_info.bounds.x == second_info.bounds.x &&
		first_info.bounds.x == first_canvas_info.bounds.x && first_info.bounds.y == first_canvas_info.bounds.y &&
		first_info.bounds.x == second_canvas_info.bounds.x && first_info.bounds.y+18 == second_info.bounds.y &&
		first_canvas_info.bounds.w == 36 && second_canvas_info.bounds.w == 36 &&
		first_info.bounds.h == 18 && second_info.bounds.h == 18,
		"every row and its canvas should share the exact measured cell-grid origin, width and row height")
	testing.expectf(t, !first_presentation.shows_caret,
		"a terminal row should not expose Alicorn's text-selection caret (shows_caret=%v)", first_presentation.shows_caret)
	display, display_found := alicorn.paint_display_list(handle.runtime)
	row_owner_commands, row_canvas_commands := 0, 0
	for command in display.commands {
		if command.owner == first_owner { row_owner_commands += 1 }
		if command.owner == first_canvas { row_canvas_commands += 1 }
	}
	testing.expectf(t, display_found && row_owner_commands == 0 && row_canvas_commands > 0,
		"the custom row owner should paint nothing while its cell canvas contributes the row (display=%v owner=%d canvas=%d)",
		display_found, row_owner_commands, row_canvas_commands)
	testing.expectf(t, !status_found,
		"the terminal view should not add a user-facing debug status node (found=%v)", status_found)
	styled_text := false
	for span in first_presentation.text_paint_spans {
		if span.color_set && span.start == 0 && span.end == 1 && abs(span.color.r-f32(0x33)/255) < 0.001 {
			styled_text = true
		}
	}
	testing.expect(t, styled_text,
		"the renderer should preserve terminal foreground colors as retained text paint spans")

	cursor := cursor_visual_for_row(snapshot, 0)
	other_row_cursor := cursor_visual_for_row(snapshot, 1)
	testing.expect(t, !cursor.visible && other_row_cursor.visible && other_row_cursor.column == 2 &&
		other_row_cursor.width == 1 && other_row_cursor.shape == .Bar &&
		abs(other_row_cursor.color.r-f32(0x11)/255) < 0.001,
		"cursor visibility, row, column, shape and color should map to the actual terminal cell")

	moved_frame := make([]u8, len(tvs2_test_frame()), context.temp_allocator)
	copy(moved_frame, tvs2_test_frame())
	tvs2_test_write_u16_le(moved_frame, 8, 1)
	tvs2_test_write_u16_le(moved_frame, 10, 0)
	moved_frame[13] = u8(Cursor_Shape.Block)
	moved, moved_error := decode_tvs2(moved_frame)
	if !testing.expect(t, moved_error == .None, "the moved cursor frame should remain valid") { return }
	moved_cursor := cursor_visual_for_row(moved, 0)
	testing.expect(t, moved_cursor.visible && moved_cursor.column == 1 && moved_cursor.width == 2 &&
		moved_cursor.shape == .Block && !cursor_visual_for_row(moved, 1).visible,
		"a block cursor on a wide glyph should occupy both terminal cells on only its reported row")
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
	testing.expectf(t, status == .Ok && after_found && after.scroll_offset_y > 0,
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

	// A press with the primary modifier names a place and leaves the selection.
	kept := app.state.selection
	modifiers := alicorn.Input_Modifiers{super=ODIN_OS == .Darwin, control=ODIN_OS != .Darwin}
	for kind in ([]alicorn.Pointer_Kind{.Down, .Up}) {
		status = testui.step(&handle, testui.Input{kind=.Pointer,
			pointer=alicorn.Pointer_Event{kind=kind, x=x_end, y=y, button=alicorn.POINTER_BUTTON_PRIMARY, click_count=1, modifiers=modifiers}})
		if !testing.expect(t, status == .Ok, "the press should be handled") { return }
	}
	testing.expect(t, app.state.activation_pending && app.state.activation.row == kept.focus.row && app.state.activation.byte == kept.focus.byte,
		"the press should name the character under it")
	testing.expect(t, app.state.selection == kept && !app.state.drag_active, "the press should not select")
}
