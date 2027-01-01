package main

import "core:fmt"
import "core:os"
import "core:strings"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"

// Scratchpad's shapes. The window is a desk, and what a person is working on
// lies on it as a sheet: rounded, lit, and the only bright area. Everything else
// is drawn on the desk itself, without bands or boxes. One colour, the caret's
// orange, marks where you are and what happens next.

SHEET_RADIUS   :: f32(10)
SHEET_MARGIN   :: f32(8)
PANEL_RADIUS   :: f32(12)
CONTROL_RADIUS :: f32(7)
ROW_RADIUS     :: f32(6)
// A button that is transparent at rest takes a colour and its opacity from the
// same mix, so what shows is about the square of this: a fifth of the accent.
ROW_SELECTED_WASH :: f32(0.45)

SHEET_SHADOW :: alicorn.Surface_Shadow{offset={0, 3}, softness=8, color={0, 0, 0, 0.16}}
PANEL_SHADOW :: alicorn.Surface_Shadow{offset={0, 10}, softness=16, color={0, 0, 0, 0.22}}

// sheet_begin is gui.surface_begin with a shadow, which that call does not take.
sheet_begin :: proc(
	ui: ^gui.UI,
	style: alicorn.Layout_Style,
	key: gui.UI_Key,
	label: string,
	fill: alicorn.Color,
	shape: alicorn.Surface_Shape,
	shadow := alicorn.Surface_Shadow{},
	stroke := alicorn.Paint_Stroke{},
	role: alicorn.Semantic_Surface_Color_Role = alicorn.Style_Color_Role.Surface,
	material := alicorn.MATERIAL_FLAT,
	physical_height: f32 = 0,
	backdrop_effect := alicorn.BACKDROP_NONE,
	loc := #caller_location,
) -> (gui.Scope, bool) {
	id := alicorn.surface_begin(ui, role, key=key, style=style, shape=shape, material=material,
		physical_height=physical_height, label=label, loc=loc, fill=fill, stroke=stroke, stroke_placement=.Inside,
		backdrop_effect=backdrop_effect, shadow=shadow)
	if id == 0 { return {}, false }
	return gui.Scope{node=id, kind=.Surface, stack=alicorn.container_scope_record(ui, id)}, true
}

// The names a theme can use to restyle these controls.
LOOK_SEGMENT :: "app.scratchpad.segment"
LOOK_ICON    :: "app.scratchpad.icon"
LOOK_ROW     :: "app.scratchpad.row"

// look_segment is one choice in a segmented control: flat until chosen.
look_segment :: proc() -> alicorn.Button_Look {
	return gui.button_look(LOOK_SEGMENT, {
		shape={kind=.Rounded_Rectangle, corner_radius=ROW_RADIUS},
		surface_role=.Subtle_Surface, text_role=.Muted_Text,
		selected={surface_role=.Subtle_Surface, surface_mix=1, text_role=.Text, text_mix=1},
		hovered={surface_role=.Subtle_Surface, surface_mix=0.5, text_role=.Text, text_mix=0.6},
		pressed={surface_role=.Subtle_Surface, surface_mix=1},
		focus_indicator_mode=.Keyboard_Only, focus_role=.Focus, semantic_active_role=.Semantic_Focus,
	})
}

look_icon :: proc() -> alicorn.Button_Look {
	return gui.button_look(LOOK_ICON, {
		shape={kind=.Rounded_Rectangle, corner_radius=ROW_RADIUS},
		surface_role=.Subtle_Surface, text_role=.Muted_Text,
		selected={surface_role=.Subtle_Surface, surface_mix=1, text_role=.Text, text_mix=1},
		hovered={surface_role=.Subtle_Surface, surface_mix=1, text_role=.Text, text_mix=1},
		pressed={surface_role=.Border, surface_mix=0.6},
		disabled={text_role=.Muted_Text, text_mix=1},
		focus_indicator_mode=.Keyboard_Only, focus_role=.Focus, semantic_active_role=.Semantic_Focus,
	})
}

