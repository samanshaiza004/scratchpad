package main

import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"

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
		testing.expect(t, testui.advance_time(&handle, 1) == .Ok, "the theme settles")

		found := testui.find(&handle, testui.Query{role=.Button, name="Open File…", match_role=true, match_name=true})
		defer testui.destroy_find_result(&found)
		if !testing.expectf(t, found.match == .Unique, "the start screen offers Open File (%v)", found.match) { return }
		bounds := found.element.bounds
		_ = testui.step(&handle, testui.Input{kind=.Pointer, pointer={kind=.Move, x=bounds.x+bounds.w/2, y=bounds.y+bounds.h/2}})
		testing.expectf(t, alicorn.motion_activity(handle.runtime).active_owners == 1, "%v: hover should start easing the fill", choice)
		_ = testui.advance_time(&handle, u64(HOVER_TRANSITION)+1)
		testing.expectf(t, alicorn.motion_activity(handle.runtime).active_owners == 0, "%v: the easing should finish", choice)
	}
}
