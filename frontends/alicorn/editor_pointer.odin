package main

import alicorn "alicorn:runtime"
import bridge "./bridge"

// Hit testing source positions and pointer selection.

editor_source_at_pointer_for_rows :: proc(
	app: ^App,
	rt: ^alicorn.Runtime,
	owner_id: alicorn.Node_ID,
	document_id: string,
	view: ^Editor_View_State,
	window: ^Editor_Window,
	rows: []Editor_Row_Target,
	x, y: f32,
	clamp_to_viewport := false,
) -> (source_byte: u64, affinity: alicorn.Text_Affinity, ok: bool) {
	if app == nil || rt == nil || owner_id == 0 || view == nil || window == nil ||
	   window.document_id != document_id || len(rows) == 0 { return }
	owner, owner_found := alicorn.node_info(rt, owner_id)
	if !owner_found || owner.scroll_viewport_width <= 0 || owner.scroll_viewport_height <= 0 { return }
	left, top := owner.bounds.x, owner.bounds.y
	right, bottom := left+owner.scroll_viewport_width, top+owner.scroll_viewport_height
	hit_x, hit_y := x, y
	if clamp_to_viewport {
		hit_x = min(max(x, left), right-0.5)
		hit_y = min(max(y, top), bottom-0.5)
	} else if hit_x < left || hit_x >= right || hit_y < top || hit_y >= bottom {
		return
	}
	best_distance := f32(1e30)
	best_line: u64
	best_y := hit_y
	for row_target in rows {
		row_node, row_found := alicorn.node_info(rt, row_target.node)
		if !row_found || row_node.bounds.h <= 0 { continue }
		if hit_y >= row_node.bounds.y && hit_y < row_node.bounds.y+row_node.bounds.h {
			best_line, best_y = row_target.logical_line, hit_y
			best_distance = 0
			break
		}
		row_y := min(max(hit_y, row_node.bounds.y), row_node.bounds.y+row_node.bounds.h-0.5)
		distance := abs(hit_y-row_y)
		if distance < best_distance {
			best_distance = distance
			best_line, best_y = row_target.logical_line, row_y
		}
	}
	if best_distance == 1e30 || (!clamp_to_viewport && best_distance > EDITOR_ROW_HEIGHT*editor_text_scale_effective(app)) { return }
	best_target: Editor_Row_Target
	best_x_distance := f32(1e30)
	best_hit_x := hit_x
	for target in rows {
		if target.logical_line != best_line { continue }
		node, node_found := alicorn.node_info(rt, target.node)
		if !node_found { continue }
		distance: f32 = 0
		if hit_x < node.bounds.x { distance = node.bounds.x-hit_x }
		else if hit_x >= node.bounds.x+node.bounds.w { distance = hit_x-(node.bounds.x+node.bounds.w) }
		if distance < best_x_distance {
			best_x_distance = distance
			best_target = target
			best_hit_x = min(max(hit_x, node.bounds.x), node.bounds.x+node.bounds.w-0.5)
		}
	}
	if best_x_distance == 1e30 { return }
	line_window := window
	if _, line_available := editor_window_line(line_window, best_line); !line_available {
		if semantic_zoom_active(view) {
			if cached := semantic_zoom_find_window(view, best_line); cached != nil { line_window = cached }
		} else if manual_folding_projection_active(view) {
			if cached := manual_folding_cached_window(view, best_line); cached != nil { line_window = cached }
		}
	}
	line, line_found := editor_window_line(line_window, best_line)
	if !line_found { return }
	position, hit := alicorn.text_node_hit_test(rt, best_target.node, best_hit_x, best_y)
	if !hit { return }
	display_line, display_found := editor_display_line_for_target(line_window, line, best_target)
	if !display_found { return }
	return editor_normalize_source_position(&display_line, editor_display_to_source(&display_line, position.byte)), position.affinity, true
}

