#!/usr/bin/env python3
"""Validate common snapshots and summarize repeated T0 process runs."""

from __future__ import annotations

import json
import pathlib
import statistics
import sys


def load(path: pathlib.Path) -> dict:
    with path.open(encoding="utf-8") as stream:
        return json.load(stream)


def median(records: list[dict], key: str) -> float:
    return statistics.median(record[key] for record in records)


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: summarize.py RESULTS_DIR", file=sys.stderr)
        return 2
    results_dir = pathlib.Path(sys.argv[1])
    workloads = ("interactive", "compiler", "resize", "tui", "unicode", "scrollback", "hidden")
    print("| Workload | Adoption p95 µs (cvt / Ghostty) | Peak RSS MiB (cvt / Ghostty) | Snapshot bytes copied at engine boundary (cvt / Ghostty) | Caliber bytes copied (cvt / Ghostty) |")
    print("|---|---:|---:|---:|---:|")
    for workload in workloads:
        rows: dict[str, list[dict]] = {"cvt": [], "ghostty": []}
        for engine in rows:
            matches = sorted(results_dir.glob(f"{workload}-{engine}-run-*.json"))
            if not matches:
                raise RuntimeError(f"missing {workload}/{engine} results in {results_dir}")
            rows[engine] = [load(path) for path in matches]
        count = len(rows["cvt"])
        if len(rows["ghostty"]) != count:
            raise RuntimeError(f"{workload}: engine run counts differ")
        for cvt, ghostty in zip(rows["cvt"], rows["ghostty"], strict=True):
            if cvt["fixture_sha256"] != ghostty["fixture_sha256"]:
                raise RuntimeError(f"{workload}: fixture digest differs")
            if cvt["snapshot_sha256"] != ghostty["snapshot_sha256"]:
                raise RuntimeError(f"{workload}: canonical snapshot digest differs")
            for field in ("cols", "rows", "cursor_x", "cursor_y", "alternate", "cursor_visible", "scrollback_rows"):
                if cvt[field] != ghostty[field]:
                    raise RuntimeError(f"{workload}: {field} differs ({cvt[field]} vs {ghostty[field]})")
        cvt, ghostty = rows["cvt"], rows["ghostty"]
        adoption = f"{median(cvt, 'output_to_adoption_p95_ns') / 1000:.1f} / {median(ghostty, 'output_to_adoption_p95_ns') / 1000:.1f}"
        peak = f"{median(cvt, 'peak_rss_bytes') / 1048576:.1f} / {median(ghostty, 'peak_rss_bytes') / 1048576:.1f}"
        engine_copy = f"{median(cvt, 'engine_boundary_copied_bytes') / 1024:.1f} KiB / {median(ghostty, 'engine_boundary_copied_bytes') / 1024:.1f} KiB"
        caliber_copy = f"{median(cvt, 'caliber_copied_bytes') / 1024:.1f} KiB / {median(ghostty, 'caliber_copied_bytes') / 1024:.1f} KiB"
        print(f"| {workload} | {adoption} | {peak} | {engine_copy} | {caliber_copy} |")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError, RuntimeError) as error:
        print(f"terminal-vt summary failed: {error}", file=sys.stderr)
        raise SystemExit(1)
