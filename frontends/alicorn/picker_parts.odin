package main

import "core:fmt"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"

// What the command palette, Quick Open, Go to Symbol and the font picker share:
// one place on the screen, one search field, one kind of row and one footer.

PICKER_WIDTH   :: f32(640)
PICKER_PADDING :: f32(10)

// picker_inset keeps a picker near the top, where the eye already is, and gives
// the space back when the window is small.
picker_inset :: proc(rt: ^alicorn.Runtime) -> f32 {
	return f32(int(clamp(alicorn.viewport_bounds(rt).h*0.09, 16, 72)))
}

picker_query :: proc(ui: ^gui.UI, label: string, buffer: ^gui.Text_Buffer, key: gui.UI_Key, height: f32 = 40) -> alicorn.Node_ID {
	return scratchpad_text_field(ui, label, buffer, key, gui.layout_style(.Row, height=scaled(ui, height)), SCRATCHPAD_PROMINENT_INPUT_TEXT_STYLE, label).node
}

// picker_row_begin opens a result. label is its spoken name. Describe what it
// shows with picker_row_content, or freely, and close it with gui.button_end.
picker_row_begin :: proc(ui: ^gui.UI, label: string, key: gui.UI_Key, height: f32, selected: bool, disabled := false, loc := #caller_location) -> (gui.Button_Scope, bool) {
	return gui.button_begin(ui, label, key=key,
		style=gui.layout_style(.Row, height=height, padding=10, gap=10, align=.Center, clip=true),
		state={selected=selected, disabled=disabled}, presentation=.Surface, look=look_row(), loc=loc)
}

// picker_row_content is a name, something quieter about it, and what belongs at
// the far end. On the chosen row the quiet parts take the full ink, which the
// stronger fill behind them needs.
picker_row_content :: proc(ui: ^gui.UI, icon: gui.Icon_ID, name, detail: string, trailing := "", shortcut := "", disabled := false, selected := false) {
	if icon != .None { _ = gui.icon(ui, icon, size=16) }
	muted := gui.style_color(ui, .Text if selected && !disabled else .Muted_Text)
	gui.text(ui, name, key="picker-name", style=gui.layout_style(.Row, width=FIT, height=FIT), text_style=TEXT_PICKER,
		color=muted if disabled else gui.style_color(ui, .Text))
	gui.text(ui, detail, key="picker-detail", style=gui.layout_style(.Row, grow=1, height=FIT), text_style=TEXT_SMALL, color=muted)
	if trailing != "" {
		gui.text(ui, trailing, key="picker-trailing", style=gui.layout_style(.Row, width=FIT, height=FIT), text_style=TEXT_SMALL, color=muted)
	}
	key_hint(ui, shortcut)
}

// picker_footer says how many there are and which keys work here.
picker_footer :: proc(ui: ^gui.UI, summary, action: string) {
	if gui.row(ui, label="picker-footer", height=scaled(ui, 26), gap=12, align=.Center) {
		if gui.column(ui, label="picker-footer-space", width=0, height=1) {}
		muted := gui.style_color(ui, .Muted_Text)
		gui.text(ui, summary, key="picker-summary", style=gui.layout_style(.Row, grow=1, height=FIT), text_style=TEXT_SMALL, color=muted)
		gui.text(ui, fmt.tprintf("↑↓ select    Enter %s    Esc close", action), key="picker-keys", style=gui.layout_style(.Row, width=FIT, height=FIT), text_style=TEXT_SMALL, color=muted)
	}
}

picker_message :: proc(ui: ^gui.UI, message: string) {
	if gui.row(ui, label="picker-message", height=FIT, padding=10) {
		gui.text(ui, message, style=gui.layout_style(.Row, grow=1, height=FIT), text_style=TEXT_NOTE, color=gui.style_color(ui, .Muted_Text))
	}
}

counted :: proc(count: int, one, many: string) -> string {
	return fmt.tprintf("%d %s", count, one if count == 1 else many)
}