editor_source_at_pointer :: proc(
	app: ^App,
	rt: ^alicorn.Runtime,
	x, y: f32,
	clamp_to_viewport := false,
) -> (source_byte: u64, affinity: alicorn.Text_Affinity, ok: bool) {
	if app == nil || rt == nil || app.editor_scroll_owner == 0 { return }
	document, found := find_document(&app.backend.state, app.backend.state.active)
	if !found { return }
	view_index, view_ok := app_editor_view_ensure(app, document.id)
	if !view_ok { return }
	view := &app.editor_views[view_index]
	window, window_matches := editor_view_window(view, &app.editor_window, app.editor_window_ready, document.id, document.editor_revision)
	if !window_matches && manual_folding_projection_active(view) {
		if cached := manual_folding_any_window(view, document.id, document.editor_revision); cached != nil {
			window, window_matches = cached, true
		}
	}
	if !window_matches { return }
	return editor_source_at_pointer_for_rows(
		app, rt, app.editor_scroll_owner, document.id, view, window,
		app.editor_row_targets[:], x, y, clamp_to_viewport,
	)
}

editor_ensure_line_visible :: proc(
	rt: ^alicorn.Runtime,
	view: ^Editor_View_State,
	owner: alicorn.Node_ID,
	logical_line: int,
	reason: string,
) -> bool {
	if view != nil && view.wrap_height_index_ready {
		return alicorn.virtual_list_variable_ensure_visible(
			rt, editor_geometry_index(view), owner, editor_geometry_row(view, logical_line), reason,
		)
	}
	return alicorn.virtual_list_ensure_visible(rt, owner, logical_line, reason)
}

editor_pointer_outside_viewport :: proc(rt: ^alicorn.Runtime, owner_id: alicorn.Node_ID, x, y: f32) -> (outside: bool, dx, dy: f32) {
	if rt == nil || owner_id == 0 { return }
	owner, found := alicorn.node_info(rt, owner_id)
	if !found || owner.scroll_viewport_width <= 0 || owner.scroll_viewport_height <= 0 { return }
	left, top := owner.bounds.x, owner.bounds.y
	right, bottom := left+owner.scroll_viewport_width, top+owner.scroll_viewport_height
	if x < left { dx = -editor_selection_autoscroll_step(left-x) }
	if x >= right { dx = editor_selection_autoscroll_step(x-right+0.5) }
	if y < top { dy = -editor_selection_autoscroll_step(top-y) }
	if y >= bottom { dy = editor_selection_autoscroll_step(y-bottom+0.5) }
	return dx != 0 || dy != 0, dx, dy
}

editor_schedule_selection_autoscroll :: proc(app: ^App, outside: bool) {
	if app == nil { return }
	if outside {
		_ = alicorn.application_schedule_after(app.services.scheduler, .Frequent, EDITOR_SELECTION_AUTOSCROLL_INTERVAL_NS)
	} else {
		_ = alicorn.application_cancel_scheduled_wake(app.services.scheduler, .Frequent)
	}
}

