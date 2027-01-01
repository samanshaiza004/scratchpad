package main

import "core:fmt"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"

SCRATCHPAD_FIND_EDITOR_JOIN_RADIUS :: SHEET_RADIUS

// The Find panel only forms a continuous vertical stack when one editor owns
// the workbench. Other layouts keep their ordinary independent surface
// geometry so a full-width Find bar does not imply a false join to split panes.
scratchpad_find_editor_join_enabled :: proc(app: ^App) -> bool {
	if app == nil || !app.find_open || app.workspace_search_mode || app.pinned.visible {
		return false
	}
	if app_workbench_group_count(app) != 1 || workbench_group_split_has_multiple(app) {
		return false
	}
	window := app_workbench_window(app)
	if window == nil { return false }
	group_index := workbench_group_find(window, window.focused_group_id)
	if group_index < 0 { return false }
	view_index := workbench_view_find(window, window.groups[group_index].active_view_id)
	return view_index >= 0 && window.views[view_index].kind == .Editor
}

Workbench_Tab_Entry :: struct {
	view_id: View_ID,
	search: bool,
}

app_workbench_tab_count :: proc(app: ^App, group_id: Pane_Group_ID) -> int {
	window := app_workbench_window(app)
	if window == nil { return 0 }
	count := 0
	for view in window.views {
		if view.group_id != group_id { continue }
		if app.floating_window != nil && view.kind == .Editor && view.resource.id == app.floating_window.document_id { continue }
		count += 1
	}
	if app.workspace_search_tab_open && window.focused_group_id == group_id { count += 1 }
	return count
}

workbench_group_views_ordered :: proc(window: ^Workbench_State, group_id: Pane_Group_ID, allocator := context.temp_allocator) -> [dynamic]View_ID {
	ordered := make([dynamic]View_ID, 0, allocator=allocator)
	if window == nil { return ordered }
	for view in window.views {
		if view.group_id == group_id { append(&ordered, view.id) }
	}
	for i := 1; i < len(ordered); i += 1 {
		j := i
		for j > 0 {
			left := workbench_view_find(window, ordered[j-1])
			right := workbench_view_find(window, ordered[j])
			if left < 0 || right < 0 || window.views[left].tab_order <= window.views[right].tab_order { break }
			ordered[j-1], ordered[j] = ordered[j], ordered[j-1]
			j -= 1
		}
	}
	return ordered
}