// look_row is a line in a list. The chosen one takes a wash of the accent.
look_row :: proc() -> alicorn.Button_Look {
	return gui.button_look(LOOK_ROW, {
		shape={kind=.Rounded_Rectangle, corner_radius=ROW_RADIUS},
		surface_role=.Subtle_Surface, text_role=.Text,
		selected={surface_role=.Accent, surface_mix=ROW_SELECTED_WASH, text_role=.Text, text_mix=1},
		hovered={surface_role=.Subtle_Surface, surface_mix=0.5},
		pressed={surface_role=.Subtle_Surface, surface_mix=0.6},
		disabled={text_role=.Muted_Text, text_mix=1},
		focus_indicator_mode=.Keyboard_Only, focus_role=.Focus, semantic_active_role=.Semantic_Focus,
	})
}

// Glyph is a symbol Alicorn's icon set does not have. Each is a few strokes on a
// 16-unit grid, drawn at the weight of the built-in icons.
Glyph :: enum { Plus, Minus, Refresh, History, Split, Branch, Trash, Diff, Search, Zoom, Restore, Lock }

glyph :: proc(ui: ^gui.UI, id: Glyph, color: alicorn.Color, size: f32 = 16) {
	p :: proc(x, y: f32) -> gui.Canvas_Point { return {x/16, y/16} }
	if c := gui.canvas(ui, "glyph", width=size, height=size); c.open {
		w := 1.4*size/16
		s := size/16
		switch id {
		case .Plus:
			gui.line(&c, p(8, 3.5), p(8, 12.5), color, w)
			gui.line(&c, p(3.5, 8), p(12.5, 8), color, w)
		case .Minus:
			gui.line(&c, p(3.5, 8), p(12.5, 8), color, w)
		case .Refresh:
			gui.arc(&c, p(8, 8), 4.6*s, -0.7, 5.2, color, w)
			gui.polyline(&c, {p(12.4, 2.6), p(12.0, 5.6), p(9.0, 5.2)}, color, w)
		case .History:
			gui.ring(&c, p(8, 8), 5.2*s, color, w)
			gui.polyline(&c, {p(8, 5), p(8, 8.2), p(10.3, 9.4)}, color, w)
		case .Split:
			gui.polyline(&c, {p(2.7, 3.5), p(13.3, 3.5), p(13.3, 12.5), p(2.7, 12.5), p(2.7, 3.5)}, color, w)
			gui.line(&c, p(8, 3.5), p(8, 12.5), color, w)
		case .Branch:
			gui.ring(&c, p(5, 4), 1.7*s, color, w)
			gui.ring(&c, p(5, 12), 1.7*s, color, w)
			gui.ring(&c, p(11.4, 5), 1.7*s, color, w)
			gui.line(&c, p(5, 5.8), p(5, 10.2), color, w)
			gui.polyline(&c, {p(11.4, 6.8), p(10.6, 8.6), p(5.2, 9.4)}, color, w)
		case .Trash:
			gui.line(&c, p(3, 4.6), p(13, 4.6), color, w)
			gui.polyline(&c, {p(6.2, 4.4), p(6.4, 2.8), p(9.6, 2.8), p(9.8, 4.4)}, color, w)
			gui.polyline(&c, {p(4.3, 4.8), p(5, 13.2), p(11, 13.2), p(11.7, 4.8)}, color, w)
		case .Search:
			gui.ring(&c, p(7, 7), 4.2*s, color, w)
			gui.line(&c, p(10.2, 10.2), p(13.4, 13.4), color, w)
		case .Zoom:
			gui.polyline(&c, {p(9.5, 3.2), p(12.8, 3.2), p(12.8, 6.5)}, color, w)
			gui.polyline(&c, {p(6.5, 12.8), p(3.2, 12.8), p(3.2, 9.5)}, color, w)
			gui.line(&c, p(9, 7), p(12.5, 3.5), color, w)
			gui.line(&c, p(7, 9), p(3.5, 12.5), color, w)
		case .Restore:
			gui.polyline(&c, {p(9.2, 3.5), p(9.2, 6.8), p(12.5, 6.8)}, color, w)
			gui.polyline(&c, {p(3.5, 9.2), p(6.8, 9.2), p(6.8, 12.5)}, color, w)
			gui.line(&c, p(9.5, 6.5), p(13, 3), color, w)
			gui.line(&c, p(6.5, 9.5), p(3, 13), color, w)
		case .Lock:
			gui.polyline(&c, {p(4, 7.4), p(12, 7.4), p(12, 13), p(4, 13), p(4, 7.4)}, color, w)
			gui.polyline(&c, {p(5.6, 7.2), p(5.6, 4.8), p(6.6, 3.2), p(9.4, 3.2), p(10.4, 4.8), p(10.4, 7.2)}, color, w)
		case .Diff:
			gui.line(&c, p(8, 2.8), p(8, 8.8), color, w)
			gui.line(&c, p(5, 5.8), p(11, 5.8), color, w)
			gui.line(&c, p(5, 12), p(11, 12), color, w)
		}
	}
}

