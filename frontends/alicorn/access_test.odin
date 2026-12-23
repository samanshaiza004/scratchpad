package main

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:unicode"
import alicorn "alicorn:runtime"
import "alicorn:testui"
import bridge "./bridge"

// Every button is announced by words, and buttons shown together can be told
// apart by name.

access_expect_named_buttons :: proc(t: ^testing.T, rt: ^alicorn.Runtime, scene: string) {
	order, ok := alicorn.retained_node_order(rt)
	if !testing.expect(t, ok, "the scene should have nodes") { return }
	seen := make(map[string]bool, allocator=context.temp_allocator)
	for id in order {
		view, found := alicorn.node_presentation(rt, id)
		if !found || view.kind != .Button { continue }
		semantic, described := alicorn.semantic_node_lookup(rt, rt.nodes[id].semantic_id)
		// The alternative an adaptive region does not show is not exposed.
		if !described { continue }
		letters := 0
		for character in semantic.label {
			if unicode.is_letter(character) { letters += 1 }
		}
		testing.expectf(t, letters >= 2, "%s: the %q button is announced as %q", scene, view.label, semantic.label)
		testing.expectf(t, semantic.label not_in seen, "%s: two buttons are announced as %q", scene, semantic.label)
		seen[strings.clone(semantic.label, context.temp_allocator)] = true
	}
}

@(test)
test_buttons_have_distinct_spoken_names :: proc(t: ^testing.T) {
	app: App
	if !git_test_app_prepare(t, &app) { return }
	defer scratchpad_workbench_test_destroy(&app)
	defer delete(app.git.repository_root, context.allocator)
	defer delete(app.git.diff.lines)
	defer delete(app.git.diff.hunks)
	app.backend.state.git.files = git_contrast_files[:]
	app.backend.state.git.commits = git_contrast_commits[:]
	app.backend.state.git.refs = git_contrast_refs[:]

	handle, ok := screens_test_open(t, &app)
	if !ok { return }
	defer testui.close(&handle)
	check :: proc(t: ^testing.T, handle: ^testui.Test_Handle(App), scene: string) {
		_ = testui.refresh(handle, scene)
		access_expect_named_buttons(t, handle.runtime, scene)
	}
	check(t, &handle, "git sidebar")
	testing.expect(t, git_workbench_select(&app, handle.runtime, .Git_History), "history opens")
	check(t, &handle, "git history")
	app.git.diff.text = "diff --git a/x b/x\n@@ -1,2 +1,2 @@\n same\n-gone\n+new\n"
	defer app.git.diff.text = ""
	git_diff_reindex(&app)
	testing.expect(t, git_workbench_select(&app, handle.runtime, .Git_Diff), "the diff opens")
	check(t, &handle, "git diff")

	added := testui.find_text(&handle, "Added line 2: new")
	defer testui.destroy_find_result(&added)
	testing.expect(t, added.match == .Unique, "an added diff line should be announced as added")
}

@(test)
test_find_controls_have_spoken_names :: proc(t: ^testing.T) {
	rt := alicorn.new_runtime({0, 0, 1200, 760})
	defer alicorn.destroy_runtime(&rt)
	app: App
	defer connected_titlebar_test_destroy(&app)
	documents := [?]bridge.State_Document{{id="named-a", path="notes.md", language="markdown", line_count=1}}
	if !testing.expect(t, connected_titlebar_test_prepare(&app, &rt, documents[:], 1200, 1), "fixture loads") { return }
	app.find_open = true
	_ = build_app(rawptr(&app), &rt, 1200, 760, 1)
	access_expect_named_buttons(t, &rt, "find and replace")
}

@(test)
test_virtualized_lists_report_their_length_and_selection :: proc(t: ^testing.T) {
	app: App
	if !git_test_app_prepare(t, &app) { return }
	defer scratchpad_workbench_test_destroy(&app)
	defer delete(app.git.repository_root, context.allocator)
	paths := make([]string, 400, context.temp_allocator)
	for &path, index in paths { path = fmt.tprintf("src/file-%03d.odin", index) }
	quick_open_test_index(&app, paths)
	defer quick_open_cache_clear(&app)
	defer scratchpad_text_set(&app.quick_open.query, "")
	app.backend.state.git.commits = git_contrast_commits[:]
	app.backend.state.git.refs = git_contrast_refs[:]

	handle, ok := screens_test_open(t, &app)
	if !ok { return }
	defer testui.close(&handle)

	app.quick_open.open = true
	_ = testui.refresh(&handle, "quick open")
	list, found := alicorn.semantic_node_lookup(handle.runtime, list_semantic_id(QUICK_OPEN_SEMANTIC_NAMESPACE))
	testing.expect(t, found && list.role == .List_Box && list.logical_count == 400,
		"Quick Open should publish every result, including the ones not on screen")
	testing.expect(t, list.selected_id == list_semantic_id(QUICK_OPEN_SEMANTIC_NAMESPACE, "src/file-000.odin"),
		"the selected result should be identified")
	app.quick_open.open = false

	testing.expect(t, git_workbench_select(&app, handle.runtime, .Git_History), "history opens")
	_ = testui.refresh(&handle, "history")
	commits, commits_found := alicorn.semantic_node_lookup(handle.runtime, list_semantic_id(GIT_HISTORY_SEMANTIC_NAMESPACE))
	testing.expect(t, commits_found && commits.logical_count == u64(len(git_contrast_commits)),
		"the commit list should publish its length")
}

