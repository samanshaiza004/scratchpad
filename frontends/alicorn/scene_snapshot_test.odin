package main

import "core:fmt"
import "core:hash"
import "core:log"
import "core:testing"
import "core:time"
import alicorn "alicorn:runtime"
import "alicorn:testui"
import bridge "./bridge"

// Representative scenes, rendered through the procedures gui.run is given. Each
// logs its retained nodes, paint commands, a fingerprint of what is on screen
// and the time of a forced re-description, so a refactor can show it changed
// nothing and a later change can show what it cost. See
// docs/frontends/alicorn/BASELINE.md.

Scene_Summary :: struct {
	nodes, commands: int,
	fingerprint:     u64,
}

// scene_summary fingerprints kinds, strings, rounded bounds and colours. Node
// identity is left out on purpose: it follows source locations, which move.
scene_summary :: proc(handle: ^testui.Test_Handle($T)) -> (summary: Scene_Summary) {
	order, ok := alicorn.retained_node_order(handle.runtime)
	if !ok { return }
	text: [dynamic]u8
	defer delete(text)
	for id in order {
		node, found := alicorn.node_presentation(handle.runtime, id)
		if !found { continue }
		summary.nodes += 1
		total, commands_ok := testui.paint_commands(handle, id, nil)
		if commands_ok { summary.commands += total }
		line := fmt.tprintf("%v|%s|%s|%.0f,%.0f,%.0f,%.0f|%.3f,%.3f,%.3f,%.3f|%v|%v\n",
			node.kind, node.label, node.text,
			node.bounds.x, node.bounds.y, node.bounds.w, node.bounds.h,
			node.color.r, node.color.g, node.color.b, node.color.a,
			node.paints_background, node.selected)
		append(&text, line)
	}
	summary.fingerprint = hash.fnv64a(text[:])
	return
}

scene_report :: proc(t: ^testing.T, name: string, handle: ^testui.Test_Handle($T)) {
	summary := scene_summary(handle)
	testing.expectf(t, summary.nodes > 1 && summary.commands > 0, "%s should describe and paint something", name)
	ROUNDS :: 20
	best := max(time.Duration)
	for _ in 0..<ROUNDS {
		started := time.tick_now()
		if testui.refresh(handle, "scene timing") != .Ok { break }
		best = min(best, time.tick_since(started))
	}
	log.infof("SCENE %s nodes=%d commands=%d fingerprint=%016x redescribe_us=%.0f",
		name, summary.nodes, summary.commands, summary.fingerprint, time.duration_microseconds(best))
}

scene_app_prepare :: proc(app: ^App) {
	app.backend.started = true
	app.workbench_model_ready = true
}

@(test)
test_scene_start_settings_and_palettes :: proc(t: ^testing.T) {
	app: App
	scene_app_prepare(&app)
	paths := make([]string, 400, context.temp_allocator)
	for &path, index in paths { path = fmt.tprintf("src/package-%02d/file-%03d.odin", index/20, index) }
	app.quick_open.ready = true
	app.quick_open.paths = paths
	app.quick_open.index_generation = 1
	defer quick_open_results_cache_clear(&app)
	defer scratchpad_text_set(&app.quick_open.query, "")

	handle, ok := screens_test_open(t, &app)
	if !ok { return }
	defer testui.close(&handle)
	scene_report(t, "start", &handle)

	app.settings_surface_open = true
	_ = testui.refresh(&handle, "settings")
	scene_report(t, "settings", &handle)
	app.settings_surface_open = false

	app.quick_open.open = true
	_ = testui.refresh(&handle, "quick open")
	scene_report(t, "quick-open", &handle)
	app.quick_open.open = false

	command_palette_open_surface(&app, handle.runtime)
	_ = testui.refresh(&handle, "command palette")
	scene_report(t, "command-palette", &handle)
}

