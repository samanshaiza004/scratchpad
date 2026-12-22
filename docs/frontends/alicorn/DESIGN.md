# Design decisions

The reusable decisions behind Scratchpad's interface. A new view should not need
a new colour, size or surface; if it does, add the decision here and to the file
that owns it.

| Decision | Where it lives |
|---|---|
| Theme colours, surfaces, materials | `themes/*.json`, `style_palette.odin` |
| Meaningful colours and readability | `design_color.odin` |
| Type scale and text-size scaling | `design.odin` |
| Selected settings page, custom control states | `settings_navigation_style.odin` |

## Type

Choose a level (`TEXT_CAPTION`, `TEXT_LABEL`, `TEXT_SMALL`, `TEXT_GROUP`,
`TEXT_STRONG`, `TEXT_TITLE`, `TEXT_HEADING`) rather than a font size.

## Text size

Alicorn scales fonts by the person's text size. It does not scale the lengths an
application states, so:

1. State no size where the content can decide it: `height=FIT` on a row or
   column, `content_height_auto` on a scroll region.
2. Pass any length that holds text through `scaled(rt, length)`: virtual row
   heights, fixed columns, adaptive breakpoints.
3. When one row can no longer hold everything, take a second row
   (`git_diff_toolbar`, the sidebar actions) or leave out what is only
   decoration.

`cut_text_test.odin` opens the main views in a usual and a narrow window, at the
default text size and at twice it, and fails on any cut-off label. Names that
come from the person (branches, commit subjects, paths) may be ellipsized.

## Colour

Views ask for a meaning (`.Danger`, `.Muted_Text`, `diff_colors`), never a
literal. A theme may name diff colours in the `app.scratchpad.git` extension
namespace (`added_fill`, `added_text`, `removed_fill`, `removed_text`);
otherwise they are derived from `success` and `danger`, and the text is moved
towards the theme's text colour until it can be read. A named `added_text` or
`removed_text` is used as written.

`contrast_test.odin` compares every painted text run with the fills beneath it,
in each built-in theme, with and without increased contrast. The minimum is
4.5:1, except Charcoal & Ink, held to 3:1 for the reason below.

### Known: themes display darker than authored

Theme files hold sRGB values. Alicorn decodes them to linear values, and its
renderers present those without encoding them again, so a colour is shown darker
than the file says. The Warm and Paper themes were written by encoding the
colours they should show, so they look as designed. Charcoal & Ink, Cool Light
and Catppuccin Mocha hold ordinary sRGB values and are shown much darker: for
example Charcoal's accent `#C3935B` appears as `#8B4A1B`. The fix belongs in
Alicorn and changes how every Alicorn application looks, so the test's lower
minimum for Charcoal stays until that is decided.

The ratio the test uses is Alicorn's `style_color_contrast_ratio`, which treats
colours as the displayed values. That matches the screen today and will need
revisiting with the fix.

## Focus

Keyboard focus uses Alicorn's focus indicator, including the outline around the
commit history list. The outline is prominent, but it is the only sign of where
the arrow keys will go.
