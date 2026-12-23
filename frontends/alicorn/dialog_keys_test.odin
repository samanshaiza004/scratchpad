package main

import "core:strings"
import "core:testing"
import alicorn "alicorn:runtime"

@(private="file")
dialog_test_build :: proc(app: ^App, rt: ^alicorn.Runtime) {
	alicorn.invalidate_root(rt, "dialog key test")
	_ = build_app(app, rt, 900, 700, 1)
}

// The same order as the native host: the application first, then the control.
@(private="file")
dialog_test_press :: proc(app: ^App, rt: ^alicorn.Runtime, key: alicorn.Application_Key) -> (claimed, activated: bool) {
	claimed = application_key(app, rt, key)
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
