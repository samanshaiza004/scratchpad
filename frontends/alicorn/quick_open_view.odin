package main

import "core:fmt"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"

// What Quick Open shows. quick_open_sync has already brought the state up to
// date, so describing changes only the node identities it records and whatever
// the person's input asks for.
//
// A procedure that owns a container opens it with the _begin form and closes it
// with defer. The `if gui.layout(...)` form closes at the end of the block it is
// written in.

QUICK_OPEN_MAX_VISIBLE_ROWS :: 10
QUICK_OPEN_ROW_HEIGHT :: f32(36)
QUICK_OPEN_RESULTS_HEIGHT :: f32(QUICK_OPEN_MAX_VISIBLE_ROWS) * QUICK_OPEN_ROW_HEIGHT
QUICK_OPEN_PANEL_HEIGHT_BASE :: f32(496)

// The panel grows with the text size until the window stops it; the result list
// takes whatever the fixed rows leave.
quick_open_panel_height :: proc(rt: ^alicorn.Runtime) -> f32 {
	return min(scaled(rt, QUICK_OPEN_PANEL_HEIGHT_BASE), max(alicorn.viewport_bounds(rt).h-48, 1))
}

quick_open_build :: proc(app: ^App, ui: ^gui.UI, rt: ^alicorn.Runtime) {
	if app == nil || ui == nil || rt == nil || !app.quick_open.open { return }
	modal, modal_ok := gui.modal_begin(ui, gui.key_string("scratchpad-quick-open-overlay"),
		gui.layout_style(.Column, grow=1, padding=24, align=.Center, clip=true),
		backdrop_color=scratchpad_modal_overlay_color(app, rt))
	if !modal_ok { return }
	defer gui.modal_end(ui, modal)
	app.quick_open.overlay_node = gui.current_container(ui)

	panel, panel_ok := scratchpad_modal_surface_begin(ui, app, rt,
		gui.key_string("scratchpad-quick-open-panel"), "scratchpad-quick-open-panel",
		gui.layout_style(.Column, width=-1, max_width=760, height=quick_open_panel_height(rt), padding=12, gap=8, clip=true),
		radius=7)
	if !panel_ok { return }
	defer gui.surface_end(ui, panel)
	app.quick_open.panel_node = gui.current_container(ui)

	quick_open_panel_input(app, ui, rt)
	if !app.quick_open.open { return }

	// Read after input: a key above may have moved the selection.
	results, _ := quick_open_results_get(app)

	if gui.layout(ui, gui.layout_style(.Row, height=scaled(rt, 28), justify=.Space_Between, align=.Center), label="quick-open-heading") {
		gui.text(ui, "Quick Open", style=gui.layout_style(.Row, grow=1))
	}
	app.quick_open.query_node = scratchpad_text_field(ui, rt, "Find a file", &app.quick_open.query,
		gui.key_string("scratchpad-quick-open-query"), gui.layout_style(.Row, height=scaled(rt, 40)),
		SCRATCHPAD_PROMINENT_INPUT_TEXT_STYLE).node
	_ = gui.initial_focus(ui, app.quick_open.query_node)
	quick_open_results_view(app, ui, rt, results)
	quick_open_footer(app, ui, rt, len(results))
}

// The panel owns Escape, Return and the arrows while it is open, including when
// the query field has focus.
quick_open_panel_input :: proc(app: ^App, ui: ^gui.UI, rt: ^alicorn.Runtime) {
	_ = gui.interaction_scope(ui, app.quick_open.panel_node, rawptr(app), gui.Interaction_Scope_Options{
		keys={.Escape, .Return, .Up, .Down},
		modal=true,
		on_text_change=quick_open_scope_text_change,
	})
	for {
		event, found := gui.interaction_event_next(ui, app.quick_open.panel_node)
		if !found { break }
		if event.kind == .Key { _ = quick_open_handle_key(app, rt, event.key, from_build=true) }
	}
}

// The slot keeps one height whatever it holds, so the panel does not jump as the
// query narrows.
quick_open_results_view :: proc(app: ^App, ui: ^gui.UI, rt: ^alicorn.Runtime, results: []Quick_Open_Result) {
	slot, slot_ok := gui.layout_begin(ui, gui.layout_style(.Column, height=-1, grow=1, max_height=scaled(rt, QUICK_OPEN_RESULTS_HEIGHT), clip=true),
		key=gui.key_string("quick-open-result-slot"), label="quick-open-result-slot")
	if !slot_ok { return }
	defer gui.layout_end(ui, slot)

	state := &app.quick_open
	message := ""
	switch {
	case state.error != "":              message = state.error
	case state.loading && !state.ready:  message = "Indexing workspace paths…"
	case len(results) == 0:              message = "No matching files"
	}
	if message != "" {
		gui.text(ui, message)
		return
	}

	// Only the rows in view are described.
	list, _ := gui.virtual_list_begin(
		ui,
		len(results),
		scaled(rt, QUICK_OPEN_ROW_HEIGHT),
		key=gui.key_string("scratchpad-quick-open-results"),
		style=gui.layout_style(height=-1, max_height=scaled(rt, QUICK_OPEN_RESULTS_HEIGHT), grow=1, clip=true),
		label="scratchpad-quick-open-results",
	)
	defer gui.virtual_list_end(ui, list)
	state.results_node = list.scroll.id
	selected_id: alicorn.Semantic_ID
	if state.selected >= 0 && state.selected < len(results) {
		selected_id = list_semantic_id(QUICK_OPEN_SEMANTIC_NAMESPACE, results[state.selected].path)
	}
	collection := alicorn.semantic_collection_begin(ui, list.scroll.id, list_semantic_id(QUICK_OPEN_SEMANTIC_NAMESPACE),
		.List_Box, "Quick Open results", u64(len(results)), selected_id=selected_id, current_id=selected_id,
		realized_first=u64(list.first), realized_last=u64(list.last))
	for index := list.first; index < list.last; index += 1 {
		result := results[index]
		// Keyed by path, so a row keeps its identity as ranking moves it.
		clicked := gui.button(ui, result.path, key=result.path, height=scaled(rt, QUICK_OPEN_ROW_HEIGHT),
			state=alicorn.Button_State{selected=index == state.selected}, variant=.Quiet,
			text_style=alicorn.Text_Style{overflow=.Ellipsis},
			content_style=gui.button_content_style(.Start, padding_x=9, padding_y=4))
		list_option(ui, collection, index, list_semantic_id(QUICK_OPEN_SEMANTIC_NAMESPACE, result.path),
			result.path, index == state.selected)
		if clicked {
			state.selected = index
			_ = quick_open_execute(app, rt, result.path, true)
		}
	}
}

quick_open_footer :: proc(app: ^App, ui: ^gui.UI, rt: ^alicorn.Runtime, count: int) {
	footer := fmt.tprintf("%d files  ·  ↑/↓ navigate  ·  Enter open  ·  Esc close", count)
	if app.quick_open.truncated { footer = fmt.tprintf("%s  ·  index capped at 5,000 files", footer) }
	gui.text(ui, footer, style=gui.layout_style(.Row, height=scaled(rt, 20)))
}