editor_update_pointer_selection :: proc(app: ^App, rt: ^alicorn.Runtime, view: ^Editor_View_State) -> bool {
	if app == nil || rt == nil || view == nil || !view.dragging_selection || !view.drag_pointer_valid { return false }
	document, document_found := find_document(&app.backend.state, view.document_id)
	if !document_found || document.id != app.backend.state.active { return false }
	window: ^Editor_Window
	source_byte: u64
	affinity: alicorn.Text_Affinity
	hit := false
	semantic := semantic_zoom_active(view)
	if semantic {
		source_byte, affinity, window, hit = semantic_zoom_pointer_context(app, rt, view, view.drag_pointer_x, view.drag_pointer_y, true)
		if window == nil || window.editor_revision != document.editor_revision { hit = false }
	} else {
		if view.zoom.depth > 0 { return false }
		authoritative: bool
		window, authoritative = editor_view_window(view, &app.editor_window, app.editor_window_ready, document.id, document.editor_revision)
		if !authoritative { return false }
		source_byte, affinity, hit = editor_source_at_pointer(app, rt, view.drag_pointer_x, view.drag_pointer_y, true)
	}
	old_anchor, old_caret := view.selection_anchor, view.caret_byte
	old_anchor_affinity, old_caret_affinity := view.anchor_affinity, view.caret_affinity
	selection_scope: alicorn.Application_Mutation_Scope
	if hit {
		when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED {
			selection_scope = alicorn.application_mutation_begin(
				rt, "active editor selection", .Description, app.selection_diagnostic_revision,
				"pointer selection drag",
			)
		}
		_ = editor_extend_pointer_selection(view, window, source_byte, affinity)
		if semantic && semantic_zoom_selection_crosses_fold(view, min(view.selection_anchor, view.caret_byte), max(view.selection_anchor, view.caret_byte)) {
			view.selection_anchor, view.caret_byte = old_anchor, old_caret
			view.anchor_affinity, view.caret_affinity = old_anchor_affinity, old_caret_affinity
		}
	}
	outside, dx, dy := editor_pointer_outside_viewport(rt, app.editor_scroll_owner, view.drag_pointer_x, view.drag_pointer_y)
	scrolled := false
	if outside {
		if owner, found := alicorn.node_info(rt, app.editor_scroll_owner); found {
			if dy != 0 { scrolled = alicorn.scroll_region_set_offset(rt, app.editor_scroll_owner, owner.scroll_offset_y+dy, "Scratchpad selection drag autoscrolled vertically") || scrolled }
			if dx != 0 { scrolled = alicorn.scroll_region_set_offset_x(rt, app.editor_scroll_owner, owner.scroll_offset_x+dx, "Scratchpad selection drag autoscrolled horizontally") || scrolled }
		}
	}
	editor_schedule_selection_autoscroll(app, outside && scrolled)
	changed := old_anchor != view.selection_anchor || old_caret != view.caret_byte ||
	           old_anchor_affinity != view.anchor_affinity || old_caret_affinity != view.caret_affinity
	if changed {
		when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED {
			application_selection_diagnostic_revision_advance(app)
		}
		if !scrolled { alicorn.invalidate_root(rt, "Scratchpad editor pointer selection extended") }
	}
	when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED {
		if hit { alicorn.application_mutation_end(rt, &selection_scope, app.selection_diagnostic_revision) }
	}
	return changed || scrolled
}

// editor_presentation_window keeps a last-good projection visible across an
// authoritative revision change. The bool remains strict: only an exact
// revision match grants source/edit interaction authority.
editor_presentation_window :: proc(
	view: ^Editor_View_State,
	base: ^Editor_Window,
	base_ready: bool,
	document_id: string,
	editor_revision: u64,
) -> (window: ^Editor_Window, authoritative: bool) {
	window, authoritative = editor_view_window(view, base, base_ready, document_id, editor_revision)
	if authoritative { return }
	if view != nil && view.optimistic_window_ready && view.optimistic_window.document_id == document_id {
		// Keep the newest user-visible projection while a fresh authoritative
		// window is in flight. This snapshot is presentation-only: callers must
		// continue to use the strict authority result for editing and hit testing.
		return &view.optimistic_window, false
	}
	if view != nil && view.source_window_ready && view.source_window.document_id == document_id {
		// Each editor view retains its own bounded range. A different view of the
		// same resource may have requested another range in the meantime.
		return &view.source_window, false
	}
	if base_ready && base != nil && base.document_id == document_id {
		// Revision mismatch invalidates interaction authority, not immediately
		// the pixels: this snapshot may remain visible until its replacement is
		// installed as one retained-tree update.
		return base, false
	}
	return nil, false
}

