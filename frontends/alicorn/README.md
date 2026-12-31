# Scratchpad Alicorn

Alicorn is Scratchpad's supported desktop frontend. The Odin/Runa frontend owns transient interaction and presentation; the Go application remains authoritative for document bytes, commands, workspace operations, saving, conflict handling, and crash recovery. The two run in one native process through the Caliber C ABI. The latest published release is v0.2.0; the current development line and its limits are summarized in [frontend coverage](../../docs/frontends/alicorn/PARITY.md).

The E0 contract for sharing one editor implementation between caller-owned text and external revisioned documents, including the current parity gates and pre-implementation baseline, is in the [editor component contract](../../docs/frontends/alicorn/editor-component-contract.md).

Ordinary production text, buttons, and simple layout scopes use Alicorn's public `alicorn:ui` helpers; advanced retained controls continue to use the runtime API where they need exact identity, scrolling, text-input, or native behavior. See the [UI API dogfood report](../../docs/frontends/alicorn/UI-API-DOGFOOD.md) for the migration scope, before/after source counts, retained-output comparison, and validation results.

The workspace explorer uses AliKit's vendored `tree_model` and `tree_view` packages for row presentation, keyboard navigation, stable accessibility identities, and focus reveal. Scratchpad still supplies the expanded filesystem projection and owns loading, file activation, drag/drop policy, and context-menu actions. See the [Tree View integration guide](../../docs/TREE-VIEW.md).

The unreleased Git workbench uses a Scratchpad-owned recursive pane tree with
typed Editor, History, and Diff views. Alicorn supplies the retained split,
tab, focus, semantic, and drag/drop primitives; the Go backend remains the
shared owner of repository state and operations. The current frontend keeps
Editor tabs in one pane group, does not persist pane placement, and does not
yet host terminal sessions. See the [Git client guide](../../docs/GIT-CLIENT.md)
for the full scope and boundaries.

## Source map

The frontend is one Odin package. File names say what each part is
responsible for; start at the top and follow only the feature you need.

| Files | Responsibility |
|---|---|
| `main.odin` | Entry point: command line, application setup and the `gui.run` call. |
| `app_state.odin` | `App`, the application state. |
| `app_lifecycle.odin` | Backend start and stop, host callbacks, wakes and error notices. |
| `app_keys.odin`, `app_actions.odin`, `app_action_ids.odin` | Key routing, command actions and their identifiers. |
| `app_documents.odin` | Open-document lookup and command results. |
| `app_layout.odin`, `workbench*.odin`, `tabs.odin` | What the window shows: the workbench, panes and tabs. |
| `editor_model.odin`, `editor_publication.odin` | Editor view state and the source windows the backend publishes. |
| `editor_pointer.odin`, `editor_keys.odin`, `editor_text_input.odin`, `editor_clipboard.odin`, `editor_selection.odin` | Editor interaction. |
| `editor_edits.odin` | Optimistic edits and their ordered delivery to the backend. |
| `editor_rendering.odin`, `app_editor_view.odin`, `editor_accessibility*.odin` | Editor presentation and semantics. |
| `quick_open*.odin`, `command_palette.odin`, `find_search*.odin`, `git*.odin`, `settings*.odin` | One feature each. |
| `floating_window.odin` | Detached document windows. |
| `bridge/` | The boundary with the Go application, which owns documents. |

## Run

From the repository root:

```powershell
.\tools\alicorn.ps1 run
.\tools\alicorn.ps1 test
.\tools\alicorn.ps1 smoke
```

```sh
./tools/alicorn.sh run
./tools/alicorn.sh test
./tools/alicorn.sh smoke
```

The wrapper synchronizes the exact Caliber and Alicorn revisions in `dependencies.lock.json`. It requires Go 1.25.5 or newer, Odin, Rust/Cargo, and platform build tools. Windows requires 64-bit Go with cgo and 64-bit MinGW-w64 GCC, plus Odin's Windows linker/SDK prerequisites. macOS requires SDL3 (for example, `brew install sdl3`).

Scratchpad opts into Alicorn's bundled Twemoji 17.0.3 fallback for UI and
monospace text, including floating editor windows. Source Unicode strings
remain unchanged. See Alicorn's `docs/unicode-font-fallback.md` for asset
provenance, licensing, and sequence coverage.