scratchpad_workbench_group_tabs_build :: proc(
	app: ^App,
	ui: ^gui.UI,
	group_id: Pane_Group_ID,
	width, height: f32,
	compact, show_empty: bool,
) -> (selected_tab: alicorn.Node_ID) {
	if app == nil || ui == nil { return }
	rt := gui.runtime_of(ui)
	window := app_workbench_window(app)
	if window == nil { return }
	ordered := workbench_group_views_ordered(window, group_id)
	defer delete(ordered)
	entries := make([dynamic]Workbench_Tab_Entry, 0, len(ordered)+1, allocator=context.temp_allocator)
	defer delete(entries)
	items := make([dynamic]alicorn.Tab_Bar_Item, 0, len(ordered)+1, allocator=context.temp_allocator)
	defer delete(items)
	group_index := workbench_group_find(window, group_id)
	if group_index < 0 { return }
	group_count := app_workbench_group_count(app)
	// Search takes the place of the focused group's view without closing it.
	search_in_front := app.workspace_search_mode && window.focused_group_id == group_id
	for view_id in ordered {
		view_index := workbench_view_find(window, view_id)
		if view_index < 0 { continue }
		view := window.views[view_index]
		if app.floating_window != nil && view.kind == .Editor && view.resource.id == app.floating_window.document_id { continue }
		label := ""
		tooltip := ""
		dirty := false
		preview := false
		switch view.kind {
		case .Editor:
			if document, found := find_document(&app.backend.state, view.resource.id); found {
				label = document_title(document.path)
				tooltip = document.path
				dirty = document.dirty
				preview = document.preview && !document.dirty
			} else {
				label = "Missing document"
				tooltip = view.resource.id
			}
		case .History:
			label, tooltip = "History", "Repository History"
		case .Diff:
			label, tooltip = "Diff", "Read-only Git Diff"
			if app.backend.state.git.diff_path != "" { label = fmt.tprintf("Diff · %s", app.backend.state.git.diff_path) }
		case .Terminal:
			label, tooltip = terminal_tab_title(app, view)
		}
		append(&entries, Workbench_Tab_Entry{view_id=view_id})
		semantic_id := workbench_view_semantic_id(view.id)
		if view.kind == .Editor && app_workbench_document_view_count(app, view.resource.id) == 1 { semantic_id = document_tab_semantic_id(view.resource.id) }
		append(&items, alicorn.Tab_Bar_Item{
			key=gui.key_string(fmt.tprintf("workbench-view-%d", u64(view.id))),
			label=label,
			label_italic=preview,
			// Alicorn draws the selected tab's label at full strength regardless.
			label_muted=true,
			tooltip=tooltip,
			selected=window.groups[group_index].active_view_id == view.id && !search_in_front,
			closable=true,
			dirty=dirty,
			semantic_id=semantic_id,
		})
	}
	if app.workspace_search_tab_open && window.focused_group_id == group_id {
		search_tooltip := "Workspace Search"
		if app.workspace_search_query.text != "" { search_tooltip = fmt.tprintf("Search: %s", app.workspace_search_query.text) }
		append(&entries, Workbench_Tab_Entry{search=true})
		append(&items, alicorn.Tab_Bar_Item{
			key=gui.key_string("scratchpad-workspace-search-tab"),
			label="Search",
			label_muted=true,
			tooltip=search_tooltip,
			selected=app.workspace_search_mode,
			closable=true,
		})
	}
	if len(items) == 0 {
		if show_empty {
			label := "No views open"
			if len(app.backend.state.documents) == 0 { label = "No documents open" }
			gui.text(ui, label, style=gui.layout_style(.Row, grow=1, height=height))
		}
		return
	}
	options := alicorn.DEFAULT_TAB_BAR_OPTIONS
	options.height = height
	options.min_tab_width = scaled(ui, SCRATCHPAD_CONTENT_TITLEBAR_MIN_TAB_WIDTH)
	options.max_tab_width = scaled(ui, options.max_tab_width)
	options.close_policy = .Selected_Or_Hover
	options.drag_type = SCRATCHPAD_DRAG_TABS
	options.animate_drag_reorder = true
	if !app.find_open && app.floating_window == nil {
		options.drag_tracking = alicorn.DRAG_TRACKING_HORIZONTAL_MAGNETIC
	}
	if compact {
		options.max_tab_width = scaled(ui, SCRATCHPAD_TAB_MAX_WIDTH)
		options.gap = 0
		options.presentation = .Compact
		if paper, found := alicorn.style_extension_color(rt, app.editor_theme, scratchpad_editor_paper_surface_role()); found {
			options.appearance = .Connected
			options.selected_fill = paper
			// Beside other panes, only the pane with the keys names its tab in full ink.
			takes_keys := group_count == 1 || window.focused_group_id == group_id
			options.selected_text = alicorn.style_theme_color(rt, app.editor_theme, .Text if takes_keys else .Muted_Text)
			options.selected_fill_set = true
		}
	}
	style := gui.layout_style(.Row, grow=1, height=height, clip=true)
	if compact && width > 0 { style = gui.layout_style(.Row, width=width, height=height, clip=true) }
	result := gui.tab_bar(
		ui,
		gui.key_string(fmt.tprintf("workbench-group-tabs-%d", u64(group_id))),
		items[:], options, style,
	)
	if compact && group_count == 1 && len(entries) == len(ordered) && len(result.item_nodes) == len(entries) {
		all_editors := true
		document_indices := make([dynamic]int, 0, len(entries), allocator=context.temp_allocator)
		defer delete(document_indices)
		for entry in entries {
			view_index := workbench_view_find(window, entry.view_id)
			if view_index < 0 || window.views[view_index].kind != .Editor { all_editors = false; break }
			document_index := -1
			for document, index in app.backend.state.documents {
				if document.id == window.views[view_index].resource.id { document_index = index; break }
			}
			if document_index < 0 { all_editors = false; break }
			append(&document_indices, document_index)
		}
		if all_editors {
			scratchpad_document_tabs_reorder_motion(
				app, ui, app.backend.state.documents, document_indices[:], result.item_nodes[:],
				app.floating_window == nil,
			)
		}
	}
	if compact {
		selected_tab = result.selected_tab
		app.connected_tab_first = items[0].selected
		if group_count == 1 { app.document_connected_tab_node = result.selected_tab }
	}
	if result.action == .None || result.item_index < 0 || result.item_index >= len(entries) { return }
	entry := entries[result.item_index]
	if entry.search {
		if result.action == .Select { workspace_search_open_surface(app) }
		else { _ = workspace_search_close_tab(app, rt) }
		return
	}
	view_index := workbench_view_find(window, entry.view_id)
	if view_index < 0 { return }
	view := window.views[view_index]
	if result.action == .Close {
		if view.kind == .Editor && app_workbench_document_view_count(app, view.resource.id) < 2 {
			if !frame_deferred_action_schedule(app, .Close_Document, view.resource.id) {
				set_error(app, "Could not queue the document close until the current frame is complete.")
			}
		} else {
			app.workbench_pending_close_view_id = view.id
		}
		return
	}
	if result.action == .Select &&
		scratchpad_document_tab_selection_is_noop(app, group_id, view.id, view.resource.id) {
		return
	}
	if app.workspace_search_mode && !workspace_search_deactivate(app, rt) { return }
	if !app_workbench_activate_view(app, view.id) {
		set_error(app, "Could not activate the selected workbench view.")
		return
	}
	return
}

