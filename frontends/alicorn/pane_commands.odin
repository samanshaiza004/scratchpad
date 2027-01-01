package main

import "core:fmt"
import alicorn "alicorn:runtime"

ACTION_PANE_SPLIT_RIGHT :: "pane.split-right"
ACTION_PANE_SPLIT_DOWN :: "pane.split-down"
ACTION_PANE_FOCUS_LEFT :: "pane.focus-left"
ACTION_PANE_FOCUS_RIGHT :: "pane.focus-right"
ACTION_PANE_FOCUS_UP :: "pane.focus-up"
ACTION_PANE_FOCUS_DOWN :: "pane.focus-down"
ACTION_PANE_MOVE_LEFT :: "pane.move-left"
ACTION_PANE_MOVE_RIGHT :: "pane.move-right"
ACTION_PANE_MOVE_UP :: "pane.move-up"
ACTION_PANE_MOVE_DOWN :: "pane.move-down"
ACTION_PANE_WIDER :: "pane.wider"
ACTION_PANE_NARROWER :: "pane.narrower"
ACTION_PANE_TALLER :: "pane.taller"
ACTION_PANE_SHORTER :: "pane.shorter"
ACTION_PANE_EVEN_OUT :: "pane.even-out"
ACTION_PANE_SWAP :: "pane.swap-next"
ACTION_PANE_ZOOM :: "pane.zoom"
ACTION_PANE_LOCK :: "pane.lock"
ACTION_PANE_MERGE :: "pane.merge"
ACTION_PANE_LAYOUT_UNDO :: "pane.layout-undo"
ACTION_PANE_LAYOUT_REDO :: "pane.layout-redo"
ACTION_PANE_ARRANGE_CODE :: "pane.arrange-code"
ACTION_PANE_ARRANGE_GIT :: "pane.arrange-git"
ACTION_PANE_ARRANGE_REVIEW :: "pane.arrange-review"
ACTION_PANE_ARRANGE_RESET :: "pane.arrange-reset"
ACTION_TERMINAL_NEW :: "terminal.new"
ACTION_TERMINAL_SHOW_HIDDEN :: "terminal.show-hidden"
ACTION_TERMINAL_END :: "terminal.end"
ACTION_TERMINAL_OPEN_REFERENCE :: "terminal.open-reference"

// AppKit names the arrow keys with characters from its private range. Other
// hosts have no menu shortcut for them.
when ODIN_OS == .Darwin {
	PANE_KEY_UP    :: rune(0xF700)
	PANE_KEY_DOWN  :: rune(0xF701)
	PANE_KEY_LEFT  :: rune(0xF702)
	PANE_KEY_RIGHT :: rune(0xF703)
} else {
	PANE_KEY_UP    :: rune(-1)
	PANE_KEY_DOWN  :: rune(-2)
	PANE_KEY_LEFT  :: rune(-3)
	PANE_KEY_RIGHT :: rune(-4)
}

Pane_Command :: struct {
	id, label: string, // a command without a label is a line between commands
	shortcut: alicorn.Menu_Shortcut,
}

@(rodata)
PANE_COMMANDS := [?]Pane_Command{
	{ACTION_PANE_SPLIT_RIGHT, "Split Right", {'\\', {.Primary}}},
	{ACTION_PANE_SPLIT_DOWN, "Split Down", {'\\', {.Primary, .Alt}}},
	{},
	{ACTION_PANE_FOCUS_LEFT, "Focus Pane on the Left", PANE_FOCUS_LEFT_KEYS},
	{ACTION_PANE_FOCUS_RIGHT, "Focus Pane on the Right", PANE_FOCUS_RIGHT_KEYS},
	{ACTION_PANE_FOCUS_UP, "Focus Pane Above", PANE_FOCUS_UP_KEYS},
	{ACTION_PANE_FOCUS_DOWN, "Focus Pane Below", PANE_FOCUS_DOWN_KEYS},
	{},
	{ACTION_PANE_MOVE_LEFT, "Move Tab to the Left Pane", {}},
	{ACTION_PANE_MOVE_RIGHT, "Move Tab to the Right Pane", {}},
	{ACTION_PANE_MOVE_UP, "Move Tab to the Pane Above", {}},
	{ACTION_PANE_MOVE_DOWN, "Move Tab to the Pane Below", {}},
	{ACTION_PANE_SWAP, "Swap with Next Pane", {}},
	{ACTION_PANE_MERGE, "Merge Pane into Its Neighbour", {}},
	{},
	{ACTION_PANE_ZOOM, "Zoom Pane", {'Z', {.Primary, .Alt}}},
	{ACTION_PANE_LOCK, "Lock or Unlock Pane", {}},
	{ACTION_PANE_WIDER, "Make Pane Wider", {}},
	{ACTION_PANE_NARROWER, "Make Pane Narrower", {}},
	{ACTION_PANE_TALLER, "Make Pane Taller", {}},
	{ACTION_PANE_SHORTER, "Make Pane Shorter", {}},
	{ACTION_PANE_EVEN_OUT, "Even Out Panes", {}},
	{},
	{ACTION_PANE_ARRANGE_CODE, "Arrange for Code", {}},
	{ACTION_PANE_ARRANGE_GIT, "Arrange for Git", {}},
	{ACTION_PANE_ARRANGE_REVIEW, "Arrange for Review", {}},
	{ACTION_PANE_ARRANGE_RESET, "Reset This Arrangement", {}},
	{},
	{ACTION_PANE_LAYOUT_UNDO, "Undo Layout Change", {}},
	{ACTION_PANE_LAYOUT_REDO, "Redo Layout Change", {}},
	{},
	{ACTION_TERMINAL_NEW, "New Terminal", {}},
	{ACTION_TERMINAL_SHOW_HIDDEN, "Show Hidden Terminals", {}},
	{ACTION_TERMINAL_OPEN_REFERENCE, "Open the Selected File Name", {}},
	{ACTION_TERMINAL_END, "End This Terminal's Shell", {}},
}

