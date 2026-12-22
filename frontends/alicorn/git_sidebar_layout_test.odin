package main

import "core:fmt"
import "core:testing"
import alicorn "alicorn:runtime"
import testui "alicorn:testui"
import "bridge"

// Text that is clipped away by an ancestor is not "cut", so this looks at where
// things are: the list takes the room its rows need, and scrolling reaches the
// end of it.
@(test)
test_git_sidebar_rows_take_room_and_scroll :: proc(t: ^testing.T) {
	app: App
	app.backend.started = true
	if !testing.expect(t, scratchpad_workbench_test_initialize(&app), "workbench initializes") { return }
	defer scratchpad_workbench_test_destroy(&app)
	defer delete(app.git.repository_root, context.allocator)
	files: [40]bridge.Git_File
	for &file, index in files { file = {path=fmt.tprintf("file-%02d.md", index), unstaged=true} }
	app.backend.state.has_workspace = true
	app.backend.state.workspace_root = "C:/sidebar-workspace"
	app.backend.state.git.available = true
	app.backend.state.git.root = "C:/sidebar-workspace"
	app.backend.state.git.branch = "main"
	app.backend.state.git.files = files[:]
	app.git.sidebar_open = true

	handle, ok := screens_test_open(t, &app)
	if !ok { return }
	defer testui.close(&handle)

	region, found := git_sidebar_test_node(&handle, "git-sidebar-scroll")
	if !testing.expect(t, found, "the list has a scroll region") { return }
	content, content_found := git_sidebar_test_node(&handle, "git-sidebar-content")
	row, row_found := git_sidebar_test_node(&handle, "git-file-working-file-00.md")
	if !testing.expect(t, content_found && row_found, "the list and its first row are described") { return }
	testing.expectf(t, row.bounds.h >= 40, "a file row holds a name and its buttons; it is %v high", row.bounds.h)
	testing.expectf(t, content.bounds.h >= 40*row.bounds.h, "the content holds every row; it is %v high", content.bounds.h)

	last_before, _ := git_sidebar_test_node(&handle, "git-file-working-file-39.md")
	testing.expect(t, last_before.bounds.y > region.bounds.y+region.bounds.h, "the last row starts out of view")
	_ = alicorn.scroll_region_set_offset(handle.runtime, region.id, content.bounds.h, "test scroll to the end")
	_ = testui.refresh(&handle, "scrolled to the end")
	last, _ := git_sidebar_test_node(&handle, "git-file-working-file-39.md")
	testing.expectf(t, last.bounds.y < region.bounds.y+region.bounds.h, "scrolling reaches the last row; it is at %v", last.bounds.y)
}

git_sidebar_test_node :: proc(handle: ^testui.Test_Handle(App), label: string) -> (result: struct { id: alicorn.Node_ID, bounds: alicorn.Rect }, found: bool) {
	order, ok := alicorn.retained_node_order(handle.runtime)
	if !ok { return }
	for id in order {
		node, present := alicorn.node_presentation(handle.runtime, id)
		if present && node.label == label { return {id, node.bounds}, true }
	}
	return
}
