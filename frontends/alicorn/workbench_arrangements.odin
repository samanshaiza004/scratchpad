package main

import alicorn "alicorn:runtime"

// An arrangement is a named way to lay out the views there are. Choosing one
// moves views; it opens no file, starts no shell and asks nothing of Git beyond
// what showing its views asks.
Workbench_Arrangement :: enum { Free, Code, Git, Review }

app_workbench_arrange :: proc(app: ^App, rt: ^alicorn.Runtime, arrangement: Workbench_Arrangement, fresh := false) {
	window := app_workbench_window(app)
	if window == nil || (arrangement == .Free && fresh) { return }
	current, captured := workbench_layout_capture(window)
	if !captured { return }
	workbench_layout_record(app)
	// Each arrangement comes back the way it was left.
	workbench_layout_destroy(&app.workbench_arrangements[app.workbench_arrangement])
	app.workbench_arrangements[app.workbench_arrangement] = current
	saved := app.workbench_arrangements[arrangement]
	if !fresh && arrangement != app.workbench_arrangement && len(saved.nodes) > 0 {
		app.workbench_arrangement = arrangement
		_ = app_workbench_layout_apply(app, rt, saved)
		return
	}
	app.workbench_arrangement = arrangement
	workbench_arrangement_build(app, rt, arrangement)
}

workbench_arrangement_build :: proc(app: ^App, rt: ^alicorn.Runtime, arrangement: Workbench_Arrangement) {
	window := app_workbench_window(app)
	window.zoomed_group_id = {}
	// Everything starts in one pane, with one tab for each document.
	home := app_workbench_editor_group(app)
	current, had_editor := app_workbench_current_editor(app)
	ids := make([dynamic]View_ID, 0, len(window.views), allocator=context.temp_allocator)
	defer delete(ids)
	for view in window.views { if view.group_id != home { append(&ids, view.id) } }
	for id in ids { _ = app_workbench_view_move(app, id, home) }

	wants_history := arrangement == .Git
	wants_diff := arrangement == .Git || arrangement == .Review
	history := arrangement_view(app, .History, wants_history)
	diff := arrangement_view(app, .Diff, wants_diff)
	window = app_workbench_window(app)
	home = app_workbench_editor_group(app)
	place :: proc(app: ^App, view_id: View_ID, group_id: Pane_Group_ID, direction: Pane_Direction, position: f32) -> Pane_Group_ID {
		if view_id == 0 { return {} }
		group, _ := workbench_model_view_move_beside(&app.workbench_model, app.primary_workbench_window_id, view_id, group_id, direction, position)
		return group
	}
	#partial switch arrangement {
	case .Git:
		side := place(app, history, home, .Right, 0.45)
		_ = place(app, diff, side if side != 0 else home, .Down, 0.45)
	case .Review:
		// The diff leads and the file it is about stands beside it.
		_ = place(app, diff, home, .Left, 0.45)
	}
	// Shells share one pane under the files.
	terminal_group: Pane_Group_ID
	clear(&ids)
	for view in window.views { if view.kind == .Terminal && view.group_id == home { append(&ids, view.id) } }
	for id in ids {
		if terminal_group == 0 { terminal_group = place(app, id, home, .Down, 0.72) }
		else { _ = app_workbench_view_move(app, id, terminal_group) }
	}
	window = app_workbench_window(app)
	home_index := workbench_group_find(window, home)
	if home_index >= 0 {
		window.focused_group_id = home
		if had_editor && workbench_view_find(window, current.id) >= 0 { _ = workbench_group_activate_view(window, home, current.id) }
	}
	if arrangement == .Review && diff != 0 {
		if index := workbench_view_find(window, diff); index >= 0 { window.focused_group_id = window.views[index].group_id }
	}
	app_workbench_settle(app, rt)
}

// arrangement_view finds a Git view, makes it when it is wanted, and closes it
// when it is not. The repository's state stays either way.
arrangement_view :: proc(app: ^App, kind: Workbench_View_Kind, wanted: bool) -> View_ID {
	existing, _ := app_workbench_group_find_view_kind(app, kind)
	if wanted {
		if existing != 0 { return existing }
		created, _ := app_workbench_view_ensure_kind(app, kind)
		return created
	}
	if existing != 0 && app_workbench_window(app) != nil && len(app_workbench_window(app).views) > 1 { _ = app_workbench_view_remove(app, existing) }
	return {}
}
