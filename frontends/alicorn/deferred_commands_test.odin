package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"

// Commands are called the same way from everywhere. These tests hold the
// promise that makes that safe: nothing replaces backend state while a
// description is borrowing it.

@(private="file")
deferred_commands_open :: proc(h: ^App_Harness, t: ^testing.T) -> bool {
	files := [?]App_Harness_File{{"a.md", "# Alpha\n"}, {"b.md", "# Beta\n"}, {"c.md", "# Gamma\n"}}
	return app_harness_open(h, t, files[:])
}

@(private="file")
deferred_commands_active :: proc(h: ^App_Harness) -> string {
	document, found := find_document(&h.app.backend.state, h.app.backend.state.active)
	return document.path if found else ""
}

@(private="file")
deferred_commands_click :: proc(h: ^App_Harness, name: string) -> bool {
	found := testui.find(&h.ui, testui.Query{role=.Button, name=name, match_role=true, match_name=true})
	defer testui.destroy_find_result(&found)
	if !app_harness_expect_ok(h, fmt.tprintf("find %s", name), found.status) { return false }
	return app_harness_expect_ok(h, fmt.tprintf("click %s", name), testui.click(&h.ui, &found.element))
}

@(test)
test_command_runs_at_once_outside_a_description :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !deferred_commands_open(&h, t) { return }
	quick_open_open_path(h.app, h.ui.runtime, fmt.tprintf("%s/a.md", h.workspace))
	testing.expect(t, strings.has_suffix(deferred_commands_active(&h), "a.md") && len(h.app.frame_deferred) == 0,
		"a command from a key or menu should not wait for a frame")
}

@(test)
test_commands_during_a_description_run_afterwards_in_order :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !deferred_commands_open(&h, t) || !app_harness_open_file(&h, "a.md") { return }
	app, rt := h.app, h.ui.runtime
	document, found := find_document(&app.backend.state, app.backend.state.active)
	if !testing.expect(t, found) { return }
	// Borrowed from backend state, as a description's arguments are.
	borrowed := document.id

	alicorn.invalidate_root(rt, "deferred command regression")
	ui, should_build := alicorn.begin_frame(rt)
	if !testing.expect(t, should_build) { return }
	commands, generation := app_harness_backend_commands(&h), app.backend.state_generation
	quick_open_open_path(app, rt, fmt.tprintf("%s/b.md", h.workspace))
	quick_open_open_path(app, rt, fmt.tprintf("%s/c.md", h.workspace))
	select_document(app, rt, borrowed)
	select_document(app, rt, borrowed)
	testing.expect(t, app_harness_backend_commands(&h) == commands && app.backend.state_generation == generation,
		"nothing may reach the backend while the description is open")
	testing.expect_value(t, len(app.frame_deferred), 4)
	alicorn.end_frame(&ui)

	frame_deferred_action_run(app, rt)
	// The first command replaced the state the third one's argument came from.
	testing.expect(t, strings.has_suffix(deferred_commands_active(&h), "a.md"), "the last command should win")
	testing.expect_value(t, len(app.backend.state.documents), 3)
	testing.expect_value(t, len(app.frame_deferred), 0)
}

@(test)
test_returning_to_an_earlier_command_keeps_its_place_in_order :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !deferred_commands_open(&h, t) || !app_harness_open_file(&h, "a.md") || !app_harness_open_file(&h, "b.md") { return }
	app, rt := h.app, h.ui.runtime
	first, second := "", ""
	for document in app.backend.state.documents {
		if strings.has_suffix(document.path, "a.md") { first = strings.clone(document.id, context.temp_allocator) }
		if strings.has_suffix(document.path, "b.md") { second = strings.clone(document.id, context.temp_allocator) }
	}

	alicorn.invalidate_root(rt, "deferred command order regression")
	ui, should_build := alicorn.begin_frame(rt)
	if !testing.expect(t, should_build) { return }
	select_document(app, rt, first)
	select_document(app, rt, second)
	select_document(app, rt, first)
	testing.expect_value(t, len(app.frame_deferred), 3)
	alicorn.end_frame(&ui)

	frame_deferred_action_run(app, rt)
	testing.expect(t, app.backend.state.active == first, "A, B, A should end on A")
}

@(test)
test_only_listed_repeats_are_coalesced :: proc(t: ^testing.T) {
	app: App
	defer frame_deferred_actions_clear(&app)
	_ = frame_deferred_action_schedule(&app, .Git_Refresh)
	_ = frame_deferred_action_schedule(&app, .Git_Refresh)
	testing.expect_value(t, len(app.frame_deferred), 1)
	_ = frame_deferred_action_schedule(&app, .Select_Document, value="a")
	_ = frame_deferred_action_schedule(&app, .Select_Document, value="a")
	_ = frame_deferred_action_schedule(&app, .Git_Refresh)
	testing.expect_value(t, len(app.frame_deferred), 4)
}

@(test)
test_git_stage_action_keeps_the_reviewed_status_generation :: proc(t: ^testing.T) {
	app: App
	defer frame_deferred_actions_clear(&app)
	queued := frame_deferred_action_schedule(&app, .Git_Path_Mutation,
		path="note.md", git_command="git_stage", git_generation=37)
	testing.expect(t, queued, "the stage action should be deferred until the description is closed")
	testing.expect(t, len(app.frame_deferred) == 1 && app.frame_deferred[0].git_generation == 37,
		"the deferred stage must retain the generation that produced its visible Git status")
}

