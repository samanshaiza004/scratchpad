# Scratchpad memory attribution for Alicorn #292

Research record for [Alicorn #292](https://github.com/Carnival-Science/Alicorn/issues/292)
(P0 Scratchpad memory growth). Baseline: Scratchpad `main` `914b1ac`, branch
`research/issue-292-memory`; locked Alicorn `983cfe8`; locked Caliber `197cd96`;
Go `1.27.1 windows/amd64` (cgo official Tree-sitter build); Odin
`dev-2026-11-nightly:08539cd`; Windows x64 debug native build on an NVIDIA RTX
2080 SUPER (WebGPU/Vulkan). Runs used `SCRATCHPAD_DISABLE_SESSION=1` and
`SCRATCHPAD_DISABLE_RECOVERY=1` unless named otherwise.

## What is measured

The three memory notions are kept separate throughout this record:

| Notion | Instrument | Meaning |
| --- | --- | --- |
| **Live allocations** | Go `runtime.MemStats.HeapAlloc` after `runtime.GC()`; Odin `core:mem.Tracking_Allocator.current_memory_allocated`; OS private bytes minus heap is not assumed | Bytes currently owned by live objects. This is what a leak grows. |
| **Cumulative allocations** | Go `TotalAlloc` deltas and per-command deltas; Odin `total_memory_allocated` | Bytes requested since start. GC/allocator reuse makes this much larger than live bytes; it drives GC work and allocator fragmentation/commit growth. |
| **Committed process memory** | Windows `PROCESS_MEMORY_COUNTERS_EX.PrivateUsage` (`PrivateUsage`), plus `WorkingSetSize` | Pages the OS has committed to the process (dedicated GPU/driver/native heaps included where Windows accounts them). It can stay high after live bytes fall, or grow with allocator retention. |

Committed process memory was about **429–431 MiB at startup** for this debug
build, higher than the founder's release/leaner-allocator baseline; compare
slopes and deltas, not absolute baselines. GPU dedicated memory was not
re-measured here; the founder's preliminary observation was flat.

## Instrumentation (default off)

- Go backend (`bridge/caliber/memprof*.go`): `SCRATCHPAD_MEM_PROF=<dir>` starts
  a localhost control endpoint and a 200 ms ambient sampler. Boundary
  snapshots (`GET /snapshot?label=...`) record ambient + post-GC `MemStats`,
  process private/working-set bytes, cumulative allocation since the previous
  snapshot (excluding profile-writing overhead), and Go heap + allocs pprof
  profiles. `GET /verify` returns active document revision/byte length/SHA-256
  and undo/redo record counts; `GET /state` is the cheap per-keystroke form.
  Per-command allocation deltas are written to `commands.jsonl`. The sampler
  and command logger reuse fixed buffers so diagnostics do not perturb
  `TotalAlloc`. `SCRATCHPAD_MEM_PROF_RATE_KB` defaults to 64 KiB.
- Odin frontend (`frontends/alicorn/mem_track.odin`):
  `SCRATCHPAD_FRONTEND_MEM_TRACK=<path>` installs `mem.Tracking_Allocator` as
  the main thread allocator, samples live/cumulative Odin bytes every 200 ms,
  and (with `SCRATCHPAD_FRONTEND_MEM_TRACK_SITES_MS`) writes the largest live
  call sites from the tracking map. It also logs Alicorn's
  `Runtime_Allocation_Stats` as a cross-check; its
  `persistent_requested_bytes_live` drifted to 135–143 MiB where the tracking
  oracle showed about 18 MiB of live Odin allocations, confirming the issue's
  note that the requested-byte diagnostic drifts under churn. The tracker is
  inert unless its environment variable is set.
- Isolation switches (research only): `SCRATCHPAD_DISABLE_UNDO=1` skips undo
  record retention; `SCRATCHPAD_DISABLE_PROJECTIONS=1` skips derived syntax
  projections. Both are read once and are off by default.
- Driver (`tools/memory_matrix.py`): launches the real app, finds/focuses its
  window (with a real titlebar click to obtain an SDL text-input focus
  transition), opens files via Quick Open, and verifies **every** simulated
  keystroke against `/verify`: revision advances, byte length changes by
  exactly +1, and the document SHA-256 changes. Keystrokes are retried only
  after re-checking state, and the reported count includes only verified
  keystrokes. All typing cells below verified 640/640 keystrokes (0 retries
  except one retry in post-fix `type-large-highlight-off`). Open/close cells
  verify document length/hash at checkpoint cycles and close returns the
  document count to zero. `tools/framework_mem_probe/main.odin` is the minimal
  public-API Alicorn text editor used for the framework comparison; each typed
  character was verified by the probe state file (buffer length increments).

Raw snapshots, pprof files, command logs, Odin traces, and `cell.json` files
are left under `out/memory-matrix*` (ignored build output).

## Attribution matrix — before fixes

Each cell is a fresh process. "Start" is after open/settle (or after warmup
for open/close); "end" is immediately after the workload; "idle" is 5 s later
(3 s in checkpoints). Go live is the post-GC `HeapAlloc`; Odin live is from the
tracking allocator; private is committed process memory.

| Experiment | Verified workload | Go live start→end→idle | Go cumulative delta | Committed private start→end→idle | Main attribution |
| --- | --- | --- | --- | --- | --- |
| Type into empty document | 640/640 chars | 1.7→2.2→1.9 MiB | +290.8 MiB | 433.5→519.5→519.1 MiB (+85.9) | Native/frontend committed growth (+85.9) not Go live; Odin live +10.95 MiB (Runa shape cache 10.06 MiB) and unreclaimed temp arena; Go cumulative mostly registry rebuilds (157 MiB) |
| Type into 1.4 MiB document | 640/640 chars | 27.1→36.3→27.4 MiB | +15,325.2 MiB | 556.9→1039.5→1060.6 MiB (+503.7) | Go cumulative: display-code rebase + duplicate projection copy 9.4 GiB; Tree-sitter 3.7 GiB; committed growth native (+~450 MiB after Go heap) |
| Type 1.4 MiB, undo disabled | 640/640 chars | 27.1→35.9→27.4 MiB | +15,388.4 MiB | 559.8→1043.7→1062.3 MiB (+502.5) | Identical to undo-on: history not the cause (typing coalesces into one record) |
| Type 1.4 MiB, highlighting off | 640/640 chars | 4.3→4.6→4.6 MiB | +1,969.9 MiB | 460.8→594.1→592.7 MiB (+131.9) | Committed growth persists without syntax parsing; Go churn is registries + visible-window encoding; native temp arena still grows |
| Type 1.4 MiB, GOGC=25 | 640/640 chars | 27.1→33.1→27.3 MiB | +15,276.2 MiB | 543.2→1008.9→1012.4 MiB (+469.2) | Only ~5% lower end private and 1347 GCs vs 401; GC tuning cannot fix native committed growth |
| Redraw 1.4 MiB without editing (200 PageDown) | hash/length unchanged | 27.1→27.3→27.1 MiB | +17.8 MiB | 557.3→764.7→764.6 MiB (+207.3) | No editing and almost no Go allocation; per-frame native temp arena growth (accessibility snapshots) is the only explanation consistent with all three cells |
| Open+close 1.4 MiB file ×100 | hashes verified; 0 docs after close | idle 1.7 MiB flat; 3.2–15.5 at checkpoint | ~65.5 MiB/cycle | 510.1 warm→1519.5 end→1519.5 idle (+9.8 MiB/cycle) | Go live returns to 1.7 MiB, Go HeapSys flat 59 MiB; OS working set grows 177→1247 MiB while native temp arena accumulates per-cycle accessibility/frame snapshots |
| Open+close 1.4 MiB, GOGC=25 | 100 cycles | idle 1.7 MiB | ~65 MiB/cycle | 494.2 warm→1494.8→1506.3 MiB | No improvement over default (1519.5 vs 1506.3) |
| Type empty, highlighting off | 640/640 chars | 1.7→2.2→1.8 MiB | +79.6 MiB | 432.8→519.2→519.7 MiB (+86.9) | Same committed growth as normal empty typing; projections/tree-sitter are not required |
| Minimal Alicorn text editor (typing) | 640/640 chars length-verified | n/a | n/a | 359.96→369.70 MiB (+9.73) | Framework text field alone grows ~9.7 MiB (consistent with Runa shape cache); ~9× smaller than Scratchpad's +86 MiB |
| Minimal Alicorn text editor (load/close 1.4 MiB buffer, 20 cycles, content not rendered inline) | state length 1,413,517↔0 each cycle | n/a | n/a | 360.03→363.73 MiB (+3.70 total; ~0.19/cycle) | Managed buffer lifecycle is nearly flat in the minimal app vs ~10 MiB/cycle in Scratchpad |

### Top allocators by Go pprof (cumulative allocation between workload boundaries)

- **Type empty:** `commands.NewRegistry`/`DefaultRegistry` from
  `stateFromApplication` 157 MiB (54% of `TotalAlloc`), then state publication
  cloning/JSON (~100 MiB), `editor.Buffer.Snapshot` 9 MiB, test readback
  diagnostics ~25 MiB. No Go live growth.
- **Type 1.4 MiB:** `document.NewCodeProjection` 5.56 GiB flat (includes
  `rebaseDisplayCode`), `rebaseDisplayCode` 4.20 GiB flat / 9.44 GiB cum,
  `language/treesitter.captureHighlights` 1.25 GiB flat, `collectSyntaxRanges`
  0.97 GiB, `commands.NewRegistry`+`DefaultRegistry` 0.76 GiB, and
  `readVisibleLines`/`encodeVisibleSlice` ~0.84 GiB. The dominant pattern is a
  full-document highlight slice copied twice per keystroke: once in the
  paint-only `DisplayCode` rebase and once again in `NewCodeProjection`.
- **Highlighting off:** `NewRegistry` + `DefaultRegistry` 0.75 GiB, `readVisibleLines`
  0.84 GiB (`editor.(*Buffer).slice` 0.42 GiB + `encodeVisibleSlice` 0.42 GiB),
  state publication 0.95 GiB cum. Still no Go live growth.
- **Redraw 200 PageDown:** total Go cumulative only 17.8 MiB; `windowPresentation`
  / `HighlightsInLimit` / `encodeVisibleSliceV2` dominate.
- **Open+close 100×:** Tree-sitter `captureHighlights` 1.69 GiB flat,
  `collectSyntaxRanges` 1.35 GiB, `go-tree-sitter.newNode` 0.65 GiB,
  `QueryCaptures.Next` 0.53 GiB, `NewCodeProjection` 0.43 GiB, `io.ReadAll` 0.30
  GiB, `NewLoaded`/`NewBuffer` 0.27 GiB.

### Odin tracking attribution (type empty)

Pre-fix `type-empty-odintrack` tracked Odin live allocations rising from
6.45 MiB opened to 17.40 MiB typed-end (peak 17.48 MiB; 1604→5670 live blocks;
cumulative Odin allocations 343 MiB). The top live call site was:

- `.deps/alicorn/third_party/Runa/cache.odin:shape_text_cached` — 10.06 MiB
  in 1,966 live allocations (plus 0.42 MiB of `strings_clone` keys). This is
  Alicorn's LRU shape cache (default soft cap 4,096 entries) filling with
  distinct text prefixes while typing; it also explains the minimal probe's
  +9.7 MiB typing growth and is bounded but sizable.
- The remaining ~75 MiB of committed growth was **not** in Odin's tracked
  allocator, Go's heap (`HeapSys` 11 MiB flat), or Working Set accounting:
  it was the host/thread `context.temp_allocator` arena. Alicorn's host
  `native_accessibility_sync` allocates a full `semantic_snapshot` on
  `context.temp_allocator` on semantic revisions
  (`host/sdl3/accessibility/accesskit.odin:561`), calls
  `semantic_snapshot_destroy` (which cannot return arena pages), and the
  Scratchpad/Alicorn frame loop never calls `free_all(context.temp_allocator)`.
  Scratchpad's workbench description also uses `context.temp_allocator` for
  per-frame rows/formatting. The arena therefore grew by roughly the size of
  one semantic snapshot per revision: ~0.13 MiB/char for a tiny editor, ~1 MiB
  per scroll step for a 13k-line file, and ~10 MiB per open/close cycle.

Post-fix `type-large-odintrack` (after the temp-arena fix) shows tracked live
33.0 MiB (Runa shape cache 11.2 MiB, font/atlas ~3.7 MiB, dynamic arena blocks
2.6 MiB, accessibility projection clones/editor maps ~5.6 MiB) against
2.95 GiB cumulative Odin allocations; Go `HeapSys` is 102.7 MiB with 19.2 MiB
live. The remaining private growth is therefore allocator retention /
fragmentation from high cumulative churn rather than retained live objects.

## Fixes made (all small and opt-in-safe)

1. **Reclaim the thread temp arena once per description pass** —
   `frontends/alicorn/app_layout.odin` `scratchpad_render` calls
   `free_all(context.temp_allocator)` at the start of the pass when a full host
   owns the thread arena (`app.services.windows.data != nil`; direct test
   harnesses may hold their own temp allocations across render calls). This is
   the primary committed-memory fix. Root cause is in the Alicorn host/app
   arena lifetime, so the proper upstream fix is in Alicorn's host loop (reset
   the thread temp arena once per event/frame boundary, and allocate the
   accessibility snapshot from a short-lived scratch arena freed immediately).
   Scratchpad's boundary workaround reclaims both app and previous frame's host
   accessibility snapshot because they share the main thread's default temp
   allocator.
