package main

import alicorn "alicorn:runtime"
import gui "alicorn:ui"

// Colours that carry meaning. A view asks for the meaning; a theme may name the
// colour, and otherwise it is derived from the theme's own roles and kept
// readable, so imported themes work without knowing about Scratchpad.

TEXT_CONTRAST_MINIMUM :: f32(4.5)
// Asked for by the person, through the system or Settings.
TEXT_CONTRAST_MINIMUM_INCREASED :: f32(7)

text_contrast_minimum :: proc(app: ^App, rt: ^alicorn.Runtime) -> f32 {
	observed := alicorn.style_root_accessibility_observation_get(rt)
	if app.accessibility_appearance.increased_contrast || observed.preferences.increased_contrast {
		return TEXT_CONTRAST_MINIMUM_INCREASED
	}
	return TEXT_CONTRAST_MINIMUM
}

Diff_Change :: enum u8 { Added, Removed }

Diff_Colors :: struct {
	fill, ink: alicorn.Color,
}

// DIFF_FILL_ALPHA tints a changed line enough to find it without reading it.
DIFF_FILL_ALPHA :: f32(0.18)

color_composite :: proc(top, under: alicorn.Color) -> alicorn.Color {
	a := clamp(top.a, 0, 1)
	return alicorn.Color{top.r*a + under.r*(1-a), top.g*a + under.g*(1-a), top.b*a + under.b*(1-a), 1}
}

// readable_ink moves hue towards the theme's text colour only as far as it takes
// to read it on backdrop.
readable_ink :: proc(hue, text, backdrop: alicorn.Color, minimum := TEXT_CONTRAST_MINIMUM) -> alicorn.Color {
	ink := hue
	ink.a = 1
	STEPS :: 10
	for step in 1..=STEPS {
		if alicorn.style_color_contrast_ratio(ink, backdrop) >= minimum { return ink }
		amount := f32(step)/f32(STEPS)
		ink = color_composite(alicorn.Color{text.r, text.g, text.b, amount}, hue)
	}
	return ink
}

// readable_fill keeps a highlight as the theme drew it while ink reads on it,
// and otherwise moves it away from the ink.
readable_fill :: proc(fill, ink, under, away: alicorn.Color, minimum: f32) -> alicorn.Color {
	shown := color_composite(fill, under)
	if alicorn.style_color_contrast_ratio(ink, shown) >= minimum { return fill }
	return readable_ink(shown, away, ink, minimum)
}

diff_colors :: proc(app: ^App, ui: ^gui.UI, rt: ^alicorn.Runtime, change: Diff_Change) -> Diff_Colors {
	hue := gui.style_color(ui, .Success if change == .Added else .Danger)
	fill := hue
	fill.a = DIFF_FILL_ALPHA
	namespace := "app.scratchpad.git"
	if themed, found := alicorn.style_extension_color(rt, app.editor_theme,
		alicorn.style_extension_color_role_id(namespace, "added_fill" if change == .Added else "removed_fill")); found {
		fill = themed
	}
	backdrop := color_composite(fill, gui.style_color(ui, .Editor_Background))
	ink := readable_ink(hue, gui.style_color(ui, .Text), backdrop, text_contrast_minimum(app, rt))
	if themed, found := alicorn.style_extension_color(rt, app.editor_theme,
		alicorn.style_extension_color_role_id(namespace, "added_text" if change == .Added else "removed_text")); found {
		ink = themed
	}
	return {fill=fill, ink=ink}
}