workbench_pane_render_node :: proc(
	app: ^App,
	ui: ^gui.UI,
	dpi_scale, width, height: f32,
	node_id: Pane_Node_ID,
) {
	window := app_workbench_window(app)
	if window == nil || ui == nil { return }
	node_index := workbench_node_find(window, node_id)
	if node_index < 0 { return }
	node := window.nodes[node_index]
	if window.zoomed_group_id != 0 && node_id == window.root_node_id {
		workbench_group_render(app, ui, dpi_scale, width, height, window.zoomed_group_id)
		return
	}
	if node.kind == .Group {
		workbench_group_render(app, ui, dpi_scale, width, height, node.group_id)
		return
	}
	dimension := width if node.axis == .Horizontal else height
	if dimension <= 0 { dimension = 1 }
	initial := clamp(node.preferred_position, 0.1, 0.9)*dimension
	minimum := min(f32(220), max(dimension*0.32, 100))
	split, _ := gui.split_begin(
		ui,
		key=gui.key_string(fmt.tprintf("workbench-pane-split-%d", u64(node.id))),
		axis=alicorn.Split_Axis(node.axis),
		initial=initial,
		min_first=minimum,
		min_second=minimum,
		style=gui.layout_style(.Row, grow=1, gap=SHEET_MARGIN),
		label="Scratchpad workbench pane split",
		restore={token=alicorn.Restore_Token(node.position_token), preferred_position=initial},
	)
	if split.position > 0 && dimension > 0 {
		if current_index := workbench_node_find(window, node.id); current_index >= 0 {
			window.nodes[current_index].preferred_position = clamp(split.position/dimension, 0.1, 0.9)
		}
	}
	first_width, first_height := width, height
	second_width, second_height := width, height
	if node.axis == .Horizontal {
		first_width = split.position
		second_width = max(width-split.position-SHEET_MARGIN, 1)
	} else {
		first_height = split.position
		second_height = max(height-split.position-SHEET_MARGIN, 1)
	}
	if gui.split_first(ui, split) {
		workbench_pane_render_node(app, ui, dpi_scale, first_width, first_height, node.first_child_id)
	}
	// The gap between two sheets shows the frame they lie on, not paper.
	gui.split_divider(ui, split, color=alicorn.style_theme_color(gui.runtime_of(ui), app.workbench_theme, .Window_Background))
	if gui.split_second(ui, split) {
		workbench_pane_render_node(app, ui, dpi_scale, second_width, second_height, node.second_child_id)
	}
	gui.split_end(ui, split)
}

