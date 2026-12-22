# Frontend baseline before the architecture work

Recorded from `dde1235` (the `alicorn:ui` port plus the Git sidebar fix), on
Windows with Alicorn `35b1ed6` and Odin `dev-2026-12`.

## Tests and size

| Measure | Value |
|---|---:|
| Go/Caliber bridge tests | 13 pass |
| Frontend tests | 265 pass |
| `main.odin` | 4,550 lines |

## Representative scenes

`frontends/alicorn/scene_snapshot_test.odin` renders these through the same
procedures the application gives `gui.run`, and logs a line per scene. The
fingerprint covers node kinds, strings, rounded bounds and colours, and leaves
node identity out so that moving code does not change it.

| Scene | Nodes | Paint commands | Fingerprint |
|---|---:|---:|---|
| start | 10 | 10 | `a2f695903c89b609` |
| settings | 55 | 48 | `3f3466b465b558d3` |
| quick-open (400 paths) | 30 | 35 | `fa2c7932a4fc89af` |
| command-palette | 17 | 27 | `236e172f7ca15678` |
| markdown-tasks | 35 | 18 | `217f045e3f74b2f4` |
| git-sidebar | 44 | 49 | `cba968e5d37b1de1` |
| git-history | 72 | 70 | `319623687d749b20` |
| git-diff | 64 | 72 | `d204f7e251d8dcb0` |

A forced re-description of each took between 40 and 120 microseconds in a
debug test build. That is a single-machine order of magnitude, not a budget:
it covers description and layout, not GPU work.

The fingerprints are a record, not an assertion. A change that is meant to
alter a screen changes its fingerprint; a change that only moves code must not.

## Not covered

- GPU pixels, window chrome, IME, screen readers and DPI transitions.
- A workspace tree with real files, and a detached editor window.
- A narrow window with enlarged text: Alicorn has no text-scale preference yet.

## The task checkbox seen ticked on first launch

A manual check of the port found a task ticked and its document modified. The
launch command had opened no file, yet by the first screenshot two files were
open and a folder was expanded, after the window had sat for 25 minutes, so
manual input is the likely cause. Describing a task list arms no toggle and
queues no edit; `test_describing_markdown_tasks_queues_no_edit` holds that.

## Changes since this baseline

The `main.odin` and Git file splits and the Quick Open restructuring left every
fingerprint as recorded above. The adaptive Git sidebar and history toolbar
change the three scenes that show them:

| Scene | Nodes | Paint commands | Fingerprint |
|---|---:|---:|---|
| git-sidebar | 47 | 49 | `f3bc0924c61ecd84` |
| git-history | 80 | 70 | `443021125027649e` |
| git-diff | 67 | 72 | `8608c032dae59995` |

After the authoring, visual, interaction and validation work (Alicorn
`ab03ca3`, 278 frontend tests):

| Scene | Nodes | Paint commands | Fingerprint |
|---|---:|---:|---|
| start | 10 | 10 | `a2f695903c89b609` |
| settings | 55 | 48 | `3f3466b465b558d3` |
| quick-open (400 paths) | 30 | 35 | `96050a6d2d9e8afa` |
| command-palette | 17 | 27 | `236e172f7ca15678` |
| markdown-tasks | 35 | 18 | `217f045e3f74b2f4` |
| git-sidebar | 48 | 50 | `8b97fb098edc8221` |
| git-history | 80 | 70 | `99357be4a7528639` |
| git-diff | 67 | 72 | `011fe59512a37918` |

Alicorn has a text-size preference after all, and the frontend now follows it,
so the two "not covered" notes about enlarged text above are out of date. The
missing workspace and detached-window scenes are GPU captures now; see
[VALIDATION.md](VALIDATION.md).
