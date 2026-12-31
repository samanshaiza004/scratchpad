# AliKit editor and terminal feasibility

**Research record — 2026-12-31**
Baseline: Scratchpad `93f8270338d93d9958e8dafed928bb850d51f286`; Alicorn
`a5dfcc0`; vendored AliKit `856447e`.

## Decision

**Scoped GO for an AliKit editor track and a separate terminal feasibility
track. Do not rewrite Scratchpad's editor or put a terminal engine in AliKit.**

Scratchpad is a useful proving ground because it has demanding existing editor
behavior and a real Go-owned document service. The extraction boundary is
between generic interaction/presentation and application policy, not between
Odin and all existing editor code. The current editor spans about 7,600 lines
across its central model, view, rendering, input, edit, accessibility, and
Markdown files. Moving that surface wholesale would move its current coupling
into AliKit.

For the terminal, preserve the existing Go PTY experiment as process-lifecycle
work. Prove a terminal emulator and snapshot contract independently before
adding a terminal view to the workbench. The first emulator candidate should be
libghostty-vt behind a narrow Odin adapter, because that can be reused by
standalone Alicorn consumers without a Go dependency. Compare Charm's current
Go emulator `charm.land/cvt` behind the same fixture contract as a
Scratchpad-specific alternative because it fits the existing Go backend. This
is a feasibility recommendation, not an engine selection.

AliKit already has a useful package shape to follow: `palette_model` plus
`command_palette`, and `tree_model` plus `tree_view`. The tree example keeps
the caller's hierarchy and commands outside the reusable package while the
component owns stable row navigation, focus, semantics, and bounded paging.
AliKit's catalog currently lists rich editors and terminals as unavailable.
The vendored snapshot has package tests but no dedicated test script, and
Scratchpad's normal test command does not directly run those package test
directories; that test-entry-point gap should be closed before new packages
are advertised as independently supported.

## Ownership boundary

| Layer | Owns |
| --- | --- |
| Alicorn | Layout, text shaping, input routing, focus, IME infrastructure, accessibility primitives, retained rendering and wake scheduling |
| AliKit editor/view packages | Reusable selection and navigation mechanics, source-window presentation, caret/selection visuals, and configurable decorations |
| AliKit terminal view | Presentation and interaction over caller-provided terminal snapshots; it does not spawn processes or emulate VT bytes |
| Scratchpad application | Document/workspace identity, Go-owned bytes and revisions, undo/save/recovery, Caliber commands, language services, syntax providers, source-reference resolution, PTY/process lifetime, and product commands |
| Terminal emulator adapter | VT parsing, terminal modes, cell grid, scrollback, input encoding, query replies, and emulator-specific effects |

Editor and terminal data models should remain different. An editor addresses
source positions and edits a document. A terminal addresses screen cells,
terminal modes, and scrollback. They can share Alicorn's shaping, glyph,
clipboard, focus, and accessibility infrastructure without sharing document
storage, cursor semantics, undo, or a single text model.

## Scratchpad editor map

