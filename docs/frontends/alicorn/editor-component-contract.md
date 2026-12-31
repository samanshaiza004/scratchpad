# Alicorn editor component contract (E0)

E0 records the source and ownership contract for a future reusable editor. It
does not introduce a component API or change Scratchpad source. The same editor
behavior must serve synchronous caller-owned text and asynchronous,
revisioned external documents.

The intended call shapes are only sketches:

```text
editor.view(ui, &state, &text)
editor.view_external(ui, &state, source, &requests)
```

Names, parameter types, result types, and exact mutation mechanics remain open.
The contract below fixes behavior and ownership so a later implementation can
choose the smallest API that satisfies it.

## One editor, two source lifetimes

Both paths use the same editor behavior and presentation implementation:
caret and directional selection, keyboard and pointer navigation, source/display
mapping, wrapping, clipboard and committed text handling, transient IME
composition, focus and accessibility semantics, and the visual editor surface.
Adapters may differ in how they read source and complete a replacement. They
must not fork those user-visible rules.

The caller owns the editor state and its lifetime. State belongs to one logical
view and keeps navigation and presentation state such as caret, selection,
scroll, and composition. Two views of one document receive separate state. If a
state value is rebound to a different source or view lifetime, the caller must
reset or explicitly reconcile it; retained coordinates must never silently
carry over to unrelated text.

| Contract | Synchronous caller-owned text | Asynchronous external document |
|---|---|---|
| Source on a view call | The caller supplies its current text. The editor borrows it for that call and does not retain its address or backing slice. | The caller supplies an immutable source snapshot/window tagged with its owner identity and version. The editor may retain only an explicitly owned, bounded copy needed for the current view or pending edit projection. |
| Edit completion | The source owner applies or rejects a validated edit within the synchronous call path. Before the next view, the caller supplies the accepted canonical text. There is no pending external write or acknowledgement state. | The editor can show an optimistic local projection while Scratchpad applies ordered edit requests. Authoritative source changes only when Scratchpad accepts them and publishes a canonical acknowledgement or fresh window. |
| Request lifetime | Any callback or edit result is consumed during the call; no borrowed value escapes it. | Request data is copied or transferred into caller-owned storage at handoff. The editor does not keep a pointer into a temporary request collection or mutate view state from a worker callback. Results are adopted on the UI thread. |
| Rejection | The caller returns the unchanged or canonical source and an explicit outcome through the chosen synchronous mechanism. The editor does not leave a hidden pending edit. | A rejection resolves the matching intent and its dependent optimistic edits. Scratchpad reports the error and supplies current authority before editing continues where the source may have changed. |

The exact synchronous mechanism could mutate a caller buffer or return an edit
for the caller to apply before the call completes. E0 requires that the caller
remain authoritative and that the next description see the accepted text; it
does not select either API form.

## Identity, revisions, and windows

An external source value identifies a particular source state and a particular
bounded window into that state. A path or document name alone is insufficient:
closing and reopening the same document must not let an old read or edit result
attach to the new instance.

The freshness contract includes the equivalent of:

- stable view identity and a lifecycle generation that changes on rebind or
  close;
- stable document identity plus an instance/epoch identity for that open
  resource;
- the authoritative source revision or version token;
- the requested byte or line window, including any source anchor used to load
  it; and
- a request or operation generation so an older result cannot replace a newer
  request for the same view.

These are semantic fields, not a required struct or wire format. The revision
must identify the source state within its resource lifetime; if an authority can
reuse a numeric revision after undo or a new edit branch, it must also provide
enough operation or epoch identity to distinguish the branch. Byte ranges sent
for edits are absolute source coordinates, never display-row coordinates.
Window-relative positions are mapped back to those source coordinates before
an edit is requested.

Presentation and parser metadata have their own readiness/version. A current
source window remains current source even while syntax or Markdown presentation
lags. Metadata may be attached only when its version and window match the
source; stale metadata must not be treated as current presentation.