// workbench_sheet_begin opens the paper a group's view lies on. The tab in front
// is part of the sheet, so the corner under it is square when it is the first.
workbench_sheet_begin :: proc(app: ^App, ui: ^gui.UI, group_id: Pane_Group_ID, paper: alicorn.Color, connected_tab: alicorn.Node_ID, joined_above: bool) -> (gui.Scope, bool) {
	return sheet_begin(ui, gui.layout_style(.Column, grow=1, gap=0),
		key=gui.key_string(fmt.tprintf("workbench-sheet-%d", u64(group_id))), label="workbench-sheet",
		fill=paper, shape=workbench_sheet_shape(app, true, connected_tab, joined_above), shadow=scratchpad_shadow(app, SHEET_SHADOW))
}

workbench_sheet_shape :: proc(app: ^App, foot: bool, connected_tab: alicorn.Node_ID, joined_above: bool) -> alicorn.Surface_Shape {
	radii := gui.Surface_Corner_Radii{top_right=SHEET_RADIUS, top_left=SHEET_RADIUS}
	if connected_tab != 0 && app.connected_tab_first { radii.top_left = 0 }
	if joined_above { radii = {} }
	if foot { radii.bottom_left, radii.bottom_right = SHEET_RADIUS, SHEET_RADIUS }
	if radii == {} { return {kind=.Rectangle} }
	return alicorn.surface_shape_rounded_corners(radii)
}

// empty_workspace_build is the sheet with nothing on it: the mark, and the few
// things worth doing from here.
empty_workspace_build :: proc(app: ^App, ui: ^gui.UI) {
	rt := gui.runtime_of(ui)
	if gui.layout(ui, gui.layout_style(.Column, width=scaled(ui, 300), height=FIT, gap=2), label="empty-editor") {
		if app.brand_mark != 0 {
			if gui.row(ui, label="empty-editor-mark", height=64, justify=.Center) {
				_ = gui.image(ui, app.brand_mark, alt_text="Scratchpad mark",
					key=gui.key_string("scratchpad-brand-mark"),
					style=gui.layout_style(.Row, width=56, height=56))
			}
		}
		centered_text(ui, "No document open", TEXT_TITLE)
		if gui.column(ui, label="empty-editor-spacer", width=1, height=14) {}
		if action_row(ui, "Quick Open…", .Search, shortcut_label("Ctrl/Cmd+P"), "empty-editor-quick-open", drawn=Glyph.Search) {
			quick_open_open_surface(app, rt)
		}
		if action_row(ui, "Command Palette…", .More_Horizontal, shortcut_label("Ctrl/Cmd+Shift+P"), "empty-editor-commands") {
			command_palette_open_surface(app, rt)
		}
		when SCRATCHPAD_TERMINAL_ENABLED {
			if action_row(ui, "Open Terminal", .Terminal, "", "empty-editor-open-terminal") {
				scratchpad_terminal_open_beside(app, rt)
			}
		}
	}
}

