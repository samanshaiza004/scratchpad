package main

import "core:sync"
import "core:testing"
import alicorn "alicorn:runtime"

// Expects one selected tab in the bar that holds the named tab.
@(private="file")
search_tab_expect_selected :: proc(h: ^App_Harness, what, member, expected: string) {
	snapshot := alicorn.semantic_snapshot(h.ui.runtime)
	defer alicorn.semantic_snapshot_destroy(&snapshot)
	bar: alicorn.Semantic_ID
	for node in snapshot.nodes { if node.role == .Tab && node.label == member { bar = node.parent } }
	if !testing.expectf(h.t, bar.value != 0, "%s: %s should have a tab", what, member) { return }
	selected := make([dynamic]string, context.temp_allocator)
	for node in snapshot.nodes {
		if node.role == .Tab && node.parent == bar && .Selected in node.states { append(&selected, node.label) }
	}
	testing.expectf(h.t, len(selected) == 1 && selected[0] == expected,
		"%s: expected only %s to be selected beside %s, got %v", what, expected, member, selected[:])
}

// Alicorn refuses to draw a tab bar with two selected tabs, so the document
// tabs used to disappear while Search was in front.
@(test)
test_search_is_the_only_selected_tab_in_its_pane :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	files := [?]App_Harness_File{{"notes.md", "# Notes\n"}, {"other.md", "# Other\n"}}
	if !app_harness_open(&h, t, files[:], SCRATCHPAD_INTERACTION_UPDATE_POLICY, SCRATCHPAD_WAKE_UPDATE_POLICY) ||
	   !app_harness_open_file(&h, "other.md") || !app_harness_open_file(&h, "notes.md") { return }
	app, rt := h.app, h.ui.runtime
	// A title bar puts one pane's tabs in it, as the Windows and macOS hosts do.
	app.window_chrome_metrics.header = {0, 0, 1200, SCRATCHPAD_CONTENT_TITLEBAR_HEIGHT}
	app.window_chrome_metrics.content_end_x = 1200
	window := app_workbench_window(app)
	documents := window.focused_group_id
	document_view := window.groups[workbench_group_find(window, documents)].active_view_id
	if !app_harness_key(&h, .Workspace_Search) || !app_harness_settle(&h, "search in one pane") { return }
	search_tab_expect_selected(&h, "search in one pane", "notes.md", "Search")
	_ = workspace_search_close_tab(app, rt)

	if !testing.expect(t, app_workbench_open_kind_beside(app, rt, .History), "History should open beside the documents") { return }
	history := window.focused_group_id
	history_view := window.groups[workbench_group_find(window, history)].active_view_id
	testing.expect(t, history != documents && app_workbench_group_count(app) == 2)
	if !app_harness_describe(&h) || !app_harness_settle(&h, "split") { return }
	search_tab_expect_selected(&h, "before search", "notes.md", "notes.md")
	search_tab_expect_selected(&h, "before search", "History", "History")

	// Search belongs to whichever pane has focus.
	if !app_workbench_activate_view(app, rt, document_view) { testing.expect(t, false, "the document pane should take focus"); return }
	if !app_harness_describe(&h) || !app_harness_settle(&h, "focus the documents") { return }
	testing.expect_value(t, window.focused_group_id, documents)
	if !app_harness_key(&h, .Workspace_Search) || !app_harness_settle(&h, "search over documents") { return }
	testing.expect(t, app.workspace_search_mode)
	search_tab_expect_selected(&h, "search over documents", "notes.md", "Search")
	search_tab_expect_selected(&h, "search over documents", "History", "History")
	testing.expect_value(t, window.groups[workbench_group_find(window, history)].active_view_id, history_view)

	_ = workspace_search_close_tab(app, rt)
	if !app_harness_describe(&h) || !app_harness_settle(&h, "search closed") { return }
	search_tab_expect_selected(&h, "search closed", "notes.md", "notes.md")
	search_tab_expect_selected(&h, "search closed", "History", "History")
	testing.expect_value(t, window.groups[workbench_group_find(window, documents)].active_view_id, document_view)
}