2. **Cache immutable Go command/language registries** —
   `commands/registry.go`, `language/provider.go`. Removes the per-state
   publication rebuild of descriptor slices/maps/closures.
3. **Stop duplicating/rebase-copying the document-sized display syntax cache**
   — `document/document.go`: `SetDerived` shares immutable `Projections.Code`
   slices for the paint-only `DisplayCode`; `rebaseDisplayCode` builds the
   projection in one copy; above `maxDisplayCodeRebaseHighlights` (64 Ki
   spans) intermediate rebasing is skipped until the next derived projection
   arrives. The bridge's presentation path reads `Projections.Code`; tests
   exercise `DisplayCodeProjection` at small sizes and continue to pass.

## Attribution matrix — after fixes

Same driver, freshly built with all three fixes (instrumentation still
default-off).

| Experiment | Go live start→end→idle | Go cumulative delta | Committed private start→end→idle | Change vs before |
| --- | --- | --- | --- | --- |
| Type empty 640 chars | 1.8→2.1→1.9 MiB | +115.2 MiB | 432.9→449.5→449.2 MiB (+16.6) | Go cumulative −60%; private growth −81% |
| Type 1.4 MiB 640 chars | 18.9→21.3→19.2 MiB | +5,145.1 MiB | 533.7→845.1→821.3 MiB (+287.6) | Go cumulative −66%; live −8.2 MiB; private growth −43% |
| Type 1.4 MiB undo disabled | 18.9→28.0→19.2 MiB | +5,190.9 MiB | 534.9→860.3→854.7 MiB (+319.8) | Same as undo-on; no history effect |
| Type 1.4 MiB highlighting off | 4.3→4.6→4.6 MiB | +1,132.4 MiB | 452.2→471.7→470.8 MiB (+18.6) | Go cumulative −43%; private growth −86% |
| Redraw 200 PageDown | 18.9→19.0→18.9 MiB | +15.9 MiB | 536.2→542.4→524.9 MiB (−11.3 by idle) | Growth eliminated |
| Open+close 1.4 MiB ×100 | idle 1.7 MiB; checkpoints 1.7–16.5 MiB | ~62.9 MiB/cycle | 489.6 warm→887.1→890.0 MiB (+400 over 100 cycles, ~4.0 MiB/cycle) | Private slope −60%; WS 176→622 MiB vs 177→1247 MiB |

