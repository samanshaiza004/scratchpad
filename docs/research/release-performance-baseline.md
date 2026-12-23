# Release-build performance baseline

Measured 2026-12-23. How quickly a key shows, how smoothly large files scroll,
and what the window costs at rest, in the optimized build people would run.

## Summary

| Target | Result | Met |
| --- | --- | --- |
| Ordinary typing under 8 ms | 95% of keys within 4.0 ms | yes |
| Typing in a 1.4 MB file under 16 ms | 7.0 ms | yes |
| 1,600-character line under 16 ms | 3.9 ms | yes |
| 10,000-character line under 33 ms | 18.9 ms | yes |
| Large files scroll at 60 FPS | 1.4 MB Go file about 164 FPS; 8 MB log about 56 FPS | **not the log** |
| Opening and closing files keeps memory bounded | 465 MiB at cycle 10, 469 MiB at cycle 100 | yes |
| Idle under 0.1% CPU | at most 0.08% of one core | yes |

Where a target has several workloads, the slowest is shown. Every typing result
is the 95th percentile.

Shaping only the changed part of a line is not needed to meet these targets.

## What was measured

- Scratchpad `5240cf2`, Alicorn `43993fa`, `alicorn-dev build --release`, no
  profiler attached. The timing records come from `--timings`, which stores
  counters while running and prints them at exit.
- Windows 10, Ryzen 5 7600X, RTX 2080 SUPER, D3D12, 164 Hz display. One machine.
- `tools/measure_latency.py`: three runs per workload, each with 80 keys, 60 ms
  apart, in a fresh process with an empty profile. Each run saves the file and
  checks that every character arrived in the right place.

Latency runs from just before the driver posts a key to the return of the first
present after it. That frame shows the character; syntax colors come later. The
display adds its own delay, which this does not see. Keys are posted to the
window, so keyboard hardware and driver time is not included either.

Fast typing by a script is a different question. Keys here are far enough apart
that each one finishes before the next.

## Typing

| Workload | P50 ms | P95 ms | P99 ms | max ms | CPU per key ms | private MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 200-line Go file | 3.2 | 4.0 | 4.3 | 4.7 | 27 | 392 |
| 1.4 MB Go file, top | 5.0 | 6.7 | 9.2 | 9.8 | 133 | 509 |
| 1.4 MB Go file, page 40 | 5.0 | 7.0 | 7.6 | 7.8 | 135 | 521 |
| 8 MB log | 4.2 | 5.0 | 5.5 | 5.8 | 70 | 435 |
| 1,600-character code line, start | 2.6 | 3.4 | 3.6 | 3.7 | 14 | 388 |
| 1,600-character code line, middle | 3.1 | 3.9 | 5.0 | 5.1 | 14 | 389 |
| 1,600-character code line, end | 2.6 | 3.5 | 3.6 | 3.8 | 13 | 386 |
| 1,600-character mixed-direction line, end | 2.3 | 3.2 | 3.2 | 4.1 | 6 | 380 |
| 10,000-character code line, start | 11.7 | 15.0 | 16.9 | 16.9 | 55 | 401 |
| 10,000-character code line, middle | 14.6 | 18.9 | 20.1 | 20.3 | 64 | 402 |
| 10,000-character code line, end | 13.2 | 15.8 | 18.1 | 21.9 | 64 | 400 |
| 10,000-character unbroken word, end | 11.8 | 13.4 | 15.1 | 17.4 | 21 | 397 |
| 10,000-character minified JSON, end | 11.4 | 12.3 | 12.7 | 16.3 | 19 | 394 |
| 300 KB minified JSON on one line, start | 17.6 | 19.0 | 19.6 | 20.3 | 39 | 402 |
| 300 KB minified JavaScript on one line, start | 17.9 | 19.6 | 22.0 | 23.2 | 41 | 405 |

