package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import alicorn "alicorn:runtime"
import bridge "./bridge"

@(private="file")
dialog_test_build :: proc(app: ^App, rt: ^alicorn.Runtime) {
	alicorn.invalidate_root(rt, "dialog key test")
	_ = build_app(app, rt, 900, 700, 1)
}

// The same order as the native host: a key scope, then the application, then
// the focused control.
@(private="file")
dialog_test_press :: proc(app: ^App, rt: ^alicorn.Runtime, key: alicorn.Application_Key) -> (claimed, activated: bool) {
	claimed = alicorn.application_dispatch_key(rt, rawptr(app), application_key_dispatch, key)
	if !claimed { activated = alicorn.application_route_focused_control_key(rt, key) }
	return
}

@(private="file")
dialog_test_focus :: proc(rt: ^alicorn.Runtime, key: string) -> bool {
	node := settings_test_find_node(rt, key, "")
	return node != 0 && alicorn.focus(rt, node)
}

@(test)
test_dialog_buttons_keep_enter_and_space :: proc(t: ^testing.T) {
	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 900, 700})
	defer alicorn.destroy_runtime(&rt)
	_ = alicorn.text_engine_load_font(&rt.text_engine, ALICORN_TEST_UI_FONT_DATA)
	_ = alicorn.text_engine_load_font_role(&rt.text_engine, .Monospace, ALICORN_TEST_MONO_FONT_DATA)

	app: App
	app.recent_workspaces_open = true
	for key in ([]alicorn.Application_Key{.Return, .Toggle}) {
		app.recent_workspaces_open = true
		dialog_test_build(&app, &rt)
		testing.expect(t, dialog_test_focus(&rt, "recent-workspaces-done"), "Done should be focusable")
		claimed, activated := dialog_test_press(&app, &rt, key)
		testing.expect(t, !claimed && activated, "Enter and Space should activate Done")
		dialog_test_build(&app, &rt)
		testing.expect(t, !app.recent_workspaces_open, "Done should close recent workspaces")
	}

	// Enter on Cancel must not replace the file.
	app.save_as_confirmation_open = true
	app.save_as_confirmation_path = strings.clone("existing.txt")
	dialog_test_build(&app, &rt)
	testing.expect(t, dialog_test_focus(&rt, "save-as-confirmation-cancel"), "Cancel should be focusable")
	claimed, activated := dialog_test_press(&app, &rt, .Return)
	testing.expect(t, !claimed && activated, "Enter should activate the focused Cancel button")
	dialog_test_build(&app, &rt)
	testing.expect(t, !app.save_as_confirmation_open, "Cancel should close the replace confirmation")

	app.workspace_mutation_kind = .Trash
	app.workspace_mutation_source = strings.clone("notes.md")
	dialog_test_build(&app, &rt)
	cancel := settings_test_find_node(&rt, "workspace-trash-cancel", "")
	testing.expect(t, cancel != 0 && alicorn.focused_node(&rt) == cancel, "Trash should open with Cancel focused")
	claimed, activated = dialog_test_press(&app, &rt, .Toggle)
	testing.expect(t, !claimed && activated, "Space should activate the focused Cancel button")
	dialog_test_build(&app, &rt)
	testing.expect(t, app.workspace_mutation_kind == .None, "Cancel should close the Trash dialog")

	app.close_document_id = "unsaved"
	dialog_test_build(&app, &rt)
	testing.expect(t, dialog_test_focus(&rt, "dirty-close-cancel"), "Cancel should be focusable")
	testing.expect(t, !application_key(&app, &rt, .Toggle), "Space should reach the unsaved-changes buttons")
	app.close_document_id = ""

	app.shutdown_intent = .Quit_Application
	dialog_test_build(&app, &rt)
	testing.expect(t, dialog_test_focus(&rt, "shutdown-cancel"), "Cancel should be focusable")
	testing.expect(t, !application_key(&app, &rt, .Toggle), "Space should reach the quit dialog buttons")
}

