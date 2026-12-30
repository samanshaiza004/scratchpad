# Scratchpad #60: Connected tabs and command-palette motion

## Current-head status

The candidate branch pins Alicorn `a5dfcc0ca1ec740ab248d8b9a76ae1ee49e70bd3`. On the local macOS host, `./tools/alicorn.sh test --verify-skipped-frames` passed the Go and bridge checks and all 335 frontend tests in both custom-titlebar and native-titlebar configurations. The native skipped-frame smoke passed Alicorn's focused runtime checks and its deliberate missed-invalidation probe, but the app lifecycle portion reported the window hidden and timed out before its first frame. No current-candidate Windows recording or physical interaction pass has been captured.

## Current implementation

Tab selection is immediate and deliberately has no selection-indicator animation. Clicking the already-visible active document tab is a no-op. Clicking that same document tab while Search, History, Diff, or a single-pane Pinned view is displayed still returns to the document.

The motion dogfood is live tab reordering. During a drag, Alicorn's bounded inert preview follows the pointer directly and Scratchpad retargets neighboring tab roots toward the proposed insertion slots with the active theme's `Settle` response. The authoritative tab order changes only on drop. Escape/capture cancellation, drop, and a new drag after an interrupted gesture snap all previously displaced tab roots back to their current logical slots. The gesture remembers that cleanup is needed even when the pointer returns to a zero-offset slot before release.

The current command palette uses AliKit's modal and query presentation. It does not declare an Alicorn motion target or render the earlier decorative accent. The focused regression in `frontends/alicorn/motion_test.odin` changes Reduce Motion while the palette is open and checks that the query, panel, and keyboard focus remain available with no active motion. This does not establish the earlier palette `Reveal` behavior; that behavior is absent from the current source.

Tab reordering uses Alicorn's motion scheduler and the current workbench theme/accessibility policy. Scratchpad owns no animation clock, frame timer, or per-frame interpolation. Motion-only presentation keeps logical tab geometry, close hit targets, focus, accessibility semantics, and native caption regions unchanged.

The development driver resolves the extracted `accesskit` and `accesskit_c` Odin collections from the Alicorn pin in `dependencies.lock.json`.

## Current source evidence

`frontends/alicorn/connected_titlebar_test.odin::test_connected_titlebar_live_reorder_motion_preserves_semantics_and_geometry` already covers the tab motion cases below, including normal and reduced-motion fixtures. No duplicate reorder regression was added.

| Acceptance case | Evidence |
| --- | --- |
| A → B → C tab selection | `connected_titlebar_test.odin` verifies immediate selected semantics and unchanged native caption geometry. |
| Clicking the selected tab | Pointer Down/Up coverage verifies no deferred selection command or backend revision change when its document is already displayed. Search, History, Diff, and single-pane Pinned cases verify returning to that document. |
| Rapid reorder reversal | Motion diagnostics sample the same neighbor before and after retargeting; normal `Settle` preserves presented position and velocity. Repeating the same target produces no additional declaration. |
| Return to original slot, then cancel | The test returns a displaced neighbor to a zero target, confirms cleanup remains armed, and verifies cancellation snaps without residual motion or document-order change. |
| Drop and cancellation | Tests verify drop commits the proposed order and drop/cancel clear presentation offsets. |
| Reduce Motion during reorder | A mid-gesture policy change reapplies the unchanged target and snaps neighbors without residual motion. |
| Palette while Reduce Motion changes | The new `motion_test.odin` regression checks that the current AliKit palette keeps its panel, query, and keyboard focus available and has no active presentation motion after Reduce Motion changes. It does not test a palette `Reveal`, because the current implementation has none. |
| Hit geometry, semantics, focus, caption regions | Existing reorder assertions compare logical bounds, tab semantics, both focus states, and native caption regions while the preview and neighbors move. |
| Idle after settlement | Existing tests rebuild after tab motion settles and verify no new declarations or active owners. |

The current local suite executed tests rather than only type-checking. It emitted existing Odin memory-tracker leak and bad-free diagnostics in several unrelated TestUI cases while still reporting all tests successful. The host smoke's successful runtime fixture and negative probe do not replace a visible-window interaction pass; that native lifecycle case needs a desktop where the app surface is visible.

## Earlier native demonstrations

[Earlier 14-second Windows recording](issue-60-connected-tabs-motion-windows.mp4) (H.264, 1024×672, 30 fps) shows document selection and command-palette opening. Selection used keyboard navigation; its indicator motion has since been removed.

[Earlier 7-second live-reorder recording](issue-60-live-reorder-windows.mp4) (H.264, 1216×798, 15 fps) shows a tab dragged across its neighbor. It predates the latest interruption and dynamic Reduce Motion regressions.

The recordings were made on Windows 10 Home build 19045 with SDL 3.4.2 and the D3D12 renderer, using a neutral Public Documents workspace. They are visual examples, not frame-time benchmarks.

## Authoring complexity

The original selection-indicator and palette dogfood changes added 88 lines and removed 2 across the tab layout, palette, and app state. The live-reorder integration added 180 lines across tab layout, drag handling, and app state; its original focused regression added 207 lines. Later reorder refinements added gesture-lifetime cleanup and deterministic tests that inspect sampled motion position and velocity. AliKit palette integration removed the earlier app-owned decorative Reveal; the current source does not share the reorder policy signature.

A manual-animation twin was not implemented, so no manual LOC ratio is claimed. The existing source comparison remains architectural: a manual implementation would need app-owned timing, per-tab interpolation, interruption/retargeting, reduced-motion handling, and drag-lifecycle cleanup. Alicorn owns those responsibilities; Scratchpad declares targets when the insertion slot or effective policy changes.

## Maintainer acceptance still needed

Run the exact current candidate natively on Windows and macOS before closing #60. Capture rapid mouse selection and drag reversal, Escape cancellation while neighbors are displaced, live Reduce Motion changes, horizontal overflow/auto-scroll, narrow-window targeting, dirty-tab interaction, minimize/restore, and tab tear-off. The current palette has no entrance motion; verify its query and focus remain usable while changing Reduce Motion. If restoring a decorative Reveal is desired, implement it in the palette owner and add a regression that proves policy changes settle it without replay. Record OS, renderer, Scratchpad commit, and capture path.

The headless suite proves the retained state and transaction boundaries; it does not substitute for native pointer feel, OS preference delivery, or a current-candidate recording.