On macOS, Scratchpad's retained document tabs share the titlebar row with AppKit's native traffic lights; application menus remain in the macOS system menu bar. Windows keeps native caption behavior and hides the permanent File/Edit/Workspace/Document/View labels. Press Alt to open the native application menu, or use its Alt+letter routes and existing command shortcuts; Ctrl+Shift+P opens the Command Palette. The sidebar and document headers belong to the same retained workspace split as their contents, so tabs follow the editor pane immediately while resizing the sidebar. The selected tab uses the active editor-paper color and a connected contour, with the paper's top material edge open at the join. Find interrupts that connection and restores the ordinary selected treatment. Alicorn resolves native-control reservations and app-declared tab, divider, and blank-drag regions from finalized layout. Linux retains its system-decorated window and separate document-tab row as an explicit visual fallback. Scratchpad owns selection, close, reorder, and detach behavior.

When Find/Replace is open over one editor pane, its header rounds only the two
exposed top corners, the editor body stays square at both joins, and the status
footer rounds only its exposed bottom corners. The geometry comes directly
from Alicorn's per-corner surface API; split panes, pinned references, and
non-editor views retain their independent rectangular surfaces. The specialized
connected titlebar-tab contour remains unchanged.

`build` creates the native artifact under `out/alicorn`. `test` runs Go/Caliber ABI checks, Odin type-checking, Alicorn bridge tests, and frontend behavior tests. `smoke` builds and launches a native window for a bounded run and checks publication, host wake, presentation, and ordered shutdown. Automated tests and package smoke cover only their stated scenarios; physical input, IME, native dialogs, clipboard, OS trash, DPI transitions, and visual behavior require platform-specific review. See [frontend coverage and validation scope](../../docs/frontends/alicorn/PARITY.md).

For development-only invalidation checks, pass `--app-mutation-diagnostics` to `build`, `test`, `smoke`, or `run`. For example, `.\tools\alicorn.ps1 test --app-mutation-diagnostics` compiles Alicorn with `-debug -define:ALICORN_APP_MUTATION_DIAGNOSTICS=true`; the option is rejected for optimized builds and packages. Scratchpad currently reports backend state/projection adoption and user selection updates; these checks verify that a changed revision schedules UI work, not that the exact affected subtree was invalidated. After building, launch `out\alicorn\scratchpad-alicorn.exe --inspector-open` to inspect the trace (F9 toggles the inspector).

## Crash diagnostics

Every build writes a separate session log under `%LOCALAPPDATA%\Scratchpad\logs`
on Windows, `~/Library/Application Support/Scratchpad/logs` on macOS, or
`$XDG_CONFIG_HOME/Scratchpad/logs` on Linux (falling back to `~/.config`). The
eight most recent session logs are retained. `SCRATCHPAD_DIAGNOSTICS_DIR` can
override the directory for an isolated reproduction. The console prints the
exact log path at launch.

Logs include the build commit, platform, process ID, stderr, and named search
editing transitions. Breadcrumbs record identities rather than document text
or search queries. A normal shutdown ends with `session.clean_exit`; a crash
can leave a log without that marker. Reopening Scratchpad creates a new file.

Odin panics and bounds failures record their location and a best-effort stack.
Development builds include debug symbols; keep the matching executable and PDB
when reporting a failure. Windows unhandled exceptions additionally record the
exception code and fault address. This is a textual crash log, not a minidump;
native macOS crash stacks remain in the operating system's DiagnosticReports.
Nothing is uploaded. For deeper host event tracing, launch with
`--diagnostic-events --capture-dir=out/diagnostics`.

`tools/alicorn.ps1 test` / `tools/alicorn.sh test` build a standalone crash probe
and verify actual panic/Windows exception termination in child processes, log
survival, and stderr restoration. The probe is a test fixture, not an app flag.

## Theme authoring

Scratchpad's Warm workbench and paper palettes are authored in `themes/scratchpad-workbench.json` and `themes/scratchpad-paper.json`; Cool Light and Charcoal & Ink are authored in `themes/scratchpad-cool-light.json` and `themes/scratchpad-charcoal-ink.json`. Charcoal & Ink adapts the retired Shirei frontend's charcoal chrome and warm ink palette for Scratchpad's editor and workbench. All palettes extend `alicorn.base` and use semantic aliases. The paper theme defines the app-specific paper-surface role and analytic paper material, while the workbench theme authors the selected Tab underline role. The document surface adds no outer padding, so the editor fills its available pane.

Choose Warm, Cool Light, or Charcoal & Ink from **View → Use … Theme**, the command palette, or **Settings → Appearance**. Scratchpad stores the choice as a small versioned JSON preference at `%LOCALAPPDATA%\\Scratchpad\\preferences.json` on Windows and `~/Library/Application Support/Scratchpad/preferences.json` on macOS (using the platform configuration directory reported by Odin). A missing, malformed, unsupported-version, or unknown-theme preference falls back to Warm. If writing the preference fails, the selected theme remains active for the current session and Scratchpad reports the save failure.

