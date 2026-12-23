package main

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "alicorn:testui"
import bridge "./bridge"

@(private="file")
STRUCTURAL_NOTES :: "# First\n\n- [ ] Task one\n- [x] Task two\n\nA [link](https://example.com).\n\n## Second\n"
@(private="file")
STRUCTURAL_OTHER :: "# Other\n\n- [ ] Only task\n\nA [link](https://example.org).\n"

@(private="file")
Structural_Case :: struct {
	name: string,
	key: testui.Key,
	total: int, // in STRUCTURAL_NOTES
	addition: string, // adds one result
	other_total: int, // in STRUCTURAL_OTHER
}

@(private="file")
structural_cases := [?]Structural_Case{
	{"Go to Symbol", APP_HARNESS_GO_TO_SYMBOL, 2, "# Added\n\n", 1},
	{"Tasks", APP_HARNESS_SHOW_TASKS, 2, "- [ ] Added\n\n", 1},
	{"Links", APP_HARNESS_SHOW_LINKS, 1, "[added](https://example.net)\n\n", 1},
}

@(private="file")
structural_expect_loaded :: proc(h: ^App_Harness, what: string, total: int) -> bool {
	app := h.app
	document, found := find_document(&app.backend.state, app.backend.state.active)
	window := app.structural_view_window
	return testing.expectf(h.t, found && app.structural_view_owned && window.ready && window.document_id == document.id &&
		window.revision == document.editor_revision && window.total == total && app.structural_view_error == "",
		"%s: expected %d current results, got owned=%v ready=%v revision=%d total=%d error=%q", what, total,
		app.structural_view_owned, window.ready, window.revision, window.total, app.structural_view_error)
}

@(private="file")
structural_expect_no_reads :: proc(h: ^App_Harness, what: string) {
	before := app_harness_backend_commands(h)
	for _ in 0..<5 { if !app_harness_describe(h) { return } }
	if !app_harness_settle(h, what) { return }
	reads := app_harness_backend_commands(h)-before
	testing.expectf(h.t, reads == 0, "%s: describing five times without a change sent %d backend commands", what, reads)
}

@(private="file")
structural_insert :: proc(h: ^App_Harness, text: string) -> bool {
	document, _ := find_document(&h.app.backend.state, h.app.backend.state.active)
	replacement := make([]int, len(text), context.temp_allocator)
	for index in 0..<len(text) { replacement[index] = int(text[index]) }
	edit := bridge.backend_command(&h.app.backend, "replace_document", document_id=document.id,
		editor_revision=document.editor_revision, start_byte=0, end_byte=0, replacement=replacement)
	defer bridge.backend_command_result_destroy(&edit, context.allocator)
	return testing.expect(h.t, edit.ok, edit.message)
}

@(test)
test_structural_views_read_the_backend_once_for_each_change :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	for fixture in structural_cases {
		h: App_Harness
		defer app_harness_close(&h)
		files := [?]App_Harness_File{{"notes.md", STRUCTURAL_NOTES}, {"other.md", STRUCTURAL_OTHER}}
		if !app_harness_open(&h, t, files[:], SCRATCHPAD_INTERACTION_UPDATE_POLICY, SCRATCHPAD_WAKE_UPDATE_POLICY) || !app_harness_open_file(&h, "notes.md") { return }

		if !app_harness_key(&h, fixture.key) || !app_harness_settle(&h, fixture.name) { return }
		structural_expect_loaded(&h, fixture.name, fixture.total)
		structural_expect_no_reads(&h, fixture.name)

		// The first read after an edit can arrive before the parser has finished.
		edited := fmt.tprintf("%s after an edit", fixture.name)
		if !structural_insert(&h, fixture.addition) || !app_harness_describe(&h) || !app_harness_settle(&h, edited) { return }
		structural_expect_loaded(&h, edited, fixture.total+1)
		structural_expect_no_reads(&h, edited)

		switched := fmt.tprintf("%s in another document", fixture.name)
		if !app_harness_open_file(&h, "other.md") { return }
		structural_expect_loaded(&h, switched, fixture.other_total)
		structural_expect_no_reads(&h, switched)
	}
}