CPU per key covers all of the process's threads. In the 1.4 MB file it is five
times that of a small file, while the character still shows within 10 ms: the
extra time is spent after the frame or beside it. See
[CPU per key](#where-the-cpu-per-key-goes).

## Wheel scrolling

The driver sends a notch every 4 ms for three seconds. Times are between
presents of frames that handled a wheel event; at 164 Hz a refresh is 6.1 ms.

| Workload | frames | P50 ms | P95 ms | P99 ms | max ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1.4 MB Go file | 600 | 6.1 | 6.3 | 11.8 | 18.1 |
| 8 MB log | 530 | 17.8 | 20.4 | 25.1 | 26.4 |

The log was the same in nine runs, about 56 FPS. See
[why the log scrolled slowly](#why-the-log-scrolled-slowly).

## Idle and repeated opening

| Idle, 20 s | CPU, % of one core | private MiB |
| --- | ---: | ---: |
| 200-line Go file | 0.00 | 388 |
| 1.4 MB Go file | 0.00 and 0.08 | 475 |

`tools/memory_matrix.py --cells open-close-large --cycles 100` on the same build:
private memory was 403 MiB after cycle 1, 465 after 10, 471 after 50, 469 after
100 and 473 once idle. The live Go heap returned to 1.7 MiB.

## Runs that were thrown out

- Another program was compiling during part of the second full set. Keys took up
  to 305 ms in those workloads, and one saved file did not match what was typed.
  All those workloads were repeated on a quiet machine, and every file matched.
  See [the saved file that did not match](#the-saved-file-that-did-not-match).
  The driver now repeats a run when other programs use more than one
  core, waits up to five seconds for a save, and keeps a file that does not match.
- In the first set, before the pin moved to `5240cf2`, one key at the end of the
  1,600-character line took 143 ms and the next 35 ms. Six later runs did not
  repeat it.

## The saved file that did not match

Scratchpad had a fault that explains it. The backend refused any command based
on an older application state, including Save and typed text. Parsing, Git and
file watching change that state by themselves, so one of them finishing between
the last key and Save was enough: Save failed with "based_on_revision 55 does
not match current application revision 56" and the file lacked the last keys. The
same refusal in the middle of typing set the text aside instead of adding it to
the document. A loaded machine makes the overlap more likely.

The driver did not keep the file or a picture, so this cannot be proven to be
what happened in that run. The driver had a fault of its own that could do the
same: it posted the S of Ctrl+S, which a busy window can receive before Control.
Both are fixed.

An edit now depends on its own document only. A document revision is never
reused for different bytes, so the document's instance and revision are enough
to reject an edit made against other text. Save writes what the document holds
when it runs.

| Check | Before | After |
| --- | --- | --- |
| `TestEditsAndSavesSurviveUnrelatedApplicationChanges` | edit refused | passes |
| `test_typing_then_saving_at_once_writes_every_character` | 20 bytes missing from the file | passes |
| `test_optimistic_replacements_converge_and_stale_chain_recovers`, repeated | 3 of 72 failed | 0 of 160 failed |

The last one is issue #85, which had the same cause.

`test_closing_right_after_typing_never_loses_text` closes the window at 40
different moments after a key. It always stopped to ask, and the saved file always
held every key. It passed without a further change.

## Why the log scrolled slowly

Moving three lines cost work in proportion to the document. The time was not in
Scratchpad's frame, the renderer or the GPU: the log's frames took less CPU than
the Go file's. It was in the host's accessibility sync after each frame. Every
scrolled frame changes the accessible scroll position, and the sync then copied
all of the document's accessible text twice and compared it.

A headless probe scrolled 60 steps of three lines in a release-optimized build:

| Document | Frame P50 | Sync P50 before | Sync P50 after |
| --- | ---: | ---: | ---: |
| 10,000 lines of 95 bytes | 0.7 ms | 1.5 ms | 0.10 ms |
| 20,000 lines of 95 bytes | 0.6 ms | 2.8 ms | 0.11 ms |
| 40,000 lines of 95 bytes | 0.6 ms | 5.7 ms | 0.14 ms |
| 84,000 lines of 95 bytes (8 MB) | 0.7 ms | 12.5 ms | 0.20 ms |
| 160,000 lines of 95 bytes | 0.7 ms | 24.9 ms | 0.34 ms |
| 20,000 lines of 40 bytes | 0.9 ms | 1.2 ms | 0.14 ms |
| 20,000 lines of 250 bytes | 0.5 ms | 7.5 ms | 0.14 ms |
| 8,000 lines of 1,000 bytes (8 MB) | 0.3 ms | 12.5 ms | 0.14 ms |
| 13,000 lines of Go, highlighted | 1.2 ms | 1.9 ms | 0.19 ms |

Bytes decide the cost, not lines or highlighting. Shaping and layout stay the
same at every size. Alicorn `b9651fea` fixes the sync. The probe has no platform
adapter, so it does not include what Windows does with the update.

A second cost grew with the square of the size. Finding a line read the file
from its start, because an unedited file was one piece of the buffer. A page
near the end of 8 MB took 3.5 ms and now takes 0.01 ms. Waiting for an opened
file's accessible text went from 1.1 s to 0.01 s at 84,000 lines, and from 4.4 s
to 0.46 s at 160,000.

The table under [Wheel scrolling](#wheel-scrolling) is from before these
changes. The window itself has not been measured again yet.

## Where the CPU per key goes

A headless probe typed 60 keys, 60 ms apart, and read CPU time per thread and a
Go profile. Its totals are close to the ones measured in the window.

| Document | Syntax analysis | Accessible text | Everything else |
| --- | ---: | ---: | ---: |
| 300-line Go file | 18 ms | under 1 ms | about 18 ms |
| 1.4 MB Go file | 73 ms | 56 ms | about 5 ms |
| 8 MB log | none | 75 ms | about 5 ms |

- **Syntax analysis.** Parsing is already incremental and is under 3% of it. The
  rest walks the whole new tree again for highlights, symbols and syntax ranges.
- **Accessible text.** Each accepted edit reads the whole document again and
  finds every grapheme boundary in it. For 8 MB that takes 291 ms, of which
  269 ms is the boundaries. A newer key cancels the older pass.

Neither delays the character. Nothing was changed here yet.

## Not covered

Other GPUs, displays, and macOS or Linux; the delay of the display itself;
sessions of several hours; and changes on `main` after `5240cf2`.