Post-fix residual: large-document typing still commits ~230 MiB outside the Go
heap while Odin live is 33 MiB and Go live 19 MiB; Odin cumulative allocations
remain 2.95 GiB and Go cumulative 5.1 GiB. Open/close still adds ~4 MiB/cycle
with flat Go live. These residuals are allocator/fragmentation retention and
application churn (repeated full visible-window requests during edits, derived
parse/projection churn, Runa cache, Caliber resource copies), not a live-value
leak. GOGC=25 was tested before the fix: it lowered big-file end private by only
~48 MiB while raising GCs from ~400 to ~1347, and did not affect open/close, so
it is not the primary remedy.

## Next-step recommendations

1. **Alicorn #292 (framework):** reset `context.temp_allocator` once per frame
   (or give the accessibility sync a scratch arena released immediately after
   the snapshot is applied) in both native hosts; add a regression check that
   repeated typed frames / scroll steps do not grow private bytes with a large
   semantic tree. Consider a lower default byte-aware budget for Runa's shape
   cache for editors.
2. **Scratchpad follow-up (bounded, not part of this P0):** coalesce/cool the
   repeated `read_visible_lines` requests per edit (about 25 per typed char in
   these traces), reduce derived projection churn for large files (debounce or
   incremental projection publication), and consider a bounded `GOMEMLIMIT`
   experiment for the Go backend after measuring CPU/latency.
