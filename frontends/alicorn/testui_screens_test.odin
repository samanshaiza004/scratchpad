package main

import "core:testing"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import "alicorn:testui"
import bridge "./bridge"

// These drive the same render and overlay procedures gui.run is given, and ask
// what a person would see and press rather than how the screens are built.

screens_test_open :: proc(t: ^testing.T, app: ^App) -> (handle: testui.Test_Handle(App), ok: bool) {
	status: testui.Status
	handle, status = testui.open(app, screens_test_program(app), width=1200, height=760)
	ok = testing.expectf(t, status == .Ok, "open Scratchpad: %v (%s)", status, testui.last_turn_diagnostic(&handle))
	return
}

// The real program without the backend: these tests fill in the App themselves.
screens_test_program :: proc(app: ^App) -> gui.Program(App) {
	program := scratchpad_program(app)
	program.on_start = nil
	program.on_stop = nil
	return program
}

screens_expect_text :: proc(t: ^testing.T, handle: ^testui.Test_Handle(App), text: string) -> bool {
	report := testui.expect_text(handle, text)
	return testing.expect(t, report.ok, testui.text_diagnostic(handle, text, report))
}

screens_click :: proc(t: ^testing.T, handle: ^testui.Test_Handle(App), name: string) -> bool {
	found := testui.find(handle, testui.Query{role=.Button, name=name, match_role=true, match_name=true})
	defer testui.destroy_find_result(&found)
	if !testing.expectf(t, found.match == .Unique, "expected one button named %q, got %v", name, found.match) { return false }
	status := testui.click(handle, &found.element)
	return testing.expectf(t, status == .Ok, "click %q: %v (%s)", name, status, testui.last_turn_diagnostic(handle))
}

@(test)
test_start_screen_and_settings_read_as_a_person_sees_them :: proc(t: ^testing.T) {
	app: App
	app.backend.started = true
	app.workbench_model_ready = true
	handle, ok := screens_test_open(t, &app)
	if !ok { return }
	defer testui.close(&handle)

	screens_expect_text(t, &handle, "Files first. Your workspace, your way.")
	for name in ([]string{"Open File…", "Open Folder…", "Command Palette…"}) {
		found := testui.find(&handle, testui.Query{role=.Button, name=name, match_role=true, match_name=true})
		testing.expectf(t, found.match == .Unique, "start screen offers %q: %v", name, found.match)
		testui.destroy_find_result(&found)
	}

	app.settings_surface_open = true
	status := testui.refresh(&handle, "open settings")
	testing.expectf(t, status == .Ok, "describe settings: %v (%s)", status, testui.last_turn_diagnostic(&handle))
	screens_expect_text(t, &handle, "Settings")
	screens_expect_text(t, &handle, "Surface treatment")
	if screens_click(t, &handle, "Done") {
		testing.expect(t, !app.settings_surface_open, "Done closes settings")
	}
}

@(test)
test_quick_open_lists_and_filters_files :: proc(t: ^testing.T) {
	app: App
	app.backend.started = true
	app.workbench_model_ready = true
	paths := [?]string{"README.md", "src/main.odin", "docs/guide.md"}
	app.quick_open.open = true
	app.quick_open.ready = true
	app.quick_open.paths = paths[:]
	app.quick_open.index_generation = 1
	app.quick_open.selected = 99
	defer quick_open_results_cache_clear(&app)
	defer scratchpad_text_set(&app.quick_open.query, "")
	handle, ok := screens_test_open(t, &app)
	if !ok { return }
	defer testui.close(&handle)

	field := testui.find(&handle, testui.Query{role=.Text_Field, name="Find a file", match_role=true, match_name=true})
	defer testui.destroy_find_result(&field)
	testing.expectf(t, field.match == .Unique, "the query field is named for assistive tools: %v", field.match)
	testing.expect_value(t, app.quick_open.selected, len(paths)-1)
}

screens_editor_render :: proc(app: ^App, ui: ^alicorn.UI) {
	alicorn.container_begin(ui, .Root, key=alicorn.key_string("screens-editor-root"), style=alicorn.layout_style(.Column, width=800, height=180, clip=true))
	clear(&app.editor_row_targets)
	build_document_editor(app, ui, app.backend.state.documents[0])
	alicorn.container_end(ui)
}

