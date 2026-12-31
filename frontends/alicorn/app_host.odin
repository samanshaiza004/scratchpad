package main

// app_host.odin is Scratchpad's host entry: the ui.* application on Alicorn's
// WebGPU renderer, in windows SDL3 opens. There is no other renderer to fall
// back to, so a problem with this one shows up here first.

import gui "alicorn:ui"
import webgpu "alicorn:ui/webgpu"

// scratchpad_program is the whole application as its host runs it. The native
// window and the tests open the same value, so a callback is registered once.
//
// Alicorn describes the window again after every interaction it consumed and
// after every wake, timer and dialog result, so those callbacks do not have to
// ask for it. A description that changes nothing draws no frame. The
// invalidate_root calls that remain are for another window, after-frame work,
// and drag, wheel and pointer movement (see GUIDE.md).
scratchpad_program :: proc(app: ^App) -> gui.Program(App) {
	program := gui.Program(App){
		render=scratchpad_render,
		render_overlays=scratchpad_render_overlays,
		on_initialize=scratchpad_application_initialize,
		on_start=application_start,
		on_wake=application_wake,
		on_scheduled_wake=application_scheduled_wake,
		on_stop=application_stop,
		on_key=application_key,
		on_text_key=scratchpad_text_key,
		on_text_input=scratchpad_text_input,
		on_pointer=application_pointer,
		on_drag=application_drag,
		on_scroll_capture=semantic_zoom_scroll_capture,
		on_menu_command=application_menu_command,
		on_close_requested=application_close_requested,
		on_dialog=application_dialog,
		menus=app.menus[:],
	}
	when ODIN_OS == .Darwin {
		program.window_decorations = .Content_Title_Bar
		program.window_chrome_height = SCRATCHPAD_CONTENT_TITLEBAR_HEIGHT
		program.window_chrome_metrics = scratchpad_content_titlebar_metrics
		program.window_chrome_layout = scratchpad_content_titlebar_layout
	}
	when ODIN_OS == .Windows {
		program.window_decorations = .Integrated_Title_Bar
		program.window_chrome_metrics = scratchpad_content_titlebar_metrics
		program.window_chrome_layout = scratchpad_content_titlebar_layout
		program.window_chrome_appearance = scratchpad_window_chrome_appearance
		program.menu_presentation = .Hidden
	}
	return program
}

run_scratchpad_application :: proc(app: ^App) {
	webgpu.run(app, scratchpad_program(app), title="Scratchpad", width=1200, height=760, smoke=app.smoke)
}
