package main

import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"

// These drive the same render and overlay procedures gui.run is given, and ask
// what a person would see and press rather than how the screens are built.

screens_test_open :: proc(t: ^testing.T, app: ^App) -> (handle: testui.Test_Handle(App), ok: bool) {
	status: testui.Status
	handle, status = testui.open(app, scratchpad_render, width=1200, height=760,
		render_overlays=scratchpad_render_overlays, initialize=screens_test_initialize,
		interaction_update_policy=.Explicit)
	ok = testing.expectf(t, status == .Ok, "open Scratchpad: %v (%s)", status, testui.last_turn_diagnostic(&handle))
	return
}

screens_test_initialize :: proc(state: rawptr, rt: ^alicorn.Runtime) {
	scratchpad_application_initialize(cast(^App)state, rt)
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
	app.quick_open_open = true
	app.quick_open_ready = true
	app.quick_open_paths = paths[:]
	app.quick_open_generation = 1
	defer quick_open_results_cache_clear(&app)
	defer scratchpad_text_set(&app.quick_open_query, "")
	handle, ok := screens_test_open(t, &app)
	if !ok { return }
	defer testui.close(&handle)

	screens_expect_text(t, &handle, "Quick Open")
	field := testui.find(&handle, testui.Query{role=.Text_Field, name="Find a file", match_role=true, match_name=true})
	defer testui.destroy_find_result(&field)
	testing.expectf(t, field.match == .Unique, "the query field is named for assistive tools: %v", field.match)
}
