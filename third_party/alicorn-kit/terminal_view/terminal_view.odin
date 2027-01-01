package terminal_view

import "core:fmt"
import "core:math"
import "core:strings"
import "core:unicode/utf8"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"
import text_selection "alicorn:text_interaction"

TVS1_HEADER_SIZE :: 24
TVS1_FLAG_ALTERNATE_SCREEN :: u8(1 << 0)
TVS1_FLAG_CURSOR_VISIBLE :: u8(1 << 1)

TVS2_HEADER_SIZE :: 40
TVS2_CELL_RECORD_SIZE :: 16
TVS2_FLAG_ALTERNATE_SCREEN :: u8(1 << 0)
TVS2_FLAG_CURSOR_VISIBLE :: u8(1 << 1)
TVS2_FLAG_CURSOR_VIEWPORT_POSITION :: u8(1 << 2)

TVS2_ATTR_BOLD :: u8(1 << 0)
TVS2_ATTR_ITALIC :: u8(1 << 1)
TVS2_ATTR_UNDERLINE :: u8(1 << 2)
TVS2_ATTR_STRIKETHROUGH :: u8(1 << 3)
TVS2_ATTR_INVERSE :: u8(1 << 4)
TVS2_ATTR_FAINT :: u8(1 << 5)
TVS2_ATTR_BLINK :: u8(1 << 6)
TVS2_ATTR_INVISIBLE :: u8(1 << 7)

Snapshot_Format :: enum u8 {
	TVS1,
	TVS2,
}

Cursor_Shape :: enum u8 {
	Block,
	Underline,
	Bar,
}

Cursor_Visual :: struct {
	column:  int,
	width:   int,
	shape:   Cursor_Shape,
	color:   ui.Color,
	visible: bool,
}

// Cell describes one row-major TVS2 viewport cell. glyph borrows bytes from
// the source frame; keep that byte slice alive and unchanged while in use.
Cell :: struct {
	glyph:           string,
	width:           u8,
	attributes:      u8,
	foreground_rgba: u32,
	background_rgba: u32,
}

// Snapshot borrows its viewport data from the decoded source byte slice.
// Keep the source bytes alive and unchanged while the Snapshot is in use.
// TVS1 provides UTF-8 row text; TVS2 provides styled row-major cells.
Snapshot :: struct {
	format:                Snapshot_Format,
	cols:                  u16,
	rows:                  u16,
	cursor_x:              u16,
	cursor_y:              u16,
	flags:                 u8,
	cursor_shape:          Cursor_Shape,
	scrollback_rows:       u32,
	cursor_color_rgba:     u32,
	default_foreground_rgba: u32,
	default_background_rgba: u32,
	text:                  string,
	cell_records:          []u8,
	glyph_blob:            string,
}

Decode_Error :: enum {
	None,
	Header_Too_Short,
	Bad_Magic,
	Text_Length_Mismatch,
	Invalid_UTF8,
	Too_Many_Viewport_Lines,
	Cell_Count_Mismatch,
	Payload_Length_Mismatch,
	Invalid_Cursor_Shape,
	Cursor_Out_Of_Bounds,
	Invalid_Cell_Width,
	Invalid_Glyph_Range,
	Invalid_Cell_UTF8,
	Invalid_Cell_Width_Glyph_Mismatch,
	Invalid_Cell_Layout,
}

@(private)
read_u16_le :: proc(data: []u8, offset: int) -> u16 {
	return u16(data[offset]) | u16(data[offset+1])<<8
}

@(private)
read_u32_le :: proc(data: []u8, offset: int) -> u32 {
	return u32(data[offset]) | u32(data[offset+1])<<8 | u32(data[offset+2])<<16 | u32(data[offset+3])<<24
}

// decode_tvs1 validates a recorded or caller-produced TVS1 envelope. The
// returned text is a borrowed view into data; no terminal engine is involved.
decode_tvs1 :: proc(data: []u8) -> (snapshot: Snapshot, err: Decode_Error) {
	if len(data) < TVS1_HEADER_SIZE { return {}, .Header_Too_Short }
	if data[0] != 'T' || data[1] != 'V' || data[2] != 'S' || data[3] != '1' {
		return {}, .Bad_Magic
	}
	text_len := read_u32_le(data, 20)
	if u64(text_len) != u64(len(data)-TVS1_HEADER_SIZE) {
		return {}, .Text_Length_Mismatch
	}
	text := string(data[TVS1_HEADER_SIZE:])
	if !utf8.valid_string(text) { return {}, .Invalid_UTF8 }

	snapshot = Snapshot{
		format=.TVS1,
		cols=read_u16_le(data, 4),
		rows=read_u16_le(data, 6),
		cursor_x=read_u16_le(data, 8),
		cursor_y=read_u16_le(data, 10),
		flags=data[12],
		scrollback_rows=read_u32_le(data, 16),
		text=text,
	}
	if viewport_line_count(text) > int(snapshot.rows) { return {}, .Too_Many_Viewport_Lines }
	return snapshot, .None
}