@(test)
test_structural_view_pages_and_failures_are_read_once :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	headings := strings.builder_make(context.temp_allocator)
	total := bridge.MAX_PROJECTION_WINDOW+20
	for index in 0..<total { fmt.sbprintf(&headings, "# Heading %d\n\n", index) }
	h: App_Harness
	defer app_harness_close(&h)
	files := [?]App_Harness_File{{"notes.md", strings.to_string(headings)}}
	if !app_harness_open(&h, t, files[:], SCRATCHPAD_INTERACTION_UPDATE_POLICY, SCRATCHPAD_WAKE_UPDATE_POLICY) || !app_harness_open_file(&h, "notes.md") { return }

	if !app_harness_key(&h, APP_HARNESS_GO_TO_SYMBOL) || !app_harness_settle(&h, "first page") { return }
	structural_expect_loaded(&h, "first page", total)
	testing.expect_value(t, h.app.structural_view_window.first, 0)
	if !app_harness_key(&h, .Page_Down) || !app_harness_settle(&h, "second page") { return }
	structural_expect_loaded(&h, "second page", total)
	testing.expect_value(t, h.app.structural_view_window.first, bridge.MAX_PROJECTION_WINDOW)
	testing.expect_value(t, len(h.app.structural_view_window.segments), 20)
	structural_expect_no_reads(&h, "second page")

	// Dropping the window, as a rejected stale range does, asks for it again.
	before := app_harness_backend_commands(&h)
	projection_sidebar_window_clear(h.app)
	if !app_harness_describe(&h) || !app_harness_settle(&h, "dropped window") { return }
	testing.expect_value(t, app_harness_backend_commands(&h)-before, 1)
	structural_expect_loaded(&h, "dropped window", total)

	// The backend rejects a kind it does not know.
	h.app.structural_projection_kind = "unknown"
	before = app_harness_backend_commands(&h)
	if !app_harness_describe(&h) || !app_harness_settle(&h, "failed read") { return }
	testing.expect_value(t, app_harness_backend_commands(&h)-before, 1)
	testing.expect(t, !h.app.structural_view_owned && h.app.structural_view_error != "", "a failed read should be reported")
	structural_expect_no_reads(&h, "failed read")
	h.app.structural_projection_kind = "symbols"
	if !app_harness_describe(&h) || !app_harness_settle(&h, "after a failed read") { return }
	structural_expect_loaded(&h, "after a failed read", total)
}

// When every wake is described, a description that sends a command each time
// would wake the application, which would describe again, without end. Wakes are
// automatic here whatever the host uses, because that is the stricter case.
@(test)
test_opening_a_structural_view_returns_to_idle :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	for fixture in structural_cases {
		h: App_Harness
		defer app_harness_close(&h)
		files := [?]App_Harness_File{{"notes.md", STRUCTURAL_NOTES}}
		if !app_harness_open(&h, t, files[:], SCRATCHPAD_INTERACTION_UPDATE_POLICY, .Invalidate_Root) ||
		   !app_harness_open_file(&h, "notes.md") { return }
		opened := fmt.tprintf("%s in an unedited document", fixture.name)
		if app_harness_key(&h, fixture.key) && app_harness_settle(&h, opened) {
			structural_expect_loaded(&h, opened, fixture.total)
			app_harness_expect_idle(&h, opened)
		}

		edited := fmt.tprintf("%s in an edited document", fixture.name)
		if structural_insert(&h, fixture.addition) && app_harness_settle(&h, edited) {
			structural_expect_loaded(&h, edited, fixture.total+1)
			app_harness_expect_idle(&h, edited)
		}
	}
}
