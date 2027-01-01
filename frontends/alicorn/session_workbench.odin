package main

import "core:mem"
import "core:slice"
import "core:strings"
import alicorn "alicorn:runtime"
import "bridge"

// The panes across a restart. What is saved names documents, kinds of view and
// terminals by number; node, group and view ids are made afresh. Restoring opens
// no file and starts no shell: a terminal comes back ended, with Start Shell.

SESSION_WORKBENCH_VERSION :: 1

@(private="file")
ARRANGEMENT_NAMES := [Workbench_Arrangement]string{.Free="free", .Code="code", .Git="git", .Review="review"}

@(private="file")
VIEW_KIND_NAMES := [Workbench_View_Kind]string{.Editor="editor", .History="history", .Diff="diff", .Terminal="terminal"}

session_workbench_capture :: proc(app: ^App, allocator: mem.Allocator) -> (result: bridge.Session_Workbench) {
	window := app_workbench_window(app)
	// Until the saved panes are in place there is nothing newer to save.
	if window == nil || !app.workbench_session_restored || !workbench_state_valid(window) { return }
	result.version = SESSION_WORKBENCH_VERSION
	result.arrangement = ARRANGEMENT_NAMES[app.workbench_arrangement]
	current := Workbench_Layout{
		root_node_id=window.root_node_id, focused_group_id=window.focused_group_id, zoomed_group_id=window.zoomed_group_id,
		nodes=window.nodes[:], groups=window.groups[:], views=window.views[:],
	}
	result.panes = session_panes_capture(app, current, true, allocator)
	saved := make([dynamic]bridge.Session_Arrangement, allocator)
	for layout, arrangement in app.workbench_arrangements {
		if arrangement == app.workbench_arrangement || len(layout.nodes) == 0 { continue }
		append(&saved, bridge.Session_Arrangement{name=ARRANGEMENT_NAMES[arrangement], panes=session_panes_capture(app, layout, false, allocator)})
	}
	result.saved = saved[:]
	return
}

@(private="file")
session_panes_capture :: proc(app: ^App, layout: Workbench_Layout, places: bool, allocator: mem.Allocator) -> []bridge.Session_Pane {
	panes := make([dynamic]bridge.Session_Pane, 0, len(layout.nodes), allocator)
	pending := make([dynamic]Pane_Node_ID, 0, len(layout.nodes), context.temp_allocator)
	append(&pending, layout.root_node_id)
	for len(pending) > 0 {
		id := pop(&pending)
		for node in layout.nodes {
			if node.id != id { continue }
			if node.kind == .Split {
				append(&panes, bridge.Session_Pane{split="row" if node.axis == .Horizontal else "column", position=node.preferred_position})
				append(&pending, node.second_child_id, node.first_child_id)
				break
			}
			append(&panes, session_pane_capture(app, layout, node.group_id, places, allocator))
			break
		}
	}
	return panes[:]
}

@(private="file")
session_pane_capture :: proc(app: ^App, layout: Workbench_Layout, group_id: Pane_Group_ID, places: bool, allocator: mem.Allocator) -> bridge.Session_Pane {
	pane := bridge.Session_Pane{focused=layout.focused_group_id == group_id, zoomed=layout.zoomed_group_id == group_id}
	active: View_ID
	for group in layout.groups { if group.id == group_id { active, pane.locked = group.active_view_id, group.locked } }
	views := make([dynamic]bridge.Session_Pane_View, allocator)
	order := make([dynamic]Workbench_View, context.temp_allocator)
	defer delete(order)
	for view in layout.views { if view.group_id == group_id { append(&order, view) } }
	slice.stable_sort_by(order[:], proc(a, b: Workbench_View) -> bool { return a.tab_order < b.tab_order })
	for view in order {
		saved := bridge.Session_Pane_View{kind=VIEW_KIND_NAMES[view.kind]}
		#partial switch view.kind {
		case .Editor:
			saved.document = view.resource.id
			if document, open := find_document(&app.backend.state, view.resource.id); open {
				// A tab that was never in front is still where the document was.
				saved.anchor, saved.cursor, saved.affinity = int(document.anchor_byte), int(document.cursor_byte), document.affinity
				saved.scroll_x, saved.scroll_y = document.scroll_x, document.scroll_y
			}
			if index := editor_view_find_by_id(app.editor_views[:], u64(view.id)); places && index >= 0 {
				state := &app.editor_views[index]
				saved.anchor, saved.cursor, saved.affinity = int(state.selection_anchor), int(state.caret_byte), u8(state.caret_affinity)
				saved.scroll_x, saved.scroll_y = state.scroll_x, semantic_zoom_session_scroll(state)
			}
		case .Terminal:
			state := scratchpad_terminal_find(app, view.resource.instance_id)
			if state == nil { continue }
			saved.terminal = state.number
		}
		if view.id == active { pane.active = len(views) }
		append(&views, saved)
	}
	pane.views = views[:]
	return pane
}