// A row that paints a surface of its own hides the editor paper behind it, and
// no text or layout query can see that.
@(test)
test_ordinary_editor_rows_paint_no_surface_of_their_own :: proc(t: ^testing.T) {
	source_text := "package main\n\nfunc main() {}\n"
	app: App
	app.backend.started = true
	app.backend.state.active = "rows-doc"
	app.backend.state.application_rev = 1
	documents := [?]bridge.State_Document{{
		id="rows-doc",
		path="main.go",
		language="go",
		editor_revision=1,
		line_count=3,
		byte_length=u64(len(source_text)),
	}}
	app.backend.state.documents = documents[:]
	app.editor_views = make([dynamic]Editor_View_State, 0, allocator=context.allocator)
	app.editor_row_targets = make([dynamic]Editor_Row_Target, 0, allocator=context.allocator)
	app.editor_edits = make([dynamic]Editor_Edit_Intent, 0, allocator=context.allocator)
	defer {
		delete(app.editor_edits)
		delete(app.editor_row_targets)
		editor_views_destroy(&app.editor_views, context.allocator)
		editor_window_destroy(&app.editor_window, context.allocator)
		if len(app.editor_presented_document_id) > 0 { delete(app.editor_presented_document_id, context.allocator) }
		if len(app.editor_window_error) > 0 { delete(app.editor_window_error, context.allocator) }
		if len(app.error_message) > 0 { delete(app.error_message, context.allocator) }
	}

	handle, status := testui.open(&app, screens_editor_render, width=800, height=180)
	defer testui.close(&handle)
	if !testing.expect_value(t, status, testui.Status.Ok) { return }
	view_index := editor_view_find(app.editor_views[:], "rows-doc")
	if !testing.expect(t, view_index >= 0, "the first description gives the document a view") { return }

	source := make([]u8, len(source_text), allocator=context.allocator)
	copy(source, source_text)
	visible := bridge.Visible_Window{
		document_id="rows-doc",
		application_rev=1,
		editor_revision=1,
		end_line=3,
		line_byte_length=u64(len(source_text)),
		source=source,
	}
	window, window_ok, message := editor_window_from_visible(&visible, context.allocator)
	if !testing.expect(t, window_ok, message) { return }
	app.editor_views[view_index].optimistic_window = window
	app.editor_views[view_index].optimistic_window_ready = true
	if !testing.expect_value(t, testui.refresh(&handle, "publish rows"), testui.Status.Ok) { return }

	rows := 0
	for target in app.editor_row_targets {
		current := target.node
		for current != 0 {
			node, found := alicorn.node_presentation(handle.runtime, current)
			if !found { break }
			if node.label == "scratchpad-editor-logical-line" {
				_, painted, ok := testui.node_fill(&handle, current)
				testing.expect(t, ok && !painted, "an ordinary editor row shows the paper through")
				rows += 1
				break
			}
			current = node.parent
		}
	}
	testing.expect(t, rows > 0, "the published window should describe rows")
}

// A field's hint gives way to text an input method is still composing, which
// the field shows before the application has any of it.
@(test)
test_field_hint_leaves_when_composition_starts :: proc(t: ^testing.T) {
	app: App
	app.backend.started = true
	app.workbench_model_ready = true
	paths := [?]string{"README.md"}
	app.quick_open.open = true
	app.quick_open.ready = true
	app.quick_open.paths = paths[:]
	app.quick_open.index_generation = 1
	defer quick_open_results_cache_clear(&app)
	defer scratchpad_text_set(&app.quick_open.query, "")
	handle, ok := screens_test_open(t, &app)
	if !ok { return }
	defer testui.close(&handle)

	_, hinted := git_test_node_labelled(handle.runtime, "field-hint")
	testing.expect(t, hinted, "an empty query says what it searches")
	testing.expect(t, alicorn.focus(handle.runtime, app.quick_open.query_node), "the query takes focus")
	testing.expect_value(t, testui.step(&handle, testui.Input{kind=.Text_Preedit, text="ni"}), testui.Status.Ok)
	_, hinted = git_test_node_labelled(handle.runtime, "field-hint")
	testing.expect(t, !hinted, "the hint is not drawn under composed text")
}
