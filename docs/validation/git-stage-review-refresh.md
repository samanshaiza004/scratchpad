# Git stage-review refresh benchmark

This benchmark compares the current `sourcecontrol.Load` refresh, including
stage-review capture, with the previous status/ref/history refresh path. The
benchmark-only baseline skips repository guards and stage-review fingerprints;
the production path keeps those checks.

## Method

- Host: macOS 27.2.1, Apple M1, `darwin/arm64`
- Go: 1.27.2
- Git: 2.54.0 (Apple Git-157)
- Command: `go test -run '^$' -bench '^BenchmarkGitSnapshotRefresh$' -benchmem -benchtime=500ms -count=2 ./sourcecontrol`
- Fixtures: temporary committed repositories with 50 base files for the 0/1
  changed cases, and 50 or 200 changed tracked files for the larger cases.
- Values below are medians of the two reported `ns/op` and `B/op` samples.

## Results

| Changed files | Previous refresh | Current refresh with review | Median added latency |
| ---: | ---: | ---: | ---: |
| 0 | 77.0 ms | 415.1 ms | 338.1 ms |
| 1 | 78.9 ms | 398.9 ms | 320.0 ms |
| 50 | 117.2 ms | 570.2 ms | 453.0 ms |
| 200 | 76.1 ms | 503.2 ms | 427.1 ms |

The paired runs show a material refresh cost: approximately 0.32–0.45 seconds
on this host. Per-refresh allocations rose from roughly 0.35–0.43 MiB to
1.9–17.2 MiB as changed-path fingerprints were captured and rechecked. The
50-file samples had noticeable run-to-run latency variation.

These are local synthetic-repository measurements, not user-facing latency
targets. Git subprocess startup contributes to both paths, and the baseline
does not provide the stage safety guarantees. Use this as evidence for a
separate refresh-cost investigation; preserve the review consistency checks
when considering any optimization.