// decode_tvs2 validates a styled, row-major TVS2 frame. The returned cell
// table and glyph strings borrow from data; no terminal engine is involved.
decode_tvs2 :: proc(data: []u8) -> (snapshot: Snapshot, err: Decode_Error) {
	if len(data) < TVS2_HEADER_SIZE { return {}, .Header_Too_Short }
	if data[0] != 'T' || data[1] != 'V' || data[2] != 'S' || data[3] != '2' {
		return {}, .Bad_Magic
	}

	cols := read_u16_le(data, 4)
	rows := read_u16_le(data, 6)
	cursor_x := read_u16_le(data, 8)
	cursor_y := read_u16_le(data, 10)
	flags := data[12]
	cursor_shape_byte := data[13]
	if cursor_shape_byte > u8(Cursor_Shape.Bar) { return {}, .Invalid_Cursor_Shape }
	if flags&TVS2_FLAG_CURSOR_VIEWPORT_POSITION != 0 &&
		(cursor_x >= cols || cursor_y >= rows) {
		return {}, .Cursor_Out_Of_Bounds
	}

	cell_count := read_u32_le(data, 20)
	glyph_blob_length := read_u32_le(data, 24)
	expected_cell_count := u64(cols)*u64(rows)
	if u64(cell_count) != expected_cell_count { return {}, .Cell_Count_Mismatch }
	cell_table_length := u64(cell_count)*u64(TVS2_CELL_RECORD_SIZE)
	expected_length := u64(TVS2_HEADER_SIZE)+cell_table_length+u64(glyph_blob_length)
	if expected_length != u64(len(data)) { return {}, .Payload_Length_Mismatch }

	table_start := TVS2_HEADER_SIZE
	table_end := table_start+int(cell_table_length)
	glyph_end := table_end+int(glyph_blob_length)
	cell_records := data[table_start:table_end]
	glyph_blob := string(data[table_end:glyph_end])
	if !utf8.valid_string(glyph_blob) { return {}, .Invalid_Cell_UTF8 }

	for index in 0..<int(cell_count) {
		record_offset := index*TVS2_CELL_RECORD_SIZE
		glyph_offset := read_u32_le(cell_records, record_offset)
		glyph_len := read_u16_le(cell_records, record_offset+4)
		width := cell_records[record_offset+6]
		attributes := cell_records[record_offset+7]
		glyph_end_offset := u64(glyph_offset)+u64(glyph_len)
		if glyph_end_offset > u64(len(glyph_blob)) { return {}, .Invalid_Glyph_Range }
		glyph := glyph_blob[int(glyph_offset):int(glyph_end_offset)]
		if !utf8.valid_string(glyph) { return {}, .Invalid_Cell_UTF8 }
		if width > 2 { return {}, .Invalid_Cell_Width }
		if (width == 0 && glyph_len != 0) || (width != 0 && glyph_len == 0) {
			return {}, .Invalid_Cell_Width_Glyph_Mismatch
		}

		col := index%int(cols) if cols > 0 else 0
		if width == 0 {
			if col == 0 { return {}, .Invalid_Cell_Layout }
			previous_offset := record_offset-TVS2_CELL_RECORD_SIZE
			if cell_records[previous_offset+6] != 2 ||
				cell_records[previous_offset+7] != attributes ||
				read_u32_le(cell_records, previous_offset+8) != read_u32_le(cell_records, record_offset+8) ||
				read_u32_le(cell_records, previous_offset+12) != read_u32_le(cell_records, record_offset+12) {
				return {}, .Invalid_Cell_Layout
			}
		} else if width == 2 {
			if col+1 >= int(cols) { return {}, .Invalid_Cell_Layout }
			next_offset := record_offset+TVS2_CELL_RECORD_SIZE
			if cell_records[next_offset+6] != 0 { return {}, .Invalid_Cell_Layout }
		}
	}

	snapshot = Snapshot{
		format=.TVS2,
		cols=cols,
		rows=rows,
		cursor_x=cursor_x,
		cursor_y=cursor_y,
		flags=flags,
		cursor_shape=Cursor_Shape(cursor_shape_byte),
		scrollback_rows=read_u32_le(data, 16),
		cursor_color_rgba=read_u32_le(data, 28),
		default_foreground_rgba=read_u32_le(data, 32),
		default_background_rgba=read_u32_le(data, 36),
		cell_records=cell_records,
		glyph_blob=glyph_blob,
	}
	return snapshot, .None
}

@(private)
viewport_line_count :: proc(text: string) -> int {
	if text == "" { return 0 }
	count := 1
	for byte in text {
		if byte == '\n' { count += 1 }
	}
	return count
}

