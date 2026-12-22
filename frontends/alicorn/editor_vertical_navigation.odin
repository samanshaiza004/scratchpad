package main

import alicorn "alicorn:runtime"
import bridge "./bridge"

// Up, Down, Page Up and Page Down. A destination is a line and a place inside
// it. When the bounded source window does not hold that line yet, the move waits
// in the view's pending_move, and later keys go on from there.

Editor_Vertical_Target :: struct {
	line:       u64,
	content_y:  f32, // from the top of the line
	visual_row: int, // or EDITOR_VISUAL_ROW_AT_Y to use content_y
}

// The next line that is not folded away.
editor_next_line :: proc(view: ^Editor_View_State, line: u64, direction: int, line_count: u64, folds: bool) -> (next: u64, found: bool) {
	if folds && manual_folding_projection_active(view) {
		return manual_folding_adjacent_visible_line(view, line, direction)
	}
	if direction < 0 { return line-1 if line > 0 else 0, true }
	return min(line+1, line_count-1 if line_count > 0 else 0), true
}

// caret_y is the middle of the caret from the top of its line. use_geometry pages
// through the main editor's measured rows; the pinned editor has its own list.
editor_page_target :: proc(
	view: ^Editor_View_State,
	line: u64,
	caret_y, caret_height, viewport_height: f32,
	line_count: u64,
	text_scale: f32,
	direction: int,
	use_geometry: bool,
) -> (target: Editor_Vertical_Target) {
	target.visual_row = EDITOR_VISUAL_ROW_AT_Y
	index := editor_geometry_index(view)
	if use_geometry && index != nil && index.item_count > 0 && viewport_height > 0 {
		page := max(viewport_height-caret_height, caret_height)
		content_y := alicorn.virtual_list_height_index_item_top(index, editor_geometry_row(view, int(line)))+caret_y+page*f32(direction)
		row := clamp(alicorn.virtual_list_height_index_item_at(index, content_y), 0, index.item_count-1)
		target.line = u64(editor_geometry_source_line(view, row))
		target.content_y = clamp(content_y-alicorn.virtual_list_height_index_item_top(index, row),
			0, max(alicorn.virtual_list_height_index_item_height(index, row)-0.5, 0))
		return
	}
	step := u64(max(int(viewport_height/(EDITOR_ROW_HEIGHT*text_scale))-1, 1))
	if direction < 0 {
		target.line = line-step if line > step else 0
	} else {
		target.line = min(line+step, line_count-1 if line_count > 0 else 0)
	}
	return
}

editor_pending_move_set :: proc(
	rt: ^alicorn.Runtime,
	view: ^Editor_View_State,
	owner: alicorn.Node_ID,
	target: Editor_Vertical_Target,
	caret_height: f32,
	shift: bool,
) {
	view.pending_move = {
		kind=.Line, shift=shift, caret_height=caret_height,
		line=target.line, content_y=target.content_y, visual_row=target.visual_row,
	}
	_ = editor_ensure_line_visible(rt, view, owner, int(target.line), "Scratchpad requested the bounded window for vertical editor navigation")
	alicorn.invalidate_root(rt, "Scratchpad vertical editor navigation left the bounded source window")
}

// Moves a waiting destination on by one key. The caret itself has not moved yet,
// so starting from it would undo the keys that are still waiting.
editor_pending_move_step :: proc(
	app: ^App,
	rt: ^alicorn.Runtime,
	view: ^Editor_View_State,
	owner: alicorn.Node_ID,
	document: bridge.State_Document,
	event: alicorn.Application_Text_Key_Event,
) -> bool {
	move := view.pending_move
	if move.kind == .None || event.control || event.alt || event.super { return false }
	if event.key != .Up && event.key != .Down && event.key != .Page_Up && event.key != .Page_Down { return false }
	direction := -1 if event.key == .Up || event.key == .Page_Up else 1
	line_count := editor_view_line_count(view, document.line_count)
	last_line := line_count-1 if line_count > 0 else 0
	line := min(move.line, last_line)
	if move.kind == .Document_End { line = last_line }
	if move.kind != .Line {
		view.preferred_x, view.preferred_x_set = 0, true
		move.content_y, move.visual_row = 0, 0 if move.kind == .Document_Start else EDITOR_VISUAL_ROW_LAST
	}
	text_scale := editor_text_scale_effective(app)
	target: Editor_Vertical_Target
	if event.key == .Up || event.key == .Down {
		next, found := editor_next_line(view, line, direction, line_count, true)
		if !found { return true }
		target = {line=next, visual_row=0 if direction > 0 else EDITOR_VISUAL_ROW_LAST}
	} else {
		viewport_height: f32
		if node, found := alicorn.node_info(rt, owner); found { viewport_height = node.scroll_viewport_height }
		// Page from the middle of a row, where the caret will be.
		row_height := move.caret_height if move.caret_height > 0 else EDITOR_ROW_HEIGHT*text_scale
		rows := 1
		if index := editor_geometry_index(view); index != nil && index.item_count > 0 {
			rows = max(int(alicorn.virtual_list_height_index_item_height(index, editor_geometry_row(view, int(line)))/row_height), 1)
		}
		row := move.visual_row if move.visual_row != EDITOR_VISUAL_ROW_AT_Y else int(move.content_y/row_height)
		caret_y := (f32(clamp(row, 0, rows-1))+0.5)*row_height
		target = editor_page_target(view, line, caret_y, row_height, viewport_height, line_count, text_scale, direction, true)
	}
	// Extending from a destination that has not loaded has no exact anchor, so a
	// plain key anywhere in the run leaves only a caret.
	editor_pending_move_set(rt, view, owner, target, move.caret_height, move.shift && event.shift)
	return true
}

