package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

PAGING_TEST_LINES :: 3000

// The editor holds a bounded window of lines. Keys pressed faster than the next
// window loads must end where the same keys end when each one waits.
@(test)
test_fast_paging_ends_where_slow_paging_does :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	workspace, workspace_error := os.make_directory_temp("", "scratchpad-paging-*", context.temp_allocator)
	if workspace_error != nil { testing.expect(t, false, "temporary paging workspace should allocate"); return }
	defer _ = os.remove_all(workspace)
	path := fmt.tprintf("%s/lines.txt", workspace)
	source := strings.builder_make(context.temp_allocator)
	for line in 0..<PAGING_TEST_LINES { fmt.sbprintf(&source, "line %d of the file\n", line) }
	testing.expect(t, os.write_entire_file(path, strings.to_string(source)) == nil)
	library, found_library := os.lookup_env("SCRATCHPAD_BACKEND_LIBRARY", context.temp_allocator)
	if !found_library { testing.expect(t, false, "paging integration needs the staged backend"); return }

	app: App
	loaded, load_error := bridge.backend_load(&app.backend, library)
	if !loaded { testing.expect(t, false, load_error); return }
	started, start_error := bridge.backend_start(&app.backend, workspace, tree_test_wake, nil)
	if !started { testing.expect(t, false, start_error); return }
	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 800, 400})
	app.editor_views = make([dynamic]Editor_View_State)
	app.editor_row_targets = make([dynamic]Editor_Row_Target)
	signal: Editor_Edit_Test_Signal
	defer {
		_ = bridge.visible_window_lane_stop(&app.visible_window_lane)
		editor_window_destroy(&app.editor_window)
		editor_views_destroy(&app.editor_views)
		tree_clear_directories(&app)
		tree_clear_focused_path(&app)
		delete(app.tree_root_path)
		delete(app.editor_row_targets)
		delete(app.editor_presented_document_id)
		delete(app.editor_window_error)
		delete(app.error_message)
		editor_window_rejection_clear(&app)
		alicorn.destroy_runtime(&rt)
		stopped, stop_error := bridge.backend_stop(&app.backend)
		testing.expect(t, stopped, stop_error)
	}
	testing.expect(t, alicorn.text_engine_load_font(&rt.text_engine, ALICORN_TEST_UI_FONT_DATA) &&
		alicorn.text_engine_load_font_role(&rt.text_engine, .Monospace, ALICORN_TEST_MONO_FONT_DATA))
	opened := bridge.backend_command(&app.backend, "open_path", path=path)
	testing.expect(t, opened.ok, "the real backend should open the fixture")
	bridge.backend_command_result_destroy(&opened, context.allocator)
	if !bridge.visible_window_lane_start(&app.visible_window_lane, &app.backend, editor_edit_test_wake, rawptr(&signal)) {
		testing.expect(t, false, "the source-window lane should start"); return
	}

	Step :: struct { key: alicorn.Application_Text_Navigation_Key, count: int, shift: bool }
	Case :: struct { name: string, steps: []Step }
	cases := [?]Case{
		{"page down", {{.Page_Down, 60, false}}},
		{"page down past the end", {{.Page_Down, 400, false}}},
		{"page up", {{.Document_End, 1, false}, {.Page_Up, 60, false}}},
		{"arrows down", {{.Down, 700, false}}},
		{"arrows up", {{.Document_End, 1, false}, {.Up, 700, false}}},
		{"down and back", {{.Page_Down, 60, false}, {.Page_Up, 20, false}, {.Down, 3, false}}},
		{"select while paging", {{.Page_Down, 60, true}}},
	}
	for fixture in cases {
		slow_caret, slow_anchor, slow_line := paging_test_run(t, &app, &rt, fixture.name, fixture.steps, true)
		fast_caret, fast_anchor, fast_line := paging_test_run(t, &app, &rt, fixture.name, fixture.steps, false)
		testing.expectf(t, fast_line == slow_line && fast_caret == slow_caret && fast_anchor == slow_anchor,
			"%s: fast keys ended on line %d (caret %d, anchor %d), slow keys on line %d (caret %d, anchor %d)",
			fixture.name, fast_line+1, fast_caret, fast_anchor, slow_line+1, slow_caret, slow_anchor)
		testing.expectf(t, slow_line > 100, "%s: the keys should leave the first window, but ended on line %d", fixture.name, slow_line+1)
	}
}

paging_test_run :: proc(t: ^testing.T, app: ^App, rt: ^alicorn.Runtime, name: string, steps: $S, wait_for_each: bool) -> (caret, anchor, line: u64) {
	// Start in column 3 of the first line, which stays the column to return to.
	document, _ := find_document(&app.backend.state, app.backend.state.active)
	editor_paste_test_frame(app, rt)
	view := &app.editor_views[editor_view_find(app.editor_views[:], document.id)]
	view.preferred_x_set = false
	_ = alicorn.scroll_region_set_offset(rt, app.editor_scroll_owner, 0, "start the paging case at the top")
	view.caret_byte, view.selection_anchor = 2, 2
	view.caret_affinity, view.anchor_affinity = .Leading, .Leading
	paging_test_settle(t, app, rt, name)
	for step in steps {
		for _ in 0..<step.count {
			_ = editor_text_key(app, gui.Application_Context(rt), app.editor_scroll_owner, alicorn.Application_Text_Key_Event{key=step.key, shift=step.shift})
			if wait_for_each { paging_test_settle(t, app, rt, name) } else { editor_paste_test_frame(app, rt) }
		}
	}
	paging_test_settle(t, app, rt, name)
	window, matches := editor_view_window(view, &app.editor_window, app.editor_window_ready, document.id, document.editor_revision)
	testing.expectf(t, matches, "%s: the window should be loaded", name)
	caret_line, found := editor_line_for_source(window, view.caret_byte)
	testing.expectf(t, found, "%s: the caret should be in the loaded window", name)
	if found { line = caret_line.logical_line }
	caret_rect, viewport, visible := editor_paste_test_caret(app, rt)
	testing.expectf(t, visible && caret_rect.y >= viewport.y-0.5 && caret_rect.y+caret_rect.h <= viewport.y+viewport.h+0.5,
		"%s: the caret should be on screen, but is at %v in %v", name, caret_rect, viewport)
	return view.caret_byte, view.selection_anchor, line
}

// Draws frames and delivers loaded windows until nothing is on its way.
paging_test_settle :: proc(t: ^testing.T, app: ^App, rt: ^alicorn.Runtime, name: string) {
	quiet_frames := 0
	started := time.tick_now()
	for time.tick_since(started) < 5*time.Second {
		application_visible_window_wake(app, rt, &app.visible_window_lane)
		editor_paste_test_frame(app, rt)
		lane := &app.visible_window_lane
		sync.mutex_lock(&lane.mutex)
		busy := lane.active || len(lane.completed) > 0 || len(lane.pending_requests) > 0
		sync.mutex_unlock(&lane.mutex)
		for view in app.editor_views { busy ||= view.reveal_request.pending }
		quiet_frames = 0 if busy else quiet_frames+1
		if quiet_frames == 2 { return }
		if busy { time.sleep(200*time.Microsecond) }
	}
	testing.expectf(t, false, "%s: the visible lines should load", name)
}