// Every picker must press a button the user has tabbed to, not its highlighted row.
// Alicorn presses a focused button before a modal key scope sees the key, so the
// pickers need no forwarding of their own. These guard that dependency.
@(test)
test_quick_open_runs_the_focused_row_on_enter_and_space :: proc(t: ^testing.T) {
	paths := [?]string{"README.md", "src/main.odin", "docs/guide.md"}
	for key in ([]alicorn.Application_Key{.Return, .Toggle}) {
		rt := alicorn.new_runtime(alicorn.Rect{0, 0, 1000, 700})
		defer alicorn.destroy_runtime(&rt)
		app: App
		defer quick_open_results_cache_clear(&app)
		app.backend.state.workspace_root = "/workspace"
		app.quick_open.open = true
		app.quick_open.ready = true
		quick_open_test_replace_index(&app, paths[:])
		if !quick_open_test_render(t, &app, &rt) { return }
		rows: [dynamic]alicorn.Node_ID
		defer delete(rows)
		for id in rt.order { if rt.nodes[id].kind == .Button { append(&rows, id) } }
		if !testing.expect(t, len(rows) == len(paths) && alicorn.focus(&rt, rows[2]), "the third row should be focusable") { return }
		_, _ = dialog_test_press(&app, &rt, key)
		alicorn.invalidate_root(&rt, "Quick Open key test")
		if !quick_open_test_render(t, &app, &rt) { return }
		testing.expect(t, !app.quick_open.open, "running a row should close Quick Open")
		testing.expect(t, app.frame_deferred_action_pending && strings.has_suffix(app.frame_deferred_action.value, paths[2]),
			"the focused row should open, not the highlighted one")
		if app.frame_deferred_action_pending { deferred_action_destroy(&app.frame_deferred_action) }
	}
}

@(test)
test_cancelling_an_overwrite_with_enter_leaves_the_file_unchanged :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	workspace, workspace_error := os.make_directory_temp("", "scratchpad-alicorn-overwrite-*", context.temp_allocator)
	if workspace_error != nil { testing.expect(t, false, "could not create a temporary workspace"); return }
	defer _ = os.remove_all(workspace)
	source := fmt.tprintf("%s/source.txt", workspace)
	destination := fmt.tprintf("%s/existing.txt", workspace)
	ORIGINAL :: "original\r\nno trailing newline"
	if os.write_entire_file_from_string(source, "source\n") != nil || os.write_entire_file_from_string(destination, ORIGINAL) != nil {
		testing.expect(t, false, "could not create the overwrite fixtures"); return
	}
	library, found_library := os.lookup_env("SCRATCHPAD_BACKEND_LIBRARY", context.temp_allocator)
	if !found_library { testing.expect(t, false, "the overwrite test requires the staged shared backend"); return }
	defer delete(library, context.temp_allocator)
	app: App
	app.tree_directories = make([dynamic]Tree_Directory, 0, allocator=context.allocator)
	app.editor_views = make([dynamic]Editor_View_State, 0, allocator=context.allocator)
	app.editor_edits = make([dynamic]Editor_Edit_Intent, 0, allocator=context.allocator)
	app.deferred_actions = make([dynamic]Deferred_Action, 0, allocator=context.allocator)
	defer {
		delete(app.editor_edits)
		deferred_actions_clear(&app)
		delete(app.deferred_actions)
	}
	loaded, load_message := bridge.backend_load(&app.backend, library)
	testing.expect(t, loaded, load_message)
	if !loaded { return }
	started, start_message := bridge.backend_start(&app.backend, workspace, tree_test_wake, nil, context.allocator)
	testing.expect(t, started, start_message)
	if !started { return }
	// The overlays are only described once the workbench model exists.
	app.workbench_model_ready = true
	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 900, 700})
	defer tree_test_cleanup(t, &app, &rt)
	defer editor_views_destroy(&app.editor_views)
	_ = alicorn.text_engine_load_font(&rt.text_engine, ALICORN_TEST_UI_FONT_DATA)
	_ = alicorn.text_engine_load_font_role(&rt.text_engine, .Monospace, ALICORN_TEST_MONO_FONT_DATA)
	response := bridge.backend_command(&app.backend, "open_path", path=source)
	testing.expect(t, response.ok, response.message)
	bridge.backend_command_result_destroy(&response, context.allocator)
	_, state_ok, state_message := bridge.backend_read_latest(&app.backend, context.temp_allocator)
	testing.expect(t, state_ok, state_message)

	// Cancel first, then Replace as the positive control.
	buttons := [2]string{"save-as-confirmation-cancel", "save-as-confirmation-replace"}
	expected := [2]string{ORIGINAL, "source\n"}
	for button, index in buttons {
		save_as_to_path(&app, &rt, app.backend.state.active, destination)
		testing.expect(t, app.save_as_confirmation_open, "saving onto an existing file should ask first")
		dialog_test_build(&app, &rt)
		cancel := settings_test_find_node(&rt, "save-as-confirmation-cancel", "")
		testing.expect(t, cancel != 0 && alicorn.focused_node(&rt) == cancel, "the replace confirmation should open with Cancel focused")
		testing.expect(t, dialog_test_focus(&rt, button), "the confirmation button should be focusable")
		_, activated := dialog_test_press(&app, &rt, .Return)
		testing.expect(t, activated, "Enter should activate the focused button")
		dialog_test_build(&app, &rt)
		content, read_error := os.read_entire_file(destination, context.temp_allocator)
		testing.expect(t, read_error == nil && string(content) == expected[index], fmt.tprintf("%s left %q", button, string(content)))
	}
}