PANE_FOCUS_LEFT_KEYS :: alicorn.Menu_Shortcut{PANE_KEY_LEFT, {.Primary, .Alt}} when ODIN_OS == .Darwin else alicorn.Menu_Shortcut{}
PANE_FOCUS_RIGHT_KEYS :: alicorn.Menu_Shortcut{PANE_KEY_RIGHT, {.Primary, .Alt}} when ODIN_OS == .Darwin else alicorn.Menu_Shortcut{}
PANE_FOCUS_UP_KEYS :: alicorn.Menu_Shortcut{PANE_KEY_UP, {.Primary, .Alt}} when ODIN_OS == .Darwin else alicorn.Menu_Shortcut{}
PANE_FOCUS_DOWN_KEYS :: alicorn.Menu_Shortcut{PANE_KEY_DOWN, {.Primary, .Alt}} when ODIN_OS == .Darwin else alicorn.Menu_Shortcut{}

pane_command_tooltip :: proc(id: string, label := "") -> string {
	for command in PANE_COMMANDS {
		if command.id != id { continue }
		title := label if label != "" else command.label
		keys := command_palette_menu_binding(command.shortcut)
		return fmt.tprintf("%s  %s", title, shortcut_label(command_palette_binding_label(keys))) if keys != "" else title
	}
	return label
}