// row_text returns the text for a zero-based viewport row. TVS1 producers may
// omit trailing empty rows, which are returned as empty strings here.
row_text :: proc(snapshot: Snapshot, row: int) -> (text: string, ok: bool) {
	if row < 0 || row >= int(snapshot.rows) { return "", false }
	if snapshot.format == .TVS2 {
		builder := strings.builder_make(context.temp_allocator)
		for col in 0..<int(snapshot.cols) {
			cell, found := cell_at(snapshot, row, col)
			if !found { return "", false }
			if cell.width == 0 { continue }
			if cell.glyph == "" { strings.write_string(&builder, " ") }
			else { strings.write_string(&builder, cell.glyph) }
		}
		return strings.to_string(builder), true
	}
	if snapshot.format != .TVS1 { return "", false }
	start, current := 0, 0
	for end in 0..<len(snapshot.text) {
		if snapshot.text[end] == '\n' {
			if current == row { return snapshot.text[start:end], true }
			current += 1
			start = end+1
		}
	}
	if current == row && start < len(snapshot.text) {
		return snapshot.text[start:], true
	}
	return "", true
}

// cell_at returns a borrowed TVS2 cell at a zero-based viewport position.
// TVS1 snapshots and out-of-range positions have no cell data.
cell_at :: proc(snapshot: Snapshot, row, col: int) -> (cell: Cell, ok: bool) {
	if snapshot.format != .TVS2 || row < 0 || row >= int(snapshot.rows) ||
		col < 0 || col >= int(snapshot.cols) {
		return {}, false
	}
	index := u64(row)*u64(snapshot.cols)+u64(col)
	record_offset_u64 := index*u64(TVS2_CELL_RECORD_SIZE)
	if record_offset_u64+u64(TVS2_CELL_RECORD_SIZE) > u64(len(snapshot.cell_records)) {
		return {}, false
	}
	record_offset := int(record_offset_u64)
	glyph_offset := read_u32_le(snapshot.cell_records, record_offset)
	glyph_len := read_u16_le(snapshot.cell_records, record_offset+4)
	glyph_end := u64(glyph_offset)+u64(glyph_len)
	if glyph_end > u64(len(snapshot.glyph_blob)) { return {}, false }
	return Cell{
		glyph=snapshot.glyph_blob[int(glyph_offset):int(glyph_end)],
		width=snapshot.cell_records[record_offset+6],
		attributes=snapshot.cell_records[record_offset+7],
		foreground_rgba=read_u32_le(snapshot.cell_records, record_offset+8),
		background_rgba=read_u32_le(snapshot.cell_records, record_offset+12),
	}, true
}

Row_Update :: struct {
	row:  int,
	text: string,
}

Row_Diff :: struct {
	changed_rows:    int,
	written_rows:    int,
	truncated:       bool,
	full_refresh:    bool,
	metadata_changed: bool,
}

@(private)
row_presentation_equal :: proc(previous, next: Snapshot, row: int) -> bool {
	if previous.format != next.format { return false }
	if previous.format == .TVS1 {
		before, before_ok := row_text(previous, row)
		after, after_ok := row_text(next, row)
		return before_ok && after_ok && before == after
	}
	for col in 0..<int(next.cols) {
		before, before_ok := cell_at(previous, row, col)
		after, after_ok := cell_at(next, row, col)
		if !before_ok || !after_ok || before != after { return false }
	}
	return true
}

// diff_rows compares viewport rows by index, including cell styling for TVS2.
// It reports a full refresh if the format or terminal dimensions changed;
// otherwise destination receives changed rows, including style-only changes.
// Returned row text borrows from the next Snapshot.
diff_rows :: proc(previous, next: Snapshot, destination: []Row_Update) -> Row_Diff {
	result := Row_Diff{
		metadata_changed=previous.cursor_x != next.cursor_x ||
			previous.cursor_y != next.cursor_y || previous.flags != next.flags ||
			previous.scrollback_rows != next.scrollback_rows ||
			previous.cursor_shape != next.cursor_shape || previous.cursor_color_rgba != next.cursor_color_rgba ||
			previous.default_foreground_rgba != next.default_foreground_rgba ||
			previous.default_background_rgba != next.default_background_rgba,
	}
	if previous.format != next.format || previous.cols != next.cols || previous.rows != next.rows {
		result.full_refresh = true
		result.metadata_changed = true
		return result
	}
	for row in 0..<int(next.rows) {
		if row_presentation_equal(previous, next, row) { continue }
		after, _ := row_text(next, row)
		result.changed_rows += 1
		if result.written_rows < len(destination) {
			destination[result.written_rows] = Row_Update{row, after}
			result.written_rows += 1
		} else {
			result.truncated = true
		}
	}
	return result
}

Point :: struct {
	row:  int,
	byte: int,
}

Selection :: struct {
	anchor: Point,
	focus:  Point,
}

