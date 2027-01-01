package main

import "core:mem"
import "core:strings"
import alicorn "alicorn:runtime"

// Pane commands: splitting, walking between, moving, sizing and zooming panes.
// They change only where views are. Documents, shells and Git stay as they are.

Pane_Direction :: enum { Left, Right, Up, Down }

Pane_Rect :: struct {
	group_id: Pane_Group_ID,
	x, y, w, h: f32,
}

PANE_RESIZE_STEP :: f32(0.05)

pane_direction_axis :: proc(direction: Pane_Direction) -> Workbench_Split_Axis {
	return .Horizontal if direction == .Left || direction == .Right else .Vertical
}

pane_direction_before :: proc(direction: Pane_Direction) -> bool {
	return direction == .Left || direction == .Up
}

// workbench_group_rects places every pane in a unit square, from the split tree
// alone, so walking between panes does not depend on what was drawn last.
workbench_group_rects :: proc(state: ^Workbench_State, allocator := context.temp_allocator) -> [dynamic]Pane_Rect {
	rects := make([dynamic]Pane_Rect, 0, len(state.groups), allocator=allocator)
	place :: proc(state: ^Workbench_State, rects: ^[dynamic]Pane_Rect, node_id: Pane_Node_ID, x, y, w, h: f32) {
		index := workbench_node_find(state, node_id)
		if index < 0 { return }
		node := state.nodes[index]
		if node.kind == .Group {
			append(rects, Pane_Rect{node.group_id, x, y, w, h})
			return
		}
		at := clamp(node.preferred_position, 0.1, 0.9)
		if node.axis == .Horizontal {
			place(state, rects, node.first_child_id, x, y, w*at, h)
			place(state, rects, node.second_child_id, x+w*at, y, w*(1-at), h)
		} else {
			place(state, rects, node.first_child_id, x, y, w, h*at)
			place(state, rects, node.second_child_id, x, y+h*at, w, h*(1-at))
		}
	}
	place(state, &rects, state.root_node_id, 0, 0, 1, 1)
	return rects
}

// workbench_group_neighbor is the pane on that side which shares the most edge.
workbench_group_neighbor :: proc(state: ^Workbench_State, group_id: Pane_Group_ID, direction: Pane_Direction) -> (neighbor: Pane_Group_ID) {
	rects := workbench_group_rects(state)
	defer delete(rects)
	from: Pane_Rect
	for rect in rects { if rect.group_id == group_id { from = rect; break } }
	if from.group_id == 0 { return }
	best: f32 = 0.0005
	for rect in rects {
		if rect.group_id == group_id { continue }
		gap, shared: f32
		switch direction {
		case .Left:  gap = rect.x+rect.w-from.x
		case .Right: gap = from.x+from.w-rect.x
		case .Up:    gap = rect.y+rect.h-from.y
		case .Down:  gap = from.y+from.h-rect.y
		}
		if abs(gap) > 0.001 { continue }
		if pane_direction_axis(direction) == .Horizontal {
			shared = min(rect.y+rect.h, from.y+from.h)-max(rect.y, from.y)
		} else {
			shared = min(rect.x+rect.w, from.x+from.w)-max(rect.x, from.x)
		}
		if shared > best+0.0005 { best, neighbor = shared, rect.group_id }
	}
	return
}

// workbench_node_position_set moves a divider. The token tells the split that is
// already on screen to follow.
workbench_node_position_set :: proc(state: ^Workbench_State, node: ^Workbench_Pane_Node, position: f32) {
	node.preferred_position = clamp(position, 0.1, 0.9)
	state.next_position_token += 1
	node.position_token = state.next_position_token
}

// workbench_group_resize moves the divider nearest to the pane in that direction.
workbench_group_resize :: proc(state: ^Workbench_State, group_id: Pane_Group_ID, axis: Workbench_Split_Axis, amount: f32) -> bool {
	group_index := workbench_group_find(state, group_id)
	if group_index < 0 { return false }
	child := state.groups[group_index].node_id
	for _ in 0..<len(state.nodes) {
		child_index := workbench_node_find(state, child)
		if child_index < 0 || state.nodes[child_index].parent_id == 0 { return false }
		parent_index := workbench_node_find(state, state.nodes[child_index].parent_id)
		if parent_index < 0 { return false }
		parent := &state.nodes[parent_index]
		if parent.axis == axis {
			change := amount if parent.first_child_id == child else -amount
			workbench_node_position_set(state, parent, parent.preferred_position+change)
			return true
		}
		child = parent.id
	}
	return false
}

