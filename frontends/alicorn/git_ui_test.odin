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
	defer deferred_action_destroy(&app.frame_deferred_action)
	testing.expect(t, queued && app.frame_deferred_action_pending,
		"opening a History diff should queue an owned post-frame request")
	if !queued { return }

	action := app.frame_deferred_action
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

	duplicate_queued := frame_deferred_action_schedule(&app, .Git_Open_Diff, value="later-revision")
	testing.expect(t, !duplicate_queued && app.frame_deferred_action.value == "0123456789abcdef",
		"rapid repeated clicks in one frame must not replace or duplicate the first owned request")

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
	defer deferred_action_destroy(&app.frame_deferred_action)

	window := app_workbench_window(&app)
	if window == nil { testing.expect(t, false, "the initialized pane model should have a window"); return }
	initial_nodes, initial_groups, initial_views := len(window.nodes), len(window.groups), len(window.views)
	git_defer_workbench_open_beside(&app, nil, .Git_History)

	window = app_workbench_window(&app)
	testing.expect(t, app.frame_deferred_action_pending &&
		app.frame_deferred_action.kind == .Workbench_Open_Beside &&
		app.frame_deferred_action.workbench_content_kind == .Git_History,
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
	defer delete(app.git_repository_root, context.allocator)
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
	app.workspace_git_sidebar = true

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
	app.git_selected_commit = "aaaaaaaaaaaa"
	if !testing.expect(t, git_workbench_select(&app, handle.runtime, .Git_History), "history opens") { return }
	if !testing.expect_value(t, testui.refresh(&handle, "history"), testui.Status.Ok) { return }
	for text in ([]string{"third commit", "second commit", "first commit", "branch  main", "branch  next", "tag  v1", "alpha.odin", "beta.odin", "gamma.odin"}) {
		testing.expectf(t, git_test_buttons_containing(handle.runtime, text) == 1, "one history row for %q", text)
	}

	app.git_diff_text = "diff --git a/x b/x\nindex 1..2\n@@ -1,3 +1,3 @@\n same\n-gone one\n-gone two\n+new one\n+new two\n@@ -9 +9 @@\n tail\n"
	git_diff_reindex(&app)
	defer delete(app.git_diff_lines)
	defer delete(app.git_diff_hunks)
	if !testing.expect(t, git_workbench_select(&app, handle.runtime, .Git_Diff), "the diff opens") { return }
	if !testing.expect_value(t, testui.refresh(&handle, "diff"), testui.Status.Ok) { return }
	for text in ([]string{"same", "gone one", "gone two", "new one", "new two", "tail"}) {
		screens_expect_text(t, &handle, text)
	}
	app.git_diff_text = ""
}