State :: struct {
	scroll_node: alicorn.Node_ID,
	selection:   Selection,
	selection_valid: bool,
	drag_active: bool,
	drag_row:    int,
	drag_text:   text_selection.Text_Selection_Drag_State,
	visible_first, visible_last: int,
	// A press with the primary modifier held selects nothing. The application
	// reads what is under it and clears the flag.
	activation: Point,
	activation_pending: bool,
}

Options :: struct {
	accessible_label: string,
	row_height:       f32,
	font_size:        f32,
	cell_width:       f32,
	cell_height:      f32,
	// interactive_input marks the viewport as a generic native text-input
	// target and leaves terminal keys to the host application. It does not
	// connect a terminal engine or transport input bytes itself.
	interactive_input: bool,
	// unfocused draws the cursor faintly, because typing goes elsewhere.
	unfocused:         bool,
}

DEFAULT_OPTIONS :: Options{
	accessible_label="Terminal viewport",
	row_height=22,
	font_size=13,
	cell_width=8,
	cell_height=22,
}

UNFOCUSED_CURSOR_OPACITY :: f32(0.3)

@(private)
options_resolve :: proc(options: Options) -> Options {
	result := options
	if result.accessible_label == "" { result.accessible_label = DEFAULT_OPTIONS.accessible_label }
	if result.row_height <= 0 || math.is_nan(result.row_height) || math.is_inf(result.row_height) {
		result.row_height = DEFAULT_OPTIONS.row_height
	}
	if result.font_size <= 0 || math.is_nan(result.font_size) || math.is_inf(result.font_size) {
		result.font_size = DEFAULT_OPTIONS.font_size
	}
	if result.cell_width <= 0 || math.is_nan(result.cell_width) || math.is_inf(result.cell_width) {
		result.cell_width = result.font_size*0.6
	}
	if result.cell_height <= 0 || math.is_nan(result.cell_height) || math.is_inf(result.cell_height) {
		result.cell_height = result.row_height
	}
	return result
}

@(private)
cell_color :: proc(rgba: u32) -> ui.Color {
	return ui.Color{f32(u8(rgba))/255, f32(u8(rgba>>8))/255, f32(u8(rgba>>16))/255, f32(u8(rgba>>24))/255}
}

@(private)
cell_display_colors :: proc(cell: Cell) -> (foreground, background: ui.Color) {
	foreground = cell_color(cell.foreground_rgba)
	background = cell_color(cell.background_rgba)
	if cell.attributes&TVS2_ATTR_INVERSE != 0 { foreground, background = background, foreground }
	if cell.attributes&TVS2_ATTR_INVISIBLE != 0 { foreground = background }
	if cell.attributes&TVS2_ATTR_FAINT != 0 { foreground = alicorn.color_mix(foreground, background, 0.45) }
	return
}

@(private)
cursor_visual_for_row :: proc(snapshot: Snapshot, row: int) -> (visual: Cursor_Visual) {
	if snapshot.format != .TVS2 || row < 0 || row >= int(snapshot.rows) ||
	   snapshot.flags&TVS2_FLAG_CURSOR_VISIBLE == 0 ||
	   snapshot.flags&TVS2_FLAG_CURSOR_VIEWPORT_POSITION == 0 || int(snapshot.cursor_y) != row ||
	   int(snapshot.cursor_x) >= int(snapshot.cols) {
		return
	}
	column := int(snapshot.cursor_x)
	cell, ok := cell_at(snapshot, row, column)
	if !ok { return }
	if cell.width == 0 && column > 0 {
		column -= 1
		cell, ok = cell_at(snapshot, row, column)
		if !ok { return }
	}
	return Cursor_Visual{
		column=column,
		width=max(1, int(cell.width)),
		shape=snapshot.cursor_shape,
		color=cell_color(snapshot.cursor_color_rgba),
		visible=true,
	}
}

@(private)
byte_to_cell_boundary :: proc(snapshot: Snapshot, row, byte: int, trailing: bool) -> int {
	if snapshot.format != .TVS2 || row < 0 || row >= int(snapshot.rows) { return 0 }
	position := 0
	for col in 0..<int(snapshot.cols) {
		cell, ok := cell_at(snapshot, row, col)
		if !ok { return col }
		if cell.width == 0 { continue }
		count := len(cell.glyph)
		if count == 0 { count = 1 }
		if byte <= position { return col }
		if byte < position+count {
			if trailing { return min(int(snapshot.cols), col+int(cell.width)) }
			return col
		}
		position += count
		if byte == position { return min(int(snapshot.cols), col+int(cell.width)) }
	}
	return int(snapshot.cols)
}