Accept an asynchronous result only when its view lifetime, document instance,
source version, request generation, and requested window still match the
current request. Drop a late result for a closed/rebound view, a different
document instance, an older source version, or a superseded window. A rejected
edit is also evidence that a cached source window may be stale even if its
numeric revision appears equal; refresh authority before reusing it.

## Pending edits and canonical acknowledgements

The external path can keep a bounded optimistic projection so typing does not
wait for the backend round trip. Pending input is ordered: an edit based on an
earlier optimistic edit must not overtake it at the authority. The current
Scratchpad path uses one in-flight replacement per document lane while later
intents remain queued locally. E0 requires equivalent causal ordering, not that
particular queue implementation.

Each submitted replacement needs enough identity to correlate its result with
the originating document instance, expected source version, edit sequence, and
absolute source range. The request lane and authority-facing sequence remain
Scratchpad-owned. The editor state owns the visible optimistic result and the
positions that need rebasing; where queue records physically live is an
implementation choice, provided their owner and lifetime are explicit.

An acknowledgement describes what Scratchpad actually applied: the matching
operation identity, authoritative source version, effective replaced range,
and canonical inserted bytes or equivalent splice. Do not assume the requested
replacement is canonical. For example, Enter can be requested as LF while
Scratchpad applies the document's CRLF convention and Markdown/list indentation.
Apply that canonical splice to the optimistic projection, then rebase queued
edit ranges, caret, and selection before sending dependent work. A no-op is an
explicit outcome, not a missing acknowledgement.

When an edit is rejected as stale, discard optimistic edits that depend on the
rejected base and load the current authoritative window. Do not replay them at
new offsets without a proven mapping. Preserve already committed user text in
an explicit recoverable form when it cannot be safely reapplied; never silently
drop it or write it at a guessed location.

## Errors and cancellation

- A source-read error is distinct from an empty document. Report it with the
  request identity and keep the last known source marked as stale or unavailable
  according to the host's UI policy. Do not issue edits against an unverified
  window.
- A write rejection resolves only its matching operation. If the result belongs
  to a stale view or document instance, it must not change that view. If the
  operation may have reached the authority, refresh or obtain a definitive
  outcome before allowing dependent writes to proceed.
- Canceling an uncommitted IME composition clears only that transient
  presentation. It does not undo committed text.
- Canceling a read may stop work or invalidate interest in its result. A late
  result is dropped by identity checks. Canceling an in-flight write is not a
  rollback guarantee; Scratchpad must report whether it applied, rejected, or
  can no longer determine the outcome, and reconcile from authority when needed.
- A closed view releases its state-owned resources and invalidates its request
  generation. Scratchpad owns shutdown/close policy and any recovery choice for
  committed input that is still pending.

Errors and recoverable input are visible to the caller. The component must not
start a private worker, event loop, document store, or retry policy that can
outlive the caller's state.

## Scratchpad ownership

| Responsibility | Owner |
|---|---|
| Canonical document bytes, source revisions/instances, edit validation, undo/redo history, dirty state, save, and external-file conflict decisions | Scratchpad Go application |
| Line-ending and Markdown command semantics, Find/Replace, semantic selection, folds/projections, and read-only policy | Scratchpad Go application and its existing language/projection owners |
| External source-window reads, request sequencing, worker/lane lifetime, wakeups, result correlation, and authoritative acknowledgements | Scratchpad application/Caliber boundary |
| Per-view caret, directional selection, viewport, composition, and transient interaction; bounded optimistic display while a matching write is pending | Caller-owned editor state, through the shared editor implementation |
| Native clipboard access and platform text-input/IME services | Alicorn host; Scratchpad/editor policy decides which source operation to request |
| Session persistence, document/window lifecycle, close prompts, and recovery UX | Scratchpad application |