workbench_group_render :: proc(
	app: ^App,
	ui: ^gui.UI,
	dpi_scale, width, height: f32,
	group_id: Pane_Group_ID,
) {
	rt := gui.runtime_of(ui)
	window := app_workbench_window(app)
	if window == nil { return }
	group_index := workbench_group_find(window, group_id)
	if group_index < 0 { return }
	group := window.groups[group_index]
	key := gui.key_string(fmt.tprintf("workbench-group-%d", u64(group_id)))
	node: alicorn.Node_ID
	paper := gui.style_color(ui, .Editor_Background)
	if value, found := alicorn.style_extension_color(rt, app.editor_theme, scratchpad_editor_paper_surface_role()); found { paper = value }
	if gui.layout(ui, gui.layout_style(.Column, grow=1, gap=0), key=key, label=fmt.tprintf("workbench-pane-group-%d", u64(group_id))) {
		node = gui.current_container(ui)
		_ = node
		_ = gui.semantic_bind(ui, workbench_group_semantic_id(group_id))
		_ = gui.drop_target(ui, SCRATCHPAD_DRAG_TABS, workbench_group_semantic_id(group_id), .On)
		// Alone, a group keeps its tabs in the title bar. Beside others it has its
		// own strip above its own sheet, joined in the same way.
		group_count := app_workbench_group_count(app)
		connected_tab := app.document_connected_tab_node if group_count == 1 else 0
		if group_count > 1 {
			if gui.row(ui, height=scaled(ui, 34), clip=true, align=.Center, key=gui.key_string(fmt.tprintf("workbench-group-tab-surface-%d", u64(group_id))), label="workbench-group-tab-surface") {
				connected_tab = scratchpad_workbench_group_tabs_build(app, ui, group_id, 0, scaled(ui, 34), true, true)
				if window.focused_group_id == group_id || group.locked {
					frame_theme := gui.style_begin(ui, alicorn.Style_Environment{theme=app.workbench_theme})
					if group.locked && glyph_button(ui, "Unlock Pane", .Lock, "workbench-pane-unlock", 26, tooltip="Locked: files open in another pane") {
						_ = app_workbench_group_focus(app, rt, group_id)
						_ = frame_deferred_action_schedule(app, .Menu_Command, source_start=u64(action_id_for(ACTION_PANE_LOCK)))
					}
					if window.focused_group_id == group_id { workbench_pane_buttons_build(app, ui, window) }
					gui.style_end(ui, frame_theme)
				}
			}
		}
		workbench_group_sheet_build(app, ui, dpi_scale, width, height, group, paper, connected_tab)
		if app.workspace_drag_kind == .Tabs { workbench_drop_edges_build(app, ui, group_id, width, height, scaled(ui, 34) if group_count > 1 else 0) }
	}
}

// workbench_pane_buttons_build puts what is done to panes beside the tabs of the
// pane it is done to.
workbench_pane_buttons_build :: proc(app: ^App, ui: ^gui.UI, window: ^Workbench_State) {
	zoomed := window.zoomed_group_id != 0
	if !zoomed && glyph_button(ui, "Split Right", .Split, "workbench-pane-split-right", 26, tooltip=pane_command_tooltip(ACTION_PANE_SPLIT_RIGHT)) {
		_ = frame_deferred_action_schedule(app, .Menu_Command, source_start=u64(action_id_for(ACTION_PANE_SPLIT_RIGHT)))
	}
	if glyph_button(ui, "Show All Panes" if zoomed else "Zoom Pane", .Restore if zoomed else .Zoom, "workbench-pane-zoom", 26, tooltip=pane_command_tooltip(ACTION_PANE_ZOOM, "Show All Panes" if zoomed else "")) {
		_ = frame_deferred_action_schedule(app, .Menu_Command, source_start=u64(action_id_for(ACTION_PANE_ZOOM)))
	}
}

// workbench_drop_edges_build lies over a pane while a tab is dragged. Each side
// is a target that splits the pane there, and the half the tab would get is
// tinted. The middle stays the pane's own target.
workbench_drop_edges_build :: proc(app: ^App, ui: ^gui.UI, group_id: Pane_Group_ID, width, height, top: f32) {
	body := max(height-top, 1)
	if app.workspace_drag_target.namespace == WORKBENCH_GROUP_SEMANTIC_NAMESPACE && app.workspace_drag_target.value == u64(group_id) {
		workbench_drop_tint(ui, "workbench-drop-tint", 0, top, width, body)
	}
	for direction in Pane_Direction {
		id := workbench_edge_semantic_id(group_id, direction)
		if app.workspace_drag_target == id {
			x, y, w, h := f32(0), top, width, body
			switch direction {
			case .Left:  w = width*0.5
			case .Right: x, w = width*0.5, width*0.5
			case .Up:    h = body*0.5
			case .Down:  y, h = top+body*0.5, body*0.5
			}
			workbench_drop_tint(ui, "workbench-drop-tint", x, y, w, h)
		}
	}
	for direction in Pane_Direction {
		x, y, w, h := f32(0), top, width*0.25, body
		switch direction {
		case .Left:
		case .Right: x = width*0.75
		case .Up:    x, w, h = width*0.25, width*0.5, body*0.25
		case .Down:  x, y, w, h = width*0.25, top+body*0.75, width*0.5, body*0.25
		}
		zone: alicorn.Node_ID
		if gui.layout(ui, gui.layout_style(.Column, width=w, height=h), key=gui.key_u64(u64(direction)+1), label="workbench-drop-edge") {
			zone = gui.current_container(ui)
			_ = gui.drop_target(ui, SCRATCHPAD_DRAG_TABS, workbench_edge_semantic_id(group_id, direction), .On)
		}
		_ = alicorn.position_child(ui, zone, alicorn.positioned(x, y))
	}
}