// workbench_panes_even_out gives panes that share a direction equal room.
workbench_panes_even_out :: proc(state: ^Workbench_State) -> bool {
	span :: proc(state: ^Workbench_State, node_id: Pane_Node_ID, axis: Workbench_Split_Axis) -> int {
		index := workbench_node_find(state, node_id)
		if index < 0 || state.nodes[index].kind == .Group { return 1 }
		node := state.nodes[index]
		first, second := span(state, node.first_child_id, axis), span(state, node.second_child_id, axis)
		return first+second if node.axis == axis else max(first, second)
	}
	changed := false
	for &node in state.nodes {
		if node.kind != .Split { continue }
		first, second := span(state, node.first_child_id, node.axis), span(state, node.second_child_id, node.axis)
		workbench_node_position_set(state, &node, f32(first)/f32(first+second))
		changed = true
	}
	return changed
}

workbench_groups_swap :: proc(state: ^Workbench_State, a, b: Pane_Group_ID) -> bool {
	a_index, b_index := workbench_group_find(state, a), workbench_group_find(state, b)
	if a == b || a_index < 0 || b_index < 0 { return false }
	a_node, b_node := workbench_node_find(state, state.groups[a_index].node_id), workbench_node_find(state, state.groups[b_index].node_id)
	if a_node < 0 || b_node < 0 { return false }
	state.nodes[a_node].group_id, state.nodes[b_node].group_id = b, a
	state.groups[a_index].node_id, state.groups[b_index].node_id = state.groups[b_index].node_id, state.groups[a_index].node_id
	return true
}

// workbench_group_place_before puts a pane that was just split off on the left or
// above. A split always makes the new pane second.
workbench_group_place_before :: proc(state: ^Workbench_State, group_id: Pane_Group_ID) -> bool {
	group_index := workbench_group_find(state, group_id)
	if group_index < 0 { return false }
	leaf_index := workbench_node_find(state, state.groups[group_index].node_id)
	if leaf_index < 0 { return false }
	parent_index := workbench_node_find(state, state.nodes[leaf_index].parent_id)
	if parent_index < 0 { return false }
	parent := &state.nodes[parent_index]
	if parent.second_child_id != state.groups[group_index].node_id { return true }
	parent.first_child_id, parent.second_child_id = parent.second_child_id, parent.first_child_id
	parent.preferred_position = 1-parent.preferred_position
	return true
}

// workbench_model_view_move_beside takes a view out of its pane and gives it a
// new one at a side of the target pane.
workbench_model_view_move_beside :: proc(
	model: ^Workbench_Model,
	window_id: Window_ID,
	view_id: View_ID,
	target_group_id: Pane_Group_ID,
	direction: Pane_Direction,
	position: f32 = 0.5,
) -> (group_id: Pane_Group_ID, ok: bool) {
	window_index := workbench_model_window_find(model, window_id)
	if window_index < 0 { return }
	window := &model.windows[window_index]
	view_index := workbench_view_find(window, view_id)
	if view_index < 0 || workbench_group_find(window, target_group_id) < 0 { return }
	source_group_id := window.views[view_index].group_id
	source_count := 0
	for view in window.views { if view.group_id == source_group_id { source_count += 1 } }
	if source_group_id == target_group_id && source_count < 2 { return }
	if source_group_id != target_group_id && !workbench_model_view_move(model, view_id, window_id, target_group_id) { return }
	group_id, ok = workbench_model_view_move_to_new_group(model, window_id, view_id, pane_direction_axis(direction), position)
	if ok && pane_direction_before(direction) { _ = workbench_group_place_before(window, group_id) }
	return
}

// app_workbench_view_move puts a view in another pane. A pane has one tab for a
// document, so moving onto a pane that has it leaves that tab.
app_workbench_view_move :: proc(app: ^App, view_id: View_ID, group_id: Pane_Group_ID) -> bool {
	window := app_workbench_window(app)
	if window == nil { return false }
	index := workbench_view_find(window, view_id)
	if index < 0 { return false }
	view := window.views[index]
	if twin := app_workbench_group_twin(window, view, group_id); twin != 0 {
		_ = workbench_group_activate_view(window, group_id, twin)
		return app_workbench_view_remove(app, view_id)
	}
	return workbench_model_view_move(&app.workbench_model, view_id, app.primary_workbench_window_id, group_id)
}