@(test)
test_git_stage_waits_for_pending_editor_work_or_composition :: proc(t: ^testing.T) {
	app: App
	app.editor_edits = make([dynamic]Editor_Edit_Intent, 0, allocator=context.allocator)
	app.editor_views = make([dynamic]Editor_View_State, 0, allocator=context.allocator)
	defer delete(app.editor_edits)
	defer delete(app.editor_views)

	testing.expect(t, !git_stage_waits_for_editor(&app), "an idle editor should not block staging")
	append(&app.editor_edits, Editor_Edit_Intent{})
	testing.expect(t, git_stage_waits_for_editor(&app), "an unacknowledged optimistic edit should block staging")
	clear(&app.editor_edits)
	append(&app.editor_views, Editor_View_State{preedit_active=true})
	testing.expect(t, git_stage_waits_for_editor(&app), "an active IME composition should block staging")
	app.editor_views[0].preedit_active = false
	app.editor_views[0].preedit_recoverable = true
	testing.expect(t, git_stage_waits_for_editor(&app), "a recoverable IME composition should block staging")
}

@(test)
test_a_full_queue_reports_the_lost_command :: proc(t: ^testing.T) {
	app: App
	defer {
		frame_deferred_actions_clear(&app)
		delete(app.error_message, context.allocator)
	}
	for _ in 0..<MAX_DEFERRED_ACTIONS { testing.expect(t, frame_deferred_action_schedule(&app, .Select_Document, value="a")) }
	testing.expect_value(t, app.error_message, "")
	testing.expect(t, !frame_deferred_action_schedule(&app, .Open_Path, value="/tmp/a.md"))
	testing.expect(t, app.error_message != "", "a command that could not be queued should be reported")
	testing.expect_value(t, len(app.frame_deferred), MAX_DEFERRED_ACTIONS)
}

@(test)
test_go_to_symbol_row_navigates_after_its_description :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !deferred_commands_open(&h, t) || !app_harness_open_file(&h, "a.md") { return }
	if !app_harness_key(&h, APP_HARNESS_GO_TO_SYMBOL) || !app_harness_settle(&h, "symbols") { return }
	if !testing.expect(t, len(h.app.structural_view_window.segments) == 1, "the heading should be listed") { return }
	generation := h.app.backend.state_generation
	// Tab from the query to the row, and activate it as a button.
	if !app_harness_key(&h, .Tab) || !app_harness_key(&h, .Return) || !app_harness_settle(&h, "navigate") { return }
	testing.expect(t, !h.app.symbol_picker_open && h.app.backend.state_generation > generation,
		"activating a symbol should close the picker and navigate")
	testing.expect_value(t, h.app.error_message, "")
}

@(test)
test_save_as_replace_writes_once_after_its_description :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !deferred_commands_open(&h, t) || !app_harness_open_file(&h, "a.md") { return }
	app := h.app
	save_as_to_path(app, h.ui.runtime, app.backend.state.active, fmt.tprintf("%s/b.md", h.workspace))
	if !app_harness_describe(&h) || !testing.expect(t, app.save_as_confirmation_open, app.error_message) { return }
	commands := app_harness_backend_commands(&h)
	if !deferred_commands_click(&h, "Replace") || !app_harness_settle(&h, "replace") { return }
	testing.expect(t, !app.save_as_confirmation_open && strings.has_suffix(deferred_commands_active(&h), "b.md"),
		"replacing should move the document to its destination")
	testing.expect_value(t, app.error_message, "")
	testing.expect(t, app_harness_backend_commands(&h) > commands)
	written, read_error := os.read_entire_file(fmt.tprintf("%s/b.md", h.workspace), context.temp_allocator)
	testing.expect(t, read_error == nil && string(written) == "# Alpha\n", "the destination should hold the replaced contents")
}

@(test)
test_shutdown_releases_commands_still_queued :: proc(t: ^testing.T) {
	app: App
	rt: alicorn.Runtime
	_ = frame_deferred_action_schedule(&app, .Open_Path, value="/tmp/a.md")
	_ = frame_deferred_action_schedule(&app, .Workspace_Switch, path="/tmp/workspace")
	testing.expect_value(t, len(app.frame_deferred), 2)
	frame_deferred_actions_clear(&app)
	frame_deferred_action_run(&app, &rt)
	testing.expect_value(t, len(app.frame_deferred), 0)
}

// How VoiceOver and other assistive technology open a file from the tree.
@(test)
test_an_accessibility_press_on_a_tree_row_opens_the_file :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !deferred_commands_open(&h, t) || !app_harness_settle(&h, "tree") { return }
	row := tree_semantic_id(fmt.tprintf("b.md"), false)
	status := testui.step(&h.ui, testui.Input{kind=.Semantic_Action, semantic_id=row, semantic_action=.Press})
	if !app_harness_expect_ok(&h, "press b.md", status) || !app_harness_settle(&h, "open") { return }
	testing.expect(t, strings.has_suffix(deferred_commands_active(&h), "b.md"), h.app.error_message)
}