workbench_drop_tint :: proc(ui: ^gui.UI, key: string, x, y, w, h: f32) {
	accent := gui.style_color(ui, .Accent)
	accent.a = 0.18
	node: alicorn.Node_ID
	if gui.surface(ui, gui.layout_style(.Column, width=w, height=h), fill=accent, key=gui.key_string(key), label="workbench-drop-tint", shape=alicorn.surface_shape_rounded_corners({SHEET_RADIUS, SHEET_RADIUS, SHEET_RADIUS, SHEET_RADIUS})) {
		node = gui.current_container(ui)
	}
	_ = alicorn.position_child(ui, node, alicorn.positioned(x, y))
}

workbench_group_sheet_build :: proc(
	app: ^App, ui: ^gui.UI,
	dpi_scale, width, height: f32,
	group: Workbench_Pane_Group,
	paper: alicorn.Color,
	connected_tab: alicorn.Node_ID,
) {
	rt := gui.runtime_of(ui)
	window := app_workbench_window(app)
	group_id := group.id
	group_count := len(window.groups)
	{
		joined_above := app.find_open && group_count == 1
		sheet, sheet_open := workbench_sheet_begin(app, ui, group_id, paper, connected_tab, joined_above)
		if !sheet_open { return }
		defer gui.surface_end(ui, sheet)
		if app.workspace_search_mode && window.focused_group_id == group_id {
			if gui.layout(ui, gui.layout_style(.Column, grow=1, padding=12, gap=4, clip=true), key=gui.key_string(fmt.tprintf("workbench-content-%d", u64(group_id))), label="workbench-view-content") {
				workspace_search_editor_build(app, ui)
			}
			return
		}
		view_index := workbench_view_find(window, group.active_view_id)
		if view_index < 0 {
			// The editor theme's ink needs the editor's paper under it: straight on
			// the workbench it can be dark text on a dark surface.
			if gui.surface(ui, gui.layout_style(.Column, grow=1, clip=true), role=gui.surface_role(scratchpad_editor_paper_surface_role()), key=gui.key_string(fmt.tprintf("workbench-empty-surface-%d", u64(group_id))), label="workbench-empty-surface", shape=workbench_sheet_shape(app, true, connected_tab, joined_above)) {
				if gui.column(ui, label=fmt.tprintf("workbench-empty-group-%d", u64(group_id)), height=-1, grow=1, align=.Center, justify=.Center, gap=6) {
					// This pane has no active view. The backend's document registry can
					// contain resources that are not currently open in the workbench.
					if group_count == 1 {
						empty_workspace_build(app, ui)
					} else {
						centered_text(ui, "This pane has no view.", TEXT_BODY, muted=true)
					}
				}
			}
			return
		}
		view := window.views[view_index]
		content_key := gui.key_string(fmt.tprintf("workbench-content-%d", u64(group_id)))
		content_label := "workbench-view-content"
		if view.kind == .Editor { content_label = "document-surface" }
		content: alicorn.Node_ID
		if gui.surface(ui, gui.layout_style(.Column, grow=1, align=.Start, clip=true), role=gui.surface_role(scratchpad_editor_paper_surface_role()), key=content_key, label=content_label, material=scratchpad_surface_material(app, app.paper_surface_material), physical_height=scratchpad_surface_height(app, -0.75), shape=workbench_sheet_shape(app, view.kind != .Editor, connected_tab, joined_above), open_top_edge=connected_tab) {
			content = gui.current_container(ui)
			_ = content
			if window.focused_group_id == group_id { build_startup_notice(app, ui) }
			switch view.kind {
			case .Editor:
				if document, found := find_document(&app.backend.state, view.resource.id); found {
					if floating_window_contains(app, document.id) {
						if gui.column(ui, label="floating-document-placeholder", height=-1, grow=1, align=.Center, justify=.Center, gap=10) {
							centered_text(ui, "This document is open in its own window.", muted=true)
							if gui.button(ui, "Return to tabs", key="floating-document-return-main", width=140, height=32, variant=.Toolbar) {
								floating_window_return_to_tabs(app, rt)
							}
						}
					} else if gui.key_scope(ui, gui.key_u64(u64(view.id))) {
						// By view and not by document id, which Save As changes:
						// the editor keeps its focus and its scroll position. One
						// scope for both cases keeps them when the pane is chosen.
						current := editor_view_is_current(app, view)
						switch document.view_kind {
						case "image", "unsupported":
							if !current {
								// One picture is decoded at a time, for the current editor.
								if gui.column(ui, label="inactive-workbench-editor", height=-1, grow=1, align=.Center, justify=.Center, gap=8) {
									centered_text(ui, document_title(document.path), TEXT_TITLE)
									centered_text(ui, "Select this pane to show the file.", muted=true)
								}
							} else {
								editor_accessibility_retire(app, rt)
								if document.view_kind == "image" { build_image_preview(app, ui, document, dpi_scale) }
								else { build_unsupported_file_view(app, ui, document) }
							}
						case:
							if current { build_document_editor(app, ui, document) }
							else { editor_pane_build(app, ui, view, document) }
						}
					}
				} else {
					gui.text(ui, "This document is no longer open.")
				}
			case .History:
				app.git.history.graph.node = 0
				app.git.history.list_node = 0
				if gui.column(ui, label="git-history-view", grow=1, height=-1, padding=12, gap=8) {
					git_history_build(app, ui, dpi_scale, width-24)
				}
			case .Diff:
				if gui.column(ui, label="git-diff-view", grow=1, height=-1, padding=12, gap=8) {
					git_diff_build(app, ui)
				}
			case .Terminal:
				terminal_workbench_build(app, ui, view, width, height)
			}
		}
		if view.kind == .Editor {
			if document, found := find_document(&app.backend.state, view.resource.id); found && !floating_window_contains(app, document.id) {
				if editor_view_is_current(app, view) { build_document_status(app, ui, document) }
				else { editor_pane_status_build(app, ui, view, document) }
			}
		}
	}
}