// app_workbench_group_twin is another view of the same document in a pane.
app_workbench_group_twin :: proc(window: ^Workbench_State, view: Workbench_View, group_id: Pane_Group_ID) -> View_ID {
	if view.kind != .Editor { return {} }
	for other in window.views {
		if other.id != view.id && other.kind == .Editor && other.group_id == group_id && other.resource.id == view.resource.id { return other.id }
	}
	return {}
}

// app_workbench_view_remove takes a view away and leaves what it showed alone.
app_workbench_view_remove :: proc(app: ^App, view_id: View_ID) -> bool {
	if !workbench_model_view_close(&app.workbench_model, view_id) { return false }
	if index := editor_view_find_by_id(app.editor_views[:], u64(view_id)); index >= 0 {
		editor_view_remove(&app.editor_views, index)
	}
	return true
}

// app_workbench_view_focus_request sends the focus to a view. A palette that the
// command came from does not first give it back to where it was.
app_workbench_view_focus_request :: proc(app: ^App, view_id: View_ID) {
	app.workbench_pending_view_focus_id = view_id
	app.command_palette_component.restore_focus = false
}

// app_workbench_settle makes the focused pane's view the one that takes the keys,
// after a change to the panes.
app_workbench_settle :: proc(app: ^App, rt: ^alicorn.Runtime) {
	editor_panes_sync(app, rt)
	if view, found := app_workbench_active_view(app); found {
		if view.kind == .Editor && app.backend.started && app.backend.state.active != view.resource.id && !floating_window_contains(app, view.resource.id) {
			select_document(app, rt, view.resource.id)
		}
		app_workbench_view_focus_request(app, view.id)
	}
	if rt != nil { alicorn.invalidate_root(rt, "Scratchpad panes changed") }
}

// app_workbench_view_close answers closing a tab. The last view of a document
// takes the document with it; any other view goes alone.
app_workbench_view_close :: proc(app: ^App, rt: ^alicorn.Runtime, view_id: View_ID) {
	window := app_workbench_window(app)
	if window == nil { return }
	index := workbench_view_find(window, view_id)
	if index < 0 { return }
	view := window.views[index]
	if view.kind == .Editor && app_workbench_document_view_count(app, view.resource.id) < 2 {
		request_close_document(app, rt, view.resource.id)
		return
	}
	workbench_layout_record(app)
	was_focused := view.group_id == window.focused_group_id
	if app_workbench_view_remove(app, view_id) && was_focused { app_workbench_settle(app, rt) }
	else if rt != nil { alicorn.invalidate_root(rt, "Scratchpad view closed") }
}

// app_workbench_split gives the focused view a second pane. A document gets a
// second view of itself, a terminal a new shell; there is one of each Git view,
// so those move.
app_workbench_split :: proc(app: ^App, rt: ^alicorn.Runtime, direction: Pane_Direction) -> bool {
	window := app_workbench_window(app)
	view, found := app_workbench_active_view(app)
	if window == nil || !found { return false }
	if app.workspace_search_mode && !workspace_search_deactivate(app, rt) { return false }
	if view.kind == .Terminal { return scratchpad_terminal_split(app, rt, direction) }
	if view.kind == .Editor && floating_window_contains(app, view.resource.id) { return false }
	if view.kind != .Editor {
		others := 0
		for other in window.views { if other.group_id == view.group_id && other.id != view.id { others += 1 } }
		if others == 0 {
			set_error(app, "This view is already alone in its pane. Open a file beside it instead.")
			return false
		}
		workbench_layout_record(app)
		if _, moved := workbench_model_view_move_beside(&app.workbench_model, app.primary_workbench_window_id, view.id, view.group_id, direction); !moved { workbench_layout_record_drop(app); return false }
		app_workbench_settle(app, rt)
		return true
	}
	workbench_layout_record(app)
	if document, open := find_document(&app.backend.state, view.resource.id); open && document.preview {
		_ = floating_window_pin_preview(app, rt, document.id)
		window = app_workbench_window(app)
	}
	duplicate, group_id, split := workbench_model_view_split(&app.workbench_model, app.primary_workbench_window_id, view.id, pane_direction_axis(direction))
	if !split { workbench_layout_record_drop(app); return false }
	if pane_direction_before(direction) { _ = workbench_group_place_before(window, group_id) }
	if !editor_view_adopt_place(app, view.id, duplicate, view.resource.id) {
		_ = workbench_model_view_close(&app.workbench_model, duplicate)
		workbench_layout_record_drop(app)
		return false
	}
	app_workbench_settle(app, rt)
	return true
}

