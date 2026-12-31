# Terminal View

`alikit:terminal_view` presents caller-owned or recorded terminal snapshots.
It renders viewport rows, supports scrollable layout and text selection, shows
cursor metadata, and reports changed rows between snapshots. It does not own a
process or interpret terminal protocol bytes.

## Boundary and data contract

The component depends on the pinned Alicorn runtime and UI only. It has no
Ghostty, cvt, Go, PTY, Caliber, or emulator dependency. The production source
closure is [`terminal_view.odin`](../terminal_view/terminal_view.odin).

T2 consumes the TVS1 envelope used by recorded T0 snapshots:

| Bytes | Value |
| --- | --- |
| 0–3 | ASCII `TVS1` |
| 4–5 | Columns, unsigned little-endian 16-bit |
| 6–7 | Rows, unsigned little-endian 16-bit |
| 8–9 | Cursor X, unsigned little-endian 16-bit |
| 10–11 | Cursor Y, unsigned little-endian 16-bit |
| 12 | Flags: bit 0 alternate screen; bit 1 cursor visible |
| 13–15 | Reserved |
| 16–19 | Scrollback row count, unsigned little-endian 32-bit |
| 20–23 | UTF-8 viewport payload byte length, unsigned little-endian 32-bit |
| 24 onward | UTF-8 viewport text, with trailing empty rows allowed to be omitted |

`decode_tvs1` checks the header, exact payload length, UTF-8 validity, and that
the represented text lines fit the declared viewport. Its `Snapshot.text` is a
borrowed view into the input bytes; keep those bytes alive and unchanged for as
long as the snapshot is used. Cursor coordinates and unknown flag bits are
preserved as reported.

TVS1 does not carry cell widths, colors, text attributes, or historical
scrollback contents. The view therefore displays ordinary shaped UTF-8 text in
stable row nodes, without claiming a terminal cell grid. It marks the cursor's
row and reports its 1-based column and row in the status line. It cannot place
an exact glyph caret at the cursor column because the snapshot has no mapping
from terminal columns to UTF-8 glyph positions. The scrollback row count is
shown as metadata; TVS1 does not provide those historical lines for rendering.

## Use

```odin
import ui "alicorn:ui"
import terminal_view "alikit:terminal_view"

snapshot, decode_error := terminal_view.decode_tvs1(recorded_bytes)
if decode_error == .None {
	_ = terminal_view.build(ctx, &app.terminal_view, snapshot,
		ui.key_string("build-log-terminal"),
		terminal_view.Options{accessible_label="Build log terminal"})
}
```

`State` is caller-owned and has no allocator or destroy step. Keep it at a
stable address while its view is active. `build` emits one keyed text node per
viewport row inside Alicorn's retained virtual list. It uses the active theme's
monospaced font and `Subtle_Surface` role to mark a visible cursor row.

The virtual list scrolls when the available layout is shorter than the
snapshot's viewport. Its one focusable `Scroll_View` handles Left/Right by one
grapheme, Up/Down by one row, Page Up/Down by ten rows, and Home/End by the
current row's text edges. Pointer drag selects text; double click selects a
word and triple click selects the logical row. Selection state is exposed as
UTF-8 byte positions in `State.selection`. The component does not edit the
snapshot or publish an editable `Text_Area` or assistive-technology text
selection action.

The row's pointer hit owner is published as a non-focusable `Group`; its child
text stays `Static_Text`. The view does not advertise row activation as a
Button action. The one focusable Scroll View owns keyboard navigation and
wheel scrolling.

Set `Options.interactive_input=true` when the application is preparing the
viewport for a live terminal input route. In that mode, the component marks its
`Scroll_View` as Alicorn's generic `text_input_target` and does not register
Left/Right/Up/Down/Page Up/Page Down/Home/End with its selection scope. Pointer
selection and drag remain enabled. The default is `false`, which preserves the
recorded viewer's arrow-key selection behavior. The consuming application still
owns text-input callbacks, key-to-terminal encoding, transport, and all
terminal-engine lifecycle; this option alone does not send input anywhere.