workbench_group_activate_from_pointer :: proc(app: ^App, rt: ^alicorn.Runtime, event: alicorn.Pointer_Event) {
	if app == nil || rt == nil || event.kind != .Down { return }
	window := app_workbench_window(app)
	if window == nil { return }
	for group in window.groups {
		key := gui.key_string(fmt.tprintf("workbench-group-%d", u64(group.id)))
		if node, found := alicorn.node_by_key(rt, key, .Container); found {
			info, info_found := alicorn.node_info(rt, node)
			if !info_found { continue }
			if event.x >= info.bounds.x && event.x < info.bounds.x+info.bounds.w &&
			   event.y >= info.bounds.y && event.y < info.bounds.y+info.bounds.h {
				_ = app_workbench_group_focus(app, rt, group.id)
				return
			}
		}
	}
}

workbench_group_activate_from_focus :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || rt == nil || workbench_focus_is_moving(app) { return }
	focus := alicorn.focused_node(rt)
	if focus == 0 { return }
	focused, found := alicorn.node_info(rt, focus)
	if !found || focused.bounds.w <= 0 || focused.bounds.h <= 0 { return }
	x := focused.bounds.x+focused.bounds.w*0.5
	y := focused.bounds.y+focused.bounds.h*0.5
	window := app_workbench_window(app)
	if window == nil { return }
	for group in window.groups {
		key := gui.key_string(fmt.tprintf("workbench-group-%d", u64(group.id)))
		if node, node_found := alicorn.node_by_key(rt, key, .Container); node_found {
			info, info_found := alicorn.node_info(rt, node)
			if info_found && x >= info.bounds.x && x < info.bounds.x+info.bounds.w &&
			   y >= info.bounds.y && y < info.bounds.y+info.bounds.h {
				_ = app_workbench_group_focus(app, rt, group.id)
				return
			}
		}
	}
}

workbench_group_split_has_multiple :: proc(app: ^App) -> bool {
	return app_workbench_group_count(app) > 1
}
