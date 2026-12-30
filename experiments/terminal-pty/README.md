# Terminal PTY lifecycle probe

This isolated test module probes the process and PTY boundary only. It creates
a child from the current Go test executable with fixed argv and environment
values; it does not invoke a shell or interpolate user input into a command.
The output collector retains at most 4 KiB and continues draining, and child
launches have a five-second deadline. Completed-child cases wait for process
exit, close the PTY to release the parent's handles, then collect drained
output. The cancellation case uses a 250 ms deadline and closes the PTY after
`Wait`.

## Run

From this directory:

```sh
go test -count=1 -v ./...
```

The tests cover input/output round-trip, PTY resize to 101×37, a child exit
status of 23, context cancellation, and handle teardown. macOS and Linux use
Unix PTYs; Windows uses ConPTY. The platform-specific child implementation
checks the actual terminal dimensions through the platform console API.

## Dependency and platform review

The probe pins `github.com/aymanbagabas/go-pty` v0.2.3, published 2026-05-17
and MIT-licensed. Its upstream repository and release metadata were checked
for this probe. It supports Unix PTYs and Windows ConPTY;
the Windows path requires a Windows version with ConPTY (Windows 10 version
1809 or later). The module declares Go 1.25.0, compatible with this repository's
Go 1.25.5 root module. This nested `go.mod` keeps every dependency out of the
root module.

The pinned module graph includes `github.com/creack/pty` v1.1.24 (MIT),
`github.com/u-root/u-root` v0.16.0 (Apache-2.0), `golang.org/x/crypto` v0.51.0
(BSD-3-Clause), and `golang.org/x/sys` v0.44.0 (BSD-3-Clause). The `u-root`
module has a broad transitive module graph, although the probe's compiled
dependency set is limited to those four modules and go-pty. Their licenses and
the module graph are packaging and attribution inputs if the PTY layer is ever
promoted. This probe makes no release or vendoring decision.

## Evidence limits and gate

The current tests establish a macOS lifecycle round-trip on the machine that
ran this probe. Linux is suitable for a local/CI run. The Windows source and
ConPTY path cross-compile, but this environment does not establish native
Windows runtime behavior; run the command on a supported Windows host to prove
that. Cross-compilation alone does not establish ConPTY teardown behavior.
The tests also do not establish process-tree cleanup for grandchildren, shell
startup behavior, Unicode/VT parsing, terminal emulation, input encoding,
scrollback, rendering, focus/accessibility, packaging, or product performance.

#41 remains gated because it has no product terminal and this probe proves
only a narrow PTY/process lifecycle. Before a product decision, the project
still needs terminal-core and renderer evidence, Windows runtime validation,
process-tree teardown coverage, and packaging review. No product UI or
workbench integration belongs to this probe.

## Sources

- [go-pty v0.2.3](https://github.com/aymanbagabas/go-pty/tree/v0.2.3)
- [go-pty package documentation](https://pkg.go.dev/github.com/aymanbagabas/go-pty@v0.2.3)
- [Microsoft ConPTY session requirements](https://learn.microsoft.com/en-us/windows/console/creating-a-pseudoconsole-session)
