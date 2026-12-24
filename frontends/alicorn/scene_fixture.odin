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
// The editing scene opens these in order, so the last one is in front.
SCENE_FIXTURE_EDITING_DOCUMENTS :: [3]string{"README.md", "notes.md", "counter.go"}
SCENE_FIXTURE_EDITING_FOLDER    :: "src"

Scene_Fixture :: struct {
	name:             string,
	theme_id:         string,
	treatment:        Scratchpad_Surface_Treatment,
	theme_requested:  bool,
	started:          time.Tick,
	requested_file:   bool,
	requested_count:  int,
	applied:          bool,
	redraw_scheduled: bool,
}

scene_fixture_initialize :: proc(app: ^App) {
	name, found := os.lookup_env(SCRATCHPAD_SCENE_ENV, context.allocator)
	if !found { return }
	theme, _ := os.lookup_env(SCRATCHPAD_SCENE_THEME_ENV, context.temp_allocator)
	theme_id := SCRATCHPAD_THEME_BUILTIN_MOCHA
	if theme != "catppuccin-mocha" {
		choice, _ := scratchpad_theme_choice_parse(theme)
		theme_id = scratchpad_theme_id_for_choice(choice)
		#partial switch choice {
		case .Flat: app.scene_fixture.treatment = .Flat
		case .Workbench_Relief: app.scene_fixture.treatment = .Workbench_Relief
		}
	}
	app.scene_fixture.name = name
	app.scene_fixture.theme_id = theme_id
	app.scene_fixture.started = time.tick_now()
}

// scene_fixture_after_frame opens the scene once what it needs has arrived.
// Backend publications draw the frames that bring it here again.
scene_fixture_after_frame :: proc(app: ^App, rt: ^alicorn.Runtime) {
	fixture := &app.scene_fixture
	if fixture.name == "" { return }
	if !fixture.redraw_scheduled {
		remaining := SCENE_FIXTURE_REDRAW_AFTER - time.tick_since(fixture.started)
		fixture.redraw_scheduled = gui.schedule_after(gui.Application_Context(rt), .Opportunistic, u64(max(remaining, 0)))
	}
	if !fixture.applied {
		fixture.applied = scene_fixture_apply(app, rt)
		if fixture.applied || fixture.requested_count > 0 {
			alicorn.invalidate_root(rt, "Scratchpad scene fixture moved its scene on")
		}
	}
}

scene_fixture_scheduled_wake :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app.scene_fixture.name == "" { return }
	alicorn.request_presentation(rt, "Scratchpad scene fixture draws the frame to capture")
	_ = gui.schedule_after(gui.Application_Context(rt), .Opportunistic, u64(SCENE_FIXTURE_REDRAW_EVERY))
}

// scene_fixture_apply reports false while it is still waiting on the backend.
scene_fixture_apply :: proc(app: ^App, rt: ^alicorn.Runtime) -> bool {
	fixture := &app.scene_fixture
	// Mocha compiles in the background; the built-in themes are ready at once.
	if !fixture.theme_requested {
		fixture.theme_requested = scratchpad_theme_request_select(app, rt, fixture.theme_id, persist=false) &&
			scratchpad_surface_treatment_select(app, rt, fixture.treatment, persist=false)
	}
	if app.selected_theme_id != fixture.theme_id { return false }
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
	case "editing":
		documents := SCENE_FIXTURE_EDITING_DOCUMENTS
		if len(app.backend.state.documents) < fixture.requested_count { return false }
		if fixture.requested_count < len(documents) {
			_ = quick_open_execute(app, rt, documents[fixture.requested_count])
			fixture.requested_count += 1
			return false
		}
		if !tree_load_directory(app, SCENE_FIXTURE_EDITING_FOLDER) { return false }
		app.editor_focus_pending = true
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