// glyph_button is a square button that shows only a glyph. name is what a
// screen reader says and what its tooltip shows.
glyph_button :: proc(ui: ^gui.UI, name: string, id: Glyph, key: gui.UI_Key, size: f32 = 26, disabled := false, selected := false, tooltip := "", loc := #caller_location) -> bool {
	_, activated := glyph_button_node(ui, name, id, key, size, disabled, selected, loc)
	_ = gui.tooltip(ui, tooltip if tooltip != "" else name)
	return activated
}

// glyph_button_node also returns the button, for a caller that registers it with
// the window or gives it a tooltip of its own.
glyph_button_node :: proc(ui: ^gui.UI, name: string, id: Glyph, key: gui.UI_Key, size: f32 = 26, disabled := false, selected := false, loc := #caller_location) -> (node: alicorn.Node_ID, activated: bool) {
	state := alicorn.Button_State{disabled=disabled, selected=selected}
	button, open := gui.button_begin(ui, name, key=key,
		style=gui.layout_style(.Row, width=size, height=size, align=.Center, justify=.Center),
		state=state, presentation=.Surface, look=look_icon(), loc=loc)
	if !open { return }
	glyph(ui, id, gui.style_color(ui, .Muted_Text))
	gui.button_end(ui, button)
	return gui.last_node(ui), button.activated && !disabled
}

// key_hint shows a keyboard shortcut the way a key looks.
key_hint :: proc(ui: ^gui.UI, shortcut: string, loc := #caller_location) {
	if shortcut == "" { return }
	if gui.panel(ui, width=FIT, height=FIT, padding=0, fill=gui.style_color(ui, .Subtle_Surface), radius=5, label="key-hint", loc=loc) {
		if gui.row(ui, width=FIT, height=scaled(ui, 20), align=.Center, label="key-hint-content") {
			if gui.column(ui, width=6, height=1, label="key-hint-space") {}
			gui.text(ui, shortcut, style=gui.layout_style(.Row, width=FIT, height=FIT), text_style=TEXT_LABEL, color=gui.style_color(ui, .Muted_Text))
			if gui.column(ui, width=6, height=1, label="key-hint-space") {}
		}
	}
}

// action_row is a thing to do, with the key that does it: an icon, words, and the
// shortcut at the far end.
action_row :: proc(ui: ^gui.UI, name: string, icon: gui.Icon_ID, shortcut: string, key: gui.UI_Key, height: f32 = 38, drawn: Maybe(Glyph) = nil, loc := #caller_location) -> bool {
	row, open := gui.button_begin(ui, name, key=key,
		style=gui.layout_style(.Row, height=scaled(ui, height), padding=10, gap=10, align=.Center, clip=true),
		presentation=.Surface, look=look_row(), loc=loc)
	if !open { return false }
	if id, ok := drawn.?; ok { glyph(ui, id, gui.style_color(ui, .Muted_Text)) } else { _ = gui.icon(ui, icon, size=16) }
	gui.text(ui, name, style=gui.layout_style(.Row, grow=1, height=FIT), text_style=TEXT_BODY, color=gui.style_color(ui, .Text))
	key_hint(ui, shortcut)
	gui.button_end(ui, row)
	return row.activated
}

// recent_row is a folder opened before: its name first, then where it is.
recent_row :: proc(ui: ^gui.UI, path: string, height: f32, loc := #caller_location) -> bool {
	row, open := gui.button_begin(ui, path, key=gui.key_string(path),
		style=gui.layout_style(.Row, height=height, padding=10, gap=10, align=.Center, clip=true),
		presentation=.Surface, look=look_row(), loc=loc)
	if !open { return false }
	_ = gui.icon(ui, .Folder_Closed, size=16)
	name, folder := path_split(path)
	path_line(ui, name, path_home_relative(folder))
	gui.button_end(ui, row)
	return row.activated
}