3. Re-run the same matrix in a release package with the founder's allocator /
   WebGPU hints to confirm absolute baselines; this record's relative slopes
   and attribution are independent of the debug baseline.

## Validation

`go run ./cmd/alicorn-dev test` was run after the changes with the
instrumentation disabled by default. It reported every root Go package test
green, the Caliber bridge package green, bridge tests `13/13`, and frontend
behavior tests `283/283` successful (with the existing memory-tracking leak
warnings only). Only `out/` artifacts and this research note were produced; no
Alicorn or Caliber dependency source was modified.

## Post-#313 integration addendum (Alicorn `9636cbd`, app workaround removed)

Integration branch `codex/integrate-313-arena` (based on Scratchpad `main`
`914b1ac`) pinned Alicorn to `9636cbd` (the merge of the #313 owned
accessibility sync arena and host temp-allocator audit) and removed the
application-side `free_all(context.temp_allocator)` workaround from
`frontends/alicorn/app_layout.odin`. The instrumentation and the registry /
projection fixes from `research/issue-292-memory` were retained. Measurements
below used the same driver, diagnostics, debug build and RTX 2080 SUPER
(D3D12), with `SCRATCHPAD_MEM_PROF` plus the opt-in frontend tracking cells.
The #313 build's startup private baseline is lower (~372 MiB vs ~433 MiB), so
compare slopes from opened/settled, as before.

