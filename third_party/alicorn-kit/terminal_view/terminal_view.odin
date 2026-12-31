package terminal_view

import "core:fmt"
import "core:math"
import "core:unicode/utf8"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"
import text_selection "alicorn:text_interaction"

TVS1_HEADER_SIZE :: 24
TVS1_FLAG_ALTERNATE_SCREEN :: u8(1 << 0)
TVS1_FLAG_CURSOR_VISIBLE :: u8(1 << 1)

// Snapshot borrows its UTF-8 viewport text from the decoded TVS1 byte slice.
// Keep the source bytes alive and unchanged while the Snapshot is in use.
// TVS1 does not include cell widths, attributes, or historical scrollback text.
Snapshot :: struct {
	cols:           u16,
	rows:           u16,
	cursor_x:       u16,
	cursor_y:       u16,
	flags:          u8,
	scrollback_rows: u32,
	text:           string,
}

Decode_Error :: enum {
	None,
	Header_Too_Short,
	Bad_Magic,
	Text_Length_Mismatch,
	Invalid_UTF8,
	Too_Many_Viewport_Lines,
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

// diff_rows compares viewport rows by index. It reports a full refresh if the
// terminal dimensions changed; otherwise destination receives only changed
// rows. Returned row text borrows from the next Snapshot.
diff_rows :: proc(previous, next: Snapshot, destination: []Row_Update) -> Row_Diff {
	result := Row_Diff{
		metadata_changed=previous.cursor_x != next.cursor_x ||
			previous.cursor_y != next.cursor_y || previous.flags != next.flags ||
			previous.scrollback_rows != next.scrollback_rows,
	}
	if previous.cols != next.cols || previous.rows != next.rows {
		result.full_refresh = true
		result.metadata_changed = true
		return result
	}
	for row in 0..<int(next.rows) {
		before, _ := row_text(previous, row)
		after, _ := row_text(next, row)
		if before == after { continue }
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
}

Options :: struct {
	accessible_label: string,
	row_height:       f32,
	font_size:        f32,
	// interactive_input marks the viewport as a generic native text-input
	// target and leaves terminal keys to the host application. It does not
	// connect a terminal engine or transport input bytes itself.
	interactive_input: bool,
}

DEFAULT_OPTIONS :: Options{
	accessible_label="Terminal viewport",
	row_height=22,
	font_size=13,
}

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
	return result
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
	alt_label := "primary screen"
	if snapshot.flags&TVS1_FLAG_ALTERNATE_SCREEN != 0 { alt_label = "alternate screen" }
	cursor_label := "hidden"
	if snapshot.flags&TVS1_FLAG_CURSOR_VISIBLE != 0 { cursor_label = "visible" }
	_ = ui.text(ctx, fmt.tprintf("%d × %d · %s · terminal cursor %s at column %d, row %d · scrollback %d rows (count only)",
		int(snapshot.cols), int(snapshot.rows), alt_label, cursor_label,
		int(snapshot.cursor_x)+1, int(snapshot.cursor_y)+1, int(snapshot.scrollback_rows)),
		key=ui.key_string("terminal-view-status"), size=12, color=ui.style_color(ctx, .Muted_Text))

	current := ui.Virtual_List_Current{}
	if state.selection_valid { current = ui.current_row(state.selection.focus.row) }
	if list, opened := ui.virtual_list(ctx, int(snapshot.rows), resolved.row_height,
		key=ui.key_string("terminal-view-rows"), label=resolved.accessible_label,
		focusable=true, current=current); opened {
		state.scroll_node = list.scroll.id
		state.visible_first, state.visible_last = list.first, list.last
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
		for row in list.first..<list.last {
			line, _ := row_text(snapshot, row)
			cursor_row := snapshot.flags&TVS1_FLAG_CURSOR_VISIBLE != 0 && int(snapshot.cursor_y) == row
			background := ui.style_color(ctx, .Surface)
			if cursor_row { background = ui.style_color(ctx, .Subtle_Surface) }
			row_label := fmt.tprintf("terminal row %d", row+1)
			row_owner, opened := ui.button_begin(ctx, row_label,
				key=ui.key_u64(u64(row)+1),
				style=ui.layout_style(.Column, width=-1, height=resolved.row_height),
				focusable=false,
				presentation=.Custom)
			if opened {
				// Alicorn has no inert pointer-hit container. This non-focusable
				// custom owner is republished as a Group, so it is not advertised as
				// an activatable Button; its child remains Static_Text.
				_ = alicorn.semantic_description(ctx, .Group, row_label)
				anchor_byte, focus_byte := selection_positions_for_row(state.selection, state.selection_valid, row, len(line))
				if ui.layout(ctx, ui.layout_style(.Column, width=-1, height=-1, padding=4, align=.Center),
					key=ui.key_u64(u64(row)+0x10000), color=background) {
					text_node := ui.text(ctx, line, key=ui.key_u64(u64(row)+1),
						style=ui.layout_style(.Column, width=-1, height=-1),
						font=.Monospace,
						text_style=ui.Text_Style{font_size=resolved.font_size, overflow=.Clip},
						decorative=false)
					_ = alicorn.text_interaction(ctx, text_node,
						alicorn.Text_Position{anchor_byte, .Leading},
						alicorn.Text_Position{focus_byte, .Leading},
						state.selection_valid && state.selection.focus.row == row)
				}
				ui.button_end(ctx, row_owner)
			}
		}
	}
	return selection_changed
}
