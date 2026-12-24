# Validation

Five layers, each catching what the one before it cannot.

| Layer | Asks | Where | Runs in |
|---|---|---|---|
| Domain | Are documents, Git, search and recovery right? | Go packages, `frontends/alicorn/bridge` | `alicorn.ps1 test` |
| TestUI | Does input do the right thing, and is it announced? | `*_test.odin` (`access_test.odin`, `git_ui_test.odin`) | `alicorn.ps1 test` |
| Paint inspection | Is what would be drawn readable and whole? | `contrast_test.odin`, `cut_text_test.odin`, `scene_snapshot_test.odin` | `alicorn.ps1 test` |
| GPU readback | Did the GPU draw each scene? | `tools/check-scene-captures` | by hand, nightly compatibility CI |
| Native acceptance | Do windows, input methods and assistive technology behave? | `alicorn.ps1 smoke`, and a person | CI (smoke), release (person) |

## Scenes

| Scene | Headless | GPU capture |
|---|---|---|
| Empty start screen | `start` | `start` |
| Workspace with many files | | `workspace` |
| Markdown with interactive tasks | `markdown-tasks` | `markdown` |
| Command palette | `command-palette` | `command-palette` |
| Quick Open | `quick-open` | `quick-open` |
| Settings and theme preview | `settings` | `settings` |
| Git diff | `git-diff` | `git-diff` |
| Git history | `git-history` | `git-history` |
| Detached editor | | `detached` |
| Narrow window, enlarged text | `cut_text_test.odin`, 760x600 at 200% | `large-text` (200%, default window size) |

## GPU captures

```powershell
.\tools\alicorn.ps1 build
```

```powershell
go run ./tools/check-scene-captures
```

It needs a desktop session and a GPU, and takes a few minutes. It opens the
built application once per scene and theme, with a throwaway profile
(`SCRATCHPAD_CONFIG_DIR`), and stops it when the picture has been written. Pictures go to
`out/scenes/<theme>/<scene>/scene.png`. No picture is compared with a stored
one, because fonts and drivers differ between machines. The checks are that
something was drawn, that each scene differs from the plain workspace, and that
the themes differ from each other. Look at the pictures when a change is meant to
be visible.

What the pictures do not show:

- **The other graphics API.** WebGPU picks one per machine, Vulkan on the
  Windows machine used so far. The smoke run takes `--backend=d3d12` or
  `--backend=vulkan`.
- **Other scales.** DPI is that of the machine that runs the capture.

Look at the pictures. The automatic checks passed while the Git sidebar's file
list had no height, because the rest of each picture was in order.
`git_sidebar_layout_test.odin` now holds that case.

## Against a newer Alicorn

`.github/workflows/alicorn-compatibility.yml` builds Scratchpad nightly against
Alicorn `master` (or a ref chosen when run by hand) and runs the tests, the
smoke run and the captures. The pin does not change. To do the same locally:

```powershell
$env:ALICORN_CANDIDATE_ROOT = 'C:\path\to\alicorn'
```

```powershell
.\tools\alicorn.ps1 test --allow-alicorn-revision
```

## Not automated

A person still has to check these before a release:

- input method composition, including at fractional display scales;
- Narrator and VoiceOver reading the main workflows, with AccessKit's known
  limits in mind;
- keyboard-only use of a whole session;
- dragging tabs between windows, and focus when moving between them.

## Profiles

No automated or trial run may touch the real profile. Set
`SCRATCHPAD_CONFIG_DIR` to a temporary directory: preferences, themes, logs,
session, recovery and recent workspaces all move there. Changing `HOME` is not
enough. A smoke run, or any run with `SCRATCHPAD_ISOLATED_PROFILE=1`, refuses to
start without it. The smoke commands also check the resolved directory before
launching and fail if a file in the real profile changes, so close Scratchpad
first.