@(private)
row_selection_columns :: proc(snapshot: Snapshot, selection: Selection, selection_valid: bool, row: int) -> (start, end: int, selected: bool) {
	if !selection_valid { return }
	first, last := selection.anchor, selection.focus
	if point_compare(first, last) > 0 { first, last = last, first }
	if row < first.row || row > last.row || point_compare(first, last) == 0 { return }
	if first.row == row { start = byte_to_cell_boundary(snapshot, row, first.byte, false) }
	if last.row == row { end = byte_to_cell_boundary(snapshot, row, last.byte, true) }
	if first.row < row { start = 0 }
	if last.row > row { end = int(snapshot.cols) }
	selected = end > start
	return
}

@(private)
point_clamp :: proc(snapshot: Snapshot, point: Point) -> Point {
	if snapshot.rows == 0 { return {} }
	row := clamp(point.row, 0, int(snapshot.rows)-1)
	line, _ := row_text(snapshot, row)
	byte := text_selection.text_selection_position_normalize(line, point.byte)
	return Point{row, byte}
}

@(private)
point_compare :: proc(a, b: Point) -> int {
	if a.row < b.row { return -1 }
	if a.row > b.row { return 1 }
	if a.byte < b.byte { return -1 }
	if a.byte > b.byte { return 1 }
	return 0
}

@(private)
selection_positions_for_row :: proc(selection: Selection, selection_valid: bool, row: int, line_len: int) -> (anchor, focus: int) {
	if !selection_valid { return 0, 0 }
	order := point_compare(selection.anchor, selection.focus)
	if order == 0 {
		if selection.focus.row == row { return selection.focus.byte, selection.focus.byte }
		return 0, 0
	}
	first, last := selection.anchor, selection.focus
	if order > 0 { first, last = last, first }
	if row < first.row || row > last.row { return 0, 0 }
	if first.row == last.row { return first.byte, last.byte }
	if row == first.row {
		if selection.anchor.row <= selection.focus.row { return first.byte, line_len }
		return line_len, first.byte
	}
	if row == last.row {
		if selection.anchor.row <= selection.focus.row { return 0, last.byte }
		return last.byte, 0
	}
	if selection.anchor.row <= selection.focus.row { return 0, line_len }
	return line_len, 0
}

@(private)
row_for_target :: proc(rt: ^alicorn.Runtime, target: alicorn.Node_ID, rows: int) -> (row: int, ok: bool) {
	node := target
	for _ in 0..<8 {
		key, found := alicorn.node_identity_key(rt, node)
		if found {
			#partial switch value in key {
			case u64:
				if value > 0 && value <= u64(rows) { return int(value-1), true }
			}
		}
		info, info_found := alicorn.node_info(rt, node)
		if !info_found || info.parent == 0 { break }
		node = info.parent
	}
	return
}

@(private)
pointer_point :: proc(state: ^State, rt: ^alicorn.Runtime, target: alicorn.Node_ID, x, y: f32, snapshot: Snapshot) -> (point: Point, ok: bool) {
	row, found := row_for_target(rt, target, int(snapshot.rows))
	text_node := target
	if !found {
		// Captured pointer events name the scroll owner. Resolve their row from
		// the small currently realized range, keeping drag hit testing bounded.
		best_distance := math.INF_F32
		for candidate in state.visible_first..<state.visible_last {
			id, exists := alicorn.node_by_key(rt, ui.key_u64(u64(candidate)+1), .Text)
			if !exists { continue }
			info, has_info := alicorn.node_info(rt, id)
			if !has_info { continue }
			if y >= info.bounds.y && y < info.bounds.y+info.bounds.h {
				row, text_node, found = candidate, id, true
				break
			}
			distance := min(abs(y-info.bounds.y), abs(y-(info.bounds.y+info.bounds.h)))
			if distance < best_distance {
				best_distance = distance
				row, text_node, found = candidate, id, true
			}
		}
	}
	if !found { return }
	resolved_text_node, text_found := alicorn.node_by_key(rt, ui.key_u64(u64(row)+1), .Text)
	if !text_found { return }
	text_node = resolved_text_node
	position, hit := alicorn.text_node_hit_test(rt, text_node, x, y)
	if !hit { return }
	line, _ := row_text(snapshot, row)
	return Point{row, text_selection.text_selection_position_normalize(line, position.byte)}, true
}

@(private)
move_point :: proc(snapshot: Snapshot, point: Point, key: alicorn.Application_Key) -> Point {
	if snapshot.rows == 0 { return {} }
	current := point_clamp(snapshot, point)
	line, _ := row_text(snapshot, current.row)
	next := current
	#partial switch key {
	case .Left:
		if current.byte > 0 {
			next.byte = text_selection.text_selection_position_normalize(line, current.byte-1)
		} else if current.row > 0 {
			next.row -= 1
			previous, _ := row_text(snapshot, next.row)
			next.byte = len(previous)
		}
	case .Right:
		if current.byte < len(line) {
			next.byte = text_selection.text_selection_position_normalize(line, current.byte+1)
		} else if current.row+1 < int(snapshot.rows) {
			next.row += 1
			next.byte = 0
		}
	case .Home:
		next.byte = 0
	case .End:
		next.byte = len(line)
	case .Up, .Down, .Page_Up, .Page_Down:
		delta := 1
		if key == .Page_Up || key == .Page_Down { delta = 10 }
		if key == .Up || key == .Page_Up { delta = -delta }
		next.row = clamp(current.row+delta, 0, int(snapshot.rows)-1)
		new_line, _ := row_text(snapshot, next.row)
		next.byte = text_selection.text_selection_position_normalize(new_line, min(current.byte, len(new_line)))
	}
	return point_clamp(snapshot, next)
}

