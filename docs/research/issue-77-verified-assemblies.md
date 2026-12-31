# Scratchpad #77: verified assembly probe

**Research prototype**

This is a bounded experiment in pairwise Git merge compatibility and
sequential patch replay from one declared base. It is not product behavior, a
cache, or a badge. A successful tree result says nothing about semantic or
runtime correctness, tests, intent, or whether either change was independently
verified.

## Identity model

Every `Snapshot` contains the complete commit OID and the complete tree OID
resolved from that commit. An input `Change` is the pair of an exact base
snapshot and an exact tip snapshot. The probe checks that each commit resolves
to the supplied tree, both changes name the requested base, and the base commit
is an ancestor of each tip. Abbreviated OIDs and mismatched or stale snapshots
are rejected.

An `Assembly` stores two independent observations:

- **Merge-compatible**: Git `merge-tree` succeeds for both operand orders.
- **Order-independent**: binary patches `base -> A` and `base -> B` are
  sequentially applicable in both orders against isolated indexes initialized
  from the exact base tree, and both replay orders produce the same full tree
  OID.

Compatibility does not imply order independence. Merge compatibility uses Git's
merge drivers; replay uses the generated patches and index state. A replay
conflict or command failure makes order independence false. Replay checks patch
applicability and tree commutativity, not semantic or runtime correctness.

## Probe bounds and command

The package invokes Git using argument vectors, never a shell. Each command has
a three-second timeout and stdout/stderr are each capped at 1 MiB. It calls
`git merge-tree --write-tree --merge-base=<base> <first-tip> <second-tip>` in
both orders. A successful output's first line is retained as the full merge
tree OID. Git exit status 1 is recorded as a merge conflict; other merge-tree
command errors are returned to the caller.

For order independence, it computes `git diff --unified=0 --binary
--full-index <base-commit> <tip-commit>` for each change. For each order, it
creates a distinct temporary `GIT_INDEX_FILE`, runs `git read-tree <base-tree>`,
applies each patch in turn with `git apply --cached --binary --unidiff-zero -`,
then records `git write-tree`. A failure in either direction is retained as a
failed replay and makes `OrderIndependent` false. The user worktree and ordinary
index are not used for replay.

This deliberately narrow probe does not verify behavior or independent change
quality, does not apply changes to a worktree, and does not establish a reusable
product identity beyond the recorded Git OIDs.

The probe uses the repository's configured Git merge behavior. In particular,
Git may invoke a configured custom merge driver. Such a driver can accept a
conflict and choose a side, so callers should treat a clean result as evidence
about that repository configuration and environment.

## Synthetic fixture evidence

Tests create temporary Git repositories and commits locally. With Git
2.54.0 (Apple Git-157), the disjoint-edit fixture produced:

| Evidence | Full OID |
| --- | --- |
| Base commit | `0e183571211272b7ba4b462944fca7a918af227d` |
| Base tree | `23d80ebceb0cea2de5a445422199ba2ec17cafb9` |
| Left tip commit | `c9521df366cf1498ab491f19d4cced1ef7c6e7ab` |
| Left tip tree | `b899eaa94801d85e1e5c250e2c528f3b2065dd5d` |
| Right tip commit | `add4f5175591c3f9a4afa25f0b9ab5a8819850fb` |
| Right tip tree | `2d48b490a05591ac80ca1417467ef7efee429bb7` |
| Both merge-tree result trees | `6de37f04d90566c0ca27691c03767b96ea42d305` |
| Both sequential replay result trees | `6de37f04d90566c0ca27691c03767b96ea42d305` |

Both merge-tree directions were clean and had matching OIDs. Sequential patch
replay was also clean and returned the same tree in both orders. A separate
same-file fixture changes the first and third lines independently; replay is
clean and equal in both orders. Another fixture changes the same line
differently on both tips; merge-tree and patch replay both report conflict.
For the same-file independent-edit fixture, both replay orders produced tree
`e4df26e189ba0b45dabc8eca2893273b5e5c5dfc` from base tree
`23d80ebceb0cea2de5a445422199ba2ec17cafb9`.

A genuine clean, order-dependent result is constructible when Git has an
asymmetric custom merge driver. The test commits
`.gitattributes` with `shared.txt merge=keep-ours`, configures
`merge.keep-ours.driver=true`, then has both tips replace the same line with
different text. Git invokes the driver for the conflict; it returns success
without changing the current side's result. Reversing the merge arguments
therefore returns the other tip's tree, while both invocations exit cleanly.
The captured full OIDs are:

| Evidence | Full OID |
| --- | --- |
| Base commit | `a792ef0fc2a2576487457b1693a97964c8e6d35b` |
| Base tree | `818f3942498f961b16c01f3405f539af658507c7` |
| Left tip commit | `82903c085a8276154b6fc3107fe5263cd5d84da8` |
| Left tip tree and left then right result | `908c9cb2b4c86c3ff5e177af65e59996bc00bf40` |
| Right tip commit | `e84fb387a963c6ee1ccb24b0a87d7e9816d94eb7` |
| Right tip tree and right then left result | `e03a6bc0f47134622152840e238d00095162498b` |

This fixture is merge-compatible, but patch replay is not order-independent:
the two base-to-tip patches conflict when applied sequentially. Its clean
merge-tree result depends on the configured driver and its “ours” behavior.
This demonstrates why merge compatibility and patch replay need separate
evidence and predicates.

The tests also reject a tip whose supplied tree OID is wrong, a change whose
declared base differs from the requested base, and a repository path that makes
Git fail. The implementation and tests are isolated in
[`changeassembly/`](../../changeassembly/); this research note is intentionally
not linked from product documentation.
