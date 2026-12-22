package main

// Minimal Alicorn text editor probe for issue #292, row "minimal alicorn text
// editor" (framework vs application). It uses only the public alicorn:ui
// package: two buttons (load/close a large text file into an app-owned
// Text_Buffer) and one focused controlled text field for ordinary typing.
// It writes a two-integer state line (buffer byte length, loaded flag) after
// changes so the external driver can verify input and load/close delivery.
//
// This probe is intentionally not part of Scratchpad. Build it against the
// pinned .deps/alicorn checkout; see docs/research/issue-292-memory-attribution.md.

import "core:fmt"
import "core:os"
import "core:strings"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"
import webgpu "alicorn:ui/webgpu"

Probe :: struct {
	buffer:     ui.Text_Buffer,
	content:    []u8,
	loaded:     bool,
	state_path: string,
	file_path:  string,
	dirty:      bool,
	hide_content: bool,
}

probe_write_state :: proc(app: ^Probe) {
	if len(app.state_path) == 0 { return }
	state := fmt.tprintf("%d %d %d\n", len(app.buffer.text), len(app.content), 1 if app.loaded else 0)
	_ = os.write_entire_file_from_string(app.state_path, state)
	app.dirty = false
}

probe_load :: proc(app: ^Probe) {
	if app == nil || app.loaded { return }
	if len(app.content) > 0 {
		delete(app.content)
		app.content = nil
	}
	data, err := os.read_entire_file_from_path(app.file_path, context.allocator)
	if err != nil { return }
	app.content = data
	if !ui.text_buffer_set(&app.buffer, string(data)) {
		delete(app.content)
		app.content = nil
		return
	}
	app.loaded = true
	app.dirty = true
}

probe_close :: proc(app: ^Probe) {
	if app == nil { return }
	if !ui.text_buffer_set(&app.buffer, "") { return }
	if len(app.content) > 0 {
		delete(app.content)
		app.content = nil
	}
	app.loaded = false
	app.dirty = true
}

render :: proc(app: ^Probe, ctx: ^ui.UI) {
	// Experimental lifetime boundary: reclaim the thread temp arena once per
	// frame (the host's accessibility snapshot and formatting use it).
	free_all(context.temp_allocator)
	if alicorn.container_begin(
		ctx, .Container, label="framework-probe-root", key="framework-probe-root",
		style=alicorn.layout_style(.Column, grow=1),
	) == 0 { return }
	defer alicorn.container_end(ctx)
	if ui.column(ctx, grow=1, padding=20, gap=12) {
		if ui.row(ctx, height=48, gap=8, align=.Center) {
			if ui.button(ctx, "Load file", width=160, height=36) { probe_load(app) }
			if ui.button(ctx, "Close file", width=140, height=36) { probe_close(app) }
		}
		if app.hide_content {
			// Load/close attribution mode: retain the 1.4 MB managed buffer but
			// do not ask the single-line text field to shape it as one run.
			ui.text(ctx, fmt.tprintf("Loaded bytes: %d", len(app.buffer.text)))
		} else {
			response := ui.text_field(
				ctx,
				"Document",
				&app.buffer,
				key="editor-text",
				grow=1,
				height=-1,
				text_style={overflow=.Wrap},
				label_visible=false,
				focus_visual=.Content,
			)
			if response.changed { app.dirty = true; probe_write_state(app) }
		}
	}
	if app.dirty { probe_write_state(app) }
}

main :: proc() {
	buffer, ok := ui.text_buffer("")
	if !ok { return }
	state_path, _ := os.lookup_env("PROBE_STATE_PATH", context.allocator)
	file_path, _ := os.lookup_env("PROBE_FILE", context.allocator)
	hide_value, _ := os.lookup_env("PROBE_HIDE_CONTENT", context.allocator)
	app := Probe{buffer=buffer, state_path=state_path, file_path=file_path, hide_content=len(hide_value) > 0 && hide_value != "0"}
	defer if len(hide_value) > 0 { delete(hide_value, context.allocator) }
	defer ui.text_buffer_destroy(&app.buffer)
	defer if len(app.content) > 0 { delete(app.content) }
	defer if len(app.state_path) > 0 { delete(app.state_path, context.allocator) }
	defer if len(app.file_path) > 0 { delete(app.file_path, context.allocator) }
	probe_write_state(&app)
	webgpu.run(&app, render, title="Alicorn Minimal Editor", width=900, height=640)
}