@(private)
apply_key :: proc(state: ^State, snapshot: Snapshot, event: alicorn.Interaction_Event) -> bool {
	if snapshot.rows == 0 { return false }
	focus := Point{}
	if state.selection_valid { focus = point_clamp(snapshot, state.selection.focus) }
	if !event.modifiers.shift && state.selection_valid && point_compare(state.selection.anchor, state.selection.focus) != 0 {
		if event.key == .Left || event.key == .Up || event.key == .Page_Up || event.key == .Home {
			if point_compare(state.selection.anchor, state.selection.focus) < 0 { focus = state.selection.anchor } else { focus = state.selection.focus }
		} else if event.key == .Right || event.key == .Down || event.key == .Page_Down || event.key == .End {
			if point_compare(state.selection.anchor, state.selection.focus) > 0 { focus = state.selection.anchor } else { focus = state.selection.focus }
		}
	}
	next := move_point(snapshot, focus, event.key)
	anchor := next
	if event.modifiers.shift && state.selection_valid { anchor = point_clamp(snapshot, state.selection.anchor) }
	changed := !state.selection_valid || point_compare(state.selection.anchor, anchor) != 0 || point_compare(state.selection.focus, next) != 0
	state.selection = Selection{anchor, next}
	state.selection_valid = true
	return changed
}

@(private)
apply_pointer_event :: proc(ctx: ^ui.UI, state: ^State, snapshot: Snapshot, event: alicorn.Interaction_Event) -> bool {
	changed := false
	switch event.pointer.kind {
	case .Down:
		point, found := pointer_point(state, ctx.runtime, event.target, event.pointer.x, event.pointer.y, snapshot)
		if !found { return false }
		if event.pointer.modifiers.super when ODIN_OS == .Darwin else event.pointer.modifiers.control {
			state.activation, state.activation_pending = point, true
			return false
		}
		line, _ := row_text(snapshot, point.row)
		if event.pointer.modifiers.shift && state.selection_valid {
			state.drag_text = {}
			state.drag_row = point.row
			state.selection.focus = point
		} else {
			drag_text, endpoints := text_selection.text_selection_drag_begin(
				line,
				point.byte,
				event.pointer.click_count,
				false,
				0,
			)
			state.drag_text = drag_text
			state.selection = Selection{Point{point.row, endpoints.anchor}, Point{point.row, endpoints.focus}}
			state.drag_row = point.row
		}
		state.selection_valid = true
		state.drag_active = ui.pointer_capture_begin(ctx, state.scroll_node)
		changed = true
	case .Move:
		if !state.drag_active { return false }
		point, found := pointer_point(state, ctx.runtime, event.target, event.pointer.x, event.pointer.y, snapshot)
		if !found { return false }
		if state.drag_row == point.row && state.drag_text.active {
			line, _ := row_text(snapshot, point.row)
			endpoints, did_extend := text_selection.text_selection_drag_extend(line, state.drag_text, point.byte)
			if did_extend {
				state.selection = Selection{Point{point.row, endpoints.anchor}, Point{point.row, endpoints.focus}}
				changed = true
			}
		} else {
			if point_compare(state.selection.focus, point) != 0 { changed = true }
			state.selection.focus = point
		}
	case .Up:
		if state.drag_active {
			if point, found := pointer_point(state, ctx.runtime, event.target, event.pointer.x, event.pointer.y, snapshot); found {
				if point_compare(state.selection.focus, point) != 0 { changed = true }
				state.selection.focus = point
			}
		}
		state.drag_active = false
		state.drag_text = {}
	case .Cancel:
		state.drag_active = false
		state.drag_text = {}
	}
	return changed
}