@(test)
test_closing_an_overlay_returns_focus_where_it_was :: proc(t: ^testing.T) {
	app: App
	if !git_test_app_prepare(t, &app) { return }
	defer scratchpad_workbench_test_destroy(&app)
	defer delete(app.git.repository_root, context.allocator)
	quick_open_test_index(&app, {"README.md", "src/main.odin"})
	defer quick_open_cache_clear(&app)
	defer scratchpad_text_set(&app.quick_open.query, "")
	app.backend.state.git.files = git_contrast_files[:]

	handle, ok := screens_test_open(t, &app)
	if !ok { return }
	defer testui.close(&handle)
	rt := handle.runtime

	// Two turns: focus moves in the after-frame hook of the pass that follows.
	turn :: proc(handle: ^testui.Test_Handle(App), reason: string) {
		_ = testui.refresh(handle, reason)
		_ = testui.refresh(handle, reason)
	}

	// The commit message field: somewhere a person would be typing.
	focus_the_field :: proc(t: ^testing.T, handle: ^testui.Test_Handle(App), app: ^App) -> bool {
		turn(handle, "focus")
		ok := alicorn.focus(handle.runtime, app.git.commit.message_node)
		turn(handle, "focused")
		return testing.expect(t, ok, "the commit message takes focus")
	}
	expect_back :: proc(t: ^testing.T, handle: ^testui.Test_Handle(App), app: ^App, overlay: string) {
		turn(handle, "closed")
		testing.expectf(t, alicorn.focused_node(handle.runtime) == app.git.commit.message_node,
			"closing %s should return focus to the commit message, not node %d", overlay, alicorn.focused_node(handle.runtime))
	}

	if !focus_the_field(t, &handle, &app) { return }
	quick_open_open_surface(&app, rt)
	turn(&handle, "quick open")
	_ = testui.step(&handle, testui.Input{kind=.Key, key=.Escape})
	testing.expect(t, !app.quick_open.open, "Escape closes Quick Open")
	expect_back(t, &handle, &app, "Quick Open")

	if !focus_the_field(t, &handle, &app) { return }
	command_palette_open_surface(&app, rt)
	turn(&handle, "palette")
	_ = testui.step(&handle, testui.Input{kind=.Key, key=.Escape})
	testing.expect(t, !app.command_palette_open, "Escape closes the command palette")
	expect_back(t, &handle, &app, "the command palette")

	if !focus_the_field(t, &handle, &app) { return }
	symbol_picker_open_surface(&app, rt)
	turn(&handle, "symbol picker")
	testing.expect(t, alicorn.focused_node(rt) == app.symbol_picker_query_node, "Go to Symbol focuses its query")
	_ = testui.step(&handle, testui.Input{kind=.Key, key=.Escape})
	testing.expect(t, !app.symbol_picker_open, "Escape closes Go to Symbol")
	expect_back(t, &handle, &app, "Go to Symbol")

	if !focus_the_field(t, &handle, &app) { return }
	settings_surface_show(&app, rt)
	turn(&handle, "settings")
	screens_click(t, &handle, "Cancel")
	testing.expect(t, !app.settings_surface_open, "Cancel closes Settings")
	expect_back(t, &handle, &app, "Settings")

	// Settings chosen from the palette replaces one modal with another.
	if !focus_the_field(t, &handle, &app) { return }
	command_palette_open_surface(&app, rt)
	turn(&handle, "palette")
	command_palette_close_surface(&app, rt, true)
	settings_surface_show(&app, rt)
	turn(&handle, "settings from palette")
	screens_click(t, &handle, "Cancel")
	expect_back(t, &handle, &app, "Settings opened from the palette")
}