| Surface | Current locations and symbols | Reuse opportunity | Risk / application ownership |
| --- | --- | --- | --- |
| Source and view model | [`editor_model.odin`](../../frontends/alicorn/editor_model.odin): `Editor_Display_Line`, `Editor_Window`, `Editor_View_State`, `editor_project_line`, `editor_display_to_source`, `editor_source_to_display`, `editor_view_window`, `editor_window_replace_bytes` | Coordinate mapping, caret/selection state, reveal and navigation over a supplied source window | **High.** `Editor_View_State` mixes reusable presentation with zoom, folds, search, IME recovery, and source-lane bookkeeping. Do not extract the struct wholesale. |
| Description and layout | [`app_editor_view.odin`](../../frontends/alicorn/app_editor_view.odin): `build_document_editor`; [`editor_rendering.odin`](../../frontends/alicorn/editor_rendering.odin): shaped caret geometry, hit testing, wrapping | Visible-row presentation, shaped hit testing, scrolling, selection/caret drawing | **Very high.** This is the biggest UI slice and is coupled to app actions, document windows, Markdown layout, and realized geometry. Alicorn APIs should remain the only runtime dependency. |
| Keyboard and pointer | [`editor_keys.odin`](../../frontends/alicorn/editor_keys.odin); [`editor_pointer.odin`](../../frontends/alicorn/editor_pointer.odin); host wiring in [`app_host.odin`](../../frontends/alicorn/app_host.odin) | Generic movement, selection extension, pointer-to-source hit testing, focus behavior | **High.** Preserve Scratchpad-specific indentation, Markdown table Tab behavior, auto-pairing, and command precedence in its adapter. |
| Text and IME | [`editor_text_input.odin`](../../frontends/alicorn/editor_text_input.odin); `editor_text_input` commit/preedit paths | Reusable composition and text-input mechanics, if their source contract is explicit | **Very high.** IME recovery and native composition need macOS/Windows acceptance. Alicorn owns IME infrastructure; the application owns document mutation and acknowledgement. |
| Optimistic edits | [`editor_input.odin`](../../frontends/alicorn/editor_input.odin): `Editor_Edit_Intent`; [`editor_edits.odin`](../../frontends/alicorn/editor_edits.odin): apply, dispatch, reconcile, acknowledge | A narrow source adapter with revision-tagged requests and canonical acknowledgements | **Very high.** Go remains authoritative for bytes, edit history, conflict and save policy. Keep its serialized edit lane and stale-revision rejection. |
| Bounded source windows | Go [`editor/buffer.go`](../../editor/buffer.go): `Buffer.BoundedLines`, `BoundedLineChunk`; Caliber [`bridge/caliber/runtime.go`](../../bridge/caliber/runtime.go): `readVisibleLines`; Odin [`bridge/session.odin`](../../frontends/alicorn/bridge/session.odin) limits | A generic provider contract for bounded reads and revisioned replacements | **High.** Current limits are 256 lines / 64 KiB per window, 16 KiB long-line chunks, and 128 KiB edit payloads. Keep requests view-scoped and preserve document-instance/lifecycle checks. |
| Accessibility and source references | [`editor_accessibility.odin`](../../frontends/alicorn/editor_accessibility.odin); [`accessibility_source_lane.odin`](../../frontends/alicorn/accessibility_source_lane.odin); [`source_reference.odin`](../../frontends/alicorn/source_reference.odin) | Generic text-area semantics and reveal requests | **High.** The source lane pages reads but assembles a whole-document projection, so retained accessibility memory is not bounded like the visual viewport. File/workspace resolution stays in Scratchpad; screen-reader and IME behavior need native validation. |
| Language/product features | [`editor_markdown.odin`](../../frontends/alicorn/editor_markdown.odin), folding, syntax, search, and editor command paths | A provider-neutral decoration input (ranges/spans/roles) may be reusable | **Medium-high.** Tree-sitter, Markdown table semantics, task toggles, URL paste, Go canonical Enter, and workspace search remain application policy. Do not make Tree-sitter an AliKit dependency. |

The existing ownership contract is recorded in
[`docs/frontends/alicorn/EDITING.md`](../frontends/alicorn/EDITING.md): Go owns
document bytes/revisions/history; Odin owns transient presentation; Caliber
carries bounded reads, edits, and acknowledgements. `editor.ScratchEditor` and
`editor.Buffer` are the current authority. The editor extraction must preserve
that contract instead of substituting an AliKit-owned buffer.

## Recommended editor slices