@(test)
test_rename_dialog_buttons_keep_enter_and_space :: proc(t: ^testing.T) {
	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 900, 700})
	defer alicorn.destroy_runtime(&rt)
	_ = alicorn.text_engine_load_font(&rt.text_engine, ALICORN_TEST_UI_FONT_DATA)
	app: App
	for key in ([]alicorn.Application_Key{.Return, .Toggle}) {
		app.workspace_mutation_kind = .Rename
		app.workspace_mutation_source = strings.clone("notes.md")
		dialog_test_build(&app, &rt)
		testing.expect(t, dialog_test_focus(&rt, "workspace-mutation-confirm"), "Rename should be focusable")
		testing.expect(t, !application_key(&app, &rt, key), "Enter and Space should reach the Rename button")
		testing.expect(t, dialog_test_focus(&rt, "workspace-mutation-cancel"), "Cancel should be focusable")
		claimed, activated := dialog_test_press(&app, &rt, key)
		testing.expect(t, !claimed && activated, "Enter and Space should activate Cancel")
		dialog_test_build(&app, &rt)
		testing.expect(t, app.workspace_mutation_kind == .None, "Cancel should close the Rename dialog")
	}
}

@(test)
test_palette_runs_the_focused_command_on_enter :: proc(t: ^testing.T) {
	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 900, 700})
	defer alicorn.destroy_runtime(&rt)
	_ = alicorn.text_engine_load_font(&rt.text_engine, ALICORN_TEST_UI_FONT_DATA)
	_ = alicorn.text_engine_load_font_role(&rt.text_engine, .Monospace, ALICORN_TEST_MONO_FONT_DATA)
	app: App
	init_menus(&app)
	command_palette_open_surface(&app, &rt)
	dialog_test_build(&app, &rt)
	dialog_test_build(&app, &rt)
	row: alicorn.Node_ID
	for id in rt.order {
		node := rt.nodes[id]
		if node.kind == .Button && strings.has_prefix(node.label, "Use Cool Light Theme") { row = id }
	}
	testing.expect(t, row != 0 && alicorn.focus(&rt, row), "a command below the highlighted one should be focusable")
	// Through the host's order: the palette's key scope receives Enter first.
	_, _ = dialog_test_press(&app, &rt, .Return)
	dialog_test_build(&app, &rt)
	testing.expect(t, !app.command_palette_open, "running the focused command should close the palette")
	testing.expect(t, app.command_palette_recent_count == 1 && app.command_palette_recent[0] == action_id_for(ACTION_VIEW_THEME_COOL_LIGHT),
		"the focused command should run, not the highlighted one")
	if app.frame_deferred_action_pending { deferred_action_destroy(&app.frame_deferred_action) }
}