// session_workbench_restore runs once, when the first state of the backend has
// given every document its view.
session_workbench_restore :: proc(app: ^App) {
	if app == nil || app.workbench_session_restored || !app.backend.started || app.backend.state.revision == 0 || !app.workbench_documents_synced { return }
	app.workbench_session_restored = true
	saved := &app.backend.state.session_workbench
	window := app_workbench_window(app)
	if window == nil || saved.version != SESSION_WORKBENCH_VERSION { return }
	for name, arrangement in ARRANGEMENT_NAMES {
		if saved.arrangement == name { app.workbench_arrangement = arrangement }
	}
	layout, places, ok := session_panes_layout(app, saved.panes, true)
	if ok {
		defer workbench_layout_destroy(&layout)
		if app_workbench_layout_apply(app, nil, layout, settle=false) { session_places_restore(app, places) }
	}
	delete(places)
	for arrangement in saved.saved {
		for name, kind in ARRANGEMENT_NAMES {
			if arrangement.name != name || kind == app.workbench_arrangement { continue }
			other, unused, other_ok := session_panes_layout(app, arrangement.panes, false)
			delete(unused)
			if !other_ok { continue }
			workbench_layout_destroy(&app.workbench_arrangements[kind])
			app.workbench_arrangements[kind] = other
		}
	}
	for state in app.terminals { state.hidden = scratchpad_terminal_view(app, state.session_id) == 0 }
	// The backend says which document is active. It differs from the saved pane
	// when that pane's file is gone.
	if view, found := app_workbench_current_editor(app); found && view.resource.id != app.backend.state.active {
		if shown, open := app_workbench_document_view(app, app.backend.state.active); open {
			_ = workbench_group_activate_view(window, shown.group_id, shown.id)
			window.focused_group_id = shown.group_id
		}
	}
}

@(private="file")
Session_View_Place :: struct {
	view_id: View_ID,
	saved: bridge.Session_Pane_View, // borrowed from the backend state
}

// session_panes_layout gives saved panes ids of their own. live is the layout
// that is about to be shown, which may make ended terminals to fill its tabs.
@(private="file")
session_panes_layout :: proc(app: ^App, panes: []bridge.Session_Pane, live: bool) -> (layout: Workbench_Layout, places: [dynamic]Session_View_Place, ok: bool) {
	places = make([dynamic]Session_View_Place, context.temp_allocator)
	model := &app.workbench_model
	window := app_workbench_window(app)
	splits := 0
	for pane in panes { if pane.split != "" { splits += 1 } }
	if window == nil || len(panes) == 0 || len(panes) != 2*splits+1 { return }
	nodes := make([]Workbench_Pane_Node, len(panes), context.allocator)
	groups := make([dynamic]Workbench_Pane_Group, 0, splits+1, context.allocator)
	views := make([dynamic]Workbench_View, context.allocator)
	complete := false
	defer if !complete {
		for view in views { delete(view.resource.id, context.allocator) }
		delete(nodes, context.allocator)
		delete(groups)
		delete(views)
	}
	// Each split waits for its first side and then for its second.
	open := make([dynamic]int, context.temp_allocator)
	defer delete(open)
	for pane, index in panes {
		node := &nodes[index]
		node.id = Pane_Node_ID(model.next_node_id)
		model.next_node_id += 1
		if index > 0 {
			if len(open) == 0 { return }
			parent := &nodes[open[len(open)-1]]
			node.parent_id = parent.id
			if parent.first_child_id == 0 { parent.first_child_id = node.id }
			else { parent.second_child_id = node.id; pop(&open) }
		}
		if pane.split != "" {
			node.kind, node.axis, node.preferred_position = .Split, .Horizontal if pane.split == "row" else .Vertical, clamp(pane.position, 0.1, 0.9)
			append(&open, index)
			continue
		}
		group := Workbench_Pane_Group{id=Pane_Group_ID(model.next_group_id), node_id=node.id, next_tab_order=1, locked=pane.locked}
		model.next_group_id += 1
		node.kind, node.group_id = .Group, group.id
		for saved, at in pane.views {
			view, found := session_pane_view(app, saved, views[:], live)
			if !found { continue }
			view.group_id, view.tab_order, view.lifecycle_generation = group.id, group.next_tab_order, 1
			group.next_tab_order += 1
			append(&views, view)
			append(&places, Session_View_Place{view.id, saved})
			if at == pane.active || group.active_view_id == 0 { group.active_view_id = view.id }
		}
		append(&groups, group)
		if pane.focused || layout.focused_group_id == 0 { layout.focused_group_id = group.id }
		if pane.zoomed { layout.zoomed_group_id = group.id }
	}
	if len(open) != 0 { return }
	layout.root_node_id = nodes[0].id
	window.next_node_id, window.next_group_id, window.next_view_id = model.next_node_id, model.next_group_id, model.next_view_id
	layout.nodes, layout.groups, layout.views = nodes, groups[:], views[:]
	complete = true
	return layout, places, true
}

