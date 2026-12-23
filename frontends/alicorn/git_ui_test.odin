package main

import "core:strings"
import "core:testing"
import "alicorn:testui"
import alicorn "alicorn:runtime"
import bridge "./bridge"

@(test)
test_git_diff_deferred_action_owns_snapshot_and_rejects_repository_switch :: proc(t: ^testing.T) {
	app: App
	app.backend.state.git.root, _ = strings.clone("/workspace/first", context.allocator)
	defer delete(app.backend.state.git.root, context.allocator)

	path, path_err := strings.clone("internal/changes.go", context.allocator)
	revision, revision_err := strings.clone("0123456789abcdef", context.allocator)
	if path_err != nil || revision_err != nil {
		delete(path, context.allocator)
		delete(revision, context.allocator)
		testing.expect(t, false, "the test should allocate borrowed Git snapshot strings")
		return
	}
	defer delete(path, context.allocator)
	defer delete(revision, context.allocator)

	queued := git_defer_open_diff(&app, nil, "commit", path, revision, beside=true)
	defer frame_deferred_actions_clear(&app)
	testing.expect(t, queued && len(app.frame_deferred) == 1,
		"opening a History diff should queue an owned post-frame request")
	if !queued { return }

	action := app.frame_deferred[0]
	delete(path, context.allocator)
	delete(revision, context.allocator)
	path, revision = "", ""
	testing.expect(t,
		action.path == "internal/changes.go" && action.value == "0123456789abcdef" &&
		action.git_kind == "commit" && action.git_beside &&
		action.document_id == "/workspace/first",
		"the deferred request must own the commit, path, and repository identity after the published snapshot is released")
	testing.expect(t, git_deferred_diff_matches_repository(&app, action.document_id),
		"the request should remain valid for the repository that produced its History snapshot")

	_ = frame_deferred_action_schedule(&app, .Git_Open_Diff, value="later-revision")
	_ = frame_deferred_action_schedule(&app, .Git_Open_Diff, value="later-revision")
	testing.expect(t, len(app.frame_deferred) == 2 && app.frame_deferred[0].value == "0123456789abcdef" &&
		app.frame_deferred[1].value == "later-revision",
		"a later request must queue behind the first, and a repeat of it must not queue twice")

	delete(app.backend.state.git.root, context.allocator)
	app.backend.state.git.root, _ = strings.clone("/workspace/second", context.allocator)
	testing.expect(t, !git_deferred_diff_matches_repository(&app, action.document_id),
		"a queued History diff must be rejected after switching repositories")
}

@(test)
test_workbench_open_beside_is_deferred_until_after_description :: proc(t: ^testing.T) {
	app: App
	if !app_workbench_initialize(&app, context.allocator) {
		testing.expect(t, false, "the pane model should initialize")
		return
	}
	defer workbench_model_destroy(&app.workbench_model)
	defer frame_deferred_actions_clear(&app)

	window := app_workbench_window(&app)
	if window == nil { testing.expect(t, false, "the initialized pane model should have a window"); return }
	initial_nodes, initial_groups, initial_views := len(window.nodes), len(window.groups), len(window.views)
	git_defer_workbench_open_beside(&app, nil, .Git_History)

	window = app_workbench_window(&app)
	testing.expect(t, len(app.frame_deferred) == 1 &&
		app.frame_deferred[0].kind == .Workbench_Open_Beside &&
		app.frame_deferred[0].workbench_content_kind == .Git_History,
		"a UI split action should be represented as a post-frame workbench mutation")
	testing.expect(t, window != nil && len(window.nodes) == initial_nodes &&
		len(window.groups) == initial_groups && len(window.views) == initial_views &&
		workbench_model_state_valid(&app.workbench_model),
		"the pane tree must remain unchanged while its current description is being built")
}

git_test_buttons_containing :: proc(rt: ^alicorn.Runtime, text: string) -> (count: int) {
	order, ok := alicorn.retained_node_order(rt)
	if !ok { return }
	for id in order {
		node, found := alicorn.node_presentation(rt, id)
		if found && node.kind == .Button && strings.contains(node.label, text) { count += 1 }
	}
	return
}

