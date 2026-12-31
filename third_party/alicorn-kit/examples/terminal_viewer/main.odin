package main

// Recorded TVS1 consumer for AliKit's terminal_view package. This example
// replays immutable snapshots and does not launch a shell or terminal engine.

import "core:fmt"
import "core:os"
import ui "alicorn:ui"
import terminal "alikit:terminal_view"

FRAME_001_BYTES := #load("fixtures/frame_001.tvs")
FRAME_002_BYTES := #load("fixtures/frame_002.tvs")

App :: struct {
	frames: [2]terminal.Snapshot,
	view:   terminal.State,
	frame:  int,
	load_error: terminal.Decode_Error,
	smoke:  bool,
}

initialize :: proc(app: ^App, _window: ui.Application_Context) {
	first, first_error := terminal.decode_tvs1(FRAME_001_BYTES[:])
	second, second_error := terminal.decode_tvs1(FRAME_002_BYTES[:])
	if first_error != .None { app.load_error = first_error; return }
	if second_error != .None { app.load_error = second_error; return }
	app.frames = {first, second}
}

render :: proc(app: ^App, ctx: ^ui.UI) {
	if ui.panel(ctx, key=ui.key_string("terminal-viewer-root"), width=-1, height=-1,
		padding=20, gap=12, fill=ui.style_color(ctx, .Window_Background), label="Terminal viewer") {
		_ = ui.text(ctx, "Recorded terminal snapshots", size=24)
		_ = ui.text(ctx,
			"The sample includes Unicode text and two deterministic frames. Select text with the pointer, or use the arrow and Home/End keys.",
			size=13, color=ui.style_color(ctx, .Muted_Text), text_style=ui.Text_Style{overflow=.Wrap})
		if app.load_error != .None {
			_ = ui.text(ctx, fmt.tprintf("Fixture decode failed: %v", app.load_error),
				color=ui.style_color(ctx, .Danger))
			return
		}
		if ui.row(ctx, key=ui.key_string("terminal-viewer-controls"), width=-1, height=36, gap=8, align=.Center) {
			if ui.button(ctx, "Previous frame", key=ui.key_string("terminal-viewer-previous")) {
				app.frame = max(app.frame-1, 0)
			}
			if ui.button(ctx, "Next frame", key=ui.key_string("terminal-viewer-next")) {
				app.frame = min(app.frame+1, len(app.frames)-1)
			}
			_ = ui.text(ctx, fmt.tprintf("Frame %d of %d", app.frame+1, len(app.frames)),
				color=ui.style_color(ctx, .Muted_Text))
		}
		changes: [8]terminal.Row_Update
		row_diff := terminal.diff_rows(app.frames[0], app.frames[app.frame], changes[:])
		_ = ui.text(ctx, fmt.tprintf("Incremental row updates: %d", row_diff.changed_rows),
			size=12, color=ui.style_color(ctx, .Muted_Text))
		_ = terminal.build(ctx, &app.view, app.frames[app.frame],
			ui.key_string("terminal-viewer-viewport"),
			terminal.Options{accessible_label="Recorded terminal screen"})
	}
}

stop :: proc(app: ^App) {
	if app.smoke {
		fmt.println("terminal_viewer_smoke", "frame", app.frame+1,
			"rows", app.frames[app.frame].rows, "cursor_y", app.frames[app.frame].cursor_y)
	}
}

main :: proc() {
	smoke := false
	for argument in os.args {
		if argument == "--smoke" { smoke = true }
	}
	app := App{smoke=smoke}
	program := ui.Program(App){render=render, on_initialize=initialize, on_stop=stop}
	ui.run(&app, program, title="AliKit Terminal Viewer", width=820, height=600, smoke=smoke)
}
