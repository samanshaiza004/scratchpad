package main

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import alicorn "alicorn:runtime"

@(test)
test_editor_content_focus_and_offscreen_status_cue :: proc(t: ^testing.T) {
	f: Semantic_Zoom_Test_Editor
	source:=semantic_zoom_test_source("md")
	if !semantic_zoom_test_open(&f,t,"md",source) { semantic_zoom_test_destroy(&f,t); return }
	defer semantic_zoom_test_destroy(&f,t)
	owner:=f.app.editor_scroll_owner
	alicorn.focus(&f.rt,owner)
	semantic_zoom_test_settle(&f)
	testing.expect(t,alicorn.focused_node(&f.rt)==owner && f.rt.nodes[owner].focusable &&
		f.rt.scroll_focus_visuals[owner]==.Content,"the editor should keep real focus while choosing its content focus visuals")
	testing.expect(t,len(f.rt.nodes[owner].paint)==0,"the editor should not paint a rectangular scroll-region focus outline")
	testing.expect(t,f.app.editor_input_anchor_node!=0 && !editor_focus_needs_status_cue(&f.app,&f.rt),
		"a visible caret and active line should provide focus indication without additional status copy")
	state:=alicorn.scroll_region_state(&f.rt,owner)
	testing.expect(t,state.max_scroll_y>300,"the fixture must have enough source to scroll the caret outside the viewport")
	alicorn.scroll_region_set_offset(&f.rt,owner,300,"test reading away from the focused caret")
	semantic_zoom_test_settle(&f)
	testing.expect(t,alicorn.focused_node(&f.rt)==owner && editor_focus_needs_status_cue(&f.app,&f.rt),
		"scrolling away from the caret must preserve editor focus and enable the quiet status fallback")
	testing.expect(t,len(f.rt.nodes[owner].paint)==0,"offscreen caret focus must not restore the perimeter outline")
}

@(private="file")
editor_focus_cue_shown :: proc(rt: ^alicorn.Runtime) -> bool {
	snapshot := alicorn.semantic_snapshot(rt)
	defer alicorn.semantic_snapshot_destroy(&snapshot)
	for node in snapshot.nodes {
		if node.label == "Editor focused" || node.value == "Editor focused" { return true }
	}
	return false
}

// Opens a file as choosing it in the workspace does: the editor takes focus.
@(private="file")
editor_focus_open_file :: proc(h: ^App_Harness, name: string) -> bool {
	h.app.editor_focus_pending = true
	if !app_harness_open_file(h, name) { return false }
	return testing.expectf(h.t, alicorn.focused_node(h.ui.runtime) == h.app.editor_scroll_owner,
		"%s: the opened document should have editor focus", name)
}

// A row that is new in a description has no caret geometry until it is laid
// out. Reading that as "off screen" left the cue beside a visible caret.
@(test)
test_editor_focus_cue_is_absent_when_the_caret_lands_on_a_new_row :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	files := [?]App_Harness_File{{"notes.md", "# Notes\nfirst\n"}, {"other.md", "# Other\nsecond\n"}}
	if !app_harness_open(&h, t, files[:], SCRATCHPAD_INTERACTION_UPDATE_POLICY, SCRATCHPAD_WAKE_UPDATE_POLICY, check_stale=true) ||
	   !editor_focus_open_file(&h, "notes.md") { return }
	app, rt := h.app, h.ui.runtime
	testing.expect(t, !editor_focus_cue_shown(rt), "opening a document shows its caret")

	if !app_harness_key(&h, .Return) || !app_harness_settle(&h, "new line") { return }
	testing.expect(t, app.editor_input_anchor_node != 0 && !editor_focus_cue_shown(rt), "the new line shows the caret")

	if !editor_focus_open_file(&h, "other.md") { return }
	testing.expect(t, !editor_focus_cue_shown(rt), "opening another document shows its caret")
	if !app_harness_describe(&h) { return }
	testing.expect(t, !editor_focus_cue_shown(rt), "describing again should change nothing")
}

@(test)
test_editor_focus_cue_appears_when_the_caret_is_scrolled_away :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	// One long wrapped line, so that part of the caret's row can be on screen
	// while the caret is above it.
	source: strings.Builder
	strings.builder_init(&source, context.temp_allocator)
	for _ in 0..<300 { strings.write_string(&source, "some words to wrap ") }
	for line in 0..<300 { fmt.sbprintf(&source, "\nline %d", line) }
	h: App_Harness
	defer app_harness_close(&h)
	files := [?]App_Harness_File{{"long.md", strings.to_string(source)}}
	if !app_harness_open(&h, t, files[:], SCRATCHPAD_INTERACTION_UPDATE_POLICY, SCRATCHPAD_WAKE_UPDATE_POLICY) ||
	   !editor_focus_open_file(&h, "long.md") { return }
	app, rt := h.app, h.ui.runtime
	testing.expect(t, !editor_focus_cue_shown(rt), "an opened document shows its caret")

	// Far away the caret's row is not described; at 60 it is new and partly on
	// screen. A change takes two descriptions in one turn: one to lay out the
	// scroll and one to show the answer.
	Step :: struct { offset: f32, shown: bool, descriptions: int }
	steps := [?]Step{{3000, true, 2}, {60, true, 1}, {0, false, 2}, {60, true, 2}, {0, false, 2}}
	for step in steps {
		before := h.descriptions
		_ = alicorn.scroll_region_set_offset(rt, app.editor_scroll_owner, step.offset, "test scrolling around the caret")
		if !app_harness_describe(&h) { return }
		testing.expectf(t, editor_focus_cue_shown(rt) == step.shown && h.descriptions-before == step.descriptions,
			"at %v: cue %v after %d descriptions, expected %v after %d",
			step.offset, editor_focus_cue_shown(rt), h.descriptions-before, step.shown, step.descriptions)
		before = h.descriptions
		if !app_harness_describe(&h) { return }
		testing.expectf(t, editor_focus_cue_shown(rt) == step.shown && h.descriptions-before == 1,
			"at %v: describing again should change nothing", step.offset)
	}
}
