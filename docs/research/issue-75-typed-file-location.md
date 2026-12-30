# Scratchpad #75: typed file-location slice

This first slice defines a typed, workspace-relative source location and a
pure resolver for an already-open document. It is not a general resource
registry or a file-opening service.

`File_Location` carries a relative path, one-based line and grapheme column,
and optional document ID, document-instance ID, and editor-revision guards. The
resolver matches the path against the current workspace and open-document
snapshot, checks every supplied identity guard, then maps the grapheme column
through the current editor projection. A separate adapter installs the result
through the existing owned, revisioned `Editor_Reveal_Request`.

Resolution fails closed for absolute or traversing paths, missing or ambiguous
open documents, stale identity/revision, invalid coordinates, and a source
projection that is not available at the requested line. Resolving a reference
does not mutate the editor's caret, selection, pending navigation, or document.

The focused Odin tests cover Unicode grapheme-to-UTF-8 mapping, owned reveal
request creation, unsafe and missing paths, ambiguous matches, stale document
and projection state, and line/column boundaries.

This slice does not yet open closed files, route references from terminal or
Git producers, implement Follow/Pin, or persist cross-window reference state.
Those need producers and independent Git-view state and remain follow-up work
under #75.