The component consumes source and returns or queues edits. It does not become a
second document authority. See the existing [editing ownership contract](EDITING.md)
for the current Scratchpad boundary and implementation history.

## Current Scratchpad parity fixtures and gates

The following are current, concrete gates in this checkout for the external
editor path. They are useful when the component lands; E0 does not claim that a
second synchronous UI consumer already exists. The synchronous mode's parity
with these behaviors is a requirement for the future shared implementation,
not an existing cross-mode test result.

| Gate | Current fixture and behavior |
|---|---|
| Drawing is not an edit | [`scene_snapshot_test.odin`](../../../frontends/alicorn/scene_snapshot_test.odin), `test_describing_markdown_tasks_queues_no_edit`: describing a task view queues no source mutation. |
| Source/display fidelity | [`editor_display_test.odin`](../../../frontends/alicorn/editor_display_test.odin), `test_editor_projection_preserves_source_bytes_and_maps_expansions`, `test_editor_projection_hit_testing_keeps_synthetic_spans_atomic`, `test_editor_projection_caret_movement_respects_grapheme_boundaries`, `test_editor_projection_accepts_multilingual_utf8_and_rejects_invalid_sequences`, and `test_editor_long_line_chunks_preserve_source_anchor_and_request_only_at_frontier`. [`editor_long_line_test.odin`](../../../frontends/alicorn/editor_long_line_test.odin), `test_display_positions_match_a_full_scan`, and [`editor_paging_test.odin`](../../../frontends/alicorn/editor_paging_test.odin), `test_fast_paging_ends_where_slow_paging_does`, cover long-line indexing and page navigation. |
| Async identity and supersession | [`main_test.odin`](../../../frontends/alicorn/main_test.odin), `test_edit_ack_identity_includes_document_instance`, `test_editor_window_rejects_same_revision_from_another_document_instance`, `test_pending_presentation_response_deduplicates_only_its_readiness_tuple`, and `test_rejected_editor_window_request_does_not_repeat_until_request_changes` cover instance, revision/readiness, and request identity. |
| Optimism and canonical edits | [`editor_history_test.odin`](../../../frontends/alicorn/editor_history_test.odin), `test_undo_waits_for_pending_optimistic_edit_and_restores_selection`, `test_canonical_enter_ack_rebases_queued_source_positions`, and `test_optimistic_replacements_converge_and_stale_chain_recovers` cover ordered writes, Scratchpad's effective Enter splice, and stale-chain recovery. |
| IME, clipboard, and bounds | [`editor_input_test.odin`](../../../frontends/alicorn/editor_input_test.odin), `test_editor_ime_preedit_is_transient_and_uses_utf8_byte_offsets`, `test_editor_ime_cancel_and_commit_are_local_until_one_replacement_is_queued`, `test_editor_clipboard_commands_preserve_bounds_and_utf8`, and `test_editor_100k_paste_fits_full_visible_window_and_bounded_optimistic_source`. [`editor_paste_viewport_test.odin`](../../../frontends/alicorn/editor_paste_viewport_test.odin) covers caret and viewport retention through wrapped and multiline paste. |
| Authority and transport | [`runtime_test.go`](../../../bridge/caliber/runtime_test.go), `TestReadVisibleLongLineAsAnchoredBoundedChunks`, `TestReplaceDocumentIsRevisionedAndAcknowledged`, `TestReplaceDocumentRejectsStaleDocumentInstance`, `TestReplaceDocumentEnterAcknowledgesScratchpadIndentAndLineEnding`, and `TestReplaceDocumentAckUsesAppliedSpliceWhenCaretIsAfterDeletion`; [`presentation_test.go`](../../../application/presentation_test.go), `TestPresentationContractAppliesRevisionedReplacement`; and [`editor_test.go`](../../../editor/editor_test.go), `TestEditorClipboardUndoRedoAndClusters`, `TestEditorInputReplacementNormalizesEnterAndPreservesPostSelection`, and `TestEditorWordNavigationMatchesShireiClassRuns`. |

