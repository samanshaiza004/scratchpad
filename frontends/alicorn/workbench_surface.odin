package main

import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

RECENT_WORKSPACE_ROW_HEIGHT :: f32(36)
RECENT_WORKSPACE_MODAL_LIST_HEIGHT :: f32(324)
RECENT_WORKSPACE_START_LIST_HEIGHT :: f32(238)

build_start_screen :: proc(app: ^App, ui: ^gui.UI) {
	if app == nil || ui == nil { return }
	rt := gui.runtime_of(ui)
	viewport := alicorn.viewport_bounds(rt)
	card_width := min(440, max(viewport.w-48, 200))
	card_max_height := min(640, max(viewport.h-40, 180))
	recent_height := max(min(RECENT_WORKSPACE_START_LIST_HEIGHT, card_max_height-300), RECENT_WORKSPACE_ROW_HEIGHT)
	if gui.column(ui, label="scratchpad-start-screen", grow=1, align=.Center, justify=.Center, padding=20, height=-1) {
		if gui.layout(ui, gui.layout_style(.Column, width=card_width, height=FIT, max_height=card_max_height, gap=2, clip=true), label="scratchpad-start-content") {
			if gui.row(ui, label="scratchpad-start-title", height=FIT, padding=10, gap=14, align=.Center) {
				if app.brand_mark != 0 {
					_ = gui.image(ui, app.brand_mark, alt_text="Scratchpad mark", key=gui.key_string("scratchpad-start-mark"), style=gui.layout_style(.Row, width=48, height=48))
				}
				if gui.column(ui, label="scratchpad-start-words", grow=1, height=FIT, gap=2) {
					gui.text(ui, "Scratchpad", text_style=TEXT_HEADING)
					gui.text(ui, "Files first. Your workspace, your way.", text_style=TEXT_BODY, color=gui.style_color(ui, .Muted_Text))
				}
			}
			if gui.column(ui, label="scratchpad-start-space", width=1, height=12) {}
			if action_row(ui, "Open Folder…", .Folder_Open, "", "start-open-folder") { dispatch_action(app, rt, ACTION_WORKSPACE_OPEN) }
			if action_row(ui, "Open File…", .File, shortcut_label("Ctrl/Cmd+O"), "start-open-file") { dispatch_action(app, rt, ACTION_FILE_OPEN) }
			if action_row(ui, "Command Palette…", .More_Horizontal, shortcut_label("Ctrl/Cmd+Shift+P"), "start-command-palette") { command_palette_open_surface(app, rt) }
			if len(app.backend.state.recent_workspaces) > 0 {
				if gui.row(ui, label="scratchpad-start-recent-title", height=scaled(ui, 44), padding=10, align=.End) {
					gui.text(ui, "Recent", text_style=TEXT_GROUP, color=gui.style_color(ui, .Muted_Text))
				}
				recent_workspaces_list_build(app, ui, "scratchpad-start-recent-workspaces", recent_height)
			}
		}
	}
}

recent_workspaces_list_build :: proc(app: ^App, ui: ^gui.UI, label: string, max_height: f32) {
	list, open := gui.virtual_list_begin(ui, len(app.backend.state.recent_workspaces), RECENT_WORKSPACE_ROW_HEIGHT,
		key=gui.key_string(label), style=gui.layout_style(height=FIT, max_height=max_height, grow=1, clip=true), label=label)
	if !open { return }
	defer gui.virtual_list_end(ui, list)
	for index in list.first..<list.last {
		path := app.backend.state.recent_workspaces[index]
		if recent_row(ui, path, RECENT_WORKSPACE_ROW_HEIGHT) { recent_workspace_open(app, gui.runtime_of(ui), path) }
	}
}

recent_workspace_open :: proc(app: ^App, rt: ^alicorn.Runtime, path: string) {
	if frame_defer_if_describing(app, rt, .Recent_Workspace_Open, path=path) { return }
	if app == nil || rt == nil || !app.backend.started || path == "" { return }
	workspace_address_request_switch(app, rt, path, false)
	if !app.workspace_address_confirm_open { app.recent_workspaces_open = false }
}

recent_workspace_clear :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if frame_defer_if_describing(app, rt, .Recent_Workspace_Clear) { return }
	if app == nil || rt == nil || !app.backend.started { return }
	response := bridge.backend_command(&app.backend, "clear_recent_workspaces")
	handle_command_result(app, rt, &response)
	bridge.backend_command_result_destroy(&response, context.allocator)
}

recent_workspaces_surface_build :: proc(app: ^App, ui: ^gui.UI) {
	if app == nil || ui == nil || !app.recent_workspaces_open { return }
	rt := gui.runtime_of(ui)
	if modal, modal_ok := gui.modal_begin(ui, gui.key_string("recent-workspaces-overlay"), gui.layout_style(.Column, grow=1, align=.Center, justify=.Center), backdrop_color=scratchpad_modal_overlay_color(app, ui)); modal_ok {
		defer gui.modal_end(ui, modal)
		if gui.surface(ui, gui.layout_style(.Column, max_width=560, height=alicorn.LAYOUT_SIZE_FIT_CONTENT, max_height=560, padding=18, gap=8, clip=true), role=.Surface, key=gui.key_string("recent-workspaces-panel"), label="recent-workspaces-panel", shape=scratchpad_surface_shape(app, PANEL_RADIUS), stroke=gui.border(1, gui.style_color(ui, .Border)), material=scratchpad_surface_material(app, app.floating_surface_material), physical_height=scratchpad_surface_height(app, 1), fill=scratchpad_modal_panel_fill(app, ui), backdrop_effect=scratchpad_modal_backdrop_effect(app, ui)) {
			dialog_title(ui, "Recent Workspaces")
			if len(app.backend.state.recent_workspaces) == 0 {
				dialog_note(ui, "No workspaces have been opened yet.")
			} else {
				recent_workspaces_list_build(app, ui, "recent-workspaces-list", RECENT_WORKSPACE_MODAL_LIST_HEIGHT)
			}
			if gui.row(ui, label="recent-workspaces-actions", height=scaled(ui, 44), gap=8, align=.End, justify=.End) {
				if gui.button(ui, "Clear Recent", key="recent-workspaces-clear", width=120, height=32, text_style=TEXT_CONTROL, variant=.Quiet) {
					recent_workspace_clear(app, rt)
				}
				if gui.button(ui, "Done", key="recent-workspaces-done", width=88, height=32, text_style=TEXT_CONTROL) {
					app.recent_workspaces_open = false
				}
			}
		}
	}
}