// Editor-local pointer placement is owned by the durable scroll region. The
// generic text-input owner captures the pointer; realized rows provide only
// shaped geometry, and Scratchpad retains caret/selection as source bytes.
pinned_source_at_pointer :: proc(
	app: ^App,
	rt: ^alicorn.Runtime,
	x, y: f32,
) -> (pin_id: bridge.Pin_ID, logical_line: int, source_byte: u64, affinity: alicorn.Text_Affinity, ok: bool) {
	if app==nil || rt==nil || !app.pinned.visible {return}
	for target in app.pinned.read_row_targets {
		node,found:=alicorn.node_info(rt,target.node)
		if !found || x<node.bounds.x || x>=node.bounds.x+node.bounds.w ||
			y<node.bounds.y || y>=node.bounds.y+node.bounds.h {continue}
		pin,pin_found:=pinned_pin_at_row(&app.pinned.snapshot,target.row)
		if !pin_found || pin.id!=target.pin || pin.status!="current" {continue}
		page,item,row_found:=pinned_find_row(&app.pinned,target.row)
		if !row_found || page==nil || page.window.epoch!=app.pinned.snapshot.epoch ||
			page.window.revision!=app.pinned.snapshot.revision || item.kind=="status" ||
			item.offset<0 || item.length<0 || item.offset+item.length>len(page.data) {continue}
		bytes:=page.data[item.offset:item.offset+item.length]
		line,projected:=editor_project_line(bytes,u64(max(item.start_byte,0)),u64(max(item.source_line,0)),context.temp_allocator)
		if !projected {continue}
		defer delete(line.display,context.temp_allocator)
		defer delete(line.display_bytes,context.temp_allocator)
		position,hit:=alicorn.text_node_hit_test(rt,target.node,x,y)
		if !hit {continue}
		source_byte=editor_normalize_source_position(&line,editor_display_to_source(&line,position.byte))
		first:=u64(max(pin.start_byte,item.start_byte))
		last:=u64(max(pin.start_byte,min(pin.end_byte,item.end_byte)))
		if last<first {continue}
		source_byte=min(max(source_byte,first),last)
		return pin.id,item.source_line,source_byte,position.affinity,true
	}
	return
}

editor_update_pinned_pointer_selection :: proc(app: ^App, rt: ^alicorn.Runtime, view: ^Editor_View_State) -> bool {
	if app == nil || rt == nil || view == nil || !app.pinned.editing ||
	   !view.dragging_selection || !view.drag_pointer_valid || view.document_id != app.pinned.edit_document_id { return false }
	document, document_found := find_document(&app.backend.state, app.pinned.edit_document_id)
	if !document_found { return false }
	window, window_matches := editor_view_window(view, &app.editor_window, app.editor_window_ready, document.id, document.editor_revision)
	if !window_matches { return false }
	source_byte, affinity, hit := editor_source_at_pointer_for_rows(
		app, rt, app.pinned.owner, document.id, view, window,
		app.pinned.edit_row_targets[:], view.drag_pointer_x, view.drag_pointer_y, true,
	)
	old_anchor, old_caret := view.selection_anchor, view.caret_byte
	old_anchor_affinity, old_caret_affinity := view.anchor_affinity, view.caret_affinity
	if hit {
		_ = editor_extend_pointer_selection(view, window, source_byte, affinity)
		pinned_edit_selection_sync(app)
	}
	outside, dx, dy := editor_pointer_outside_viewport(rt, app.pinned.owner, view.drag_pointer_x, view.drag_pointer_y)
	scrolled := false
	if outside {
		if owner, found := alicorn.node_info(rt, app.pinned.owner); found {
			if dy != 0 { scrolled = alicorn.scroll_region_set_offset(rt, app.pinned.owner, owner.scroll_offset_y+dy, "Pinned text selection autoscrolled vertically") || scrolled }
			if dx != 0 { scrolled = alicorn.scroll_region_set_offset_x(rt, app.pinned.owner, owner.scroll_offset_x+dx, "Pinned text selection autoscrolled horizontally") || scrolled }
		}
	}
	editor_schedule_selection_autoscroll(app, outside && scrolled)
	changed := old_anchor != view.selection_anchor || old_caret != view.caret_byte ||
	           old_anchor_affinity != view.anchor_affinity || old_caret_affinity != view.caret_affinity
	if changed || scrolled { alicorn.invalidate_root(rt, "Pinned source selection changed") }
	return changed || scrolled
}

