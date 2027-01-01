package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import alicorn "alicorn:runtime"

@(test)
test_file_references_in_output :: proc(t: ^testing.T) {
	Case :: struct { line: string, press: string, path: string, line_number, column: u64 }
	for test in ([]Case{
		{"src/main.go:12:5: undefined: x", "main", "src/main.go", 12, 5},
		{"src/main.go:12:5: undefined: x", "12", "src/main.go", 12, 5},
		{"  --> src/lib.rs:7:1", "lib", "src/lib.rs", 7, 1},
		{"app.ts(12,5): error TS2304", "app", "app.ts", 12, 5},
		{"app.ts(12,5): error TS2304", "5)", "app.ts", 12, 5},
		{"/w/a.odin(83:29) Error", "a.odin", "/w/a.odin", 0, 0},
		{"at run (./lib/a.js:3:9)", "a.js", "lib/a.js", 3, 9},
		{"see README.md.", "READ", "README.md", 0, 0},
		{"\"my.txt\":4", "my", "my.txt", 0, 0},
		{"grep.c:88:int main", "grep", "grep.c", 88, 0},
		{"a.go:99999999999999999999:1", "a.go", "a.go:99999999999999999999", 1, 0}, // no such file
	}) {
		got, ok := file_reference_parse(test.line, strings.index(test.line, test.press))
		testing.expectf(t, ok && got.path == test.path && got.line == test.line_number && got.column == test.column, "%q at %q: %v %v", test.line, test.press, got, ok)
	}
	for line in ([]string{"https://example.com/a.go:1:2", "   ", "", "::::", "..."}) {
		for at in -1..=len(line)+1 { _, ok := file_reference_parse(line, at); testing.expectf(t, !ok, "%q at %d names no file", line, at) }
	}
	// Nothing a program can print may read outside the line.
	hostile := "((((,,,,a(1,2)::9(3,:4:)(((\x1b[31m\xff\xfe:1:1("
	for at in -2..=len(hostile)+2 { _, _ = file_reference_parse(hostile, at) }
}

@(test)
test_opening_a_file_reference_leaves_a_locked_pane_alone :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	text := strings.builder_make(context.temp_allocator)
	for index in 0..<300 { fmt.sbprintf(&text, "line %d\n", index) }
	if !app_harness_open(&h, t, {{"a.txt", strings.to_string(text)}, {"b.txt", strings.to_string(text)}, {"c.txt", strings.to_string(text)}}) { return }
	app, rt := h.app, h.ui.runtime
	if !app_harness_open_file(&h, "a.txt") { return }
	a := strings.clone(app.backend.state.active, context.temp_allocator)
	_ = app_workbench_split(app, rt, .Right)
	_ = app_harness_describe(&h) && app_harness_settle(&h, "split")
	window := app_workbench_window(app)
	kept := window.focused_group_id
	testing.expect(t, app_workbench_lock_toggle(app, rt), "lock")
	kept_view, _ := workbench_group_active_view(window, kept)

	open :: proc(h: ^App_Harness, location: File_Location) -> Reference_Problem {
		problem := file_reference_open(h.app, h.ui.runtime, location)
		_ = app_harness_describe(h) && app_harness_settle(h, "reference")
		return problem
	}
	testing.expect(t, open(&h, {path="b.txt", line=120, column=3}) == .None, "open")
	current, _ := app_workbench_current_editor(app)
	index := editor_view_find_by_id(app.editor_views[:], u64(current.id))
	first := u64(strings.index(strings.to_string(text), "line 119\n"))
	testing.expectf(t, current.group_id != kept && app.editor_views[index].caret_byte == first+2, "the caret is at %d, not %d", app.editor_views[index].caret_byte, first+2)
	testing.expect(t, alicorn.focused_node(rt) == app.editor_scroll_owner, "the file has the keys")
	still, _ := workbench_group_active_view(app_workbench_window(app), kept)
	testing.expect(t, still.id == kept_view.id && still.resource.id == a, "the locked pane shows what it did")

	// With every pane locked, a file gets a new one.
	testing.expect(t, app_workbench_lock_toggle(app, rt), "lock the other")
	testing.expect(t, open(&h, {path="c.txt"}) == .None, "open beside")
	testing.expect(t, len(app_workbench_window(app).groups) == 3 && workbench_state_valid(app_workbench_window(app)), "a third pane")

	// What leads nowhere opens nothing and says so.
	documents := len(app.backend.state.documents)
	link := fmt.tprintf("%s/out.txt", h.workspace)
	_ = os.symlink("/etc/hosts", link)
	Case :: struct { path: string, problem: Reference_Problem }
	for test in ([]Case{
		{"../secret.txt", .Outside_Workspace}, {"/etc/hosts", .Outside_Workspace}, {"out.txt", .Outside_Workspace},
		{"a/../../b.txt", .Outside_Workspace}, {"missing.txt", .Missing}, {".", .Outside_Workspace},
	}) {
		set_error(app, "")
		testing.expectf(t, open(&h, {path=test.path, line=1}) == test.problem, "%s should be %v", test.path, test.problem)
		testing.expectf(t, app.error_message != "", "%s: a problem is shown", test.path)
	}
	testing.expect(t, len(app.backend.state.documents) == documents, "nothing was opened")
	set_error(app, "")
	_ = open(&h, {path="b.txt", line=9000})
	testing.expect(t, strings.contains(app.error_message, "line 9000 is not there"), "a line past the end is reported")
	testing.expect(t, app.reference_reveal.path == "", "and nothing stays pending")
}