Settings also supports locally installed Alicorn color themes: select **Settings → Appearance → Import…**, choose a versioned theme JSON file, or use **Duplicate & customize…** to create a local copy and edit Editor paper, Accent, Workbench surface, or any named syntax role (comment, keyword, string, number, type, function, method, variable, constant, property, operator, punctuation, builtin, parameter, tag, or attribute). Choices preview immediately and are committed with **Done**; **Cancel** restores the previous theme. Files are discovered in `%LOCALAPPDATA%\\Scratchpad\\themes`, `~/Library/Application Support/Scratchpad/themes`, or `$XDG_CONFIG_HOME/Scratchpad/themes` (falling back to `~/.config/Scratchpad/themes`). Scratchpad compiles each selected file in a sleeping background worker over Alicorn's base plus complete Scratchpad defaults, applies the validated snapshot to open runtimes, and uses an explicit **Reload themes** action instead of polling. The app theme format and its current color-only scope are documented in [Scratchpad color themes](../../docs/THEMES.md).

The paper, Cool Light, and Charcoal & Ink themes also author the editor's code syntax palette as
`app.scratchpad.syntax.*` extension roles. The editor maps Tree-sitter semantic
kinds to those named roles; the selected Alicorn theme supplies the colors.
Modal backdrops use the `app.scratchpad.workbench.modal_backdrop` role as well,
so switching themes updates overlays with the rest of the workbench appearance.

The build, test, smoke, and run commands use Alicorn's `theme compile` command to generate static Odin data for built-in palettes before checking or building the frontend. Separately, the shipped application uses Alicorn's theme parser/compiler on a sleeping worker when a user imports or selects a local theme; it does not include the command-line theme tool. The paper surface uses its namespaced role and generated material definition, while Alicorn's core editor-background role remains available as the fallback. The tab recipe remains a sparse override of Alicorn's built-in defaults. Scratchpad does not maintain a separate theme serialization format.

From the repository root, check and explain authored tokens with:

    odin run .deps/alicorn/tools/theme -collection:alicorn=.deps/alicorn -out:out/alicorn/theme-tool.exe -- check themes/scratchpad-workbench.json
    odin run .deps/alicorn/tools/theme -collection:alicorn=.deps/alicorn -out:out/alicorn/theme-tool.exe -- explain themes/scratchpad-paper.json scratchpad.semantic.paper.surface
    odin run .deps/alicorn/tools/theme -collection:alicorn=.deps/alicorn -out:out/alicorn/theme-tool.exe -- explain themes/scratchpad-paper.json material.app.scratchpad.editor.paper
    odin run .deps/alicorn/tools/theme -collection:alicorn=.deps/alicorn -out:out/alicorn/theme-tool.exe -- explain themes/scratchpad-workbench.json recipe.button.tab

Run the same commands for either theme file; explain prints token values and alias provenance, material parameters and source location, or the authored recipe fields and source location.

## Editor typography

Settings uses separate Appearance, Editor, Workspace, and Accessibility pages.
Large windows show a category sidebar; smaller windows use a category selector.
Each page scrolls independently of the fixed header and Done action. Font and
theme changes apply immediately.

Open **Settings → Editor** to choose an installed editor font, change its
logical pixel size, or reset to bundled Atkinson Hyperlegible Mono at 16 px.
The searchable picker lists monospaced families first and also allows
proportional families for prose. Its results are virtualized; each listed name
uses the workbench font, and the selected face appears in the live Settings
preview and the editor. Fonts without an accessible compatible regular face
are reported as unavailable rather than silently substituted.

The preference shares the existing atomic `preferences.json` file with the
theme. Existing theme-only files keep their theme and gain default typography.
Font preferences store a family name and size, resolve local faces at startup,
and fall back to the bundled face when a family disappears. Failed selections
leave the last working font active. The main editor and floating document use
the same regular and optional authentic italic faces, while UI typography stays
unchanged. View → Zoom changes and persists the editor size; Reset Zoom restores
16 px without changing the family.

Windows discovery uses DirectWrite; macOS uses CoreText. Scratchpad supplies
the chosen bytes to Alicorn and resets its own wrapped-row and table-layout
measurements before rebuilding. Font files and extracted collection faces are
limited to 64 MiB. See [font implementation and validation](../../docs/frontends/alicorn/EDITOR-FONTS.md)
for platform coverage and current limitations.

## Included behavior

Alicorn provides native File/Workspace/Edit/View menus; reorderable document tabs and tab drag-and-drop; dirty-close decisions and deferred app shutdown with Save All / Discard All / Cancel; saved-session restoration with per-document editor positions and recent workspaces; a virtualized workspace tree with search, quick open, create, rename, move, OS trash, and file/directory drag-and-drop; current-file Find/Replace and Go to Line; clipboard, undo/redo, IME composition, recovery, conflict resolution, and Save As; a command palette; live Markdown typography and editing commands; Tree-sitter syntax highlighting for Go, TypeScript, and TSX; table navigation/formatting; prose and cell-aware table wrapping; and per-document wrap override.