// The git views build one row per file, commit, ref and diff line. Each needs
// its own identity, which only a description with several of them can show.
@(test)
test_git_views_describe_every_row_of_their_lists :: proc(t: ^testing.T) {
	app: App
	app.backend.started = true
	if !testing.expect(t, scratchpad_workbench_test_initialize(&app), "workbench initializes") { return }
	defer scratchpad_workbench_test_destroy(&app)
	defer delete(app.git.repository_root, context.allocator)
	defer delete(app.error_message, context.allocator)
	files := [?]bridge.Git_File{
		{path="one.odin", staged=true},
		{path="two.odin", staged=true},
		{path="three.odin", unstaged=true},
		{path="four.odin", unstaged=true, untracked=true},
	}
	app.backend.state.has_workspace = true
	app.backend.state.workspace_root = "C:/git-rows"
	app.backend.state.git.available = true
	app.backend.state.git.root = "C:/git-rows"
	app.backend.state.git.branch = "main"
	app.backend.state.git.files = files[:]
	app.git.sidebar_open = true

	handle, ok := screens_test_open(t, &app)
	if !ok { return }
	defer testui.close(&handle)
	for file in files { screens_expect_text(t, &handle, file.path) }

	parents := [?]string{"bbbbbbbbbbbb"}
	commits := [?]bridge.Git_Commit{
		{hash="aaaaaaaaaaaa", parents=parents[:], author="A", subject="third commit"},
		{hash="bbbbbbbbbbbb", author="B", subject="second commit"},
		{hash="cccccccccccc", author="C", subject="first commit"},
	}
	refs := [?]bridge.Git_Ref{
		{full_name="refs/heads/main", name="main", kind="branch", target="aaaaaaaaaaaa", head=true},
		{full_name="refs/heads/next", name="next", kind="branch", target="bbbbbbbbbbbb"},
		{full_name="refs/tags/v1", name="v1", kind="tag", target="cccccccccccc"},
	}
	changed := [?]bridge.Git_Changed_File{
		{status="M", path="alpha.odin", additions=1, deletions=1},
		{status="M", path="beta.odin", additions=2},
		{status="A", path="gamma.odin", additions=3},
	}
	app.backend.state.git.commits = commits[:]
	app.backend.state.git.refs = refs[:]
	app.backend.state.git.detail_ready = true
	app.backend.state.git.detail = {hash="aaaaaaaaaaaa", subject="third commit", files=changed[:]}
	app.git.history.selected_commit = "aaaaaaaaaaaa"
	if !testing.expect(t, git_workbench_select(&app, handle.runtime, .Git_History), "history opens") { return }
	if !testing.expect_value(t, testui.refresh(&handle, "history"), testui.Status.Ok) { return }
	for text in ([]string{"third commit", "second commit", "first commit", "branch  main", "branch  next", "tag  v1", "alpha.odin", "beta.odin", "gamma.odin"}) {
		testing.expectf(t, git_test_buttons_containing(handle.runtime, text) == 1, "one history row for %q", text)
	}

	app.git.diff.text = "diff --git a/x b/x\nindex 1..2\n@@ -1,3 +1,3 @@\n same\n-gone one\n-gone two\n+new one\n+new two\n@@ -9 +9 @@\n tail\n"
	git_diff_reindex(&app)
	defer delete(app.git.diff.lines)
	defer delete(app.git.diff.hunks)
	if !testing.expect(t, git_workbench_select(&app, handle.runtime, .Git_Diff), "the diff opens") { return }
	if !testing.expect_value(t, testui.refresh(&handle, "diff"), testui.Status.Ok) { return }
	// Each line is read with its change and number, which colour alone would hide.
	for text in ([]string{"Line 1: same", "Removed line 2: gone one", "Removed line 3: gone two",
		"Added line 2: new one", "Added line 3: new two", "Line 9: tail"}) {
		screens_expect_text(t, &handle, text)
	}
	app.git.diff.text = ""
}