// Places the caret once the window that holds its destination is installed.
editor_view_resolve_pending_line :: proc(
	app: ^App,
	rt: ^alicorn.Runtime,
	view: ^Editor_View_State,
	document: bridge.State_Document,
	window: ^Editor_Window,
	window_matches: bool,
	wrap_width: f32,
	presentation_current: bool,
	text_scale: f32,
) {
	move := view.pending_move
	if move.kind != .Line || semantic_zoom_active(view) { return }
	line_count := editor_view_line_count(view, document.line_count)
	target := Editor_Vertical_Target{
		line=min(move.line, line_count-1 if line_count > 0 else 0),
		content_y=move.content_y, visual_row=move.visual_row,
	}
	target_window := window if window_matches else nil
	line, found := editor_window_line(target_window, target.line)
	if !found && manual_folding_projection_active(view) {
		target_window = manual_folding_cached_window(view, target.line)
		line, found = editor_window_line(target_window, target.line)
	}
	if !found { return }
	caret, affinity, ok := editor_vertical_caret(
		app, rt, view, target_window, line, target, {}, {}, false,
		document.language, wrap_width, presentation_current, text_scale, false,
	)
	if !ok { return }
	editor_undo_group_break(view)
	editor_view_finish_pending_move(view, caret, affinity)
	when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED { application_selection_diagnostic_revision_advance(app) }
	// Measuring the new lines can shift them, so ask for the caret, not the line.
	_ = editor_reveal_request_set(view, document.id, document.editor_revision, caret, caret, target.line, .Nearest)
}

// The source position at the view's preferred x in a line of this window.
editor_vertical_caret :: proc(
	app: ^App,
	rt: ^alicorn.Runtime,
	view: ^Editor_View_State,
	window: ^Editor_Window,
	line: ^Editor_Display_Line,
	target: Editor_Vertical_Target,
	rows: []Editor_Row_Target,
	current_target: Editor_Row_Target,
	current_target_found: bool,
	language: string,
	wrap_width: f32,
	presentation_current: bool,
	text_scale: f32,
	pinned_owner: bool,
) -> (caret: u64, affinity: alicorn.Text_Affinity, ok: bool) {
	node := alicorn.Node_ID(0)
	width := wrap_width
	display_line := line^
	row_target: Editor_Row_Target
	row_target_found := false
	origin_x: f32 = 0
	if !pinned_owner && editor_table_line_is_projected(window, line) && editor_table_line_fit(window, line, wrap_width, text_scale) {
		layout := editor_table_row_layout(window, line, wrap_width, text_scale=text_scale)
		cell_index := editor_table_cell_for_x(layout, view.preferred_x)
		if current_target_found && current_target.is_cell { cell_index = current_target.cell_index }
		if cell_index >= 0 && cell_index < len(layout.cells) {
			display_line = layout.cells[cell_index]
			width = layout.widths[cell_index]
			origin_x = layout.origins[cell_index]
			for candidate in rows {
				if candidate.logical_line == target.line && candidate.is_cell && candidate.cell_index == cell_index {
					row_target, row_target_found = candidate, true
					break
				}
			}
		}
	}
	if !row_target_found && (pinned_owner || !current_target_found || !current_target.is_cell || !editor_table_line_is_projected(window, line)) {
		row_target, row_target_found = editor_row_target_for_source(rows, target.line, line.source_start)
		if row_target_found { display_line, _ = editor_display_line_for_target(window, line, row_target) }
	}
	if row_target_found {
		node = row_target.node
		if row_target.is_cell {
			width = row_target.cell_width
			origin_x = row_target.cell_origin_x
		}
	}
	return editor_source_at_visual_point(
		rt, window, &display_line, language, width, presentation_current,
		node, view.preferred_x-origin_x, target.content_y, target.visual_row, view.wrap_mode, text_scale,
	)
}