// shortcut_label writes a binding as this platform does: ⇧⌘P on a Mac and
// Ctrl+Shift+P elsewhere. It takes the "Ctrl/Cmd+Shift+P" form.
shortcut_label :: proc(binding: string, allocator := context.temp_allocator) -> string {
	if binding == "" { return "" }
	when ODIN_OS == .Darwin {
		out := strings.builder_make(allocator)
		parts := strings.split(binding, "+", allocator)
		// Apple's order is control, option, shift, command.
		for wanted in ([4]string{"Ctrl", "Alt", "Shift", "Ctrl/Cmd"}) {
			for part in parts[:max(len(parts)-1, 0)] {
				if part != wanted && !(wanted == "Ctrl/Cmd" && part == "Cmd") && !(wanted == "Alt" && part == "Alt/Option") { continue }
				switch wanted {
				case "Ctrl": strings.write_string(&out, "⌃")
				case "Alt": strings.write_string(&out, "⌥")
				case "Shift": strings.write_string(&out, "⇧")
				case "Ctrl/Cmd": strings.write_string(&out, "⌘")
				}
				break
			}
		}
		key := parts[len(parts)-1]
		if key == "" { key = "+" }
		strings.write_string(&out, key)
		return strings.to_string(out)
	} else {
		label, _ := strings.replace_all(binding, "Ctrl/Cmd", "Ctrl", allocator)
		return label
	}
}

// path_split separates a path into what it is called and where it is.
path_split :: proc(path: string) -> (name, folder: string) {
	trimmed := strings.trim_right(path, "/\\")
	slash := strings.last_index_any(trimmed, "/\\")
	if slash < 0 { return trimmed, "" }
	return trimmed[slash+1:], trimmed[:slash]
}

// A dialog asks one question: the question, then what a person needs to know to
// answer it, quieter. dialog_path is the file it is about.
dialog_title :: proc(ui: ^gui.UI, title: string, loc := #caller_location) {
	gui.text(ui, title, style=gui.layout_style(.Row, height=FIT), text_style={font_size=17, font_weight=alicorn.FONT_WEIGHT_SEMIBOLD, overflow=.Wrap}, color=gui.style_color(ui, .Text), loc=loc)
}

dialog_note :: proc(ui: ^gui.UI, note: string, role := alicorn.Style_Color_Role.Muted_Text, loc := #caller_location) {
	gui.text(ui, note, style=gui.layout_style(.Row, height=FIT), text_style=TEXT_NOTE, color=gui.style_color(ui, role), loc=loc)
}

dialog_path :: proc(ui: ^gui.UI, path: string, loc := #caller_location) {
	gui.text(ui, path, style=gui.layout_style(.Row, height=FIT), text_style={font_size=13, font_weight=alicorn.FONT_WEIGHT_MEDIUM, overflow=.Wrap}, color=gui.style_color(ui, .Text), loc=loc)
}

// path_home_relative writes the home folder as ~, as a shell prompt does.
path_home_relative :: proc(path: string) -> string {
	home := os.get_env("HOME", context.temp_allocator)
	if home == "" || !strings.has_prefix(path, home) { return path }
	rest := path[len(home):]
	if rest != "" && rest[0] != '/' { return path }
	return fmt.tprintf("~%s", rest)
}

// path_line is a file's name with its folder beside it, quieter. When there is
// too little room the folder gives way first.
path_line :: proc(ui: ^gui.UI, name, folder: string, text_style := TEXT_BODY, loc := #caller_location) {
	gui.text(ui, name, key="path-name", style=gui.layout_style(.Row, width=FIT, height=FIT), text_style=text_style, color=gui.style_color(ui, .Text), loc=loc)
	quiet := text_style
	quiet.font_size = max(text_style.font_size-1, 11)
	gui.text(ui, folder, key="path-folder", style=gui.layout_style(.Row, grow=1, height=FIT), text_style=quiet, color=gui.style_color(ui, .Muted_Text), loc=loc)
}
