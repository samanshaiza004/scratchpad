package main

// app_host.odin is Scratchpad's host entry: the ui.* application on Alicorn's
// WebGPU renderer, in windows SDL3 opens. There is no other renderer to fall
// back to, so a problem with this one shows up here first.

import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import webgpu "alicorn:ui/webgpu"

// The update policies for the main window. Tests open the application with the
// same values.
SCRATCHPAD_INTERACTION_UPDATE_POLICY :: alicorn.Interaction_Update_Policy.Correct_After_Interaction
SCRATCHPAD_WAKE_UPDATE_POLICY :: alicorn.Wake_Update_Policy.Invalidate_Root

// Alicorn describes the window again after every interaction it consumed and
// after every wake, timer and dialog result, so those callbacks do not have to
// ask for it. A description that changes nothing draws no frame. Existing
// invalidate_root calls stay until each has been checked.
run_scratchpad_application :: proc(app: ^App) {
	window_decorations := alicorn.Window_Decoration_Mode.System
	window_chrome_height: f32
	window_chrome_metrics: proc(^App, gui.Application_Context, alicorn.Window_Chrome_Metrics)
	window_chrome_layout: proc(^App, gui.Application_Context) -> alicorn.Window_Chrome_Layout
	window_chrome_appearance: proc(^App, gui.Application_Context) -> alicorn.Window_Chrome_Appearance
	menu_presentation := alicorn.Menu_Presentation.Labels
	when ODIN_OS == .Darwin {
		window_decorations = .Content_Title_Bar
		window_chrome_height = SCRATCHPAD_CONTENT_TITLEBAR_HEIGHT
		window_chrome_metrics = scratchpad_content_titlebar_metrics
		window_chrome_layout = scratchpad_content_titlebar_layout
	}
	when ODIN_OS == .Windows {
		window_decorations = .Integrated_Title_Bar
		window_chrome_metrics = scratchpad_content_titlebar_metrics
		window_chrome_layout = scratchpad_content_titlebar_layout
		window_chrome_appearance = scratchpad_window_chrome_appearance
		menu_presentation = .Hidden
	}
	menus := scratchpad_native_menus(app.menus[:])

	program := gui.Program(App){
		render=scratchpad_render,
		render_overlays=scratchpad_render_overlays,
		on_initialize=scratchpad_application_initialize,
		on_start=application_start,
		on_wake=application_wake,
		on_scheduled_wake=application_scheduled_wake,
		on_stop=application_stop,
		on_key=application_key,
		on_text_key=editor_text_key,
		on_text_input=editor_text_input,
		on_pointer=application_pointer,
		on_drag=application_drag,
		on_scroll_capture=semantic_zoom_scroll_capture,
		on_menu_command=application_menu_command,
		on_close_requested=application_close_requested,
		on_dialog=application_dialog,
		menu_presentation=menu_presentation,
		window_decorations=window_decorations,
		window_chrome_height=window_chrome_height,
		window_chrome_metrics=window_chrome_metrics,
		window_chrome_layout=window_chrome_layout,
		window_chrome_appearance=window_chrome_appearance,
		menus=menus,
	}
	webgpu.run(app, program, title="Scratchpad", width=1200, height=760, smoke=app.smoke)
}
