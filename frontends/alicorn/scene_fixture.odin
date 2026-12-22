package main

import "core:os"
import "core:time"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"

// SCRATCHPAD_SCENE_FIXTURE opens one scene in the running application, so
// tools/check-scene-captures can screenshot what the GPU drew. It drives the
// same commands a person would, against whatever workspace is open.

SCRATCHPAD_SCENE_ENV       :: "SCRATCHPAD_SCENE_FIXTURE"
SCRATCHPAD_SCENE_THEME_ENV :: "SCRATCHPAD_SCENE_THEME"

// An idle application submits nothing and the capture is taken after a
// submission, so from just after the capture time the fixture keeps asking for
// one until the tool that started the application stops it.
SCENE_FIXTURE_REDRAW_AFTER :: 5500*time.Millisecond
SCENE_FIXTURE_REDRAW_EVERY :: 500*time.Millisecond

SCENE_FIXTURE_DOCUMENT :: "notes.md"

Scene_Fixture :: struct {
	name:             string,
	theme:            Scratchpad_Theme_Choice,
	started:          time.Tick,
	requested_file:   bool,
	applied:          bool,
	redraw_scheduled: bool,
}

scene_fixture_initialize :: proc(app: ^App) {
	name, found := os.lookup_env(SCRATCHPAD_SCENE_ENV, context.allocator)
	if !found { return }
	theme, _ := os.lookup_env(SCRATCHPAD_SCENE_THEME_ENV, context.temp_allocator)
	choice, _ := scratchpad_theme_choice_parse(theme)
	app.scene_fixture = {name=name, theme=choice, started=time.tick_now()}
}

// scene_fixture_after_frame opens the scene once what it needs has arrived.
// Backend publications draw the frames that bring it here again.
scene_fixture_after_frame :: proc(app: ^App, rt: ^alicorn.Runtime) {
	fixture := &app.scene_fixture
	if fixture.name == "" { return }
	if !fixture.redraw_scheduled {
		remaining := SCENE_FIXTURE_REDRAW_AFTER - time.tick_since(fixture.started)
		fixture.redraw_scheduled = gui.ui_schedule_after(app.services.scheduler, .Opportunistic, u64(max(remaining, 0)))
	}
	if !fixture.applied {
		fixture.applied = scene_fixture_apply(app, rt)
		if fixture.applied { alicorn.invalidate_root(rt, "Scratchpad scene fixture opened its scene") }
	}
}

scene_fixture_scheduled_wake :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app.scene_fixture.name == "" { return }
	alicorn.request_presentation(rt, "Scratchpad scene fixture draws the frame to capture")
	_ = gui.ui_schedule_after(app.services.scheduler, .Opportunistic, u64(SCENE_FIXTURE_REDRAW_EVERY))
}

// scene_fixture_apply reports false while it is still waiting on the backend.
scene_fixture_apply :: proc(app: ^App, rt: ^alicorn.Runtime) -> bool {
	fixture := &app.scene_fixture
	if !scratchpad_theme_select(app, rt, fixture.theme, persist=false) { return false }
	if fixture.name == "start" { return true }
	if !app.backend.started || !app.backend.state.has_workspace || app.backend.state.revision == 0 { return false }

	switch fixture.name {
	case "workspace":
	case "command-palette":
		command_palette_open_surface(app, rt)
	case "quick-open":
		quick_open_open_surface(app, rt)
	case "settings":
		dispatch_action(app, rt, ACTION_WORKSPACE_SETTINGS)
	case "large-text":
		_ = alicorn.style_root_accessibility_observation_set(rt, {text_scale=2, text_scale_known=true})
		app.git.sidebar_open = true
	case "markdown", "detached":
		document, open := find_document(&app.backend.state, app.backend.state.active)
		if !open {
			if !fixture.requested_file {
				fixture.requested_file = true
				_ = quick_open_execute(app, rt, SCENE_FIXTURE_DOCUMENT)
			}
			return false
		}
		if fixture.name == "detached" { return floating_window_open(app, rt, document.id) }
	case "git-diff", "git-history":
		app.git.sidebar_open = true
		if !app.backend.state.git.available { return false }
		if fixture.name == "git-diff" {
			git_defer_open_diff(app, rt, "working", SCENE_FIXTURE_DOCUMENT, "", untracked=false)
		} else {
			return git_workbench_select(app, rt, .Git_History)
		}
	}
	return true
}
