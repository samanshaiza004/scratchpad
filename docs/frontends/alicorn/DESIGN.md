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

Linux has no custom title bar, so tabs and workspace tools get rows of their own
(`CUSTOM_TITLEBAR`). `alicorn-dev test` runs the suite with both layouts.

## Colour

Views ask for a meaning (`.Danger`, `.Muted_Text`, `diff_colors`), never a
literal. A theme may name diff colours in the `app.scratchpad.git` extension
namespace (`added_fill`, `added_text`, `removed_fill`, `removed_text`);
otherwise they are derived from `success` and `danger`, and the text is moved
towards the theme's text colour until it can be read. A named `added_text` or
`removed_text` is used as written.

`contrast_test.odin` compares every painted text run with the fills beneath it,
in each built-in theme, with and without increased contrast. The minimum is
4.5:1 in all of them.

Theme files show the colours written in them: a `srgb` value there, a hex code
in a design tool and `ui.rgb` in code all give the same pixel.

## Emphasis

One thing in a group is at full strength and the rest is `.Muted_Text`: the tab in
front, the caret's line number, the title of an empty view. Muted text must still
reach 4.5:1 on every surface it is used on, including the status bar.

An empty view is one centred column: picture, title, one muted sentence, the
action, then its shortcut. Use `centered_text`; plain text fills the column and
starts at its left edge.

## Rows

AliKit's tree rows paint nothing, so `workspace_tree_row_hook` draws them. An
accent tint is the selection, a faint tint is the pointer, and an outline is the
keyboard's row while the tree has focus. The open document's name is in the accent
colour whether or not its row is selected.

## Motion

`scratchpad_theme_register` gives every theme the same easing for filled
buttons: 90 ms on hover, none on press. Alicorn eases only opaque fills whose text
colour stays the same, so quiet buttons, tabs and tree rows still change at once. Panels and menus appear at once. Alicorn's reveal motion is
only for content without controls, and a panel you are about to type in should not
make you wait.

## Focus

Keyboard focus uses Alicorn's focus indicator, including the outline around the
commit history list. The outline is prominent, but it is the only sign of where
the arrow keys will go.