app_workbench_focus_direction :: proc(app: ^App, rt: ^alicorn.Runtime, direction: Pane_Direction) -> bool {
	window := app_workbench_window(app)
	if window == nil { return false }
	neighbor := workbench_group_neighbor(window, window.focused_group_id, direction)
	if neighbor == 0 || !app_workbench_group_focus(app, rt, neighbor) { return false }
	if view, found := workbench_group_active_view(window, neighbor); found { app_workbench_view_focus_request(app, view.id) }
	return true
}

// app_workbench_move_direction moves the focused view to the pane on that side,
// or makes one there when there is none.
app_workbench_move_direction :: proc(app: ^App, rt: ^alicorn.Runtime, direction: Pane_Direction) -> bool {
	window := app_workbench_window(app)
	view, found := app_workbench_active_view(app)
	if window == nil || !found { return false }
	neighbor := workbench_group_neighbor(window, view.group_id, direction)
	if neighbor == 0 {
		others := 0
		for other in window.views { if other.group_id == view.group_id && other.id != view.id { others += 1 } }
		if others == 0 { return false }
	}
	workbench_layout_record(app)
	moved := false
	if neighbor != 0 { moved = app_workbench_view_move(app, view.id, neighbor) }
	else { _, moved = workbench_model_view_move_beside(&app.workbench_model, app.primary_workbench_window_id, view.id, view.group_id, direction) }
	if !moved { workbench_layout_record_drop(app); return false }
	if neighbor != 0 { window.focused_group_id = neighbor }
	app_workbench_settle(app, rt)
	return true
}

// app_workbench_pane_close gives a pane's tabs to its neighbour.
app_workbench_pane_close :: proc(app: ^App, rt: ^alicorn.Runtime) -> bool {
	window := app_workbench_window(app)
	if window == nil || len(window.groups) < 2 { return false }
	source := window.focused_group_id
	target: Pane_Group_ID
	for direction in ([4]Pane_Direction{.Left, .Up, .Right, .Down}) {
		if target = workbench_group_neighbor(window, source, direction); target != 0 { break }
	}
	if target == 0 { return false }
	workbench_layout_record(app)
	active: View_ID
	if view, found := workbench_group_active_view(window, target); found { active = view.id }
	ordered := workbench_group_views_ordered(window, source)
	defer delete(ordered)
	for view_id in ordered { _ = app_workbench_view_move(app, view_id, target) }
	window.focused_group_id = target
	if active != 0 { _ = workbench_group_activate_view(window, target, active) }
	app_workbench_settle(app, rt)
	return true
}

app_workbench_zoom_toggle :: proc(app: ^App, rt: ^alicorn.Runtime) -> bool {
	window := app_workbench_window(app)
	if window == nil || len(window.groups) < 2 { return false }
	workbench_layout_record(app)
	window.zoomed_group_id = window.focused_group_id if window.zoomed_group_id == 0 else {}
	app_workbench_settle(app, rt)
	return true
}

// Dropping a tab on a pane's edge splits the pane there. The value of the drop
// target carries the pane and the side.
WORKBENCH_EDGE_SEMANTIC_NAMESPACE :: u64(0x574F524B45444731)

workbench_edge_semantic_id :: proc(group_id: Pane_Group_ID, direction: Pane_Direction) -> alicorn.Semantic_ID {
	return {namespace=WORKBENCH_EDGE_SEMANTIC_NAMESPACE, value=u64(group_id)*4+u64(direction)}
}

workbench_edge_from_semantic_id :: proc(id: alicorn.Semantic_ID) -> (group_id: Pane_Group_ID, direction: Pane_Direction, ok: bool) {
	if id.namespace != WORKBENCH_EDGE_SEMANTIC_NAMESPACE || id.value < 4 { return }
	return Pane_Group_ID(id.value/4), Pane_Direction(id.value%4), true
}