// build describes one viewport. It emits stable row-keyed text nodes so
// Alicorn can retain unchanged rows across complete snapshots. The returned
// bool is true when this description adopted a pointer or keyboard selection.
@(private)
build_row :: proc(
	ctx: ^ui.UI,
	state: ^State,
	snapshot: Snapshot,
	row: int,
	line: string,
	options: Options,
) {
	if snapshot.format == .TVS2 {
		grid_width := options.cell_width*f32(snapshot.cols)
		default_background := cell_color(snapshot.default_background_rgba)
		if canvas := ui.canvas(ctx, fmt.tprintf("terminal-row-%d-cells", row), width=grid_width, height=options.cell_height); canvas.open {
			col := 0
			for col < int(snapshot.cols) {
				cell, ok := cell_at(snapshot, row, col)
				if !ok { break }
				_, background := cell_display_colors(cell)
				run_end := col+1
				for run_end < int(snapshot.cols) {
					next, next_ok := cell_at(snapshot, row, run_end)
					if !next_ok { break }
					_, next_background := cell_display_colors(next)
					if next_background != background { break }
					run_end += 1
				}
				// The default background is whatever the viewport lies on.
				if background != default_background {
					ui.rectangle(&canvas, alicorn.Rect{f32(col)/f32(snapshot.cols), 0,
						f32(run_end-col)/f32(snapshot.cols), 1}, background)
				}
				col = run_end
			}

			selection_start, selection_end, has_selection := row_selection_columns(
				snapshot, state.selection, state.selection_valid, row)
			if has_selection {
				ui.rectangle(&canvas, alicorn.Rect{f32(selection_start)/f32(snapshot.cols), 0,
					f32(selection_end-selection_start)/f32(snapshot.cols), 1}, ui.style_color(ctx, .Selection))
			}

			cursor := cursor_visual_for_row(snapshot, row)
			if options.unfocused { cursor.color.a *= UNFOCUSED_CURSOR_OPACITY }
			if cursor.visible {
				if cursor.shape == .Block {
					ui.rectangle(&canvas, alicorn.Rect{f32(cursor.column)/f32(snapshot.cols), 0,
						f32(cursor.width)/f32(snapshot.cols), 1}, cursor.color)
				} else if cursor.shape == .Underline {
					underline_height := min(2/options.cell_height, 1)
					ui.rectangle(&canvas, alicorn.Rect{f32(cursor.column)/f32(snapshot.cols), 1-underline_height,
						f32(cursor.width)/f32(snapshot.cols), underline_height}, cursor.color)
				} else {
					bar_width := min(1.5/options.cell_width, 1)/f32(snapshot.cols)
					ui.rectangle(&canvas, alicorn.Rect{f32(cursor.column)/f32(snapshot.cols), 0,
						bar_width, 1}, cursor.color)
				}
			}
		}

		paint_spans := make([dynamic]alicorn.Text_Paint_Span, 0, int(snapshot.cols), context.temp_allocator)
		style_spans := make([dynamic]alicorn.Text_Style_Span, 0, int(snapshot.cols), context.temp_allocator)
		byte_position := 0
		cursor := cursor_visual_for_row(snapshot, row)
		for col in 0..<int(snapshot.cols) {
			cell, ok := cell_at(snapshot, row, col)
			if !ok || cell.width == 0 { continue }
			byte_len := len(cell.glyph)
			if byte_len == 0 { byte_len = 1 }
			start, end := byte_position, byte_position+byte_len
			foreground, background := cell_display_colors(cell)
			cursor_on_cell := cursor.visible && cursor.column == col
			if cursor_on_cell && cursor.shape == .Block && !options.unfocused {
				foreground = background
			}
			if cell.attributes&(TVS2_ATTR_UNDERLINE|TVS2_ATTR_STRIKETHROUGH) != 0 ||
				foreground != cell_color(snapshot.default_foreground_rgba) {
				append(&paint_spans, alicorn.Text_Paint_Span{
					start=start, end=end, color=foreground, color_set=true,
					underline=cell.attributes&TVS2_ATTR_UNDERLINE != 0,
					strikethrough=cell.attributes&TVS2_ATTR_STRIKETHROUGH != 0,
				})
			}
			if cell.attributes&(TVS2_ATTR_BOLD|TVS2_ATTR_ITALIC) != 0 {
				append(&style_spans, alicorn.Text_Style_Span{
					start=start, end=end,
					font_weight=alicorn.FONT_WEIGHT_BOLD,
					font_weight_set=cell.attributes&TVS2_ATTR_BOLD != 0,
					italic=cell.attributes&TVS2_ATTR_ITALIC != 0,
					italic_set=cell.attributes&TVS2_ATTR_ITALIC != 0,
				})
			}
			byte_position = end
		}
		text_node := ui.positioned_text(ctx, line, 0, 0,
			key=ui.key_u64(u64(row)+1), size=options.font_size,
			color=cell_color(snapshot.default_foreground_rgba),
			style=ui.layout_style(.Column, width=grid_width, height=options.cell_height),
			font=.Monospace,
			text_style=ui.Text_Style{font_size=options.font_size, overflow=.Clip},
			decorative=false, width=grid_width, height=options.cell_height,
			clip=true)
		if len(paint_spans) > 0 { _ = ui.text_paint_spans(ctx, text_node, paint_spans[:]) }
		if len(style_spans) > 0 { _ = ui.text_style_spans(ctx, text_node, style_spans[:]) }
		return
	}

	_ = ui.positioned_text(ctx, line, 0, 0,
		key=ui.key_u64(u64(row)+1), size=options.font_size,
		style=ui.layout_style(.Column, width=options.cell_width*f32(snapshot.cols), height=options.cell_height),
		font=.Monospace,
		text_style=ui.Text_Style{font_size=options.font_size, overflow=.Clip},
		decorative=false, width=options.cell_width*f32(snapshot.cols), height=options.cell_height,
		clip=true)
}

