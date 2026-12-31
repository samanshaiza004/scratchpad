package main

import "core:fmt"
import "core:sync"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"

// A terminal session is a shell and its screen. Views show sessions: closing a
// tab hides a running shell, and only End Shell, or quitting, ends it.

TERMINAL_SESSIONS_MAX :: 16

scratchpad_terminal_find :: proc(app: ^App, session_id: u64) -> ^Scratchpad_Terminal {
	if app == nil || session_id == 0 { return nil }
	for state in app.terminals { if state.session_id == session_id { return state } }
	return nil
}

// scratchpad_terminal_for_node is the terminal whose screen this node is.
scratchpad_terminal_for_node :: proc(app: ^App, node: alicorn.Node_ID) -> ^Scratchpad_Terminal {
	if app == nil || node == 0 { return nil }
	for state in app.terminals { if state.viewer.scroll_node == node { return state } }
	return nil
}

scratchpad_terminal_shown :: proc(app: ^App, session_id: u64) -> bool {
	window := app_workbench_window(app)
	if window == nil { return false }
	for group in window.groups {
		if !app_workbench_group_shown(app, window, group.id) { continue }
		if view, found := workbench_group_active_view(window, group.id); found && view.kind == .Terminal && view.resource.instance_id == session_id { return true }
	}
	return false
}

scratchpad_terminal_view :: proc(app: ^App, session_id: u64) -> View_ID {
	window := app_workbench_window(app)
	if window == nil { return {} }
	for view in window.views { if view.kind == .Terminal && view.resource.instance_id == session_id { return view.id } }
	return {}
}

scratchpad_terminal_create :: proc(app: ^App, start := true) -> ^Scratchpad_Terminal {
	if len(app.terminals) >= TERMINAL_SESSIONS_MAX {
		set_error(app, fmt.tprintf("Scratchpad keeps up to %d terminals. End one to open another.", TERMINAL_SESSIONS_MAX))
		return nil
	}
	state, err := new(Scratchpad_Terminal)
	if err != nil { set_error(app, "Could not open another terminal."); return nil }
	app.terminal_next_session_id += 1
	state.session_id = app.terminal_next_session_id
	state.number = 1
	for {
		taken := false
		for other in app.terminals { if other.number == state.number { taken = true; break } }
		if !taken { break }
		state.number += 1
	}
	state.waker = app.waker
	state.start_requested = start
	if !start { state.finished = true }
	append(&app.terminals, state)
	return state
}

scratchpad_terminal_destroy :: proc(app: ^App, index: int) {
	state := app.terminals[index]
	terminal_stop(state)
	delete(state.workspace, context.allocator)
	free(state)
	ordered_remove(&app.terminals, index)
}

scratchpad_terminals_destroy :: proc(app: ^App) {
	for len(app.terminals) > 0 { scratchpad_terminal_destroy(app, len(app.terminals)-1) }
	delete(app.terminals)
	app.terminals = {}
}

// scratchpad_terminal_hidden notes that a session has lost its last view.
scratchpad_terminal_hidden :: proc(app: ^App, session_id: u64) {
	state := scratchpad_terminal_find(app, session_id)
	if state != nil && scratchpad_terminal_view(app, session_id) == 0 { state.hidden = true }
}

scratchpad_terminal_hidden_count :: proc(app: ^App) -> (count: int) {
	for state in app.terminals { if state.hidden { count += 1 } }
	return
}

terminal_tab_title :: proc(app: ^App, view: Workbench_View) -> (label, tooltip: string) {
	state := scratchpad_terminal_find(app, view.resource.instance_id)
	if state == nil { return "Terminal", "Terminal" }
	label = "Terminal" if state.number == 1 else fmt.tprintf("Terminal %d", state.number)
	place := path_home_relative(state.workspace if state.workspace != "" else terminal_workspace(app))
	if state.started && !terminal_state_finished(state) { return label, fmt.tprintf("zsh in %s. Closing the tab keeps it running.", place) }
	if !state.start_requested { label = fmt.tprintf("%s · ended", label) }
	return label, fmt.tprintf("zsh in %s", place)
}

// terminal_view_add shows a session: beside a view when there is a direction, as
// a tab in the group otherwise.
terminal_view_add :: proc(app: ^App, state: ^Scratchpad_Terminal, group_id: Pane_Group_ID, direction: Maybe(Pane_Direction), position: f32 = 0.5) -> (view_id: View_ID, ok: bool) {
	window := app_workbench_window(app)
	if window == nil || workbench_group_find(window, group_id) < 0 { return }
	resource := Workbench_Resource_Ref{kind=.Terminal_Session, id=app_workbench_repository_identity(app), instance_id=state.session_id}
	occupied := false
	for view in window.views { if view.group_id == group_id { occupied = true; break } }
	if side, beside := direction.?; beside && occupied {
		new_group: Pane_Group_ID
		view_id, new_group, ok = workbench_model_group_split_add_view(&app.workbench_model, app.primary_workbench_window_id, group_id, .Terminal, resource, pane_direction_axis(side), position)
		if ok && pane_direction_before(side) { _ = workbench_group_place_before(window, new_group) }
	} else {
		view_id, ok = workbench_model_view_add(&app.workbench_model, app.primary_workbench_window_id, group_id, .Terminal, resource)
	}
	if ok { state.hidden = false }
	return
}

