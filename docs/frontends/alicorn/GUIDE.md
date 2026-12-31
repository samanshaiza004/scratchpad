# Building a desktop application with Alicorn

A tour of Scratchpad's native frontend, for someone about to write an Alicorn
application of their own. Each chapter says how one problem is solved here and
where to read the code and its tests. Alicorn's own
[guide](https://github.com/Carnival-Science/Alicorn/blob/master/docs/guide.md)
and
[reference](https://github.com/Carnival-Science/Alicorn/blob/master/docs/reference.md)
describe the API itself.

Paths are under [`frontends/alicorn`](../../../frontends/alicorn). The revision
of Alicorn this describes is in
[`dependencies.lock.json`](../../../dependencies.lock.json).

1. [Starting the application](#1-starting-the-application)
2. [Composing the workbench](#2-composing-the-workbench)
3. [Managing state](#3-managing-state)
4. [Building a feature: Quick Open](#4-building-a-feature-quick-open)
5. [Styling](#5-styling)
6. [Large collections](#6-large-collections)
7. [Building an editor](#7-building-an-editor)
8. [Working asynchronously](#8-working-asynchronously)
9. [Multiple windows](#9-multiple-windows)
10. [Accessibility](#10-accessibility)
11. [Testing and diagnostics](#11-testing-and-diagnostics)
12. [Packaging](#12-packaging)
13. [Experimental terminal](#13-experimental-terminal)

## Where to look for a capability

| To learn | Read |
|---|---|
| Initialization and shutdown | [`app_host.odin`](../../../frontends/alicorn/app_host.odin), [`app_lifecycle.odin`](../../../frontends/alicorn/app_lifecycle.odin) |
| Responsive layout | [`git_sidebar.odin`](../../../frontends/alicorn/git_sidebar.odin), [`git_diff.odin`](../../../frontends/alicorn/git_diff.odin) |
| Virtualization | [`quick_open_view.odin`](../../../frontends/alicorn/quick_open_view.odin), [`git_history.odin`](../../../frontends/alicorn/git_history.odin) |
| Keyboard navigation | [`command_palette.odin`](../../../frontends/alicorn/command_palette.odin), [`app_keys.odin`](../../../frontends/alicorn/app_keys.odin) |
| A modal surface | [`quick_open_view.odin`](../../../frontends/alicorn/quick_open_view.odin) |
| Theming | [`settings_surface.odin`](../../../frontends/alicorn/settings_surface.odin), [`style_palette.odin`](../../../frontends/alicorn/style_palette.odin) |
| Custom painting | [`git_dag.odin`](../../../frontends/alicorn/git_dag.odin), [`editor_rendering.odin`](../../../frontends/alicorn/editor_rendering.odin) |
| Accessibility | [`access.odin`](../../../frontends/alicorn/access.odin), [`editor_accessibility.odin`](../../../frontends/alicorn/editor_accessibility.odin) |
| Multiple windows | [`floating_window.odin`](../../../frontends/alicorn/floating_window.odin) |
| Background work | [`quick_open_index.odin`](../../../frontends/alicorn/quick_open_index.odin), [`image_preview_lane.odin`](../../../frontends/alicorn/image_preview_lane.odin) |
| Testing | [`access_test.odin`](../../../frontends/alicorn/access_test.odin), [`contrast_test.odin`](../../../frontends/alicorn/contrast_test.odin) |
| Diagnostics | [`editor_row_trace.odin`](../../../frontends/alicorn/editor_row_trace.odin) |

## 1. Starting the application

`main` in [`main.odin`](../../../frontends/alicorn/main.odin) reads the
environment into one `App` value, then `run_scratchpad_application` in
[`app_host.odin`](../../../frontends/alicorn/app_host.odin) hands it to a host.
Alicorn owns the window, the event loop and painting; the application supplies
procedures.

- `on_initialize` runs once per runtime: fonts and images are loaded here
  (`scratchpad_application_initialize`).
- `on_start` starts the backend and its workers. Each keeps the waker from
  `ui.waker(window)`, so it can wake the interface when it has something.
- `on_stop` shuts down in order: workers join, pending edits drain, the session
  is saved, then memory is released (`application_stop`, `stop_backend`).

`scratchpad_program` gathers them into one `ui.Program`. `webgpu.run`, the only
renderer Scratchpad has (see [WEBGPU-RENDERER.md](WEBGPU-RENDERER.md)), opens it
in the native window and the tests open the same value, so register a callback
there and nowhere else. The floating window has its own program.

Callbacks take a `ui.Application_Context`: the window they belong to. Ask it for
host work (`ui.quit`, `ui.open_file_dialog`, `ui.clipboard_get`,
`ui.schedule_after`) rather than storing a service. A view takes `app` and `ui`;
it reaches the runtime with `ui.runtime_of(ui)` only for the calls listed in
[RUNTIME-API.md](RUNTIME-API.md). Do not add a runtime parameter beside a `ui`.

Alicorn describes a window again after every
interaction it consumed and after every wake, timer, dialog result and deferred
close request. A description that changes nothing draws no frame.

So a handler changes state and returns. Do not call `alicorn.invalidate_root`
from one. The calls that remain cover what no policy does:

| State changed by | Where |
| --- | --- |
| Work that runs after a frame | `frame_deferred_action_run`, `workspace_search_transition_after_frame`, `editor_focus_cue_after_frame`, `pinned_after_frame`, the scene fixture |
| A drag, pointer movement or the wheel | `application_drag`, the sidebar resize in `application_pointer`, the two selection drags, `semantic_zoom_scroll_capture` |
| The other window | `application_wake`, `set_error`, editor zoom, themes, opening and closing the floating window |
| Measuring or loading text while describing | folded, zoomed and pinned source |

[`screen_currency_test.odin`](../../../frontends/alicorn/screen_currency_test.odin)
walks commands, controls and pointer gestures and fails when describing once more
would change the screen. Add a step there when you add a surface.

A command chosen while describing waits for the frame to finish. The command
decides this itself (`frame_defer_if_describing`), so its callers do not. The
queue is ordered. It drops a request only when it repeats the newest one and is
listed in `deferred_action_coalesces`, and it shows an error when it is full.

Describing has to be safe to repeat. A description that starts backend work must
remember that it did, whatever the answer: the answer wakes the application, and
a wake describes again. See `projection_sidebar_prepare`.

Checked by the clean and recovery runs of `alicorn.ps1 smoke`, and by
[`structural_view_test.odin`](../../../frontends/alicorn/structural_view_test.odin)
(opening a view returns to idle).

## 2. Composing the workbench

`scratchpad_render` in
[`app_layout.odin`](../../../frontends/alicorn/app_layout.odin) has three steps
worth copying:

1. **Prepare.** Work the description depends on, without reading the frame being
   built.
2. **Describe.** State in, widgets out.
3. **After the frame.** Anything that needs the finished layout: focus, scroll
   position, geometry. Registered with `gui.after_frame`.

Modals and menus are described separately in `render_overlays`, above
everything else.

The workbench itself is data: windows, groups, splits and views in
[`workbench.odin`](../../../frontends/alicorn/workbench.odin), which knows
nothing about drawing. [`workbench_layout.odin`](../../../frontends/alicorn/workbench_layout.odin)
turns it into panes and tab strips.

A container has two forms. `if gui.row(ui) { ... }` and `if gui.layout(...)`
close at the end of the block they are written in, so call them in the block
that describes the children. A procedure that opens a container for someone else
uses `gui.layout_begin` with `defer gui.layout_end`. Wrapping the short form in
a helper compiles and lays out wrongly.

Tests: [`workbench_view_test.odin`](../../../frontends/alicorn/workbench_view_test.odin),
[`app_frame_test.odin`](../../../frontends/alicorn/app_frame_test.odin).

## 3. Managing state

Each piece of state has one owner.

| State | Owner | Lives in |
|---|---|---|
| Documents, saving, recovery, Git, search | Go backend | read through `app.backend.state` |
| Workspace, tabs, which document is active | application session | backend state and `app.workbench_model` |
| Selection, viewport, uncommitted typing | view | `app.editor_views`, one per document |
| Query text, open surfaces, list selection | feature | a struct per feature, such as `app.quick_open` |
| Hover, focus, layout, scroll mechanics | Alicorn | asked for by node identity |

The frontend never edits its copy of a document's metadata. It sends a command
and adopts the next publication.

**Changing state from a description.** A button reports its click while the
description is running, and the description may still be reading what the click
would change. Small local state (a selection, a toggle) is changed at once.
A command that replaces backend state, or frees something on screen, starts with
`frame_defer_if_describing` and returns when it is true. Its callers just call
it. There are two queues:

- the frame queue runs after this frame, and copies the command's arguments;
- `deferred_action_enqueue` runs after pending editor edits are acknowledged, so
  a command cannot overtake typing.

A new state-replacing command needs that first line. The harness tests fail when
state is replaced during a description.

Both are in [`app_deferred.odin`](../../../frontends/alicorn/app_deferred.odin).

Rules this frontend has been audited against:

- Nothing from `context.temp_allocator` is kept past the frame.
- A result that arrives late is checked against what asked for it (chapter 8).
- Closing an overlay returns focus where it was (chapter 10).
- Describing a document queues no edit, including Markdown task boxes.
- State that differs per window is swapped in while that window is described
  (chapter 9).

## 4. Building a feature: Quick Open

One feature from keypress to opened file. It is small enough to read whole:
[`quick_open.odin`](../../../frontends/alicorn/quick_open.odin) (actions),
[`quick_open_index.odin`](../../../frontends/alicorn/quick_open_index.odin) (data),
[`quick_open_match.odin`](../../../frontends/alicorn/quick_open_match.odin) (ranking),
[`quick_open_view.odin`](../../../frontends/alicorn/quick_open_view.odin) (description).

1. **Command.** The shortcut and the File menu item both resolve to one action,
   so there is one way in: `quick_open_open_surface`.
2. **Open.** It remembers the focused node, clears the query and asks for the
   file index.
3. **Index.** The listing runs on a worker. The panel shows "Indexing workspace
   paths…" until a wake delivers it.
4. **Rank.** `quick_open_results_get` scores paths and keeps the answer until the
   query or the index changes. The view, the arrow keys and Return all read the
   same list.
5. **Describe.** A modal, a heading, a text field, a virtual list and a footer.
   The panel claims Escape, Return and the arrows through an interaction scope,
   so they work while the field has focus.
6. **Execute.** A click happens during the description, so opening is scheduled
   for after the frame. A key handled outside a description opens at once.
7. **Close.** The result array is kept until the frame ends, and focus goes back
   after the modal has left.

The match and filter procedures are pure, so most of
[`quick_open_test.odin`](../../../frontends/alicorn/quick_open_test.odin) needs no
window.

## 5. Styling

Views ask for meaning, not colour. `gui.style_color(ui, .Surface)`, button
variants and surface roles resolve against the current theme.

- Themes are JSON in [`themes`](../../../themes), compiled to
  Odin by the build. Do not edit the `*_generated.odin` files.
- [`design.odin`](../../../frontends/alicorn/design.odin) holds the type scale
  and the rule for sizes that hold text: let a container measure its content, and
  pass any number you must state through `scaled`.
- [`design_color.odin`](../../../frontends/alicorn/design_color.odin) picks
  readable ink where a hue is used for text or behind it.

[DESIGN.md](DESIGN.md) records the decisions, including a known difference
between authored and displayed colours.

Tests: [`contrast_test.odin`](../../../frontends/alicorn/contrast_test.odin)
measures what would be painted, in every built-in theme, with and without
increased contrast.
[`cut_text_test.odin`](../../../frontends/alicorn/cut_text_test.odin) does the
same for text that no longer fits, at 100% and 200%.

## 6. Large collections

Describe the rows in view and no others. `gui.virtual_list_begin` takes a count
and a row height and returns the range to describe; see
[`quick_open_view.odin`](../../../frontends/alicorn/quick_open_view.odin) for the
smallest example.

- Key each row by what it is (a path, a commit hash), not by its index, so it
  keeps identity, focus and animation when the list is reordered.
- To keep a selection visible, call `alicorn.virtual_list_ensure_visible`.
- Publish the collection's full length and selection with
  `alicorn.semantic_collection_begin`, because assistive technology cannot count
  rows that were never described.

Trees add expansion and lazy loading:
[`workspace_tree.odin`](../../../frontends/alicorn/workspace_tree.odin). A list
whose rows are also drawn as a graph:
[`git_history.odin`](../../../frontends/alicorn/git_history.odin) with
[`git_dag.odin`](../../../frontends/alicorn/git_dag.odin).

## 7. Building an editor

The hardest part of this frontend, and the one to read last.
[EDITING.md](EDITING.md) specifies the behavior.

- Go owns the text. The frontend holds a bounded window around the viewport, so
  a large file costs what is on screen.
- What is painted is not byte for byte what is stored (tabs, Markdown, control
  characters). [`editor_model.odin`](../../../frontends/alicorn/editor_model.odin)
  maps positions both ways; every caret and selection goes through it.
- Typing is applied locally at once and sent on a serial worker. An
  acknowledgement confirms or repairs it
  ([`editor_edits.odin`](../../../frontends/alicorn/editor_edits.odin)).
- Input methods have their own path
  ([`editor_text_input.odin`](../../../frontends/alicorn/editor_text_input.odin)):
  composition is not an edit until it commits.

Tests: [`editor_input_test.odin`](../../../frontends/alicorn/editor_input_test.odin),
[`stale_window_test.odin`](../../../frontends/alicorn/stale_window_test.odin),
[`editor_history_test.odin`](../../../frontends/alicorn/editor_history_test.odin).

## 8. Working asynchronously

The interface thread never waits for disk, Git or the backend's slower work.
Each kind of work has a lane: one worker thread, a request, a result, and the
waker.

```
request(identity) -> worker -> wake -> take result -> still wanted? -> adopt -> describe
```

The step to copy is "still wanted?". `quick_open_take_completion` drops a result
whose generation or workspace is no longer current. The image preview, visible
window, accessibility source and directory browser lanes check in the same way.

A wake describes the window again, so an adopted result reaches the screen without
a call to `alicorn.invalidate_root`. Wake only for a result: each wake costs a
description. `application_wake` in
[`app_lifecycle.odin`](../../../frontends/alicorn/app_lifecycle.odin) is the one
place results are collected.

Tests: [`image_preview_lane_test.odin`](../../../frontends/alicorn/image_preview_lane_test.odin)
(superseded results, cancellation, shutdown without polling).

## 9. Multiple windows

[`floating_window.odin`](../../../frontends/alicorn/floating_window.odin)
detaches an editor into its own window. `gui.open_window` takes its own render
and callbacks, and the new window has its own runtime: node identities, fonts,
materials and theme handles are not shared.

Both windows use one `App` and one backend. Editor code reads window-specific
fields from `App`, so `floating_editor_scope_enter` swaps the floating window's
values in and `floating_editor_scope_leave` puts the main window's back. That
lets one editor serve both. If you design from nothing, passing a window context
to the view is simpler to reason about.

Register fonts and themes again in the new window's `on_initialize`, and handle
the window failing to open.

Tests: [`floating_window_test.odin`](../../../frontends/alicorn/floating_window_test.odin),
[`tab_detach_test.odin`](../../../frontends/alicorn/tab_detach_test.odin).

## 10. Accessibility

Alicorn publishes buttons, fields and text without being asked. The application
has to supply what it cannot know.

- **Names.** A label that is a symbol, or repeats on every row, needs a spoken
  name: `button_named` in
  [`access.odin`](../../../frontends/alicorn/access.odin).
- **Meaning carried by colour.** Diff lines are read as added, removed or
  unchanged.
- **Virtual lists.** Publish the collection (chapter 6).
- **Focus.** Remember it when an overlay opens. Restore it after the frame in
  which the overlay is gone: a modal still on screen refuses the focus, which is
  what `focus_return` waits for.
- **Preferences.** Follow the text size and contrast the host reports
  (chapter 5).
- **Custom surfaces.** An editor drawn by the application must describe its own
  text and selection; see
  [`editor_accessibility.odin`](../../../frontends/alicorn/editor_accessibility.odin).

Not established here: how Narrator and VoiceOver read these in practice, and
input method behavior at fractional display scales. The command palette comes
from a vendored kit and has not been given collection semantics.

Tests: [`access_test.odin`](../../../frontends/alicorn/access_test.odin),
[`editor_accessibility_test.odin`](../../../frontends/alicorn/editor_accessibility_test.odin).

## 11. Testing and diagnostics

`testui` runs the real runtime and the real render procedure with no window: send
input, step a frame, find by label or text, inspect semantics and paint
commands. [`access_test.odin`](../../../frontends/alicorn/access_test.odin) is a
short example. [VALIDATION.md](VALIDATION.md) describes the layers above that,
up to screenshots read back from the GPU.

`app_harness_open` opens `scratchpad_program` with the real backend. Every turn
fails if describing once more would change the screen. That check describes an
extra time, so a test that counts descriptions passes `check_stale=false` and
says why; nothing else should.

To investigate a running application:

- `--diagnostics` writes a bundle of metrics, the node tree and a screenshot;
  `--capture-after=N` and `--capture-dir=PATH` control it.
- `python tools/measure_frontend.py` measures launch, typing, paging, memory and
  idle use of a build from outside the process (Windows).
- `python tools/measure_latency.py` measures the time from a key to the frame
  that shows it, wheel scrolling and idle CPU of a release build (Windows). See
  the [baseline](../../research/release-performance-baseline.md).
- `SCRATCHPAD_EDITOR_ROW_TRACE_PATH` records which editor rows changed and why
  ([`editor_row_trace.odin`](../../../frontends/alicorn/editor_row_trace.odin)).

## 12. Packaging

`.\tools\alicorn.ps1 build --release` produces the application and its backend
in `out/alicorn`. `.\tools\alicorn.ps1 package` assembles the distributable,
with third-party licenses and a record of the source revisions used
([`package.go`](../../../cmd/alicorn-dev/package.go),
[`package_test.go`](../../../cmd/alicorn-dev/package_test.go)). Dependencies are
pinned by revision in
[`dependencies.lock.json`](../../../dependencies.lock.json), and the build
refuses any other unless told to allow it.

## 13. Experimental terminal

On macOS, `./tools/alicorn.sh run --terminal` builds the optional Ghostty
adapter and PTY worker. Add `--workspace PATH` to choose the initial shell
directory. The normal build remains free of the terminal dependency. In
Scratchpad, choose **Open Terminal** on the empty editor screen or **View → Open
Terminal**, then choose **Start Shell**; opening the pane alone does not start a
process. Closing the terminal view or the application stops the worker and
shell.

This first viewer uses the pilot's bounded TVS1 text snapshot. It handles basic
keyboard input, paste, viewport selection and copy, shell exit/restart, and
pane resizing. It processes output while hidden without asking Alicorn to draw
frames. TVS1 does not yet carry per-cell colors or attributes, wide-cell
metadata, or historical scrollback text, so this is a live terminal pilot and
not full terminal visual parity. The PTY/Ghostty build path currently targets
macOS only.
