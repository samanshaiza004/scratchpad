#!/usr/bin/env python3
"""Write the shared, deterministic VT byte streams used by both consumers."""

from __future__ import annotations

import hashlib
import json
import pathlib
import sys


def decoded(text: str) -> bytes:
    return (
        text.replace("<ESC>", "\x1b")
        .replace("<CR>", "\r")
        .replace("<LF>", "\n")
        .replace("<BS>", "\b")
        .replace("<TAB>", "\t")
        .encode("utf-8")
    )


def fixtures() -> dict[str, str]:
    compiler = []
    for i in range(1800):
        compiler.append(
            f"<ESC>[90m[{i:04d}/1800]<ESC>[0m compiling "
            f"pkg/unit_{i % 37:02d}.go: symbol_{i:04d} type-check ok<CR><LF>"
        )
    compiler.append("<ESC>[32mBUILD-SUCCESS 0042<ESC>[0m<CR><LF>")

    scrollback = [f"SCROLLBACK-LINE-{i:04d} deterministic output<CR><LF>" for i in range(1600)]
    scrollback.append("SCROLLBACK-END-1599<CR><LF>")

    hidden = [f"hidden-worker {i:04d}: received chunk; state pending<CR><LF>" for i in range(1800)]
    hidden.append("HIDDEN-OUTPUT-END<CR><LF>")

    return {
        "interactive": "$ echo hello<CR><LF>hello<CR><LF>$ <ESC>[D",
        "compiler": "".join(compiler),
        "resize": "",
        "tui": (
            "<ESC>[?1049h<ESC>[?25l<ESC>[2J<ESC>[H"
            "╭──────────────────────────────────────────────╮<CR><LF>"
            "│ Scratchpad terminal comparison                │<CR><LF>"
            "│ FULL SCREEN READY                             │<CR><LF>"
            "│ alternate screen, cursor hidden               │<CR><LF>"
            "╰──────────────────────────────────────────────╯"
        ),
        "unicode": (
            "CJK: 端末の表示幅<CR><LF>"
            "combining: é and ñ<CR><LF>"
            "emoji: 👩🏽‍💻 🧑‍🚀 family: 👨‍👩‍👧‍👦<CR><LF>"
        ),
        "scrollback": "".join(scrollback),
        "hidden": "".join(hidden),
    }


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: gen_fixtures.py OUTPUT_DIR", file=sys.stderr)
        return 2
    output = pathlib.Path(sys.argv[1])
    output.mkdir(parents=True, exist_ok=True)
    rows = {}
    for name, source in fixtures().items():
        path = output / f"{name}.vt"
        path.write_text(source, encoding="utf-8", newline="")
        data = decoded(source)
        rows[name] = {"bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}
    (output / "manifest.json").write_text(
        json.dumps({"fixture_contract": 1, "workloads": rows}, indent=2) + "\n",
        encoding="utf-8",
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