| Experiment | Verified workload | Go live start→end→idle | Go cumulative delta | Committed private start→end→idle | Change vs pre-fix / vs workaround |
| --- | --- | --- | --- | --- | --- |
| Type into empty document | 640/640 chars, 0 retries | 1.8→2.0→1.9 MiB | +110.6 MiB | 376.6→446.1→446.1 MiB (+69.5) | Pre-fix +85.9; workaround +16.6. Worse than expected; only ~19 MiB better than pre-fix |
| Type into 1.4 MiB document | 640/640 chars, 0 retries | 18.9→30.6→19.2 MiB | +5,233.7 MiB | 491.6→917.2→919.8 MiB (+425.6) | Pre-fix +503.7; workaround +287.6. Worse than workaround by 138 MiB |
| Redraw 1.4 MiB (200 PageDown) | hash/length unchanged | 18.9→19.0→18.9 MiB | +16.4 MiB | 490.9→599.0→581.3 MiB (+108.1 end; +90.4 idle) | Pre-fix +207.3; workaround −11.3. Not flat |
| Open+close 1.4 MiB ×100 | hashes/length verified; 0 docs after close | idle 1.7 MiB flat; checkpoints 3.1–16.6 MiB | ~620 MiB/cycle | 444.8 warm→1430.3 end→1440.2 idle (+985.5; ~9.9 MiB/cycle) | Pre-fix +1010 (~9.8/cycle); workaround +400 (~4.0/cycle). Back to pre-fix slope |

