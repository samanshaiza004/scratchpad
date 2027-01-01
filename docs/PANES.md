# Panes

A window can show several files, Git views and terminals at once. This guide
describes unreleased work after v0.2.0.

## Arranging

Every command is in the **Panes** menu and the command palette.

- **Split Right** and **Split Down** open the current file again beside itself.
  The two editors share the document and its undo history, and each has its own
  caret, selection, scroll position and folds.
- Drag a tab to another pane to move it there, or to the edge of a pane to split
  it. **Move Tab to …** does the same from the keyboard.
- **Focus Pane …**, **Make Pane Wider** and its relatives, **Even Out Panes**,
  **Swap with Next Pane** and **Merge Pane into Its Neighbour** work on the
  focused pane.
- **Zoom Pane** shows one pane alone until it is used again. The others keep
  their state.
- **Lock or Unlock Pane** keeps the files in a pane as they are. A file opened
  from elsewhere goes to another pane, or to a new one if every pane of files is
  locked. Tabs can still be moved in by hand.
- **Undo Layout Change** and **Redo Layout Change** concern only where things
  are. They never touch text or Git, and editor undo never moves a pane.

**Arrange for Code**, **Git** and **Review** are three arrangements. Each keeps
the changes made to it. **Reset This Arrangement** starts the current one afresh.

History and Diff each have one view. Opening one that is already on screen moves
or focuses it.

## Terminals

Closing a terminal's tab hides it: the shell keeps running, and a chip at the
end of the tabs says how many are hidden. **Show Hidden Terminals** brings them
back. Only **End This Terminal's Shell**, or quitting, ends a shell. A terminal
has one view, so splitting one opens a new shell.

Hold Cmd (Ctrl elsewhere) and click a file name in a terminal, such as
`src/main.go:12:5` or `app.ts(12,5)`, to open that place. **Open the Selected
File Name** does it from a selection. The text comes from a program, so it is
not trusted: it is read only when you ask, can name only files inside the
workspace, and can only show one. A name that is missing, outside the workspace
or ambiguous is reported and opens nothing.

## After a restart

The panes, tabs and arrangements come back, as described in
[Session restoration](SESSION-RESTORATION.md). Terminals come back without their
shell or output, each with a Start Shell button.
