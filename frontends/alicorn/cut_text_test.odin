package main

import "core:fmt"
import "core:strings"
import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"
import bridge "./bridge"

// No control label or interface text may be cut off, at the default text size or
// at twice it. Names that come from the person (branches, commit subjects) may
// be ellipsized, but never clipped in height, and so may workspace paths.

Cut_Text_Case :: struct {
	width, height: int,
	scale:         f32,
}

// A usual window and a narrow one, each at both text sizes.
CUT_TEXT_CASES :: [4]Cut_Text_Case{{1200, 760, 1}, {1200, 760, 2}, {760, 600, 1}, {760, 600, 2}}
CUT_TEXT_USER_DATA :: [6]string{"aaaaaaa  ·  A", "connected-titlebar-fixture", "a-rather-long-branch-name", "split the application entry point", "C:/connected-titlebar-fixture", "branch  main  · HEAD"}

cut_text_expect_none :: proc(t: ^testing.T, rt: ^alicorn.Runtime, window: Cut_Text_Case, scene: string) {
	order, ok := alicorn.retained_node_order(rt)
	if !testing.expect(t, ok, "the scene should have nodes") { return }
	failures := strings.builder_make(context.temp_allocator)
	for id in order {
		view, found := alicorn.node_presentation(rt, id)
		if !found || view.text_cut == {} { continue }
		value := view.label if len(view.label) > 0 && view.kind != .Text else view.text
		user_data := false
		for name in CUT_TEXT_USER_DATA {
			if strings.contains(value, name) { user_data = true }
		}
		if user_data && view.text_cut == {.Ellipsized} { continue }
		fmt.sbprintf(&failures, "\n  %v %q %v box=%.0fx%.0f text=%.0fx%.0f",
			view.kind, value, view.text_cut, view.bounds.w, view.bounds.h, view.text_run.width, view.text_run.height)
	}
	testing.expectf(t, strings.builder_len(failures) == 0, "%s at %dx%d, text %vx, cuts off:%s", scene, window.width, window.height, window.scale, strings.to_string(failures))
}

@(test)
test_no_text_is_cut_off_in_the_main_views :: proc(t: ^testing.T) {
	for window in CUT_TEXT_CASES {
		app: App
		if !git_test_app_prepare(t, &app) { return }
		defer scratchpad_workbench_test_destroy(&app)
		defer delete(app.git.repository_root, context.allocator)
		defer delete(app.git.diff.lines)
		defer delete(app.git.diff.hunks)
		quick_open_test_index(&app, {"README.md", "src/main.odin", "src/app_state.odin"})
		defer quick_open_cache_clear(&app)
		defer scratchpad_text_set(&app.quick_open.query, "")
		app.backend.state.git.files = git_contrast_files[:]
		app.backend.state.git.commits = git_contrast_commits[:]
		app.backend.state.git.refs = git_contrast_refs[:]

		handle, ok := screens_test_open(t, &app)
		if !ok { return }
		defer testui.close(&handle)
		_ = testui.set_appearance(&handle, alicorn.Accessibility_Appearance_Observation{text_scale=window.scale, text_scale_known=true})
		_ = testui.resize(&handle, window.width, window.height)

		check :: proc(t: ^testing.T, handle: ^testui.Test_Handle(App), window: Cut_Text_Case, scene: string) {
			_ = testui.refresh(handle, scene)
			cut_text_expect_none(t, handle.runtime, window, scene)
		}
		check(t, &handle, window, "git sidebar")
		app.settings_surface_open = true
		for category in Settings_Category {
			app.settings_category = category
			check(t, &handle, window, fmt.tprintf("settings %v", category))
		}
		app.settings_surface_open = false
		app.quick_open.open = true
		check(t, &handle, window, "quick open")
		app.quick_open.open = false
		command_palette_open_surface(&app, handle.runtime)
		check(t, &handle, window, "command palette")
		command_palette_close_surface(&app, handle.runtime, false)
		testing.expect(t, git_workbench_select(&app, handle.runtime, .Git_History), "history opens")
		check(t, &handle, window, "git history")
		app.git.diff.text = "diff --git a/x b/x\n@@ -1,2 +1,2 @@\n same\n-gone\n+new\n"
		defer app.git.diff.text = ""
		git_diff_reindex(&app)
		testing.expect(t, git_workbench_select(&app, handle.runtime, .Git_Diff), "the diff opens")
		check(t, &handle, window, "git diff")
	}
}

@(test)
test_no_text_is_cut_off_around_an_open_document :: proc(t: ^testing.T) {
	for window in CUT_TEXT_CASES {
		width, height := f32(window.width), f32(window.height)
		rt := alicorn.new_runtime({0, 0, width, height})
		defer alicorn.destroy_runtime(&rt)
		app: App
		defer connected_titlebar_test_destroy(&app)
		defer find_set_message(&app.find_error, "")
		defer find_set_message(&app.find_replace_message, "")
		documents := [?]bridge.State_Document{
			{id="cut-a", path="notes.md", language="markdown", line_count=1},
			{id="cut-b", path="main.odin", language="odin", line_count=1},
		}
		if !testing.expect(t, connected_titlebar_test_prepare(&app, &rt, documents[:], width, 1), "fixture loads") { return }
		_ = alicorn.style_root_accessibility_observation_set(&rt, {text_scale=window.scale, text_scale_known=true})
		_ = build_app(rawptr(&app), &rt, window.width, window.height, 1)
		cut_text_expect_none(t, &rt, window, "open document")
		app.find_open = true
		alicorn.invalidate_root(&rt, "test opens Find")
		_ = build_app(rawptr(&app), &rt, window.width, window.height, 1)
		cut_text_expect_none(t, &rt, window, "find and replace")
	}
}

// The position grows as the caret moves down a file. The label must grow with
// it instead of keeping the width it had when the file opened.
@(test)
test_the_status_bar_position_grows_with_its_text :: proc(t: ^testing.T) {
	rt := alicorn.new_runtime({0, 0, 1216, 799})
	defer alicorn.destroy_runtime(&rt)
	app: App
	defer connected_titlebar_test_destroy(&app)
	documents := [?]bridge.State_Document{
		{id="long", path="long.go", language="go", line_count=20_003, view_kind="text"},
	}
	if !testing.expect(t, connected_titlebar_test_prepare(&app, &rt, documents[:], 1216, 1), "fixture loads") { return }
	window := Cut_Text_Case{width=1216, height=799, scale=1}
	_ = build_app(rawptr(&app), &rt, window.width, window.height, 1)
	cut_text_expect_none(t, &rt, window, "just opened")
	index, found := app_editor_view_ensure(&app, "long")
	if !testing.expect(t, found, "the document has a view") { return }
	app.editor_views[index].pending_goto_line = true
	for line in ([3]u64{0, 1_344, 19_999}) {
		app.editor_views[index].pending_goto_target_line = line
		app.editor_views[index].pending_goto_column = 1
		alicorn.invalidate_root(&rt, "test moves the caret")
		_ = build_app(rawptr(&app), &rt, window.width, window.height, 1)
		cut_text_expect_none(t, &rt, window, "caret moved")
	}
}