Idle behavior: Go live returned to its baseline after GC (1.9 MiB empty,
19.2 MiB large, 18.9 MiB redraw, 1.7 MiB open/close); the redraw cell released
~18 MiB of committed private memory by idle, while the others stayed flat or
slightly higher. Odin tracking cells (`type-empty-odintrack`,
`type-large-odintrack`, `redraw-large-odintrack`,
`open-close-large-odintrack`) showed bounded tracked live heaps of 18.2, 32.9,
30.8 and 10.7 MiB respectively, and runtime scratch peak stayed ≤ 2.3 MiB.
Alicorn's `persistent_requested_bytes_live` plateaued during the workload and
idle samples (144.5 MB empty, 132.1 MB large, 21.7 MB redraw, 27.7 MB
open-close; still drifting from the 18.2/32.9/30.8/10.7 MiB tracking oracle as
noted above), so alicorn persistent bytes stayed bounded; the growth is in the
thread temporary arena.

### Attribution of the remaining growth (hold)

Temporarily binding Scratchpad's own callbacks (`scratchpad_render`,
`scratchpad_render_overlays`, `scratchpad_after_frame`, `editor_text_input`,
`application_wake`, `application_key`, `editor_text_key`,
`application_scheduled_wake`) to `alicorn.runtime_scratch_allocator(rt)` did
not change the matrix (type-empty stayed at +69.5 MiB; runtime scratch calls
rose by only ~91 total), so Scratchpad's application temporaries are not the
source. A temporary `free_all(context.temp_allocator)` at any periodic point in
the per-keystroke cycle (start or end of `scratchpad_render`, end of
`host/sdl3` `sdl3_webgpu_application_handle_event`, end of
`sdl3_webgpu_application_key_down`) dropped type-empty to +14–18 MiB and
redraw to ~+9 MiB, confirming the remaining growth is the thread
`context.temp_allocator` arena.

The remaining allocator is Alicorn runtime trace-reason formatting:
`record_trace(rt, ..., fmt.tprintf(...))` in `runtime/layout.odin`,
`runtime/layout_grid.odin` and `runtime/layout_measure.odin` (plus
`trace_layout_reason_format` in `runtime/runtime_state.odin` and
`menu_shortcut_label` in `runtime/menus.odin`) formats reasons on
`context.temp_allocator`, then `record_trace` copies the string into
`rt.persistent_allocator` and the temporary is never reclaimed. The #313
validation note recorded this as an out-of-scope residual (~86 B/revision in
the minimal probe); in Scratchpad's larger workbench it is ~50–55 MiB over 640
keystrokes (~86 KiB/frame) and ~100 MiB over 200 scroll frames. Passing
`runtime_scratch_allocator` to the WebGPU presenter's `Compositor_Prepare` was
also tested and did not change the numbers, ruling out the compositor default
scratch.

Because removing the application workaround regresses the committed-memory
matrix against the founder's expectations, the integration branch is **held,
not merged to `main`**. The #313 accessibility-sync fix itself holds (the
tracking oracle and scratch peak are bounded and the host snapshot no longer
accumulates), but a follow-up Alicorn fix is needed for runtime trace formatting
before Scratchpad can drop the thread-arena workaround: format trace reasons
with `rt.scratch_allocator` (which is reset at the frame boundary) or directly
into the owned persistent string, rather than `context.temp_allocator`.

### Validation on the held branch