```odin
_ = terminal_view.build(ctx, &app.terminal_view, snapshot,
	ui.key_string("terminal-viewport"),
	terminal_view.Options{interactive_input=true})
```

TVS1 remains a text-only snapshot: it has no emulator ownership, cell colors or
attributes, terminal cell widths, or historical scrollback contents. This mode
does not make the pilot a live terminal component.

## Incremental row updates

`diff_rows(previous, next, destination)` compares same-sized viewport rows by
index and writes only changed row numbers and their new text. A dimension
change sets `full_refresh`; cursor, flags, or scrollback-count changes set
`metadata_changed`. The returned update strings borrow from `next.text`.
`build` also keys each retained text node by its viewport row, so Alicorn can
reuse unchanged rows when the caller describes a complete new snapshot.

The example replays two checked-in fixtures:

- [`frame_001.tvs`](../examples/terminal_viewer/fixtures/frame_001.tvs)
- [`frame_002.tvs`](../examples/terminal_viewer/fixtures/frame_002.tvs)
- [`terminal_viewer` consumer](../examples/terminal_viewer/main.odin)
- [`terminal_view` tests](../terminal_view/terminal_view_test.odin)

The deterministic tests cover valid and malformed TVS1 data, omitted empty
rows, row diffs and resize invalidation, cursor coordinate and row-paint
changes across recorded frames, wheel scrolling in a constrained viewport,
pointer selection over UTF-8 text, non-activating row semantics, and retained
identity/paint for unchanged rows while changed text updates in place. They
also verify the default arrow-key selection mode, the interactive generic
text-input target, key pass-through, and pointer selection while interactive
input is enabled.

Run these commands from the Scratchpad root after its pinned dependencies have
been prepared. The native-link tail below is the macOS arm64 recipe used for
this validation; use Alicorn's platform recipe on Windows or Linux. Scratchpad's
`./tools/alicorn.sh build` and `./tools/alicorn.sh test` also pass
`third_party/alicorn-kit` as the `alikit` collection to application
build/check/test commands. The frontend suite does not enumerate tests inside
vendored packages, so run the terminal package test directly as shown.

```sh
odin build third_party/alicorn-kit/examples/terminal_viewer \
  -collection:alikit=third_party/alicorn-kit \
  -collection:alicorn=.deps/alicorn \
  -collection:accesskit=.deps/alicorn/.deps/odin-accesskit \
  -collection:accesskit_c=.deps/alicorn/.deps/accesskit/accesskit-c-0.23.1/lib/macos/arm64/static \
  '-extra-linker-flags:-framework AppKit -framework Foundation -framework CoreFoundation -lc++ -L/opt/homebrew/opt/sdl3/lib' \
  -out:/tmp/scratchpad-alikit-terminal-viewer
```

Run the deterministic package tests with the same collections. Scratchpad's
general frontend test command makes this vendor collection available but does
not automatically enumerate tests in vendored packages; invoke this test target
directly when validating the pilot:

```sh
odin test third_party/alicorn-kit/terminal_view \
  -collection:alikit=third_party/alicorn-kit \
  -collection:alicorn=.deps/alicorn \
  -collection:accesskit=.deps/alicorn/.deps/odin-accesskit \
  -collection:accesskit_c=.deps/alicorn/.deps/accesskit/accesskit-c-0.23.1/lib/macos/arm64/static \
  '-extra-linker-flags:-framework AppKit -framework Foundation -framework CoreFoundation -lc++ -L/opt/homebrew/opt/sdl3/lib' \
  -out:/tmp/scratchpad-alikit-terminal-view-tests
```

The terminal-view pilot originated at AliKit commit
`2d34879cc92fa1d5cd92478a3b6d00ecc6ba3110`. That upstream revision was authored
against Alicorn `4f53bcbe5ac2f58d5bbbbfb67e9ed751503c63d2`; this Scratchpad
vendor copy was compiled and its tests run against the Alicorn revision pinned
by Scratchpad's `dependencies.lock.json` (`a5dfcc0ca1ec740ab248d8b9a76ae1ee49e70bd3`)
with Odin `dev-2026-12:709b1cf51`. The example uses recorded data only; it never
starts a shell.
