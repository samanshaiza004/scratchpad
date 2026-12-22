package main

import alicorn "alicorn:runtime"

// Sizes that hold text.
//
// Prefer not to state one: a Row or Column with a FIT height measures its
// content, and a button inside a FIT-width row is as wide as its label. Where a
// size has to be a number (virtual rows, adaptive bars, fixed columns), pass it
// through scaled so that it grows with the reader's text size.

FIT :: alicorn.LAYOUT_SIZE_FIT_CONTENT

// text_scale is the text size the host reports for this person, 1 by default.
text_scale :: proc(rt: ^alicorn.Runtime) -> f32 {
	observation := alicorn.style_root_accessibility_observation_get(rt)
	if observation.text_scale_known && observation.text_scale > 0 { return observation.text_scale }
	return 1
}

// scaled is a length authored at the default text size.
scaled :: proc(rt: ^alicorn.Runtime, length: f32) -> f32 {
	return length * text_scale(rt)
}

// The type scale. Views choose a level rather than a size.
TEXT_CAPTION :: alicorn.Text_Style{font_size=11, overflow=.Ellipsis}
TEXT_LABEL   :: alicorn.Text_Style{font_size=11, font_weight=alicorn.FONT_WEIGHT_MEDIUM, overflow=.Ellipsis}
TEXT_SMALL   :: alicorn.Text_Style{font_size=12, overflow=.Ellipsis}
TEXT_GROUP   :: alicorn.Text_Style{font_size=12, font_weight=alicorn.FONT_WEIGHT_SEMIBOLD, overflow=.Ellipsis}
TEXT_STRONG  :: alicorn.Text_Style{font_size=13, font_weight=alicorn.FONT_WEIGHT_MEDIUM, overflow=.Ellipsis}
TEXT_TITLE   :: alicorn.Text_Style{font_size=17, font_weight=alicorn.FONT_WEIGHT_SEMIBOLD, overflow=.Ellipsis}
TEXT_HEADING :: alicorn.Text_Style{font_size=20, font_weight=alicorn.FONT_WEIGHT_SEMIBOLD, overflow=.Ellipsis}
