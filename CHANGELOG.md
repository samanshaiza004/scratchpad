# Changelog

Notable changes to Scratchpad are collected here. The latest published release
is [v0.2.0](https://github.com/samanshaiza004/scratchpad/releases/tag/v0.2.0).
The Unreleased section tracks changes after v0.2.0. Merge commits and duplicate
integration commits are represented by their resulting changes, not repeated
as separate entries.

## [Unreleased]

### Changed
- Scratchpad has a new look. Documents sit on a rounded sheet joined to their
  tab, over a quieter desk that holds the sidebar. Controls, fields, menus and
  dialogs share one set of rows, fields, spacing and type sizes, in every theme
  and surface treatment.
- The terminal belongs to its tab like a document: it takes the editor theme's
  paper, ink and colours, the editor's font and text size, and an inset. Its bar
  names the shell and folder, with Restart Shell and End Shell at the far end. A
  shell starts when a terminal is first opened, no longer when Scratchpad starts.
  Prompt symbols such as `➜` that the editor font lacks are drawn on macOS.
- The command palette, Quick Open, the symbol picker and the font picker share
  one search field, one row and one footer. Empty search fields say what they
  search.
- The Git sidebar shows each file on one line with its status, and stages or
  unstages it with a + or − button. The commit form stays at the bottom. History
  puts a commit's subject above its hash, author and refs.
- Settings and dialogs are sized to what they hold.
- A file that is still loading shows blank lines instead of "Loading line".
- The main window is described again after every interaction it handles and every
  background result, so a change no longer depends on each callback asking for an
  update. A description that changes nothing draws nothing. The floating window
  now works the same way.
- Scratchpad draws only with WebGPU. The SDL_GPU renderer, `--renderer` and
  `SCRATCHPAD_RENDERER` are gone; SDL3 still opens windows and handles input.
  `--backend=d3d12` or `--backend=vulkan` picks the graphics API on Windows. See
  [WEBGPU-RENDERER.md](docs/frontends/alicorn/WEBGPU-RENDERER.md) for how the two
  compared.
- Files in the explorer show which row is selected, under the pointer, and where
  the arrow keys will go. Selection follows the document you bring to the front.
  Folders have a chevron again and nested rows are indented further.
- The empty editor is one centred group. Tabs that are not in front are muted, so
  are line numbers except the caret's, and the status bar writes language names
  properly. Secondary text in the Warm theme is darker.
- Filled buttons ease their colour under the pointer. A press still shows at once,
  and Reduce Motion turns the easing off.
- The Git sidebar stays usable at narrow widths: its actions have their own row,
  file rows put the name, before its directory, on a line above the actions, the
  commit message is one line high again, and staging actions are labelled
  "Stage" and "Unstage". The history toolbar shortens its labels in a narrow
  pane.
- Reorganized the Alicorn frontend by responsibility: `main.odin` is only the
  entry point, and Quick Open and the Git views own their state and files.
- Rewrote the Alicorn frontend against `alicorn:ui`: lexical and procedure-owned
  layout scopes, host-run `gui.run`/`webgpu.run` with typed callbacks, controlled
  `gui.Text_Buffer` fields, and `testui` screen tests. Updated the Alicorn pin.

### Added
- Files, Git views and terminals can be arranged in panes: split, move, resize,
  swap, merge, zoom and lock them from the new Panes menu, the command palette, or
  by dragging tabs. One file can be open in several panes, each with its own caret,
  selection and scroll position. Layout changes have their own undo. See
  [Panes](docs/PANES.md).
- Code, Git and Review arrangements, which keep the changes made to them. Panes
  and arrangements come back after a restart.
- Several terminals at once. Closing a terminal's tab hides it and leaves its shell
  running; End Shell ends it.
- Cmd-click (Ctrl-click elsewhere) a file name in a terminal to open it at its line.
- Packages again, now with WebGPU, for Windows x64, Apple Silicon and, for the
  first time, Linux x64. They carry every library that is not part of the system,
  including the Visual C++ runtime on Windows, and the notices of the Go modules
  and Rust crates compiled into them. `tools/verify_package.py` uses a finished
  package on a machine without the build tools.
- The backend embeds one Go grammar instead of about 200, which halves the size
  of the Windows download.
- Added Alicorn's optional bundled Twemoji 17.0.3 color-font fallback to the
  primary and floating editor runtimes, preserving source Unicode text.

- Added native drag-out for workspace files and folders: crossing the retained
  tree drag threshold starts the shared `application_file_drag_start` service
  with the item's absolute path on both the SDL_GPU reference and hosted WebGPU
  hosts. Tab drags keep the retained in-app reorder path.
- Added the vendored AliKit Tree View to Scratchpad's workspace explorer, preserving stable semantic IDs, active-document styling, focus and scroll state, drag/drop, and application-owned context-menu actions.

- Added local Alicorn color-theme import, preview, persistence, and duplicate-
  and-customize controls in Settings, with built-in Catppuccin Mocha and
  layered Scratchpad defaults.
- Added a local Git Source Control sidebar with branch/upstream status, staged
  and unstaged file groups, file staging and unstaging, and local commits.
- Added workbench History and read-only Diff views with bounded recent history,
  branch/remote/tag navigation, commit filtering, first-parent commit details,
  changed-file summaries, keyboard selection, and a retained commit graph
  aligned to virtualized rows. History and Diff can open beside a document;
  History's refs, commits, and details are independently resizable.
- Added readable diff line gutters, hunk navigation, horizontal scrolling, and
  bounded diff parsing for working, staged, and historical changes.
- Added asynchronous repository inspection and serialized Git mutations through
  the Go backend. Git status uses porcelain v2, repository paths and subprocess
  arguments are validated, stale workspace results are discarded, and historical
  diffs remain separate from editable document buffers.
- Added a recursive workbench pane tree for Editor, History, and Diff views,
  with group-local tabs, tab reordering and movement between groups, and
  side-by-side History/Diff workflows. The existing Source Control sidebar
  remains the compact repository navigator; document editing still uses one
  editor-bearing group, and pane placement is not yet persisted.

### Fixed
- Code blocks and quotes in Markdown files no longer show thin gaps between lines.
- Rows in a Markdown file have their final height as soon as the file is parsed.
  Code lines in a narrow pane no longer leave an empty row below them, and headings
  have their spacing before the first edit. Line numbers stand beside the first line
  of a tall row.
- The quiet text on a chosen row of the command palette, Quick Open and the symbol
  and font pickers is readable in every theme.
- Code blocks and quotes in Markdown are one solid block, with no thin line of
  paper between their rows.
- Tooltips follow the theme.
- Save As keeps the document's tab, caret, keyboard focus and undo history. It left a
  tab named "Missing document", and what was typed next went nowhere. The panel now
  suggests the document's own folder and name.
- Select All, Cut, Copy, Paste, Undo, Redo and Save in a second window act on the
  document in that window. Its caption has an Edit menu.
- A document that returns from its own window takes typing at once, without a click.
- End, Ctrl+End, Down and Page Down drop the selection when the caret is already at the
  end. After Select All they left it, and typing replaced the whole document.
- On macOS a tab in the title bar can be dragged, and with it a second window opened.
- A screen reader hears each window's title, and on an X11 desktop finds elements where
  they are on the screen.
- Scrolling a large file no longer slows down with its size. While an
  accessibility client was active, each scrolled frame copied the whole
  document's text.
- Reading a page near the end of a large file, and preparing an 8 MB file for
  assistive technology, no longer reads the file from its start each time.
- Typing, pasting and saving no longer fail when parsing, Git or another file
  changes something in the background at the same moment. Save could be refused,
  leaving the last typed text out of the file, and typed text could be set aside
  instead of entering the document.
- Save no longer writes a document without text that is on screen but still
  waiting to enter it. It adds the text first, or says that it did not save.
- Dragging the sidebar edge resizes the tab bar as you drag while search results,
  Git history or a preview is showing. It used to keep its old width.
- Typing in a very long line is much faster: at 1,500 characters a key took about
  210 ms in a debug build and now takes 56 ms. Finding the caret and placing
  syntax colours compared each character with the others.

- Editing or reopening a large source file no longer leaks memory. Each syntax
  pass left behind memory the Tree-sitter binding never freed, several megabytes
  per edit in a 1.4 MB file.
- Updated the Alicorn pin so typing in one long line no longer keeps a shaped
  copy of the line for every key.
- Updated the Alicorn pin so redrawing highlighted text no longer leaves a little
  memory behind each time.
- The document tabs no longer disappear while Workspace Search is in front.
- "Editor focused" in the status bar no longer stays beside a visible caret after
  opening a document or adding a line. It still appears when the caret is
  scrolled out of view.
- Go to Symbol, Tasks and Links read the document once for each change, not every
  time the window is described. They also no longer stay on "Updating source
  structure…" after you switch to another document.
- Page Up, Page Down and held arrow keys keep every press in a large file. Presses
  that came before the next lines had loaded used to scroll without moving the
  caret or extending the selection.
- The line and column in the status bar are no longer cut to "Ln ..." beside
  empty space.
- Where tabs have a row of their own (Linux, and split panes everywhere), they
  grow with the text size, and the editor stays inside a narrow window.
- Fixed Odin license discovery for package manifests when the compiler is
  installed through a Homebrew symlink into its Cellar.
- Fixed Settings scroll sizing on compact windows and at enlarged text scales by
  using Alicorn's measured scroll extent and scaling control geometry with text.
  The modal now keeps a usable scroll viewport and visible footer without an
  after-frame rebuild loop.
- Updated the Alicorn pin to include preferred-fallback invalidation, keeping
  emoji face selection consistent when fonts are registered after text runs.
- Preserved syntax highlighting while typing: the exact presentation-ready
  source window now retires the matching-revision optimistic snapshot, so
  published parser tokens stay visible instead of being shadowed by a stale
  rebased window and dropped by the metadata-refresh gate.
- Anchored the command palette like VS Code Quick Open: the search field keeps
  its position and the results area grows or shrinks beneath it instead of
  re-centering the whole fit-content panel when the result count changes.
- Replaced the pinned card's text ellipsis with Alicorn's built-in
  `More_Horizontal` icon button while keeping the `More actions` semantic
  description and menu behavior.

- Kept open-document synchronization retryable after a workbench view allocation
  or activation failure, so a partial sync cannot be cached as complete.

## [0.2.0] — 2026-11-11

See the [v0.2.0 release](https://github.com/samanshaiza004/scratchpad/releases/tag/v0.2.0)
for platform downloads, package manifests, and checksums.

### Added

- Added bounded, revision-scoped semantic selection expansion and a reusable
  source-projection core. Stale document instances, revisions, or ambiguous
  edits are rejected instead of being applied to unrelated bytes.
- Added source-connected Full, Focus, Skim, and Overview views, with semantic
  zoom anchors, modifier-wheel/menu/command controls, source navigation, local
  reversible folds, and parser-backed Markdown and code structure. Editing
  returns to the authoritative full source.
- Added a Pinned working pane for source ranges, including references across
  files, current/stale/missing state, navigation to source, and conservative
  write-through for unambiguous edits.
- Added workspace Search and Symbols surfaces. Search results can be edited
  against their source; task, symbol, heading, and link projections navigate
  to exact source locations. Markdown task markers can be toggled in place.
- Added read-only PNG and QOI previews in ordinary tabs, with bounded
  background decoding, zoom, pan, and retained per-tab view state.
- Added detachable text-document windows and a shared workspace across primary
  and floating editors.
- Added complete clean-session restoration for workspace, tabs, active and
  preview documents, editor positions, tree focus, and pane sizes. Recent
  workspaces persist independently from session restoration and crash recovery.
- Added installed-font selection, persisted editor family and size, independent
  editor zoom, and proportional-font support for prose.
- Added persisted Warm and Cool Light themes, theme-authored syntax and modal
  colors, and the optional Workbench Relief appearance.
- Added an opt-in Quick Open backdrop-blur comparison and adopted the Gaussian
  blur presentation for the Scratchpad palette.
- Added Scratchpad Windows `.ico` and macOS `.icns` application branding.
- Added development dogfood for live color-theme replacement in open editor
  windows, including detached editors, while retaining document and view state.
- Added a development-only watcher path that keeps the last valid editor theme
  active when a candidate theme is invalid.
- Added a semantic source editor fold model that supports nested, revision-safe
  Markdown and code folds and navigation into collapsed ranges.
- Added an editable workspace-address picker in the titlebar and controls for
  switching workspaces from the workspace header.

### Changed

- Connected document tabs to the editor surface on macOS and Windows, moved
  workspace switching and address controls into the titlebar, and added
  animated tab reordering and tab overflow controls.
- Added the native Windows caption frame and macOS content-titlebar treatment;
  Linux keeps its system-decorated window and separate-tab fallback.
- Reworked Settings into responsive, independently scrolling pages and made
  editor toolbars and workspace layouts fit their content more closely.
- Refined the native titlebar, connected tab and workspace states, preview-tab
  styling, overflow controls, font-picker sizing, and workspace tree focus.
- Improved source-mapped Markdown presentation, table-aware wrapping, folded
  source density, pinned cards, editor focus visuals, and workspace navigation.
- Added motion dogfood for connected tabs, tab reordering, and Quick Open; kept
  the Quick Open blur comparison opt-in and the editing foreground crisp.
- Dogfooded Alicorn's public UI helpers for ordinary controls while retaining
  direct runtime access for editor, scrolling, text-input, and native features.
- Updated Scratchpad's Alicorn pin to include connected tabs, UI sizing, and
  restored trackpad momentum, while keeping native rendering and interaction
  ownership in Alicorn.

### Fixed

- Resolved workspace-relative Quick Open paths and kept workspace context
  intact while editing Search results.
- Preserved the editor viewport during clipboard paste and retained editor
  focus and caret when navigating from semantic views to source.
- Corrected tab tear-off input routing, optional tab-node handling, font
  resolution against the selected Alicorn checkout, and Windows DirectWrite
  font-file discovery.
- Fixed recent-workspace persistence being coupled to session restore, tree
  focus leaking across workspace switches, and watcher races in live UI dogfood.
- Fixed Duplicate & Customize for valid themes with trailing whitespace and
  sparse role declarations by editing parsed JSON while preserving color
  declarations; generated color-token names avoid collisions, and errors now
  identify the failing customization stage.
- Deferred semantic-view changes until safe frame boundaries; corrected
  selection, clipboard, whitespace-fold, source-anchor, and hidden-range
  navigation behavior.
- Kept search editing state valid across result switches and freed results;
  retained crash diagnostics and prevented stale result context from replacing
  the active editor unexpectedly.
- Routed typing and paste to the focused Find field, and deferred result
  switches and semantic-view actions to safe frame boundaries.
- Preserved committed IME edits across stale acknowledgements and distinguished
  reopened documents with a new source-instance identity.
- Stabilized editor presentation during edits, preserved unaffected wrapped-row
  measurements, aligned Explorer rows, compacted collapsed folds, and removed
  excess editor surface spacing.
- Honored system contrast preferences and restored editor helpers needed by the
  theme and presentation paths.

### Performance

- Bounded semantic selection expansion and added large-document benchmarks.
- Preserved unaffected wrap-height measurements across local edits and counted
  status-bar columns in one grapheme pass.
- Kept image decoding, font catalog work, source projection transport, and
  semantic-view rendering bounded or off the latency-sensitive UI path.
- Moved large semantic-plan construction to a bounded worker over immutable
  source snapshots, with cooperative cancellation and document-instance,
  revision, and request-generation checks. Repeated million-line worker results
  and platform release evidence are recorded in the [Windows](docs/validation/issue-17-windows-2026-11-10.md)
  and [macOS](docs/validation/issue-17-macos-2026-11-11.md) validation reports.
  The earlier 206 ms synchronous construction result remains a historical
  baseline, not a current foreground-latency measurement.

### Build, packaging, and validation

- Added opt-in Windows static-SDL packaging work and tightened package
  provenance, selected-library checks, manifests, checksums, and clean-location
  launch validation.
- Pinned the macOS package to macOS 13, aligned SDL with Alicorn, synchronized
  SDL 3.4.18 fixtures, and pinned validated macOS host and CI toolchains.
- Fixed macOS CoreText fixture ownership, CoreFoundation string conversion,
  Rust dylib link-edit alignment, and the Windows AccessKit bootstrap's
  PowerShell selection.
- Added native session-restoration and crash-recovery smoke coverage to CI.
- Fixed Linux native menu setup and semantic shortcuts, and used the host-owned
  Linux font fallback.
- Added retained-mutation diagnostics and native validation records for
  semantic zoom, connected-tab motion, and live-theme dogfood.
- Added package-launch checks outside the source checkout and removed unused
  implementation code.
- Completed v0.2.0 release acceptance and recorded the current Windows and
  macOS test, physical-validation, and package evidence in [issue #17](https://github.com/samanshaiza004/scratchpad/issues/17).

## [0.1.1] — 2026-10-12

See the [v0.1.1 release](https://github.com/samanshaiza004/scratchpad/releases/tag/v0.1.1)
for downloads, manifests, checksums, and package verification details.

- Added clean-session and recent-workspace restoration, persistent appearance
  preferences, editor text zoom, accessibility appearance controls, and
  improvements to Find, Settings, Quick Open, tabs, and the welcome surface.
- Improved status-bar and tab presentation, close-button contrast, wrapped
  Settings layouts, atomic preference writes, and Windows workspace trash.
- Published a portable Windows x64 ZIP and an Apple Silicon macOS app ZIP with
  dependency audits, manifests, checksums, and extracted-package smoke checks.
- The macOS package requires macOS 13 or later. Packages are not Developer ID
  signed/notarized on macOS or Authenticode signed on Windows.

## [0.1.0] — 2026-10-04

See the [v0.1.0 release](https://github.com/samanshaiza004/scratchpad/releases/tag/v0.1.0)
for the original package hashes and release instructions.

- Established the native, file-first editor with Alicorn as its supported
  desktop frontend, ordinary-file persistence, workspace operations, and
  predictable editing and recovery behavior.
- Published a portable Windows x64 build and a universal macOS app for Apple
  Silicon and Intel, targeting macOS 13 and using statically built SDL 3.4.16.
- Verified clean launch, open/edit/save, quit, and relaunch. The packages were
  unsigned and not notarized at release.
