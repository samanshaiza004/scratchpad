package main

import "core:testing"
import alicorn "alicorn:runtime"
import bridge "./bridge"

@(test)
test_symbol_picker_sizes_to_results_with_bounded_height :: proc(t: ^testing.T) {
	previous_height: f32
	for count in ([3]int{1, 8, 64}) {
		rt := alicorn.new_runtime({0, 0, 1000, 800})
		defer alicorn.destroy_runtime(&rt)
		_ = alicorn.text_engine_load_font(&rt.text_engine, ALICORN_TEST_UI_FONT_DATA)
		app: App
		app.symbol_picker_open = true
		app.structural_view_owned = true
		segments := make([]bridge.Semantic_View_Segment, count, context.temp_allocator)
		defer delete(segments, context.temp_allocator)
		for &segment, index in segments { segment = {ordinal=index, label="heading", text="Heading"} }
		app.structural_view_window = {ready=true, supported=true, total=count, segments=segments}
		documents := [?]bridge.State_Document{{id="symbols", path="notes.md", language="markdown"}}
		app.backend.state.active = "symbols"
		app.backend.state.documents = documents[:]
		ui, _ := alicorn.begin_frame(&rt)
		alicorn.container_begin(&ui, .Root, style=alicorn.layout_style(.Column, width=1000, height=800))
		alicorn.container_end(&ui)
		// Modal overlays are described after the root, as in ui.run's overlay pass.
		symbol_picker_build(&app, &ui, &rt)
		alicorn.end_frame(&ui)
		panel, found := alicorn.node_info(&rt, app.symbol_picker_panel_node)
		testing.expect(t, found && panel.bounds.h <= 520 && panel.bounds.h > previous_height,
			"the Symbol picker should grow with its results up to a bounded scrollable height")
		if count == 1 { testing.expect(t, panel.bounds.h < 220, "one symbol should not produce a tall empty dialog") }
		previous_height = panel.bounds.h
	}
}

// The rows are the picker's only tab stops between the query field and its page
// buttons: the list itself is not one.
@(test)
test_symbol_picker_tabs_straight_to_its_rows :: proc(t: ^testing.T) {
	rt := alicorn.new_runtime({0, 0, 1000, 800})
	defer alicorn.destroy_runtime(&rt)
	_ = alicorn.text_engine_load_font(&rt.text_engine, ALICORN_TEST_UI_FONT_DATA)
	app: App
	// Activating a row queues the navigation.
	defer frame_deferred_actions_clear(&app)
	app.symbol_picker_open = true
	app.structural_view_owned = true
	segments := [3]bridge.Semantic_View_Segment{
		{ordinal=0, label="heading", text="Notes"},
		{ordinal=1, label="heading", text="Alpha"},
		{ordinal=2, label="heading", text="Beta"},
	}
	app.structural_view_window = {ready=true, supported=true, total=len(segments), segments=segments[:]}
	documents := [?]bridge.State_Document{{id="symbols", path="notes.md", language="markdown"}}
	app.backend.state.active = "symbols"
	app.backend.state.documents = documents[:]

	build :: proc(app: ^App, rt: ^alicorn.Runtime) {
		alicorn.invalidate_root(rt, "symbol picker focus test")
		ui, _ := alicorn.begin_frame(rt)
		alicorn.container_begin(&ui, .Root, style=alicorn.layout_style(.Column, width=1000, height=800))
		alicorn.container_end(&ui)
		symbol_picker_build(app, &ui, rt)
		alicorn.end_frame(&ui)
	}
	focused_label :: proc(rt: ^alicorn.Runtime) -> string {
		return rt.nodes[alicorn.focused_node(rt)].label
	}
	build(&app, &rt)
	query := app.symbol_picker_query_node
	testing.expect_value(t, alicorn.focused_node(&rt), query)

	for label in ([]string{"Notes", "Alpha", "Beta"}) {
		_ = alicorn.application_dispatch_tab_focus(&rt, false)
		testing.expect_value(t, focused_label(&rt), label)
	}
	_ = alicorn.application_dispatch_tab_focus(&rt, false)
	testing.expect_value(t, alicorn.focused_node(&rt), query)
	_ = alicorn.application_dispatch_tab_focus(&rt, true)
	testing.expect_value(t, focused_label(&rt), "Beta")

	// An arrow moves the highlight and returns to the query field.
	_ = symbol_picker_handle_key(&app, &rt, .Down)
	testing.expect_value(t, app.symbol_picker_selected_index, 1)
	testing.expect_value(t, alicorn.focused_node(&rt), query)

	// Each row is still exposed to assistive technology as a named button.
	build(&app, &rt)
	snapshot := alicorn.semantic_snapshot(&rt, context.temp_allocator)
	defer alicorn.semantic_snapshot_destroy(&snapshot)
	named := 0
	for node in snapshot.nodes {
		if node.role == .Button && (node.label == "Notes" || node.label == "Alpha" || node.label == "Beta") { named += 1 }
	}
	testing.expect_value(t, named, 3)

	// Enter and Space activate the focused row, not the highlighted one.
	for key, offset in ([]alicorn.Application_Key{.Return, .Toggle}) {
		build(&app, &rt)
		_ = alicorn.focus(&rt, app.symbol_picker_query_node)
		for _ in 0..<3-offset { _ = alicorn.application_dispatch_tab_focus(&rt, false) }
		testing.expect(t, dialog_test_press(&app, &rt, key), "the focused row should take the key")
		build(&app, &rt)
		testing.expect_value(t, app.symbol_picker_selected_index, 2-offset)
	}

	// With no match there is nothing to tab to but the query field.
	scratchpad_text_set(&app.symbol_picker_query, "zzz")
	build(&app, &rt)
	_ = alicorn.focus(&rt, app.symbol_picker_query_node)
	_ = alicorn.application_dispatch_tab_focus(&rt, false)
	testing.expect_value(t, alicorn.focused_node(&rt), app.symbol_picker_query_node)

	testing.expect(t, symbol_picker_handle_key(&app, &rt, .Escape) && !app.symbol_picker_open, "Escape should close the picker")
}