PNG and QOI files open in normal read-only document tabs, including workspace previews, Quick Open, recent files, session restoration, and reopening a closed tab. The viewer provides Fit, 100% (one source pixel per physical pixel), zoom buttons/shortcuts, and two-axis wheel/scrollbar panning. Zoom preserves the image point at the viewport center. Zoom and pan are retained per open image tab; external file changes replace the image safely. Classification reads only the header. A single worker reads and decodes the latest requested image, discards superseded revisions, and wakes the UI on completion; finished pixels are adopted without a second decode or copy. Encoded input is limited to 128 MiB and decoded pixels to 64 MiB with a 16,384-pixel dimension limit. Invalid or unsupported files show a contextual preview message. Recoverable application errors use persistent dismissible notices above the workspace without shifting its layout.

The editor reads a bounded source window, maps displayed bytes back to source offsets, and keeps edits optimistic while Go remains authoritative. Markdown meaning comes from the Go projection; the frontend renders transported ranges and does not parse Markdown.

Scratchpad installs its bundled Atkinson UI and monospace faces through Alicorn's public application font API, then registers the available platform UI fallback from disk. The empty-editor state uses a small app-owned PNG mark; switching between light and dark themes replaces its Runtime image handle and defers release of the old handle until a later build callback, after the replacement presentation has completed. The native host owns GPU textures and rebuilds them from Runtime-owned decoded pixels. Consumer packages include both Atkinson OFL notices in their release manifest.

## Current scope

The frontend includes source-connected Full, Focus, Skim, and Overview views; local source folding; semantic selection; pinned ranges; editable workspace Search; task, symbol, heading, and link navigation; session restoration; editor font controls; persisted themes; and PNG/QOI previews. These capabilities shipped in v0.2.0. See [semantic zoom and folding](../../docs/SEMANTIC_VIEWS.md) for the interaction contract and [frontend coverage](../../docs/frontends/alicorn/PARITY.md) for known limits. The [roadmap](../../docs/PLAN.md) describes current post-release development.

The retired Shirei and GPUI source is preserved at Git ref `archive/pre-v0.1.0-frontends`; it is no longer an active build target.


## Floating documents

Drag a text-document tab vertically at least 24 logical pixels beyond its tab
track, then release to open it in a compact floating editor. Horizontal movement
reorders tabs while the preview stays magnetized to the track; returning within
8 logical pixels reattaches it. Tear-off depends on this breakout, not the window
edge. The document remains in the shared authoritative workspace, but its tab
and editor view move to the child window. The floating editor has an independent
Alicorn Runtime, source-window reader, and accessibility reader; edits still flow
through Scratchpad's shared serial edit lane. Use **Return to tabs** (or close the
floating window) to put the document back in the primary tab strip. **On top**
is an optional native window setting. Only text-document tabs can be detached;
image previews and unsupported-file tabs remain in the primary window.

Detaching promotes a preview to a regular document and selects the next primary
tab, or the preceding tab when detaching the last one. On Windows, document
metadata, Save, On top, Return to tabs, and native caption controls share one
workbench-themed title bar. Context menus and persistent operation notices
use the selected workbench theme.

## Durable UI restoration

Clean sessions also retain the focused workspace-tree path and tree scroll, or
the editor focus area. These fields are stored in the current version-2 session
through Go's atomic persistence; version-1 sessions migrate in memory. Alicorn
node IDs and restore tokens never enter that file. Startup expands only the focused
path's ancestors and restores through a fresh tree owner; deleted or hidden paths
fall back to the editor (or tree owner when no document exists). A virtualized
focus target remains logical until its row is described. Last-minute split and
tree-scroll input is captured at shutdown even without another description.

The Find query dogfoods Alicorn's `Text_Field_Buffer` and `text_field_controlled`
API. Its allocator is retained with the application and released at shutdown;
closing Find preserves the query. Committed input refreshes matches after adoption,
then requests an explicit final description. IME preedit remains transient.
Unmodified, non-repeating Enter uses the field's one-shot submit response to move
to the next match; F3/Shift+F3 and Escape keep their existing navigation behavior.
The frontend tests exercise this path against the actual Go backend, including
preedit, commit, submit, programmatic replacement, reopen, source invariance,
and allocator cleanup. Native smoke covers launch and shutdown; physical IME
composition and mixed-DPI pointer behavior require platform-specific
verification. See the validation index for scoped evidence.