// pane_command_run carries out a command from the Panes menu or the palette.
pane_command_run :: proc(app: ^App, rt: ^alicorn.Runtime, command: alicorn.Action_ID) -> bool {
	id := ""
	for candidate in PANE_COMMANDS { if candidate.id != "" && action_id_for(candidate.id) == command { id = candidate.id; break } }
	window := app_workbench_window(app)
	if id == "" || window == nil { return false }
	resize :: proc(app: ^App, rt: ^alicorn.Runtime, window: ^Workbench_State, axis: Workbench_Split_Axis, amount: f32) {
		workbench_layout_record(app)
		if !workbench_group_resize(window, window.focused_group_id, axis, amount) { workbench_layout_record_drop(app); return }
		alicorn.invalidate_root(rt, "Scratchpad pane resized")
	}
	switch id {
	case ACTION_PANE_SPLIT_RIGHT: _ = app_workbench_split(app, rt, .Right)
	case ACTION_PANE_SPLIT_DOWN: _ = app_workbench_split(app, rt, .Down)
	case ACTION_PANE_FOCUS_LEFT: _ = app_workbench_focus_direction(app, rt, .Left)
	case ACTION_PANE_FOCUS_RIGHT: _ = app_workbench_focus_direction(app, rt, .Right)
	case ACTION_PANE_FOCUS_UP: _ = app_workbench_focus_direction(app, rt, .Up)
	case ACTION_PANE_FOCUS_DOWN: _ = app_workbench_focus_direction(app, rt, .Down)
	case ACTION_PANE_MOVE_LEFT: _ = app_workbench_move_direction(app, rt, .Left)
	case ACTION_PANE_MOVE_RIGHT: _ = app_workbench_move_direction(app, rt, .Right)
	case ACTION_PANE_MOVE_UP: _ = app_workbench_move_direction(app, rt, .Up)
	case ACTION_PANE_MOVE_DOWN: _ = app_workbench_move_direction(app, rt, .Down)
	case ACTION_PANE_WIDER: resize(app, rt, window, .Horizontal, PANE_RESIZE_STEP)
	case ACTION_PANE_NARROWER: resize(app, rt, window, .Horizontal, -PANE_RESIZE_STEP)
	case ACTION_PANE_TALLER: resize(app, rt, window, .Vertical, PANE_RESIZE_STEP)
	case ACTION_PANE_SHORTER: resize(app, rt, window, .Vertical, -PANE_RESIZE_STEP)
	case ACTION_PANE_EVEN_OUT:
		workbench_layout_record(app)
		if !workbench_panes_even_out(window) { workbench_layout_record_drop(app) }
		alicorn.invalidate_root(rt, "Scratchpad panes evened out")
	case ACTION_PANE_SWAP:
		for direction in ([4]Pane_Direction{.Right, .Down, .Left, .Up}) {
			neighbor := workbench_group_neighbor(window, window.focused_group_id, direction)
			if neighbor == 0 { continue }
			workbench_layout_record(app)
			if workbench_groups_swap(window, window.focused_group_id, neighbor) { app_workbench_settle(app, rt) }
			else { workbench_layout_record_drop(app) }
			break
		}
	case ACTION_PANE_ZOOM: _ = app_workbench_zoom_toggle(app, rt)
	case ACTION_PANE_LOCK: _ = app_workbench_lock_toggle(app, rt)
	case ACTION_TERMINAL_OPEN_REFERENCE: terminal_reference_open_selected(app, rt)
	case ACTION_PANE_MERGE: _ = app_workbench_pane_close(app, rt)
	case ACTION_PANE_LAYOUT_UNDO: _ = app_workbench_layout_undo(app, rt)
	case ACTION_PANE_LAYOUT_REDO: _ = app_workbench_layout_undo(app, rt, redo=true)
	case ACTION_PANE_ARRANGE_CODE: app_workbench_arrange(app, rt, .Code)
	case ACTION_PANE_ARRANGE_GIT: app_workbench_arrange(app, rt, .Git)
	case ACTION_PANE_ARRANGE_REVIEW: app_workbench_arrange(app, rt, .Review)
	case ACTION_PANE_ARRANGE_RESET: app_workbench_arrange(app, rt, app.workbench_arrangement, fresh=true)
	case ACTION_TERMINAL_NEW: _ = scratchpad_terminal_new(app, rt)
	case ACTION_TERMINAL_SHOW_HIDDEN: scratchpad_terminal_show_hidden(app, rt)
	case ACTION_TERMINAL_END:
		if view, found := app_workbench_active_view(app); found && view.kind == .Terminal {
			if state := scratchpad_terminal_find(app, view.resource.instance_id); state != nil {
				state.stop_requested = true
				alicorn.invalidate_root(rt, "Scratchpad terminal ending")
			}
		}
	}
	return true
}

// pane_commands_state_update greys out what would do nothing.
pane_commands_state_update :: proc(app: ^App) {
	window := app_workbench_window(app)
	if window == nil { return }
	split := len(window.groups) > 1
	view, found := app_workbench_active_view(app)
	for command, index in PANE_COMMANDS {
		enabled := true
		switch command.id {
		case ACTION_PANE_SPLIT_RIGHT, ACTION_PANE_SPLIT_DOWN, ACTION_PANE_MOVE_LEFT, ACTION_PANE_MOVE_RIGHT, ACTION_PANE_MOVE_UP, ACTION_PANE_MOVE_DOWN: enabled = found
		case ACTION_PANE_FOCUS_LEFT, ACTION_PANE_FOCUS_RIGHT, ACTION_PANE_FOCUS_UP, ACTION_PANE_FOCUS_DOWN, ACTION_PANE_WIDER, ACTION_PANE_NARROWER,
		     ACTION_PANE_TALLER, ACTION_PANE_SHORTER, ACTION_PANE_EVEN_OUT, ACTION_PANE_SWAP, ACTION_PANE_MERGE, ACTION_PANE_ZOOM, ACTION_PANE_LOCK: enabled = split
		case ACTION_PANE_LAYOUT_UNDO: enabled = len(app.workbench_layouts.undo) > 0
		case ACTION_PANE_LAYOUT_REDO: enabled = len(app.workbench_layouts.redo) > 0
		case ACTION_TERMINAL_NEW: enabled = SCRATCHPAD_TERMINAL_ENABLED
		case ACTION_TERMINAL_SHOW_HIDDEN: enabled = scratchpad_terminal_hidden_count(app) > 0
		case ACTION_TERMINAL_END: enabled = found && view.kind == .Terminal
		case ACTION_TERMINAL_OPEN_REFERENCE:
			state := scratchpad_terminal_find(app, view.resource.instance_id) if found && view.kind == .Terminal else nil
			enabled = state != nil && state.viewer.selection_valid
		}
		app.pane_items[index].state.enabled = enabled
	}
}
