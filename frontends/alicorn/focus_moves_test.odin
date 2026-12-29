package main

import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"
import bridge "./bridge"

// Where focus goes when the thing that had it goes away. A person using the
// keyboard acts on whatever has focus next, so it must never be a surprise and
// never a control that loses work.

@(private="file")
focus_moves_expect :: proc(h: ^testui.Test_Handle(App), t: ^testing.T, name, when_: string, loc := #caller_location) {
	button, found := focus_moves_find(h, t, name, loc)
	if !found { return }
	actual := alicorn.focused_node(h.runtime)
	testing.expectf(t, actual == button.node, "%s: focus should be on %q (node %d), not node %d", when_, name, button.node, actual, loc=loc)
}

@(private="file")
Focus_Moves_Button :: struct { node: alicorn.Node_ID, semantic: alicorn.Semantic_ID }

@(private="file")
focus_moves_find :: proc(h: ^testui.Test_Handle(App), t: ^testing.T, name: string, loc := #caller_location) -> (button: Focus_Moves_Button, ok: bool) {
	found := testui.find(h, testui.Query{role=.Button, name=name, match_role=true, match_name=true})
	defer testui.destroy_find_result(&found)
	ok = testing.expectf(t, found.match == .Unique, "expected one %q button, got %v", name, found.match, loc=loc)
	return {found.element.visual_node, found.element.semantic_id}, ok
}

@(private="file")
focus_moves_tree_row :: proc(h: ^App_Harness, slash_path: string) -> bool {
	// The tree spells paths with the platform's separator.
	path := tree_normalize_separators(slash_path, tree_preferred_separator(h.app))
	rows := make([dynamic]Tree_Row, 0, allocator=context.temp_allocator)
	tree_flatten_directory(h.app, "", 0, &rows)
	for row, index in rows {
		if row.path != path { continue }
		tree_set_focused_row(h.app, h.ui.runtime, row, index)
		return app_harness_describe(h)
	}
	return testing.expectf(h.t, false, "%s should be listed", path)
}

// The deletion itself is done here: the real one hands the file to the Trash.
@(test)
test_deleting_the_focused_workspace_row_moves_focus_to_its_folder :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !app_harness_open(&h, t, {{"a.md", "a\n"}, {"b.md", "b\n"}}) { return }
	folder := fmt.tprintf("%s/notes", h.workspace)
	if !testing.expect(t, os.make_directory(folder) == nil) { return }
	for name in ([]string{"one.md", "two.md"}) {
		if !testing.expect(t, os.write_entire_file_from_string(fmt.tprintf("%s/%s", folder, name), "x\n") == nil) { return }
	}
	app, rt := h.app, h.ui.runtime
	if !testing.expect(t, tree_reload_directory(app, "") && tree_load_directory(app, "notes", true)) { return }
	if !app_harness_describe(&h) || !focus_moves_tree_row(&h, "notes/one.md") { return }

	workspace_mutation_open_selected(app, rt, .Trash)
	if !app_harness_describe(&h) || !app_harness_describe(&h) { return }
	focus_moves_expect(&h.ui, t, "Cancel", "the confirmation opens")

	if !testing.expect(t, os.remove(fmt.tprintf("%s/one.md", folder)) == nil) { return }
	removed := tree_normalize_separators("notes/one.md", tree_preferred_separator(app))
	testing.expect(t, workspace_mutation_refresh_tree(app, rt, .Trash, removed, "", false))
	app.workspace_mutation_restore_pending = true
	app.workspace_mutation_restore_node = app.tree_scroll_owner
	app.workspace_mutation_restore_semantic = alicorn.semantic_focus_state(rt)
	workspace_mutation_clear(app)
	if !app_harness_describe(&h) || !app_harness_describe(&h) { return }
	testing.expectf(t, app.tree_focused_path == "notes" && app.tree_focused_is_dir, "the folder should be the focused row, not %q", app.tree_focused_path)
	testing.expect(t, alicorn.focused_node(rt) == app.tree_scroll_owner, "the keyboard should stay in the tree")
	testing.expect(t, alicorn.semantic_focus_state(rt).id == tree_semantic_id("notes", true), "assistive technology should be told the same row")
}

@(test)
test_a_dialog_opened_by_assistive_technology_returns_focus_to_its_button :: proc(t: ^testing.T) {
	app: App
	app.backend.started = true
	app.workbench_model_ready = true
	h, ok := screens_test_open(t, &app)
	if !ok { return }
	defer testui.close(&h)
	opener, found := focus_moves_find(&h, t, "Command Palette…")
	if !found { return }
	testing.expect(t, alicorn.focused_node(h.runtime) != opener.node, "the button must not have focus already")
	testing.expect(t, alicorn.semantic_action_request(h.runtime, opener.semantic, .Press))
	for _ in 0..<2 { _ = testui.refresh(&h) }
	if !testing.expect(t, app.command_palette_open, "the press should open the palette") { return }
	_ = testui.step(&h, testui.Input{kind=.Key, key=.Escape})
	for _ in 0..<2 { _ = testui.refresh(&h) }
	testing.expect(t, !app.command_palette_open)
	focus_moves_expect(&h, t, "Command Palette…", "the palette closes")
}

// Saving can leave a dialog that offers only to lose work or to go back. The
// key that pressed Save All may still be down.
@(test)
test_a_save_button_that_goes_away_never_hands_its_key_to_a_destructive_one :: proc(t: ^testing.T) {
	documents := [?]bridge.State_Document{{id="a", path="a.md", language="markdown", line_count=1, dirty=true}}
	app: App
	app.backend.started = true
	app.workbench_model_ready = true
	app.backend.state.documents = documents[:]
	app.shutdown_intent = .Quit_Application
	h, ok := screens_test_open(t, &app)
	if !ok { return }
	defer testui.close(&h)
	save, found := focus_moves_find(&h, t, "Save All")
	if !found || !testing.expect(t, alicorn.focus(h.runtime, save.node)) { return }
	_ = testui.refresh(&h)

	documents[0].dirty = false
	app.shutdown_edit_failed = true
	for _ in 0..<2 { _ = testui.refresh(&h) }
	if _, offered := focus_moves_find(&h, t, "Close Anyway"); !offered { return }
	focus_moves_expect(&h, t, "Cancel", "Save All goes away")
	for key in ([]testui.Key{.Return, .Space}) {
		_ = testui.step(&h, testui.Input{kind=.Key, key=key, repeat=true})
		testing.expectf(t, app.shutdown_intent == .Quit_Application, "a held %v must press nothing", key)
	}
	_ = testui.step(&h, testui.Input{kind=.Key, key=.Return})
	testing.expect(t, app.shutdown_intent == .None && !app.shutdown_edit_failed, "a new press should answer Cancel")
}
