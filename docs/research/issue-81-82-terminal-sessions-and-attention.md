# Scratchpad #81 and #82: terminal sessions that outlive a view, and attention

**Research note, 2026-12-31.** Based on the pane work on branch `panes`. This
records findings and recommendations. Only what "Already true" lists is built.

## Already true

- A session has its own ID and is separate from its view. Hiding its view does
  not end it. Ending it is a separate command.
- One session has at most one view, so there is one PTY size and one source of
  input.
- Nothing a shell does opens, moves or focuses a pane.
- Output is not recorded. A restart restores the layout and not the output.

## Words

| Action | View | Shell | Output |
| --- | --- | --- | --- |
| Hide | gone | runs | kept in memory |
| Detach (not built) | gone | runs in another process | kept there |
| End | stays, marked ended | ended | kept until the view closes |
| Archive (not built) | any | any | written to disk, by choice |
| Start again from the layout | new | new | none |

Starting again is not recovery, so the interface says the shell has ended.

## Two views of one session

Recommended policy, if it is built:

- The emulator, its screen and its scrollback belong to the session. Scroll
  position and selection belong to the view.
- One view holds the session. It sets the PTY size and is the only one that
  types. Focusing another view does not take over; a visible Take Over does.
- Other views show the holder's grid, clipped or scrolled. They never resize it.

Our viewer state is already separate from the session's snapshot, but the
snapshot covers one visible screen. Two scroll positions need the adapter to
produce a snapshot for a given viewport. That is the first piece of work.

## A separate server

Each shell already has its own worker process, connected by pipes. When
Scratchpad goes away the pipe closes, and the worker ends the shell. Measured on
one Apple silicon Mac with `/bin/cat` as the child: one worker uses 9.1 MiB, and
after its input closed both it and its child were gone when checked 0.7 s later.

| | Today's workers | Own server | tmux control mode |
| --- | --- | --- | --- |
| Survives closing the window | yes | yes | yes |
| Survives quitting or a crash of Scratchpad | no | yes | yes |
| Survives a crash of the server | not applicable | no | no |
| Survives a reboot | no | no | no |
| Added delay | none | one local socket hop | a hop, and text parsing |
| Screen state | ours | ours, moved to the server | tmux keeps its own; ours would be a second |
| Packaging | ships today | a helper that outlives the app, with its own updates | needs tmux installed; no native Windows build |
| New failures | none | version mismatch after an update, orphaned shells | tmux version differences |

The hop is not the obstacle. A round trip over a local socket pair between two
threads took 23 µs at the median and 61 µs at p99 for 16 bytes, and 43 µs and
116 µs for 16 KiB (5,000 each). That is a lower bound: it excludes a second
process, framing and the emulator. tmux itself was not measured.

In [control mode](https://github.com/tmux/tmux/wiki/Control-Mode) tmux sends
output as text notifications. A client affects the window size only after it sets
its own size, and can ask tmux to pause a pane that falls behind. Both are worth
copying.

**Recommendation: do not build a server now.** It buys survival across quit and
crash, and costs a second lifecycle, an update protocol and a way to find and end
orphaned shells. If people ask for that survival, move the existing worker behind
a per-user socket. Offer tmux as something to run inside a terminal, not as a
foundation.

## Threats

| Threat | Today | Needed before going further |
| --- | --- | --- |
| Output that makes the terminal answer back, and so type | The adapter installs no reply callback, so queries get no answer | Any reply must come from a fixed list and contain no text taken from output |
| Output that writes the clipboard (OSC 52) | Not connected | Keep off, or ask each time |
| Links whose text hides their target (OSC 8) | Not connected; links are plain text | Show the whole target before opening, and allow few schemes |
| Output naming a file outside the workspace | Refused, links on disk included; only a deliberate click reads it | The same rule for every new producer |
| Output that imitates Scratchpad | Drawn inside the terminal only | Attention items must show who sent them and never take their text as a command |
| Writing to another session | No interface for it | Permission per session, with a lease that ends |
| An old handle reaching a new session | IDs are not reused while the app runs | Handles must carry the run they came from |
| Secrets in scrollback | In memory only, bounded, never saved | Recording is opt-in per session and visible while on |
| Prompt injection through output given to an agent | No agent access | Treat output as data, and ask before any typing it leads to |

Escape sequences have caused real harm in several terminals: see
[this survey](https://dgl.cx/term), and a report of output
[planting a command in the clipboard](https://bugzilla.gnome.org/show_bug.cgi?id=795774).

Typing into a shell can run anything. Reading status, reading bounded output,
starting, typing and ending should therefore be five separate permissions, with a
log of the last three. Typing should never be included in another.

## Attention (#81)

What a session can be known to be doing depends on the source:

| State | Source | Certain |
| --- | --- | --- |
| Ended, with its exit code | The worker | yes |
| Running | The worker | yes, but not whether it is busy |
| At a prompt, or the last command's result | Shell integration marks (OSC 133) | only when the shell sends them |
| Waiting for an answer | Guessing from the screen | no |

A quiet shell is not an idle one. Without shell integration only the first two
can be shown, so a queue built today would hold little more than "a shell ended".

Recommended order:

1. Mark a hidden or background terminal whose shell ended, with its exit code.
   The hidden chip is already the one-line form. It needs no new wakeups, because
   the worker reports the exit.
2. Read OSC 133 marks. That gives the compact form: command, running or done, and
   result. Output can forge these marks, so they may inform and must not act.
3. Only then a queue, and only if step 2 leaves people looking through tabs. Going
   to an item should use the same route as a file reference, which respects locked
   panes.

Guessing prompts from the screen is not recommended. The issue's own test, whether
people still have to look for themselves, cannot be answered before step 2.
