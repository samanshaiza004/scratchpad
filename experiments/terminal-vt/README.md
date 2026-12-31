# Terminal VT feasibility experiment (T0)

This is an opt-in comparison of [`libghostty-vt`](https://github.com/ghostty-org/ghostty/blob/main/PACKAGING-LIBGHOSTTY.md) and [`charm.land/cvt`](https://pkg.go.dev/charm.land/cvt) behind one terminal snapshot envelope. It does not add either emulator to Scratchpad or AliKit's required dependencies.

The probe exercises identical deterministic output streams at 80×24 and 100×32: byte-at-a-time interactive output, compiler output, 600 resize changes, alternate-screen TUI output, CJK/combining/emoji text, 1,600 lines of scrollback, and output with one snapshot after the full hidden batch. Both engines use a 2,000-line maximum scrollback. TVS1 contains the active viewport text, dimensions, cursor, active-screen/cursor flags, and scrollback row count. Trailing empty viewport rows are omitted. Each run checks a fixture digest, a canonical snapshot digest, and terminal metadata.

## Run on macOS

Prerequisites are Go with cgo enabled, Odin, a C compiler and archiver, Python 3, Zig 0.17.x, and the Scratchpad Caliber build artifacts. From the Scratchpad root, first run:

```sh
./tools/alicorn.sh build
```

Then run the experiment:

```sh
./experiments/terminal-vt/run.sh
```

The runner downloads the official libghostty-vt 1.0.0 source and dependency tarballs into ignored `.out/`, verifies their published SHA-256 checksums, builds for macOS 14+, and runs five fresh processes per workload. Set `TERMINAL_VT_RUNS=1` for a quick smoke run or `TERMINAL_VT_GHOSTTY_PREFIX` to use a separately installed 1.0.0 build. Raw JSON, TVS1 snapshots, binaries, and generated fixtures stay under `.out/`.

## What the measurements mean

`output_to_adoption_p95_ns` measures one output/resize event through snapshot production and a Caliber publish/read round trip. The report takes the median of that per-process p95 across repeated runs. It is not GPU presentation latency. `engine_boundary_copied_bytes` counts Ghostty's explicit snapshot buffer copy from libghostty's C allocation into the Odin-owned buffer; cvt's engine and TVS1 serializer are both in Go, so that field is zero. `caliber_copied_bytes` counts the two copies in the Caliber round trip. Peak RSS and process CPU include terminal and bridge work. Ghostty's own terminal resident-byte estimate is also in its raw JSON.

Idle wake counts come from Caliber's wake sequence during a 100 ms quiet interval; they do not measure a live PTY reader or the Alicorn host event loop. The workloads replay terminal bytes and do not spawn a shell, send interactive input through a PTY, or render a GPU frame. The probe measures the Caliber data boundary but does not yet exercise Scratchpad's real Go-to-Odin hosted session end to end. This is a feasibility and architecture-cost comparison, not a production integration benchmark.

## T0 results

The clean helper build passed on 2026-12-31: it downloaded the two official
1.0.0 archives, verified both SHA-256 values, and built the library for
`aarch64-macos.14.0`. The end-to-end probe then passed five fresh processes per
workload. In all seven workloads, both engines produced the same canonical
snapshot digest and terminal metadata for the shared fixture.

Environment: macOS 27.2.1 (arm64), Apple M1 MacBook Air, 8 GiB RAM; Odin
`dev-2026-12:709b1cf51`, Go `1.27.2`, Zig `0.17.0`, Caliber release build.
Numbers below are medians across five processes of each process's p95, CPU,
and peak RSS measures:

| Workload | Output-to-adoption p95 µs (cvt / Ghostty) | CPU ms (cvt / Ghostty) | Peak RSS MiB (cvt / Ghostty) | Engine snapshot copy KiB (cvt / Ghostty) | Caliber copy KiB (both) | Idle wakes / 100 ms (both) |
|---|---:|---:|---:|---:|---:|---:|
| Interactive bytes | 45.0 / 4.0 | 9.1 / 7.3 | 7.0 / 6.5 | 0 / 0.9 | 1.8 | 0 |
| Compiler output | 651.0 / 31.0 | 27.2 / 8.2 | 22.7 / 8.4 | 0 / 65.5 | 131.1 | 0 |
| Rapid resize | 283.0 / 34.0 | 92.0 / 23.7 | 15.7 / 7.3 | 0 / 14.1 | 28.1 | 0 |
| Full-screen TUI | 253.8 / 83.0 | 8.3 / 7.5 | 7.4 / 6.6 | 0 / 0.5 | 0.9 | 0 |
| Unicode and emoji | 164.1 / 62.0 | 8.3 / 6.7 | 7.2 / 6.5 | 0 / 0.1 | 0.3 | 0 |
| Scrollback navigation | 443.2 / 25.0 | 13.9 / 8.4 | 15.3 / 7.7 | 0 / 16.7 | 33.4 | 0 |
| Hidden output batch | 116.9 / 38.0 | 17.5 / 8.4 | 18.3 / 8.1 | 0 / 1.5 | 3.0 | 0 |

The median direct probe artifacts were 5,668,642 bytes for the Go/cvt
executable, 319,104 bytes for the Odin/Ghostty executable, 2,214,328 bytes for
`libghostty-vt`, and 464,024 bytes for `libcaliber_ffi`. Counting each
executable and its direct non-system dylib gives about 6.13 MB for cvt and
2.997 MB for Ghostty. These are unsigned probe files, not complete `.app`
packages; signing, packaging metadata, and runtime dependency closure were not
measured.

## T0 assessment

**GO: use Ghostty for the next bounded integration prototype. Do not promote it
to the production default yet.** On these deterministic workloads it had lower
output-to-adoption latency, CPU, and peak RSS, and its direct probe artifacts
were smaller after including the Ghostty dylib. The C ABI and Odin adapter also
work against the official clean-built library. This is enough evidence to
justify integrating a real session next.

This does not establish terminal compatibility or end-to-end application
performance. The probe replays bytes; it does not launch a PTY, accept
interactive input, run a live Go-to-Odin hosted session, render a GPU frame, or
exercise accessibility. It was run on one macOS/Apple Silicon host. Windows and
Linux builds, full-screen application compatibility, and clean-machine packaged
acceptance remain open. Keep `cvt` as a measured comparison/fallback until the
real PTY integration answers those questions; keep both emulators optional to
AliKit and Scratchpad's ordinary build.