// ---- layout history ----------------------------------------------------------

WORKBENCH_LAYOUT_HISTORY_MAX :: 32

// Workbench_Layout is where the views were. It holds no text, no shell and no
// scroll place: views keep those, so putting a layout back keeps them too.
Workbench_Layout :: struct {
	root_node_id: Pane_Node_ID,
	focused_group_id: Pane_Group_ID,
	zoomed_group_id: Pane_Group_ID,
	nodes: []Workbench_Pane_Node,
	groups: []Workbench_Pane_Group,
	views: []Workbench_View, // resource ids are owned
}

Workbench_Layout_History :: struct {
	undo, redo: [dynamic]Workbench_Layout,
}

workbench_layout_destroy :: proc(layout: ^Workbench_Layout) {
	for view in layout.views { delete(view.resource.id, context.allocator) }
	delete(layout.views, context.allocator)
	delete(layout.groups, context.allocator)
	delete(layout.nodes, context.allocator)
	layout^ = {}
}

workbench_layout_capture :: proc(window: ^Workbench_State) -> (layout: Workbench_Layout, ok: bool) {
	layout.root_node_id, layout.focused_group_id, layout.zoomed_group_id = window.root_node_id, window.focused_group_id, window.zoomed_group_id
	err: mem.Allocator_Error
	if layout.nodes, err = make([]Workbench_Pane_Node, len(window.nodes), context.allocator); err != nil { workbench_layout_destroy(&layout); return }
	if layout.groups, err = make([]Workbench_Pane_Group, len(window.groups), context.allocator); err != nil { workbench_layout_destroy(&layout); return }
	if layout.views, err = make([]Workbench_View, len(window.views), context.allocator); err != nil { workbench_layout_destroy(&layout); return }
	copy(layout.nodes, window.nodes[:])
	copy(layout.groups, window.groups[:])
	for view, index in window.views {
		layout.views[index] = view
		layout.views[index].resource.id = strings.clone(view.resource.id, context.allocator)
	}
	return layout, true
}

workbench_layout_list_clear :: proc(list: ^[dynamic]Workbench_Layout) {
	for &layout in list { workbench_layout_destroy(&layout) }
	clear(list)
}

workbench_layout_history_destroy :: proc(history: ^Workbench_Layout_History) {
	workbench_layout_list_clear(&history.undo)
	workbench_layout_list_clear(&history.redo)
	delete(history.undo)
	delete(history.redo)
	history^ = {}
}

// workbench_layout_record is called before a change to the panes.
workbench_layout_record :: proc(app: ^App) {
	window := app_workbench_window(app)
	if window == nil { return }
	layout, ok := workbench_layout_capture(window)
	if !ok { return }
	workbench_layout_list_clear(&app.workbench_layouts.redo)
	if len(app.workbench_layouts.undo) >= WORKBENCH_LAYOUT_HISTORY_MAX {
		workbench_layout_destroy(&app.workbench_layouts.undo[0])
		ordered_remove(&app.workbench_layouts.undo, 0)
	}
	append(&app.workbench_layouts.undo, layout)
}

// workbench_layout_record_drop forgets the last record when nothing changed.
workbench_layout_record_drop :: proc(app: ^App) {
	if len(app.workbench_layouts.undo) == 0 { return }
	layout := pop(&app.workbench_layouts.undo)
	workbench_layout_destroy(&layout)
}

app_workbench_layout_undo :: proc(app: ^App, rt: ^alicorn.Runtime, redo := false) -> bool {
	window := app_workbench_window(app)
	from, to := &app.workbench_layouts.undo, &app.workbench_layouts.redo
	if redo { from, to = to, from }
	if window == nil || len(from) == 0 { return false }
	current, captured := workbench_layout_capture(window)
	if !captured { return false }
	layout := pop(from)
	defer workbench_layout_destroy(&layout)
	append(to, current)
	return app_workbench_layout_apply(app, rt, layout, undo=true)
}