build :: proc(
	ctx: ^ui.UI,
	state: ^State,
	snapshot: Snapshot,
	key: ui.UI_Key,
	options: Options = {},
) -> (selection_changed: bool) {
	if ctx == nil || ctx.runtime == nil || state == nil { return false }
	resolved := options_resolve(options)
	if !ui.key_scope(ctx, key) { return false }
	if snapshot.rows == 0 { state.selection_valid = false }
	if state.selection_valid { state.selection = Selection{point_clamp(snapshot, state.selection.anchor), point_clamp(snapshot, state.selection.focus)} }

	current := ui.Virtual_List_Current{}
	if state.selection_valid { current = ui.current_row(state.selection.focus.row) }
	rows_key := ui.key_string("terminal-view-rows")
	if resolved.interactive_input {
		// The cursor shows that a live terminal has focus, so the viewport has no
		// outline. A virtual list always draws one; a scroll region need not.
		content_height := resolved.cell_height*f32(snapshot.rows)
		region, opened := ui.scroll_region_begin(ctx, ui.layout_style(.Column, grow=1, clip=true), key=rows_key,
			content_height=content_height, line_height=resolved.cell_height, label=resolved.accessible_label,
			axes=.Vertical, focusable=true, focus_visual=.Content)
		if !opened { return }
		defer ui.scroll_region_end(ctx, region)
		scroll := region.handle
		first := clamp(int(scroll.offset_y/resolved.cell_height), 0, int(snapshot.rows))
		last := clamp(int(math.ceil((scroll.offset_y+scroll.viewport_height)/resolved.cell_height))+1, first, int(snapshot.rows))
		if ui.scroll_content(ctx, ui.layout_style(.Column, height=max(scroll.viewport_height, resolved.cell_height), clip=true),
			offset_y=scroll.offset_y, layout_offset_y=scroll.offset_y-f32(first)*resolved.cell_height, label="terminal-rows") {
			return build_rows(ctx, state, snapshot, resolved, scroll.id, first, last)
		}
		return
	}
	if list, opened := ui.virtual_list(ctx, int(snapshot.rows), resolved.cell_height,
		key=rows_key, label=resolved.accessible_label,
		focusable=true, current=current); opened {
		return build_rows(ctx, state, snapshot, resolved, list.scroll.id, list.first, list.last)
	}
	return selection_changed
}

@(private)
build_rows :: proc(
	ctx: ^ui.UI,
	state: ^State,
	snapshot: Snapshot,
	resolved: Options,
	scroll_node: alicorn.Node_ID,
	first, last: int,
) -> (selection_changed: bool) {
	state.scroll_node = scroll_node
	state.visible_first, state.visible_last = first, last
	if resolved.interactive_input {
		_ = alicorn.text_input_target(ctx, state.scroll_node)
	}
	scope_options := alicorn.Interaction_Scope_Options{pointers={.Primary_Down}}
	if !resolved.interactive_input {
		scope_options.keys = {.Left, .Right, .Up, .Down, .Page_Up, .Page_Down, .Home, .End}
	}
	_ = ui.interaction_scope(ctx, state.scroll_node, rawptr(state), scope_options)
	for {
		event, found := ui.interaction_event_next(ctx, state.scroll_node)
		if !found { break }
		switch event.kind {
		case .Key:
			selection_changed = apply_key(state, snapshot, event) || selection_changed
		case .Pointer:
			selection_changed = apply_pointer_event(ctx, state, snapshot, event) || selection_changed
		}
	}
	for row in first..<last {
		line, _ := row_text(snapshot, row)
		row_label := fmt.tprintf("terminal row %d", row+1)
		row_owner, opened := ui.button_begin(ctx, row_label,
			key=ui.key_u64(u64(row)+1),
			style=ui.layout_style(.Column, width=-1, height=resolved.cell_height),
			focusable=false,
			presentation=.Custom)
		if opened {
			// Alicorn has no inert pointer-hit container. This non-focusable
			// custom owner is republished as a Group, so it is not advertised as
			// an activatable Button; its child remains Static_Text.
			_ = alicorn.semantic_description(ctx, .Group, row_label)
			build_row(ctx, state, snapshot, row, line, resolved)
			ui.button_end(ctx, row_owner)
		}
	}
	return selection_changed
}
