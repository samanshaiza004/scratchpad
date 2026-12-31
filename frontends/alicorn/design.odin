package main

import "core:strings"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"

// Sizes that hold text.
//
// Prefer not to state one: a Row or Column with a FIT height measures its
// content, and a button inside a FIT-width row is as wide as its label. Where a
// size has to be a number (virtual rows, adaptive bars, fixed columns), pass it
// through scaled so that it grows with the reader's text size.

FIT :: alicorn.LAYOUT_SIZE_FIT_CONTENT

// text_scale is the text size the host reports for this person, 1 by default.
// Views pass their ui; key and after-frame handlers have only the runtime.
text_scale :: proc{text_scale_ui, text_scale_runtime}

text_scale_ui :: proc(ui: ^gui.UI) -> f32 { return text_scale_runtime(gui.runtime_of(ui)) }

text_scale_runtime :: proc(rt: ^alicorn.Runtime) -> f32 {
	observation := alicorn.style_root_accessibility_observation_get(rt)
	if observation.text_scale_known && observation.text_scale > 0 { return observation.text_scale }
	return 1
}

// scaled is a length authored at the default text size.
scaled :: proc{scaled_ui, scaled_runtime}

scaled_ui :: proc(ui: ^gui.UI, length: f32) -> f32 { return length * text_scale_ui(ui) }

scaled_runtime :: proc(rt: ^alicorn.Runtime, length: f32) -> f32 { return length * text_scale_runtime(rt) }

// The type scale. Views choose a level rather than a size.
TEXT_CAPTION :: alicorn.Text_Style{font_size=11, overflow=.Ellipsis}
TEXT_LABEL   :: alicorn.Text_Style{font_size=11, font_weight=alicorn.FONT_WEIGHT_MEDIUM, overflow=.Ellipsis}
TEXT_SMALL   :: alicorn.Text_Style{font_size=12, overflow=.Ellipsis}
TEXT_GROUP   :: alicorn.Text_Style{font_size=12, font_weight=alicorn.FONT_WEIGHT_SEMIBOLD, overflow=.Ellipsis}
TEXT_BODY    :: alicorn.Text_Style{font_size=13, overflow=.Ellipsis}
TEXT_NOTE    :: alicorn.Text_Style{font_size=13, overflow=.Wrap}
TEXT_CONTROL :: alicorn.Text_Style{font_size=14, overflow=.Ellipsis}
TEXT_PICKER  :: alicorn.Text_Style{font_size=14, overflow=.Ellipsis}
TEXT_STRONG  :: alicorn.Text_Style{font_size=13, font_weight=alicorn.FONT_WEIGHT_MEDIUM, overflow=.Ellipsis}
TEXT_TITLE   :: alicorn.Text_Style{font_size=17, font_weight=alicorn.FONT_WEIGHT_SEMIBOLD, overflow=.Ellipsis}
TEXT_HEADING :: alicorn.Text_Style{font_size=22, font_weight=alicorn.FONT_WEIGHT_SEMIBOLD, overflow=.Ellipsis}

// centered_text is one line in the middle of a column. Plain text fills the
// column's width, so its words would start at the left edge.
centered_text :: proc(ui: ^gui.UI, content: string, text_style := alicorn.Text_Style{overflow=.Ellipsis}, muted := false, loc := #caller_location) {
	if gui.row(ui, label="centered-text", height=FIT, justify=.Center, loc=loc) {
		gui.text(ui, content, text_style=text_style, color=gui.style_color(ui, .Muted_Text if muted else .Text))
	}
}

// language_name is how a person writes the language the backend names by id.
language_name :: proc(id: string) -> string {
	switch id {
	case "plain-text": return "Plain text"
	case "javascript": return "JavaScript"
	case "typescript": return "TypeScript"
	case "tsx": return "TSX"
	case "json": return "JSON"
	case "yaml": return "YAML"
	}
	if id == "" { return "" }
	name := transmute([]u8)strings.clone(id, context.temp_allocator)
	if name[0] >= 'a' && name[0] <= 'z' { name[0] -= 'a'-'A' }
	return string(name)
}