editor_pointer :: proc(state: rawptr, rt: ^alicorn.Runtime, event: alicorn.Pointer_Event, target: alicorn.Node_ID) {
	app := cast(^App)state
	if app == nil || !app.backend.started || (app.editor_scroll_owner == 0 && (!app.pinned.editing || app.pinned.owner == 0)) { return }
	editor_task_marker_pointer_finish(app, rt, event)
	defer pinned_edit_selection_sync(app)
	if event.kind == .Move {
		if captured, found := alicorn.node_info(rt, alicorn.captured_node(rt)); found &&
		   captured.kind == .Split_Handle && captured.split_owner == app.workspace_editor_split_node {
			alicorn.invalidate_root(rt, "Scratchpad editor width changed during split resize")
			return
		}
	}
	if event.kind == .Cancel || event.kind == .Up {
		drag_ended := false
		for &view in app.editor_views {
			if view.dragging_selection {
				view.dragging_selection = false
				view.drag_pointer_valid = false
				drag_ended = true
			}
		}
		editor_schedule_selection_autoscroll(app, false)
		if event.kind == .Up && drag_ended { alicorn.invalidate_root(rt, "Scratchpad text selection ended") }
		return
	}
	pinned_drag_active:=false
	if app.pinned.editing {
		if view_index:=editor_view_find(app.editor_views[:],app.pinned.edit_document_id);view_index>=0 {
			pinned_drag_active=app.editor_views[view_index].dragging_selection
		}
	}
	pinned_capture := app.pinned.editing && app.pinned.owner != 0 &&
	                  (alicorn.captured_node(rt) == app.pinned.owner || pinned_drag_active)
	if event.kind == .Move && pinned_capture {
		if view_index := editor_view_find(app.editor_views[:], app.pinned.edit_document_id); view_index >= 0 {
			view := &app.editor_views[view_index]
			if view.dragging_selection {
				view.drag_pointer_x, view.drag_pointer_y = event.x, event.y
				view.drag_pointer_valid = true
				_ = editor_update_pinned_pointer_selection(app, rt, view)
				_ = alicorn.focus(rt, app.pinned.owner)
			}
		}
		return
	}
	if event.kind == .Move {
		if document, found := find_document(&app.backend.state, app.backend.state.active); found {
			if view_index := editor_view_find(app.editor_views[:], document.id); view_index >= 0 {
				view := &app.editor_views[view_index]
				if view.dragging_selection && alicorn.captured_node(rt) == app.editor_scroll_owner {
					view.drag_pointer_x, view.drag_pointer_y = event.x, event.y
					view.drag_pointer_valid = true
					_ = editor_update_pointer_selection(app, rt, view)
					_ = alicorn.focus(rt, app.editor_scroll_owner)
				}
			}
			return
		}
	}
	if event.kind != .Down || event.button != 1 { return }
	if app.pinned.editing && app.editor_scroll_owner!=0 && target==app.editor_scroll_owner {
		pinned_edit_finish(app,rt,false)
		if app.pinned.editing {return}
	}
	if app.pinned.owner!=0 && app.pinned.visible {
		clicked_pin,clicked_line,clicked_byte,clicked_affinity,hit:=
			pinned_source_at_pointer(app,rt,event.x,event.y)
		if hit && (!app.pinned.editing || clicked_pin!=app.pinned.edit_pin) {
			if app.pinned.editing {
				pinned_edit_finish(app,rt,false)
				if app.pinned.editing {return}
			}
			pinned_edit_begin(app,rt,clicked_pin,
				initial_byte=clicked_byte,
				initial_line=clicked_line,
				initial_affinity=clicked_affinity,
				place_initial_caret=true)
			if app.pinned.editing && app.pinned.edit_pin==clicked_pin {
				if view_index:=editor_view_find(app.editor_views[:],app.pinned.edit_document_id);view_index>=0 {
					view:=&app.editor_views[view_index]
					document,document_found:=find_document(&app.backend.state,app.pinned.edit_document_id)
					if document_found {
						window,window_matches:=editor_view_window(view,&app.editor_window,app.editor_window_ready,document.id,document.editor_revision)
						if window_matches && editor_apply_pointer_selection(view,window,clicked_byte,clicked_affinity,event.click_count,event.modifiers.shift) {
							pinned_edit_selection_sync(app)
							view.dragging_selection=true
							view.drag_pointer_x,view.drag_pointer_y=event.x,event.y
							view.drag_pointer_valid=true
						}
					}
				}
				_ = alicorn.focus(rt,app.pinned.owner)
				alicorn.invalidate_root(rt,"Scratchpad activated and placed the caret in a pinned passage")
			}
			return
		}
	}
	pinned_down := app.pinned.editing && app.pinned.owner != 0 && target == app.pinned.owner
	if pinned_down {
		pointer_on_text:=false
		for row_target in app.pinned.edit_row_targets {
			if row_node,found:=alicorn.node_info(rt,row_target.node);found &&
				event.x>=row_node.bounds.x && event.x<row_node.bounds.x+row_node.bounds.w &&
				event.y>=row_node.bounds.y && event.y<row_node.bounds.y+row_node.bounds.h {
				pointer_on_text=true
				break
			}
		}
		if !pointer_on_text {return}
		document, found := find_document(&app.backend.state, app.pinned.edit_document_id)
		if !found { return }
		view_index := editor_view_find(app.editor_views[:], document.id)
		if view_index < 0 { return }
		view := &app.editor_views[view_index]
		window, window_matches := editor_view_window(view, &app.editor_window, app.editor_window_ready, document.id, document.editor_revision)
		if !window_matches { return }
		source_byte, affinity, hit := editor_source_at_pointer_for_rows(
			app, rt, app.pinned.owner, document.id, view, window,
			app.pinned.edit_row_targets[:], event.x, event.y,
		)
		if !hit { return }
		editor_undo_group_break(view)
		view.pending_document_edge = .None
		view.pending_document_edge_shift = false
		if !editor_apply_pointer_selection(view, window, source_byte, affinity, event.click_count, event.modifiers.shift) { return }
		pinned_edit_selection_sync(app)
		view.dragging_selection = true
		view.drag_pointer_x, view.drag_pointer_y = event.x, event.y
		view.drag_pointer_valid = true
		if caret_line, caret_line_found := editor_line_for_source(window, view.caret_byte); caret_line_found {
			_ = pinned_edit_ensure_line_visible(app, rt, caret_line.logical_line)
		}
		_ = alicorn.focus(rt, app.pinned.owner)
		alicorn.invalidate_root(rt, "Scratchpad placed a selection in the pinned source passage")
		return
	}
	if app.editor_scroll_owner == 0 || target != app.editor_scroll_owner { return }
	document, found := find_document(&app.backend.state, app.backend.state.active)
	if !found { return }
	view_index, view_ok := app_editor_view_ensure(app, document.id)
	if !view_ok { return }
	view := &app.editor_views[view_index]
	if view.zoom.depth > 0 && !semantic_zoom_active(view) { semantic_zoom_reveal_input(app, rt, view) }
	if semantic_zoom_active(view) {
		if source, affinity, window, ok := semantic_zoom_pointer_context(app, rt, view, event.x, event.y); ok && window != nil {
			old_anchor, old_caret := view.selection_anchor, view.caret_byte
			old_anchor_affinity, old_caret_affinity := view.anchor_affinity, view.caret_affinity
			editor_undo_group_break(view)
			view.pending_document_edge, view.pending_document_edge_shift = .None, false
			selection_scope: alicorn.Application_Mutation_Scope
			when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED {
				selection_scope = alicorn.application_mutation_begin(
					rt, "active editor selection", .Description, app.selection_diagnostic_revision,
					"semantic zoom pointer selection placed",
				)
			}
			if editor_apply_pointer_selection(view, window, source, affinity, event.click_count, event.modifiers.shift) {
				if event.modifiers.shift && semantic_zoom_selection_crosses_fold(view,
					min(view.selection_anchor, view.caret_byte), max(view.selection_anchor, view.caret_byte)) {
					view.selection_anchor, view.caret_byte = old_anchor, old_caret
					view.anchor_affinity, view.caret_affinity = old_anchor_affinity, old_caret_affinity
					set_error(app, "Expand collapsed content before selecting across it.")
					alicorn.invalidate_root(rt, "Scratchpad refused a selection spanning hidden semantic content")
					when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED { alicorn.application_mutation_end(rt, &selection_scope, app.selection_diagnostic_revision) }
					return
				}
				view.zoom.anchor_byte = view.caret_byte
				if line, found := editor_line_for_source(window, view.caret_byte); found { view.zoom.anchor_line = line.logical_line }
				view.dragging_selection = true
				view.drag_pointer_x, view.drag_pointer_y = event.x, event.y
				view.drag_pointer_valid = true
				when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED {
					if old_anchor != view.selection_anchor || old_caret != view.caret_byte { application_selection_diagnostic_revision_advance(app) }
					alicorn.application_mutation_end(rt, &selection_scope, app.selection_diagnostic_revision)
				}
				_ = alicorn.focus(rt, app.editor_scroll_owner)
				alicorn.invalidate_root(rt, "Scratchpad selected an authoritative source position in semantic zoom")
			} else {
				when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED { alicorn.application_mutation_end(rt, &selection_scope, app.selection_diagnostic_revision) }
			}
		}
		return
	}
	if source_byte, affinity, ok := editor_source_at_pointer(app, rt, event.x, event.y); ok {
		editor_undo_group_break(view)
		view.pending_document_edge = .None
		view.pending_document_edge_shift = false
		window, authoritative := editor_view_window(view, &app.editor_window, app.editor_window_ready, document.id, document.editor_revision)
		if !authoritative { return }
		selection_scope: alicorn.Application_Mutation_Scope
		when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED {
			selection_scope = alicorn.application_mutation_begin(
				rt, "active editor selection", .Description, app.selection_diagnostic_revision,
				"pointer selection placed",
			)
		}
		if !editor_apply_pointer_selection(view, window, source_byte, affinity, event.click_count, event.modifiers.shift) {
			when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED { alicorn.application_mutation_end(rt, &selection_scope, app.selection_diagnostic_revision) }
			return
		}
		if !event.modifiers.shift && !event.modifiers.control && !event.modifiers.alt && !event.modifiers.super &&
		   event.click_count <= 1 && !view.preedit_active && len(app.editor_edits) == 0 {
			if marker_start, marker_end, hit := editor_task_marker_at_pointer(app, rt, window, event.x, event.y); hit {
				view.task_toggle_pending = true
				view.task_toggle_start, view.task_toggle_end = marker_start, marker_end
				view.task_toggle_revision = document.editor_revision
				view.task_toggle_x, view.task_toggle_y = event.x, event.y
			}
		}
		when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED { application_selection_diagnostic_revision_advance(app) }
		view.dragging_selection = true
		view.drag_pointer_x, view.drag_pointer_y = event.x, event.y
		view.drag_pointer_valid = true
		_ = alicorn.focus(rt, app.editor_scroll_owner)
		alicorn.invalidate_root(rt, "Scratchpad editor pointer selection placed")
		when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED { alicorn.application_mutation_end(rt, &selection_scope, app.selection_diagnostic_revision) }
	}
}
