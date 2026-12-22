package main

// app_host.odin is Scratchpad's host entry. There is one ui.* application: the
// same render, overlays and typed callbacks. The renderer choice is only which
// run procedure receives them.
//
//   * sdl-gpu: alicorn:ui run, the reference renderer.
//   * webgpu: alicorn:ui/webgpu run, the hosted SDL3/WebGPU host.

import "core:os"
import "core:strings"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import webgpu "alicorn:ui/webgpu"

SCRATCHPAD_RENDERER_ENV :: "SCRATCHPAD_RENDERER"

Scratchpad_Renderer :: enum {
	SDL_GPU,
	WebGPU,
}

scratchpad_renderer :: proc() -> Scratchpad_Renderer {
	raw := os.get_env(SCRATCHPAD_RENDERER_ENV, context.temp_allocator)
	for argument in os.args {
		if strings.has_prefix(argument, "--renderer=") {
			raw = argument[len("--renderer="):]
		}
	}
	switch strings.to_lower(raw, context.temp_allocator) {
	case "webgpu", "web-gpu", "gpu":
		return .WebGPU
	case "", "sdl-gpu", "sdl_gpu", "sdlgpu", "native":
		return .SDL_GPU
	}
	// Unknown values keep the reference renderer so a typo never changes which
	// renderer a developer is validating by accident.
	return .SDL_GPU
}

// run_scratchpad_application runs the application on the selected renderer.
// Both run procedures take the same parameters, so the two calls must match.
//
// Scratchpad wakes often from its worker lanes and invalidates only what each
// wake changed, so both update policies are explicit.
run_scratchpad_application :: proc(app: ^App) {
	window_decorations := alicorn.Window_Decoration_Mode.System
	window_chrome_height: f32
	window_chrome_metrics: alicorn.Window_Chrome_Metrics_Proc
	window_chrome_layout: alicorn.Window_Chrome_Layout_Proc
	window_chrome_appearance: alicorn.Window_Chrome_Appearance_Proc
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

	if scratchpad_renderer() == .WebGPU {
		webgpu.run(app, scratchpad_render,
			render_overlays=scratchpad_render_overlays,
			title="Scratchpad", width=1200, height=760, smoke=app.smoke,
			on_initialize=scratchpad_application_initialize,
			on_services=application_services,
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
			interaction_update_policy=.Explicit,
			wake_update_policy=.Explicit,
			menus=menus, menu_presentation=menu_presentation,
			window_decorations=window_decorations,
			window_chrome_height=window_chrome_height,
			window_chrome_metrics=window_chrome_metrics,
			window_chrome_layout=window_chrome_layout,
			window_chrome_appearance=window_chrome_appearance,
		)
		return
	}
	gui.run(app, scratchpad_render,
		render_overlays=scratchpad_render_overlays,
		title="Scratchpad", width=1200, height=760, smoke=app.smoke,
		on_initialize=scratchpad_application_initialize,
		on_services=application_services,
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
		interaction_update_policy=.Explicit,
		wake_update_policy=.Explicit,
		menus=menus, menu_presentation=menu_presentation,
		window_decorations=window_decorations,
		window_chrome_height=window_chrome_height,
		window_chrome_metrics=window_chrome_metrics,
		window_chrome_layout=window_chrome_layout,
		window_chrome_appearance=window_chrome_appearance,
	)
}