`go run ./cmd/alicorn-dev test` (Alicorn `9636cbd`) passed all root Go
packages, the Caliber bridge, bridge tests `13/13` and frontend tests
`283/283`; `settings_navigation_style_test.odin` was updated because Alicorn's
modal-focus change (`8dcb332`, included in `9636cbd`) now focuses the first
modal control when the overlay opens, making the test's second `focus` call a
no-op; the test now requests the focus-indicator description explicitly.
`smoke --backend=d3d12` passed clean and recovery; the `--renderer` flag and
SDL_GPU renderer no longer exist on `main` `914b1ac` (removed by `6348a50`), so
WebGPU D3D12 is the only smoke target. `go run ./cmd/alicorn-dev build`
reported only the pre-existing stack-reference/stack-size warnings.

## Post-#313 trace-fix addendum (Alicorn `b97e4bd`, hold lifted)

The held integration was completed after fixing the runtime trace-formatting
leak flagged above. Alicorn branch `fix/issue-313-trace-format` was pinned at
`b97e4bd` (commits: `e58c156` format trace reasons in the runtime scratch arena
and `menu_shortcut_label` callers with explicit ownership;
`7b6ff46` add the runtime regression
`test_layout_trace_formatting_does_not_touch_thread_temp_allocator`, which fails
against `c143d04` with 85 ambient allocations / 4,277 bytes on cycle 0 and passes
after the fix; `b97e4bd` move the last runtime frame-local temporary stores in
`visual_parts`/`tab_bar` off the ambient arena). Trace reasons are formatted in
`rt.scratch_allocator` (reset at the next frame boundary) before the immediate
persistent copy, deferred layout reasons are formatted directly into their
owned persistent slot, and `context.temp_allocator` is no longer used by trace
formatting paths.

Rerunning the matrix with only the Alicorn fix still showed +67.6 MiB for
`type-empty`, +416.5 MiB for `type-large`, +100.7 MiB for `redraw-large` and
~9.9 MiB/cycle for open/close. The remaining thread-temporary consumption was
in Scratchpad's own frontend callbacks: per-frame `fmt.tprintf` labels/status
text, editor row/status formatting, workspace tree/tab lists, and temporary
text runs were allocated on `context.temp_allocator` (the removed workaround had
been reclaiming those too). The integration branch now directs application
callbacks' `context.temp_allocator` to `alicorn.runtime_scratch_allocator(rt)`
for the duration of the callback and restores the previous allocator afterward
(`frontends/alicorn/app_scratch.odin`), covering render, overlays, after-frame,
key/text/pointer/drag/scroll/wake/dialog/menu callbacks and floating-window
callbacks. It never resets the host-owned thread temporary arena. The app
workaround remains removed.

Final measurements (same driver, debug build, RTX 2080 SUPER D3D12; fresh
processes; instrumentation default-off; 640/640 keystrokes verified with 0
retries):

| Experiment | Verified workload | Go live start→end→idle | Go cumulative delta | Committed private start→end→idle | Change vs pre-fix / workaround / held |
| --- | --- | --- | --- | --- | --- |
| Type into empty document | 640/640 chars | 1.8→2.2→1.9 MiB | +116.6 MiB | 377.6→397.4→396.9 MiB (+19.8 end; +19.3 idle) | Pre-fix +85.9; workaround +16.6; held +69.5. A repeat of the same build measured +16.0 MiB (378.1→394.1); remaining growth is Runa shape-cache/allocator retention, not the thread arena |
| Type into 1.4 MiB document | 640/640 chars | 18.9→28.1→19.2 MiB | +5,204.8 MiB | 488.2→844.4→858.6 MiB (+356.2 end; +370.5 idle) | Pre-fix +503.7; workaround +287.6; held +425.6. Drops by the ~69 MiB of thread-temp growth |
| Redraw 1.4 MiB (200 PageDown) | hash/length unchanged | 18.9→19.0→18.9 MiB | +15.9 MiB | 483.1→493.7→477.7 MiB (+10.6 end; −5.5 idle) | Pre-fix +207.3; workaround −11.3; held +108.1 end / +90.4 idle. Growth eliminated; idle releases ~16 MiB of committed pages |
| Open+close 1.4 MiB A-100 | hashes/length verified; 0 docs after close | idle 1.7 MiB flat; checkpoints 3.1–16.6 MiB | ~62 MiB/cycle (~620 MiB per 10-cycle checkpoint) | 436.5 warm→834.1 cycle-100→827.5 idle (+397.6; ~4.0 MiB/cycle) | Pre-fix +1010 (~9.8/cycle); workaround +400 (~4.0/cycle); held +985.5 (~9.9/cycle). Slope matches the workaround |