| Order | Slice | Size | Behavior risk | Dependencies | Acceptance / value |
| --- | --- | --- | --- | --- | --- |
| E0 | **Write the source-adapter contract and parity inventory.** Define source-window lifetime, revision identity, replacement requests/acks, errors, reveal requests, and view-local state. | Small | Medium | None beyond existing Alicorn/Caliber boundary | Establishes what is generic before code moves. Inventory fixtures in `editor_display_test.odin`, `editor_input_test.odin`, `editor_history_test.odin`, `stale_window_test.odin`, and native IME/accessibility validation. |
| E1 | **Extract pure editor-model primitives.** Start with source/display mapping and small view-state operations over caller-provided data. | Medium | High | Ordinary Odin; no document backend | Test UTF-8, synthetic display spans, CRLF, long-line chunks, source-window edges, wrapped rows, and stale revisions. This is the lowest-cost reusable core. |
| E2 | **Build a bounded `editor_view` with an independent Notepad consumer.** Keep source bytes in the consumer; have the component request edits and consume canonical acknowledgements. | Large | Very high | Alicorn public UI/runtime APIs only | Prove the same component can serve an independent consumer and Scratchpad. Match pointer/keyboard selection, clipboard, viewport, wrapping, IME, accessibility, and existing key-to-present behavior before migrating more features. Start with an example-owned buffer; extract a standalone `text_buffer` only if a second real consumer needs it. |
| E3 | **Add a `code_editor` composition and provider-neutral decorations.** Keep language parsing outside the component. | Medium | High | No mandatory parser or Scratchpad dependency | Supply syntax spans and diagnostics as ranges/roles. Keep folding, language-aware commands, semantic zoom, Markdown tables, and Tree-sitter policy in the application unless a second consumer proves a reusable contract. |
| T0 | **Run a terminal engine/snapshot spike; then build a recorded-session `terminal_view`.** Keep terminal feasibility parallel to E0–E2. | Medium for spike; large for the view | High | Existing Go PTY module for live trials; emulator candidates isolated behind an adapter | First produce immutable copied snapshots with rows/cells, grapheme text, display width, styles, cursor, modes, and revision. Drive the view from recorded fixtures before spawning a shell. Do not describe one UI node per cell; test row/run rendering and damage coalescing. |

These are slices, not a promise to extract every existing editor capability.
Apply the two-consumer rule before making shared behavior public. A Scratchpad
integration plus a small independent app/example is the relevant proof; a
Scratchpad-only wrapper around its current Go model is not enough.
The intended proof apps are a small Notepad, a code or shader editor that
supplies its own syntax provider, and a terminal viewer that replays recorded
frames before it can launch a live shell.

### Editor parity gates

- UTF-8 byte offsets and display/source mappings preserve the defined
  projection; synthetic rows resolve through an explicit source anchor, while
  CRLF and long-line chunks retain correct source positions.
- Keyboard, pointer, wrapped-row movement, clipboard, selection, and reveal
  target the originating view and preserve independent view state.
- Optimistic edit acknowledgements can replace predicted bytes and rebase
  queued offsets; obsolete revisions and document instances cannot submit or
  install stale state.
- IME preedit/commit/recovery and accessibility actions have dedicated tests
  plus native macOS and Windows checks.
- Existing Scratchpad commands and user-visible editing behavior remain
  unchanged through migration. Save, undo, recovery, and language policy stay
  in Go/Scratchpad.

## Terminal emulator comparison

The PTY probe in [`experiments/terminal-pty`](../../experiments/terminal-pty/README.md)
proves only process I/O, resize, exit status, cancellation, and teardown. It
does not establish a VT emulator, terminal cell correctness, scrollback,
rendering, product packaging, or native Windows ConPTY runtime behavior.

| Candidate | Fit and strengths | Costs / gates | Assessment |
| --- | --- | --- | --- |
| **libghostty-vt** | C ABI; consumes VT bytes; separate render-state API exposes rows/cells/cursor and damage. Snapshot/render state separates terminal update from painting. The C ABI was declared stable with 1.0.0. | Zig version is pinned per release; use the paired source and dependency tarballs. Host calls on a handle need serialization. Data borrowed from render state must be copied before the next update. Tier 1 lists macOS 14+, Linux x86_64/aarch64, and Windows x86_64 GNU ABI; older macOS and Windows ARM are built but not upstream CI-tested. Check the minimum macOS fit, Odin linker path, Windows import library, and static SIMD dependencies. | **First feasibility candidate.** Prototype a narrow Odin adapter while Scratchpad keeps PTY/process ownership; do not make the Go binding the stable boundary. |
| **Charm `charm.land/cvt`** | Current stable Go module is v1.1.0; fits beside the Go PTY/backend. Exposes emulator cells, input encoders, modes, scrollback, damage, and a `SafeEmulator` wrapper. | Its documented `Draw` paints the full visible screen, so test/copy dirty rows yourself for the Alicorn snapshot path. Its unbuffered reply/input pipe must always be drained. Validate target TUI behavior and snapshot ownership. | **Scratchpad-backend comparator/fallback**, not an AliKit dependency. Prefer it over the deprecated `charmbracelet/x/vt` module. |
| **Alacritty terminal** | Rust `Term`/`Grid`, renderable content, cursor/modes, and partial/full row damage are available. | No C ABI; a wrapper must publish owned data across Rust/Go/Odin boundaries. Coordinate with Caliber's Rust layer and current Go PTY ownership. Published docs and the repository manifest may be on different revisions. | **Second fallback** if the Rust integration is already justified by Caliber and proves easier to package than Ghostty. |
| **libvterm** | Small C library with screen damage/move/cursor/property callbacks, cell access, keyboard encoding, and MIT license. | Upstream has no first-party binary matrix for Scratchpad's three targets; package it locally. Check its fixed per-cell codepoint capacity against combining and multi-codepoint emoji fixtures. | **Minimal-scope alternative**, not the default for a modern interactive shell without compatibility evidence. |