terminal_session_show :: proc(app: ^App, rt: ^alicorn.Runtime, state: ^Scratchpad_Terminal, group_id: Pane_Group_ID, direction: Maybe(Pane_Direction), position: f32 = 0.5) -> bool {
	workbench_layout_record(app)
	view_id, ok := terminal_view_add(app, state, group_id, direction, position)
	if !ok || !app_workbench_activate_view(app, view_id) { workbench_layout_record_drop(app); return false }
	app_workbench_settle(app, rt)
	return true
}

// scratchpad_terminal_group is the pane that already has terminals in it.
scratchpad_terminal_group :: proc(app: ^App) -> Pane_Group_ID {
	window := app_workbench_window(app)
	if window == nil { return {} }
	for view in window.views { if view.kind == .Terminal && view.group_id == window.focused_group_id { return view.group_id } }
	for view in window.views { if view.kind == .Terminal { return view.group_id } }
	return {}
}

// scratchpad_terminal_open_beside goes to the terminal there is, brings back a
// hidden one, or starts the first.
scratchpad_terminal_open_beside :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || rt == nil { return }
	if alicorn.description_is_open(rt) {
		_ = frame_deferred_action_schedule(app, .Workbench_Open_Beside, workbench_content_kind=.Terminal)
		return
	}
	window := app_workbench_window(app)
	if window == nil { return }
	if group_id := scratchpad_terminal_group(app); group_id != 0 {
		target: View_ID
		for view in window.views {
			if view.kind != .Terminal || view.group_id != group_id { continue }
			if target == 0 || window.groups[workbench_group_find(window, group_id)].active_view_id == view.id { target = view.id }
		}
		_ = app_workbench_activate_view(app, target)
		app_workbench_settle(app, rt)
		return
	}
	state: ^Scratchpad_Terminal
	#reverse for candidate in app.terminals { if candidate.hidden { state = candidate; break } }
	if state == nil { state = scratchpad_terminal_create(app) }
	if state == nil { return }
	if !terminal_session_show(app, rt, state, window.focused_group_id, Pane_Direction.Down, 0.72) { set_error(app, "Could not open the terminal pane.") }
}

// scratchpad_terminal_new opens another shell as a tab beside the others.
scratchpad_terminal_new :: proc(app: ^App, rt: ^alicorn.Runtime) -> bool {
	window := app_workbench_window(app)
	if window == nil || !SCRATCHPAD_TERMINAL_ENABLED { return false }
	state := scratchpad_terminal_create(app)
	if state == nil { return false }
	if group_id := scratchpad_terminal_group(app); group_id != 0 { return terminal_session_show(app, rt, state, group_id, nil) }
	return terminal_session_show(app, rt, state, window.focused_group_id, Pane_Direction.Down, 0.72)
}

scratchpad_terminal_split :: proc(app: ^App, rt: ^alicorn.Runtime, direction: Pane_Direction) -> bool {
	window := app_workbench_window(app)
	if window == nil || !SCRATCHPAD_TERMINAL_ENABLED { return false }
	state := scratchpad_terminal_create(app)
	return state != nil && terminal_session_show(app, rt, state, window.focused_group_id, direction)
}

scratchpad_terminal_show_hidden :: proc(app: ^App, rt: ^alicorn.Runtime) {
	window := app_workbench_window(app)
	if window == nil { return }
	for state in app.terminals {
		if !state.hidden { continue }
		if group_id := scratchpad_terminal_group(app); group_id != 0 { _ = terminal_session_show(app, rt, state, group_id, nil) }
		else { _ = terminal_session_show(app, rt, state, window.focused_group_id, Pane_Direction.Down, 0.72) }
	}
}

// terminal_hidden_chip_build is all that is left on screen of shells whose tabs
// are closed: how many there are, and the way back to them.
terminal_hidden_chip_build :: proc(app: ^App, ui: ^gui.UI) -> alicorn.Node_ID {
	count := scratchpad_terminal_hidden_count(app)
	if count == 0 { return 0 }
	label := fmt.tprintf("%d hidden", count)
	name := fmt.tprintf("Show %d hidden terminal%s", count, "" if count == 1 else "s")
	if button_named(ui, gui.button(ui, label, key="terminal-hidden-chip", height=scaled(ui, 24), text_style=TEXT_SMALL, variant=.Toolbar), name) {
		_ = frame_deferred_action_schedule(app, .Menu_Command, source_start=u64(action_id_for(ACTION_TERMINAL_SHOW_HIDDEN)))
	}
	node := gui.last_node(ui)
	_ = gui.tooltip(ui, name)
	return node
}

terminal_session_running :: proc(state: ^Scratchpad_Terminal) -> bool {
	if state == nil || !state.started { return false }
	sync.mutex_lock(&state.mutex)
	defer sync.mutex_unlock(&state.mutex)
	return !state.finished
}
