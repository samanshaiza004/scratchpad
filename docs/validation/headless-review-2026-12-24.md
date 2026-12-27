# Headless review, 24 December 2026

Nine agents each reviewed one feature of `6666a1b` without a window, for an
[experiment in Alicorn](https://github.com/Carnival-Science/Alicorn/blob/master/docs/research/headless-agent-evaluation.md).
Seven of their copies had a defect planted in them, which this list leaves out.
What remains was reported against Scratchpad's own code.

## Confirmed

Reproduced with a separate program on an unmodified copy, on macOS, without a window.

Eleven were fixed on 26 December, each with a test that failed before it, in
[`headless_review_test.odin`](../../frontends/alicorn/headless_review_test.odin) and
[`recovery_test.go`](../../bridge/caliber/recovery_test.go). The two marked * are
fixed by the `searchable-lists` branch instead.

| Feature | What happens |
|---|---|
| Find | **Typing in the document while Find is open overwrites matches.** After each edit is acknowledged the selection jumps to a match and the next letter replaces it. With `cat` in Find, `XYZ` typed at the end of line 1 was saved as `oneX`, `Y two`, `Z three`. `find_refresh_if_needed` applies the active match after every new revision. |
| Closing | **Discard All does not discard.** With recovery on, the next start reopens the document as modified, holding the discarded text. |
| Find | Closing Find after Replace All shortened the document leaves the caret past its end. Typed text is held and the document cannot be saved until it is copied or discarded. |
| Go to Line | A line outside the loaded part of a long file is never reached. The status bar says "Ln 1000" while the view and the caret stay at the top. |
| Opening, Save As | Opening a file from Quick Open while another document is showing, or saving under a new name, moves the keyboard to "Wrap: Auto" in the status bar. Save As also puts the caret at the start. |
| Opening | Open File leaves nothing focused, so typing goes nowhere until a click. |
| Replace | Replace never moves on when the replacement contains the search text: `cat` to `concat`, three times, gives `conconconcat`. |
| Command palette * | Typing keeps the earlier command highlighted. Return after "new file" opens the Open File panel. |
| Command palette | Rename, Move and Move to Trash are offered and then report that they are not available. |
| Command palette | The zoom commands, Go to Workspace and Open Recent Workspace are missing. |
| Go to Line | It opens on top of Quick Open, and both stay open. Quick Open does the same to Go to Symbol. |
| Quick Open * | Typing after scrolling leaves the selected first result out of view. |
| Quick Open | `übersicht` does not find `Übersicht.md`. |

## Reported by two or more agents, not reproduced separately

- Save As leaves the new file out of the sidebar and Quick Open until a refresh.
- Quick Open retries for ever, showing "Indexing workspace paths…", when the
  workspace cannot be listed. One unreadable folder is enough.
- Quick Open's index also stops at 128 KiB of paths, and then says "index capped at
  5,000 files".
- After Quick Open closes, or when nothing matches, the accessibility tree still
  lists its old results.
- Find: matches after the first 1,000 cannot be reached; results are not announced; it is in no menu and not in the
  palette; long messages push the Replace field to nothing.
- Prompts have no dialog role or name, and sit against the top edge of the window.

## Reported once, not reproduced

- **Settings:** accessibility choices are not saved, though
  [PARITY.md](../frontends/alicorn/PARITY.md) says they are; pages cannot be scrolled
  from the keyboard; the font picker can apply another font than the first match
  (`editor_font_picker.odin` swaps the value and the index); the customize dialog
  overflows its panel; errors stay hidden until Settings closes; the font list is
  unsorted on macOS; Reload themes ignores edits to the theme in use.
- **Closing:** when Save All fails, nothing says so until the prompt is canceled.
- **Save As:** in a detached window
  Cmd+Shift+S saves the main window's document, and the conflict banner's "Save As…"
  does nothing; the Replace prompt hides the end of a long path; the language does not
  follow the new extension.
- **Go to Line:** an error pushes the buttons out of the dialog; it opens in the main
  window when asked for in a detached one.
- **Command palette:** the highlighted command is not exposed to assistive
  technology.
- **Replace:** Return while composing text in the Replace field replaces the match.
- **Find:** typing a query letter by letter moves past the first match.
- **Quick Open:** partial paths match nothing in deep folders; long paths lose the file
  name.