These are deterministic Odin `testui` and Go behavior gates. They do not certify
physical keyboard/IME behavior, native clipboard behavior, display scaling, or
GPU rasterization on every platform; the current limits are tracked in
[`PARITY.md`](PARITY.md) and the [validation index](../../validation/README.md).

## E0 baseline before implementation

Run date: 2026-12-31.

Checkout: branch `codex/editor-terminal-first-slices`, Scratchpad revision
`f9159f5d5b6e64bf0ace0450bc0c7ad3fa106553`; Alicorn dependency
`a5dfcc0ca1ec740ab248d8b9a76ae1ee49e70bd3`. The installed compiler reports
`odin version dev-2026-12:709b1cf51`. The available Alicorn skill describes the
same Odin release line but a different Alicorn revision, so this baseline uses
the exact Scratchpad lock and dependency checkout.

`./tools/test.sh` is absent from this checkout (shell exit 127). The supported
current command, `./tools/alicorn.sh test`, exited 0. It ran Go tests with the
repository's `treesitter_release` tag, Odin frontend type-checking, 13 bridge
tests, and the 344-test frontend suite in both native titlebar configurations.
Compiler lifetime warnings and Odin memory-tracker leak/bad-free warnings were
printed by existing tests; they did not change the successful test result.

The nearest current editor-related performance measures were run with:

```sh
go test ./editor ./document ./application ./commands -run '^$' -bench 'Benchmark(BufferBoundedLines|BuildLineIndex|MarkdownPresentation|FindCurrentLimited10MiB|SelectionExpandLargeDocuments)' -benchmem -count=1 -benchtime=250ms
```

Environment: Go `go1.27.2 darwin/arm64`, default optimized `go test` benchmark
build (no `-race`, custom `-gcflags`, or release wrapper), Darwin 27.2.0, Apple
M1 MacBook Air, 8 GiB RAM. This is one run with a 250 ms target per ordinary
benchmark and one process-local machine; it is a characterization snapshot,
not a repeatable cross-machine budget.

| Existing measure | Result from this run |
|---|---|
| `editor.BenchmarkBufferBoundedLines` | 24.405 µs/op, 9,472 B/op, 1 alloc/op (256 lines from a 2,000-line buffer). |
| `editor.BenchmarkBufferBoundedLinesNearEndOfLargeFile` | 21.892 µs/op, 9,472 B/op, 1 alloc/op (256 lines near line 249,000 of 250,000). |
| `document.BenchmarkBuildLineIndex/10MiB` | 8.234 ms/op, 1,273.44 MB/s, 16,766,213 B/op, 33 allocs/op. |
| `document.BenchmarkMarkdownPresentationSpansIn/10k`; late viewport with enclosing span | 342.0 ns/op; 489.6 ns/op. Both reported 2,048 B/op and 1 alloc/op. |
| `application.BenchmarkFindCurrentLimited10MiB` | Late match: 7.001 ms/op; no match: 939.1 µs/op. |
| `commands.BenchmarkSelectionExpandLargeDocuments` | Its own 20-sample `p95-ns/expand` metric reported 20.140 ms for 10 MiB word-to-long-sentence expansion and 21.866 ms including `NewRequest` + `Execute`. The benchmark does not use the standard `b.N` loop, so its custom p95 is the relevant output; the printed standard `ns/op` is not used here. |

These Go measures cover source-window extraction, source indexing, presentation
range lookup, search, and a selection command. They do not measure the
Alicorn editor's keystroke-to-visible latency, full view description/layout/
paint cost, per-editor allocation profile, GPU work, or native IME. The old
`scratcheditor` TSVs under `docs/baselines/` are historical artifacts from a
retired frontend and do not have a current reproduction command. No comparable
editor-component performance baseline exists yet; keep the measures above as
the nearest existing evidence and close the gap only with a real editor
workload and existing diagnostics.
