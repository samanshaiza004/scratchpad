package main

import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

RECENT_WORKSPACE_ROW_HEIGHT :: f32(36)
RECENT_WORKSPACE_MODAL_LIST_HEIGHT :: f32(324)
RECENT_WORKSPACE_START_LIST_HEIGHT :: f32(238)

build_start_screen :: proc(app: ^App, ui: ^gui.UI, rt: ^alicorn.Runtime) {
	if app == nil || ui == nil || rt == nil { return }
	viewport := alicorn.viewport_bounds(rt)
	card_width := min(520, max(viewport.w-48, 200))
	card_max_height := min(640, max(viewport.h-40, 180))
	recent_height := max(min(RECENT_WORKSPACE_START_LIST_HEIGHT, card_max_height-220), RECENT_WORKSPACE_ROW_HEIGHT)
	if gui.column(ui, label="scratchpad-start-screen", grow=1, align=.Center, justify=.Center, padding=20, height=-1) {
		if gui.layout(ui, gui.layout_style(.Column, width=card_width, height=alicorn.LAYOUT_SIZE_FIT_CONTENT, max_height=card_max_height, padding=28, gap=14, clip=true), label="scratchpad-start-content", color=gui.style_color(ui, .Surface)) {
			gui.text(ui, "Scratchpad")
			gui.text(ui, "Files first. Your workspace, your way.")
			if gui.row(ui, label="scratchpad-start-actions", height=42, gap=8, align=.Center) {
				if gui.button(ui, "Open File…", key="start-open-file", grow=1, height=38) {
					dispatch_action(app, rt, ACTION_FILE_OPEN)
				}
				if gui.button(ui, "Open Folder…", key="start-open-folder", grow=1, height=38, variant=.Primary) {
					dispatch_action(app, rt, ACTION_WORKSPACE_OPEN)
				}
			}
			if gui.button(ui, "Command Palette…", key="start-command-palette", grow=1, height=36, variant=.Quiet) {
				command_palette_open_surface(app, rt)
			}
			if len(app.backend.state.recent_workspaces) > 0 {
				gui.text(ui, "Recent Workspaces")
				list, _ := gui.virtual_list_begin(
					ui,
					len(app.backend.state.recent_workspaces),
					RECENT_WORKSPACE_ROW_HEIGHT,
					key=gui.key_string("scratchpad-start-recent-workspaces"),
					style=gui.layout_style(height=alicorn.LAYOUT_SIZE_FIT_CONTENT, max_height=recent_height, grow=1, clip=true),
					label="scratchpad-start-recent-workspaces",
				)
				for index := list.first; index < list.last; index += 1 {
					path := app.backend.state.recent_workspaces[index]
					if gui.button(ui, path, key=path, height=RECENT_WORKSPACE_ROW_HEIGHT, text_style=alicorn.Text_Style{overflow=.Ellipsis}, variant=.Quiet) {
						recent_workspace_open(app, rt, path)
					}
				}
				gui.virtual_list_end(ui, list)
			}
		}
	}
}
recent_workspace_open :: proc(app: ^App, rt: ^alicorn.Runtime, path: string) {
	if frame_defer_if_describing(app, rt, .Recent_Workspace_Open, path=path) { return }
	if app == nil || rt == nil || !app.backend.started || path == "" { return }
	workspace_address_request_switch(app, rt, path, false)
	if !app.workspace_address_confirm_open { app.recent_workspaces_open = false }
	alicorn.invalidate_root(rt, "Scratchpad selected a recent workspace")
}

recent_workspace_clear :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if frame_defer_if_describing(app, rt, .Recent_Workspace_Clear) { return }
	if app == nil || rt == nil || !app.backend.started { return }
	response := bridge.backend_command(&app.backend, "clear_recent_workspaces")
	handle_command_result(app, rt, &response)
	bridge.backend_command_result_destroy(&response, context.allocator)
	alicorn.invalidate_root(rt, "Scratchpad cleared recent workspaces")
}

recent_workspaces_surface_build :: proc(app: ^App, ui: ^gui.UI, rt: ^alicorn.Runtime) {
	if app == nil || ui == nil || rt == nil || !app.recent_workspaces_open { return }
	if modal, modal_ok := gui.modal_begin(ui, gui.key_string("recent-workspaces-overlay"), gui.layout_style(.Column, grow=1, align=.Center, justify=.Center), backdrop_color=scratchpad_modal_overlay_color(app, rt)); modal_ok {
		defer gui.modal_end(ui, modal)
		if gui.surface(ui, gui.layout_style(.Column, max_width=680, height=alicorn.LAYOUT_SIZE_FIT_CONTENT, max_height=560, padding=18, gap=8, clip=true), role=.Surface, key=gui.key_string("recent-workspaces-panel"), label="recent-workspaces-panel", shape=scratchpad_surface_shape(app, 7), material=scratchpad_surface_material(app, app.floating_surface_material), physical_height=scratchpad_surface_height(app, 1), fill=scratchpad_modal_panel_fill(app, rt), backdrop_effect=scratchpad_modal_backdrop_effect(app, rt)) {
			gui.text(ui, "Recent Workspaces")
			if len(app.backend.state.recent_workspaces) == 0 {
				gui.text(ui, "No workspaces have been opened yet.")
			} else {
				list, _ := gui.virtual_list_begin(
					ui,
					len(app.backend.state.recent_workspaces),
					RECENT_WORKSPACE_ROW_HEIGHT,
					key=gui.key_string("recent-workspaces-list"),
					style=gui.layout_style(height=alicorn.LAYOUT_SIZE_FIT_CONTENT, max_height=RECENT_WORKSPACE_MODAL_LIST_HEIGHT, grow=1, clip=true),
					label="recent-workspaces-list",
				)
				for index := list.first; index < list.last; index += 1 {
					path := app.backend.state.recent_workspaces[index]
					if gui.button(ui, path, key=path, height=RECENT_WORKSPACE_ROW_HEIGHT, text_style=alicorn.Text_Style{overflow=.Ellipsis}, content_style=gui.button_content_style(.Start, padding_x=8), variant=.Quiet) {
						recent_workspace_open(app, rt, path)
					}
				}
				gui.virtual_list_end(ui, list)
			}
			if gui.row(ui, label="recent-workspaces-actions", height=38, gap=8, align=.End) {
				if gui.button(ui, "Clear Recent", key="recent-workspaces-clear", width=120, height=34, variant=.Quiet) {
					recent_workspace_clear(app, rt)
				}
				if gui.button(ui, "Done", key="recent-workspaces-done", width=88, height=34) {
					app.recent_workspaces_open = false
					alicorn.invalidate_root(rt, "Scratchpad closed recent workspaces")
				}
			}
		}
	}
}
