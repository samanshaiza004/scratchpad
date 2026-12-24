package main

import "core:fmt"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"

// build_app drives one frame the way gui.run does: render fills a column root,
// then render_overlays describes the layer above it. A hard authoring error
// during the frame fails the test run instead of only being printed.
build_app :: proc(
	state: rawptr,
	rt: ^alicorn.Runtime,
	logical_width, logical_height: int,
	dpi_scale: f32,
) -> alicorn.Node_ID {
	app := cast(^App)state
	rt.viewport = alicorn.Rect{0, 0, f32(logical_width), f32(logical_height)}
	_ = alicorn.set_presentation_scale(rt, dpi_scale, dpi_scale)
	ctx, should_build := alicorn.begin_frame(rt)
	if !should_build { return 0 }
	errors_before := alicorn.hard_error_sequence(rt)
	root := alicorn.container_begin(&ctx, .Root, label="ui-root", key="alicorn.ui.root",
		style=alicorn.layout_style(.Column, grow=1))
	if root != 0 {
		scratchpad_render(app, cast(^gui.UI)&ctx)
		alicorn.container_end(&ctx)
		scratchpad_render_overlays(app, cast(^gui.UI)&ctx)
	}
	alicorn.end_frame(&ctx)
	if alicorn.hard_error_sequence(rt) != errors_before {
		text, _ := alicorn.hard_error_drain(rt, "Scratchpad description", context.temp_allocator)
		fmt.panicf("%s", text)
	}
	return root
}

// application_key_dispatch is the rawptr shape alicorn.application_dispatch_key
// takes; hosts build the same thunk from a typed ui.run callback.
application_key_dispatch :: proc(state: rawptr, rt: ^alicorn.Runtime, key: alicorn.Application_Key) -> bool {
	return application_key(cast(^App)state, gui.Application_Context(rt), key)
}
