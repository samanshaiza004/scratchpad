package main

import "core:sync"
import "core:testing"
import "core:time"
import bridge "./bridge"

@(private="file")
backend_wake_read_page :: proc(h: ^App_Harness) -> bool {
	document, _ := find_document(&h.app.backend.state, h.app.backend.state.active)
	page := bridge.backend_command(&h.app.backend, "read_visible_lines", document_id=document.id, max_lines=3, max_bytes=1024,
		editor_revision=document.editor_revision, source_instance=document.instance_id,
		allow_unversioned_read=true, read_latest_after=false)
	defer bridge.backend_command_result_destroy(&page, context.allocator)
	return testing.expect(h.t, page.ok && page.visible_window_owned, page.message)
}

// A read publishes a resource, which Caliber announces like any other
// publication. Describing for each one made typing in a long document describe
// the window hundreds of times a second while its text was read for screen
// readers.
@(test)
test_background_reads_do_not_wake_the_application :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	files := [?]App_Harness_File{{"notes.md", "# Notes\n\nOne line.\n"}}
	if !app_harness_open(&h, t, files[:], SCRATCHPAD_INTERACTION_UPDATE_POLICY, .Invalidate_Root) ||
	   !app_harness_open_file(&h, "notes.md") { return }
	backend := &h.app.backend

	announced, revision := sync.atomic_load(&backend.waiter.notifications), backend.state_revision
	for _ in 0..<20 {
		if !backend_wake_read_page(&h) || !app_harness_settle(&h, "a page", quiet=5*time.Millisecond) { return }
	}
	if !app_harness_settle(&h, "every page") { return }
	// The parser can finish meanwhile, which is a state change of its own. Wakes
	// that workers send for their results are not counted here.
	announced = sync.atomic_load(&backend.waiter.notifications)-announced
	changes := backend.state_revision-revision
	testing.expectf(t, announced <= changes, "20 reads announced %d state changes, but there were %d", announced, changes)

	// A state change that only the wake can announce must still arrive.
	document, _ := find_document(&backend.state, backend.state.active)
	before := document.editor_revision
	replacement := [?]int{'x'}
	edit := bridge.backend_command(backend, "replace_document", document_id=document.id,
		editor_revision=document.editor_revision, start_byte=0, end_byte=0, replacement=replacement[:], read_latest_after=false)
	defer bridge.backend_command_result_destroy(&edit, context.allocator)
	if !testing.expect(t, edit.ok, edit.message) || !app_harness_settle(&h, "edit") { return }
	changed, _ := find_document(&backend.state, backend.state.active)
	testing.expect(t, changed.editor_revision > before, "the application should adopt the edited state")
}