@(private="file")
session_pane_view :: proc(app: ^App, saved: bridge.Session_Pane_View, taken: []Workbench_View, live: bool) -> (view: Workbench_View, found: bool) {
	window := app_workbench_window(app)
	resource: string
	switch saved.kind {
	case "editor":
		document, open := find_document(&app.backend.state, saved.document)
		if !open { return }
		view.kind, resource = .Editor, document.id
		view.resource = {kind=.Document, instance_id=document.instance_id}
	case "history", "diff":
		if !app.backend.state.has_workspace { return }
		view.kind, resource = .History if saved.kind == "history" else .Diff, app_workbench_repository_identity(app)
		view.resource.kind = .Repository if view.kind == .History else .Revision
		for other in taken { if other.kind == view.kind { return } } // there is one of each
	case "terminal":
		if !SCRATCHPAD_TERMINAL_ENABLED || saved.terminal <= 0 { return }
		state: ^Scratchpad_Terminal
		for candidate in app.terminals { if candidate.number == saved.terminal { state = candidate } }
		if state == nil && live {
			state = scratchpad_terminal_create(app, start=false)
			if state != nil { state.number = saved.terminal }
		}
		if state == nil { return }
		view.kind, resource = .Terminal, app_workbench_repository_identity(app)
		view.resource = {kind=.Terminal_Session, instance_id=state.session_id}
	case: return
	}
	// A view that exists already keeps its id, once.
	existing: for candidate in window.views {
		if candidate.kind != view.kind || candidate.resource.instance_id != view.resource.instance_id || (view.kind == .Editor && candidate.resource.id != resource) { continue }
		for other in taken { if other.id == candidate.id { continue existing } }
		view.id = candidate.id
		break
	}
	if view.id == 0 {
		view.id = View_ID(app.workbench_model.next_view_id)
		app.workbench_model.next_view_id += 1
	}
	id, err := strings.clone(resource, context.allocator)
	if err != nil { return }
	view.resource.id = id
	return view, true
}

// session_places_restore puts the caret and the scroll position of every view
// where that view had them. The document itself only has those of one.
@(private="file")
session_places_restore :: proc(app: ^App, places: [dynamic]Session_View_Place) {
	for place in places {
		if place.saved.kind != "editor" { continue }
		document, open := find_document(&app.backend.state, place.saved.document)
		if !open { continue }
		index, ok := editor_view_ensure_for_id(&app.editor_views, u64(place.view_id), document.id)
		if !ok { continue }
		view := &app.editor_views[index]
		view.document_instance_id = document.instance_id
		view.authoritative_revision = document.editor_revision
		view.selection_anchor = min(u64(max(place.saved.anchor, 0)), document.byte_length)
		view.caret_byte = min(u64(max(place.saved.cursor, 0)), document.byte_length)
		view.caret_affinity = alicorn.Text_Affinity(min(place.saved.affinity, u8(max(alicorn.Text_Affinity))))
		view.anchor_affinity = view.caret_affinity
		view.scroll_x, view.scroll_y = place.saved.scroll_x, place.saved.scroll_y
		view.restore_x_pending, view.restore_y_pending = true, true
	}
}
