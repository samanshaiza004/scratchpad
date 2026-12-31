# AliKit source snapshot

This source snapshot is vendored from `samanshaiza004/alicorn-kit` under the
MIT License. The command-palette and Tree View baseline came from commit
`856447e2083a2261d8f5b01a8ca436142f597de5`. The recorded terminal-view pilot,
its tests, fixtures, example, and guide were ported from upstream commit
`2d34879cc92fa1d5cd92478a3b6d00ecc6ba3110`.

The snapshot includes the UI-independent tree model, Alicorn tree presentation,
command palette, and recorded terminal-view pilot. The terminal viewer consumes
recorded TVS1 snapshots only. It does not connect to a shell, PTY, Ghostty, or
any live terminal session; it must not be described as an interactive terminal.
Update the snapshot from a reviewed AliKit commit and record the source commit
for each imported set of files.

Scratchpad carries a compatibility backport of the Tree View focus and
selection fixes upstreamed in AliKit commit
`cff5c029`. The backport synchronizes the tree's model from matching semantic
focus before key handling and row description, and applies pointer selection
after all rows in the current description have been built. The rest of AliKit
`main` is not vendored because its scoped-input integration requires the newer
Alicorn revision; update the dependency and snapshot together when adopting that
API. The terminal-view pilot is copied from the exact upstream commit listed
above and does not replace or modify these backports.

Scratchpad also carries one local command-palette presentation change: the
modal overlay anchors the fit-content panel at a stable top inset
(`justify=.Start`) instead of centering it, so the Quick Open search field does
not move when the result count changes. The rest of the palette package is the
reviewed snapshot above. Port this anchoring change to `samanshaiza004/alicorn-kit`
before the next snapshot update and record the upstream commit here.

Other vendored changes must be ported upstream before they are added here.
