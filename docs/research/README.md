# Research and design investigations

These notes capture design questions, implementation options, and evidence gathered while developing Scratchpad. A research document may predate the implementation it discusses; check its opening scope and date before treating recommendations as current behavior.

## Current and reusable research

- [Semantic zoom](semantic-zoom.md) — source-anchored reduced views and construction cost.
- [Pinned source ranges](pinned-source-ranges.md) — multi-range source mapping and editing constraints.
- [Theme audit](issue-30-theme-audit.md) — semantic theme roles and appearance coverage.
- [UI sizing dogfood](ui-sizing-dogfood.md) — measured use of Alicorn's public UI helpers.
- [Windows static SDL dogfood](windows-static-sdl-dogfood.md) — package-build and dependency provenance investigation.
- [Workbench views and pane groups (#71)](issue-71-workbench-views-and-pane-groups.md) — stable view identity, shared resources, pane-tree ownership, and a staged implementation plan.
- [Terminal sessions and attention (#81, #82)](issue-81-82-terminal-sessions-and-attention.md) — hiding, detaching and ending, a server compared with tmux, threats, and what can be known about a shell.
- [Tree-sitter options](TREE-SITTER-OPTIONS.md) — parser dependency and integration choices.
- [Release performance baseline](release-performance-baseline.md) — key-to-present latency, scrolling, idle CPU and reopening memory in the release build, against targets.
- [Program API port](program-api-port/README.md) — authoring tasks, acceptance tests and benchmark used to compare Alicorn's old and new application API.
- [Issue #292 memory attribution](issue-292-memory-attribution.md) — live vs cumulative vs committed memory matrix, top allocators, and the temp-arena/Runa-cache findings for Alicorn #292.
- [AliKit editor and terminal feasibility](alikit-editor-terminal-feasibility.md) — Scratchpad editor extraction boundaries, staged AliKit slices, terminal emulator comparison, and cross-platform acceptance gates.

For what is implemented now, use the [roadmap](../PLAN.md), [Alicorn coverage](../frontends/alicorn/PARITY.md), and [changelog](../../CHANGELOG.md). Earlier experiments and superseded proposals are indexed in [engineering history](../history/README.md).