Validation on the completed integration (`b97e4bd`): Go root packages green,
Caliber bridge green, bridge tests `13/13`, frontend tests `283/283` (both
custom-titlebar variants);
`smoke --backend=d3d12` passed clean and recovery; `build` succeeded with only
the pre-existing warnings. The hold on `codex/integrate-313-arena` is lifted and
the branch is merged to Scratchpad `main`.

## Plateau addendum (Alicorn `c9473d7`)

The residuals above were attributed to allocator retention. They were leaks.
Runs long enough to show a plateau, and pprof's blind spot for C memory, are
what separated the two. Three causes, all fixed:

1. **Tree-sitter binding leak (Scratchpad `5363a22`).** In go-tree-sitter 0.25.0
   `QueryCaptures.Next` allocates a `TSQueryMatch` with `C.malloc` and never
   frees it, so a syntax pass leaks one block per capture: about 7 MiB per edit
   in a 1.4 MB file with 20,000 functions. Neither Go's heap counters nor the
   Odin tracker sees it. This was all of the reopen growth. Highlights are now read through
   `QueryMatches`, which frees its match, and sorted into the order the old
   iterator gave. The published highlights were identical for 2,500 Go files and
   for 400 TypeScript files under both the TypeScript and TSX grammars.
2. **Shape cache bounded only by entries (Alicorn `6edf828`).** The driver types
   one ever longer line, and every key cached the whole line again. The cache
   now also stays within 8 MiB.
3. **Presenter temporary memory (Alicorn `c9473d7`).** The WebGPU text pass
   builds a winner per byte for overlapping color spans in
   `context.temp_allocator`, which the host never resets. It is now released
   when a frame has been encoded. The earlier test that ruled the presenter out
   used an empty document, which has no spans.

Same driver and debug build; private MiB:

| Type into the 1.4 MiB file | settled | 320 | 640 | 960 | 1,280 | 1,600 | idle |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Before (640-character run) | 488 | | 844 | | | | 859 |
| With 1 | 473 | | 577 | | 668 | | |
| With 1 and 2 | 481 | 535 | 564 | 588 | 623 | 651 | |
| With 1, 2 and 3 | 480 | 509 | 514 | 521 | 514 | 522 | 518 |

The run with 1 continued to 776 at 1,920 characters and 892 at 2,560. The run
with 1 and 2 stopped just after 1,600 characters because one key was counted
twice, so it has no idle sample.

| Open and close the 1.4 MiB file | warm | 10 | 50 | 100 | idle |
| --- | --- | --- | --- | --- | --- |
| Before | 437 | | | 834 | 828 |
| With 1 | 433 | 475 | 478 | 478 | 426 |

Each row is one run. `HeapSys` is flat at about 102 MiB while typing and 63 MiB
while reopening.

### Still open

- **Allocation churn.** A syntax pass still allocates tens of MiB of Go memory:
  it rebuilds every highlight, fold, symbol and selection range of the document
  for each edit. This costs CPU and does not accumulate.
- **Long lines: fixed after this run.** In the 2,560-character run the time per
  key rose from 33 ms to about 500 ms as the line grew (debug build). Shaping,
  caret lookup and the source-to-display mapping were quadratic in the line's
  length; they are now linear (Alicorn `594f9c1`, Scratchpad `7f3d1f8`). Median
  time per key, one run each: 29 ms before and after in the first 160
  characters, 118 ms before and 49 ms after at 960 to 1,120, and 212 ms before
  and 56 ms after at 1,440 to 1,600. Private memory was 534 MiB at 1,600 and 519
  idle.
- Not measured: idle beyond 30 s, sessions of hours, other document sizes,
  release builds, other platforms.