// workbench_layout_view_available says whether a view that has been closed since
// can be shown again. A layout never opens a document or starts a shell.
workbench_layout_view_available :: proc(app: ^App, view: Workbench_View) -> bool {
	switch view.kind {
	case .Editor: return document_is_open(&app.backend.state, view.resource.id)
	case .Terminal: return scratchpad_terminal_find(app, view.resource.instance_id) != nil
	case .History, .Diff: return true
	}
	return false
}

// app_workbench_layout_apply puts the views back where a layout had them. What
// has been closed for good is left out and its pane closes; what has been opened
// since stays, in the pane it is in or in the focused one.
app_workbench_layout_apply :: proc(app: ^App, rt: ^alicorn.Runtime, layout: Workbench_Layout, undo := false, settle := true) -> bool {
	window := app_workbench_window(app)
	if window == nil || len(layout.nodes) == 0 || len(layout.groups) == 0 { return false }
	group_in :: proc(layout: Workbench_Layout, id: Pane_Group_ID) -> bool {
		for group in layout.groups { if group.id == id { return true } }
		return false
	}
	placed :: proc(layout: Workbench_Layout, id: View_ID) -> int {
		for view, index in layout.views { if view.id == id { return index } }
		return -1
	}
	previous_focus := window.focused_group_id
	spare := layout.focused_group_id if group_in(layout, layout.focused_group_id) else layout.groups[0].id
	clear(&window.nodes)
	clear(&window.groups)
	append(&window.nodes, ..layout.nodes)
	append(&window.groups, ..layout.groups)
	// A divider that is already on screen has to be told where it was.
	for &node in window.nodes { if node.kind == .Split { workbench_node_position_set(window, &node, node.preferred_position) } }
	window.root_node_id, window.focused_group_id = layout.root_node_id, spare
	window.zoomed_group_id = layout.zoomed_group_id
	for view in layout.views {
		if workbench_view_find(window, view.id) >= 0 || !workbench_layout_view_available(app, view) { continue }
		if view.kind == .History || view.kind == .Diff {
			if existing, _ := app_workbench_group_find_view_kind(app, view.kind); existing != 0 { continue }
		}
		returned := view
		id, err := strings.clone(view.resource.id, window.allocator)
		if err != nil { continue }
		returned.resource.id = id
		append(&window.views, returned)
	}
	for index := len(window.views)-1; index >= 0; index -= 1 {
		view := &window.views[index]
		if at := placed(layout, view.id); at >= 0 {
			view.group_id, view.tab_order = layout.views[at].group_id, layout.views[at].tab_order
			continue
		}
		// A second view of a document that the layout did not have goes with the
		// split that made it.
		if view.kind == .Editor {
			known := false
			for old in layout.views { if old.kind == .Editor && old.resource.id == view.resource.id { known = true; break } }
			if known {
				if editor_index := editor_view_find_by_id(app.editor_views[:], u64(view.id)); editor_index >= 0 {
					editor_view_remove(&app.editor_views, editor_index)
				}
				delete(view.resource.id, window.allocator)
				ordered_remove(&window.views, index)
				continue
			}
		}
		// Showing a terminal is a layout change too. Undoing it hides it again.
		if undo && view.kind == .Terminal {
			delete(view.resource.id, window.allocator)
			ordered_remove(&window.views, index)
			continue
		}
		if !group_in(layout, view.group_id) { view.group_id = spare }
		group := &window.groups[workbench_group_find(window, view.group_id)]
		view.tab_order = group.next_tab_order
		group.next_tab_order += 1
	}
	for &group in window.groups {
		active := workbench_view_find(window, group.active_view_id)
		if active < 0 || window.views[active].group_id != group.id { group.active_view_id = workbench_group_first_view(window, group.id) }
	}
	for group in layout.groups { _ = workbench_group_collapse_if_empty(window, group.id) }
	if workbench_group_find(window, window.zoomed_group_id) < 0 || len(window.groups) < 2 { window.zoomed_group_id = {} }
	if workbench_group_find(window, window.focused_group_id) < 0 {
		window.focused_group_id = previous_focus if workbench_group_find(window, previous_focus) >= 0 else window.groups[0].id
	}
	workbench_reorder_history_clear(window)
	for state in app.terminals { state.hidden = scratchpad_terminal_view(app, state.session_id) == 0 }
	assert(workbench_state_valid(window), "a layout that is put back must be a valid one")
	if settle { app_workbench_settle(app, rt) }
	return true
}