@(test)
test_scene_git_views :: proc(t: ^testing.T) {
	app: App
	app.backend.started = true
	if !testing.expect(t, scratchpad_workbench_test_initialize(&app), "workbench initializes") { return }
	defer scratchpad_workbench_test_destroy(&app)
	defer delete(app.git_repository_root, context.allocator)
	defer delete(app.git_diff_lines)
	defer delete(app.git_diff_hunks)
	files := [?]bridge.Git_File{
		{path="frontends/alicorn/main.odin", staged=true},
		{path="docs/frontends/alicorn/BASELINE.md", unstaged=true, untracked=true},
		{path="frontends/alicorn/quick_open.odin", unstaged=true},
	}
	app.backend.state.has_workspace = true
	app.backend.state.workspace_root = "C:/scene-workspace"
	app.backend.state.git.available = true
	app.backend.state.git.root = "C:/scene-workspace"
	app.backend.state.git.branch = "modernize/s1-architecture"
	app.backend.state.git.upstream = "origin/modernize/s1-architecture"
	app.backend.state.git.ahead = 2
	app.backend.state.git.files = files[:]
	app.workspace_git_sidebar = true
	app.workspace_sidebar_width = 250

	handle, ok := screens_test_open(t, &app)
	if !ok { return }
	defer testui.close(&handle)
	scene_report(t, "git-sidebar", &handle)

	commits := [?]bridge.Git_Commit{
		{hash="aaaaaaaaaaaa", author="A", subject="split the application entry point"},
		{hash="bbbbbbbbbbbb", author="B", subject="freeze the port"},
	}
	refs := [?]bridge.Git_Ref{{full_name="refs/heads/main", name="main", kind="branch", target="aaaaaaaaaaaa", head=true}}
	app.backend.state.git.commits = commits[:]
	app.backend.state.git.refs = refs[:]
	if !testing.expect(t, git_workbench_select(&app, handle.runtime, .Git_History), "history opens") { return }
	_ = testui.refresh(&handle, "history")
	scene_report(t, "git-history", &handle)

	app.git_diff_text = "diff --git a/x b/x\n@@ -1,2 +1,2 @@\n same\n-gone\n+new\n"
	defer app.git_diff_text = ""
	git_diff_reindex(&app)
	if !testing.expect(t, git_workbench_select(&app, handle.runtime, .Git_Diff), "the diff opens") { return }
	_ = testui.refresh(&handle, "diff")
	scene_report(t, "git-diff", &handle)
}

@(test)
test_describing_markdown_tasks_queues_no_edit :: proc(t: ^testing.T) {
	source_text := "# Notes\n\n- [ ] first task\n- [x] second task\n"
	app: App
	app.backend.started = true
	app.backend.state.active = "tasks-doc"
	app.backend.state.application_rev = 1
	documents := [?]bridge.State_Document{{
		id="tasks-doc",
		path="notes.md",
		language="markdown",
		editor_revision=1,
		line_count=5,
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
	view_index := editor_view_find(app.editor_views[:], "tasks-doc")
	if !testing.expect(t, view_index >= 0, "the first description gives the document a view") { return }
	source := make([]u8, len(source_text), allocator=context.allocator)
	copy(source, source_text)
	visible := bridge.Visible_Window{
		document_id="tasks-doc",
		application_rev=1,
		editor_revision=1,
		end_line=5,
		line_byte_length=u64(len(source_text)),
		source=source,
	}
	window, window_ok, message := editor_window_from_visible(&visible, context.allocator)
	if !testing.expect(t, window_ok, message) { return }
	app.editor_views[view_index].optimistic_window = window
	app.editor_views[view_index].optimistic_window_ready = true
	for _ in 0..<3 {
		testing.expect_value(t, testui.refresh(&handle, "describe tasks"), testui.Status.Ok)
	}
	testing.expect(t, len(app.editor_edits) == 0, "describing a task list must not edit it")
	testing.expect(t, !app.editor_views[view_index].task_toggle_pending, "no toggle is armed without a press")
	scene_report(t, "markdown-tasks", &handle)
}
