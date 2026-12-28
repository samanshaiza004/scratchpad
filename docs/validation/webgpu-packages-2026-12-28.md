# WebGPU packages, 2026-12-28

`tools/verify_package.py` again, after the faults from
[2026-12-27](webgpu-packages-2026-12-27.md) were fixed. The method and the machines
are the same. All 11 checks pass on every machine.

The archives are the application of `984f4e0` on Alicorn `4cc0fcd`, built by a
temporary workflow with the steps of "Consumer package candidates".

| Machine | Result |
| --- | --- |
| Windows Server (hosted) | 11 of 11 |
| Ubuntu 22.04 and 26.04 containers | 11 of 11 |
| macOS 15 and 26 arm64 (hosted) | 11 of 11 |

New in the checks:

- Dragging a tab out opens a second window on macOS. The window behind it stays put.
- After Save As the document stays in its tab and typing continues without a click.
- On macOS the Save panel suggests the document's own name, and Cmd+A in the panel
  selects that name, not the document.
- In the second window: select all, cut, copy, paste and undo act on that window's
  document only.
- After the second window closes, the first press in the main window counts: the tab
  can be dragged out again at once. On macOS that press used to be lost every time.
- After the second window closes, typing goes on in the document's tab without a click.
- End after Select All drops the selection. This check found that it did not, so the
  next typed character replaced the whole document, in any window.
- A screen reader is told the application's name and each window's title.
- On Linux under X11, reported positions match the screen.

On macOS 15 and 26 the tab was also dragged out, typed in and returned 20 times each
before the last fix and 10 times each after it. Typing in the second window worked
all 60 times. One earlier package check on macOS 15 lost that typing once; the cause
is not known and it did not happen again.

## Limits

- Input was synthesized by the system. Nobody dragged a tab by hand on a Mac.
- Linux ran under X11 with a software Vulkan driver. A physical graphics card and a
  Wayland session were not tested. Wayland does not tell an application where its
  windows are, so positions there are relative to the window.
- The accessibility trees were read by a program. No screen reader was run.
- The second window has no tabs to drag back; its "Return to tabs" button was used in
  the repeats only.