git_test_node_labelled :: proc(rt: ^alicorn.Runtime, label: string, parent: alicorn.Node_ID = 0) -> (node: alicorn.Node_Presentation, found: bool) {
	order, ok := alicorn.retained_node_order(rt)
	if !ok { return }
	for id in order {
		candidate, exists := alicorn.node_presentation(rt, id)
		if !exists || candidate.label != label { continue }
		if parent != 0 && !alicorn.node_is_within(rt, id, parent) { continue }
		return candidate, true
	}
	return
}

git_test_app_prepare :: proc(t: ^testing.T, app: ^App) -> bool {
	app.backend.started = true
	if !testing.expect(t, scratchpad_workbench_test_initialize(app), "workbench initializes") { return false }
	app.backend.state.has_workspace = true
	app.backend.state.workspace_root = "C:/git-widths"
	app.backend.state.git.available = true
	app.backend.state.git.root = "C:/git-widths"
	app.backend.state.git.branch = "a-rather-long-branch-name-for-a-narrow-sidebar"
	app.git.sidebar_open = true
	return true
}

// The sidebar can be dragged down to 180 pixels. Its actions must stay inside
// it, apart from each other and wide enough to read.
@(test)
test_git_sidebar_actions_fit_every_sidebar_width :: proc(t: ^testing.T) {
	for width in ([]f32{180, 250, 420}) {
		app: App
		if !git_test_app_prepare(t, &app) { return }
		defer scratchpad_workbench_test_destroy(&app)
		defer delete(app.git.repository_root, context.allocator)
		app.backend.state.sidebar_width = width

		handle, ok := screens_test_open(t, &app)
		if !ok { return }
		defer testui.close(&handle)
		row, row_found := git_test_node_labelled(handle.runtime, "git-sidebar-actions")
		if !testing.expect(t, row_found, "the sidebar has an action row") { continue }
		testing.expectf(t, row.bounds.w <= width, "the row is inside a %.0f pixel sidebar: %.1f", width, row.bounds.w)
		right := row.bounds.x
		for label in ([]string{"Refresh", "History", "Beside"}) {
			button, found := git_test_node_labelled(handle.runtime, label, row.id)
			if !testing.expectf(t, found, "%q at %.0f", label, width) { continue }
			testing.expectf(t, button.bounds.x >= right && button.bounds.x+button.bounds.w <= row.bounds.x+row.bounds.w+0.5 && button.bounds.w >= 48,
				"%q at sidebar width %.0f: %v in %v", label, width, button.bounds, row.bounds)
			right = button.bounds.x+button.bounds.w
		}
	}
}

// The history toolbar uses its full labels only where they fit.
@(test)
test_git_history_toolbar_adapts_to_its_pane :: proc(t: ^testing.T) {
	// The editor keeps 458 pixels at a window width of 640, and 378 at 560.
	for window_width in ([]int{1200, 560}) {
		app: App
		if !git_test_app_prepare(t, &app) { return }
		defer scratchpad_workbench_test_destroy(&app)
		defer delete(app.git.repository_root, context.allocator)

		handle, status := testui.open(&app, scratchpad_render, width=window_width, height=760,
			render_overlays=scratchpad_render_overlays, initialize=screens_test_initialize,
			interaction_update_policy=SCRATCHPAD_INTERACTION_UPDATE_POLICY)
		if !testing.expect_value(t, status, testui.Status.Ok) { return }
		defer testui.close(&handle)
		if !testing.expect(t, git_workbench_select(&app, handle.runtime, .Git_History), "history opens") { return }
		if !testing.expect_value(t, testui.refresh(&handle, "history"), testui.Status.Ok) { return }
		// Both alternatives have the same spoken name, so look for the words on
		// the one that is exposed.
		full := false
		order, _ := alicorn.retained_node_order(handle.runtime)
		for id in order {
			view, found := alicorn.node_presentation(handle.runtime, id)
			if !found || view.kind != .Button || view.label != "Open Beside" { continue }
			if _, exposed := alicorn.semantic_node_lookup(handle.runtime, handle.runtime.nodes[id].semantic_id); exposed { full = true }
		}
		offered := window_width == 1200
		testing.expectf(t, full == offered, "full label in a %d pixel window: %v", window_width, full)
	}
}