The official libghostty-vt packaging guide says to use matching signed source
and dependency tarballs, documents its Zig-version requirement and native
artifact layouts, and describes the ABI/versioning policy. Its render-state
guide describes a snapshot decoupled from the live terminal. The current
Charm package docs mark `v1.1.0` stable; its README documents the output/input
pipe and warns that writes can block unless replies are drained. Alacritty's
crate exposes `Term` and `Grid` but is a Rust library. The Neovim libvterm
mirror is archived; the upstream project page describes an older, standalone C
library.

Sources:

- [libghostty-vt packaging](https://github.com/ghostty-org/ghostty/blob/main/PACKAGING-LIBGHOSTTY.md)
- [libghostty-vt render state](https://lib.ghostty.org/vt/group__render.html)
- [libghostty-vt rendering guide](https://lib.ghostty.org/vt/guide-rendering.html)
- [libghostty-vt terminal API](https://lib.ghostty.org/vt/group__terminal.html)
- [Charm cvt package and versions](https://pkg.go.dev/charm.land/cvt)
- [Charm cvt README](https://github.com/charmbracelet/cvt)
- [Alacritty terminal crate](https://docs.rs/alacritty_terminal/latest/alacritty_terminal/)
- [Alacritty terminal manifest](https://github.com/alacritty/alacritty/blob/master/alacritty_terminal/Cargo.toml)
- [libvterm upstream project](https://www.leonerd.org.uk/code/libvterm/)
- [Neovim libvterm mirror README](https://github.com/neovim/libvterm/blob/nvim/README.md)

### Terminal acceptance gates

1. Feed the same deterministic protocol fixtures to each candidate: alternate
   screen, resize and reflow, cursor/modes, query/reply, title/clipboard
   effects, wide glyphs, combining sequences, emoji, paste, and keyboard input.
2. Publish copied, revisioned snapshots. No consumer may retain a pointer into
   an emulator buffer across its next update. Bound scrollback, drain every
   PTY byte, and coalesce presentation wakes while preserving all input/output
   bytes at the emulator boundary.
3. Build and package the chosen adapter on macOS, Windows, and Linux. Run
   ConPTY natively on Windows; cross-compilation is not runtime validation.
4. Replay recorded snapshots in an Alicorn/AliKit view before adding a live
   shell. Measure row damage, CPU while idle, output bursts, memory, and
   artifact size; no performance or packaging comparison has been measured in
   this research pass.

## Recommendation

Proceed with **E0 and E1**, while a separate **T0 emulator spike** first builds
a minimal Odin consumer against libghostty-vt and compares `cvt` using the same
copied-snapshot contract. If direct Odin linking or Ghostty's platform/package
requirements block the consumer, keep `cvt` as a Scratchpad-only backend option
and revisit the terminal host boundary before choosing it. Keep E2 gated on
source/IME/accessibility parity and an independent consumer. Keep the current
Go document service, Caliber protocol, PTY process management, and all
application commands in Scratchpad. Keep parsing/emulation behind a terminal
adapter. AliKit should receive only reusable model/view packages and borrowed
data/events; importing `terminal_view` must never start a shell.

This research used source inspection and upstream documentation. It did not
compile candidate libraries, run a new test suite, benchmark rendering, or
perform native IME, accessibility, ConPTY, or screen-reader acceptance.
