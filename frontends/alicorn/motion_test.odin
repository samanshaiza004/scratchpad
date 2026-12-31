package main

import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"
import alikit "alikit:command_palette"

// A filled button eases its hover fill and finishes. Alicorn does the easing;
// this holds the policy scratchpad_theme_register gives each theme.
@(test)
test_filled_buttons_ease_under_the_pointer_in_every_theme :: proc(t: ^testing.T) {
	for choice in ([?]Scratchpad_Theme_Choice{.Warm, .Cool_Light, .Charcoal_Ink}) {
		app: App
		app.backend.started = true
		app.workbench_model_ready = true
		handle, opened := screens_test_open(t, &app)
		if !opened { return }
		defer testui.close(&handle)
		if !testing.expectf(t, scratchpad_theme_select(&app, handle.runtime, choice, persist=false), "select %v", choice) { return }
		app.settings_surface_open = true
		_ = testui.refresh(&handle, "open settings")
		testing.expect(t, testui.advance_time(&handle, 1) == .Ok, "the theme settles")

		found := testui.find(&handle, testui.Query{role=.Button, name="Done", match_role=true, match_name=true})
		defer testui.destroy_find_result(&found)
		if !testing.expectf(t, found.match == .Unique, "Settings offers Done (%v)", found.match) { return }
		bounds := found.element.bounds
		_ = testui.step(&handle, testui.Input{kind=.Pointer, pointer={kind=.Move, x=bounds.x+bounds.w/2, y=bounds.y+bounds.h/2}})
		testing.expectf(t, alicorn.motion_activity(handle.runtime).active_owners == 1, "%v: hover should start easing the fill", choice)
		_ = testui.advance_time(&handle, u64(HOVER_TRANSITION)+1)
		testing.expectf(t, alicorn.motion_activity(handle.runtime).active_owners == 0, "%v: the easing should finish", choice)
	}
}

@(test)
test_command_palette_remains_usable_when_reduce_motion_changes_while_open :: proc(t: ^testing.T) {
	rt := alicorn.new_runtime({0, 0, 900, 650})
	defer alicorn.destroy_runtime(&rt)
	app: App
	defer alikit.destroy(&app.command_palette_component)
	app.accessibility_appearance_override_enabled = true
	_ = alicorn.motion_clock_set_time(&rt, alicorn.Motion_Time(0))

	command_palette_open_surface(&app, &rt)
	if !command_palette_styled_test_build(t, &app, &rt) { return }
	command_palette_restore_focus_after_frame(&app, &rt)
	query_id := app.command_palette_node
	panel_id := app.command_palette_panel_node
	query_before, query_before_ok := alicorn.node_info(&rt, query_id)
	panel_before, panel_before_ok := alicorn.node_info(&rt, panel_id)
	testing.expect(t, app.command_palette_open && query_id != 0 && panel_id != 0 &&
		query_before_ok && query_before.active && panel_before_ok && panel_before.active &&
		rt.focused == query_id,
		"the command query and focus should be available immediately after opening")

	// Reduce Motion can change while the modal stays open. Keep the assertion on
	// the current interactive contract; this branch's AliKit palette has no
	// application-declared entrance Reveal to settle or replay.
	app.accessibility_appearance.reduce_motion = true
	alicorn.invalidate_root(&rt, "Reduce Motion changed while command palette is open")
	_ = alicorn.motion_clock_set_time(&rt, alicorn.Motion_Time(10_000_000))
	if !command_palette_styled_test_build(t, &app, &rt) { return }
	command_palette_restore_focus_after_frame(&app, &rt)
	query_after, query_after_ok := alicorn.node_info(&rt, app.command_palette_node)
	panel_after, panel_after_ok := alicorn.node_info(&rt, app.command_palette_panel_node)
	testing.expect(t, app.command_palette_open && app.command_palette_node == query_id &&
		app.command_palette_panel_node == panel_id && query_after_ok && query_after.active &&
		panel_after_ok && panel_after.active && rt.focused == query_id,
		"changing Reduce Motion must preserve the open palette, its query, and keyboard focus")
	testing.expect(t, alicorn.motion_activity(&rt).active_owners == 0,
		"the reduced-motion palette state should have no active presentation motion")
}
