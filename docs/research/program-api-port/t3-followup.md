Follow-up change, in the same project directory and under the same rules as before (see common.md).

Now make the confirmation dialog reusable from the floating document window and the main window, and ensure cancelling restores focus in both.

- Clear Recent keeps behaving exactly as it does now, using the reusable dialog.
- In the floating document window, the "Return to tabs" button now asks first: "Return this document to the main window?", with the buttons "Return" and "Cancel". Cancel has keyboard focus when the question opens. Cancel or Escape closes the question, leaves the document floating and returns keyboard focus to "Return to tabs". Return does what the button did before.
- The question belongs to the window that asked it: it appears only there.

`./test.sh all` was reporting 12 failures that had nothing to do with your work; they came from a fault in the script, which is now fixed. Add or extend tests, append a section "Follow-up" to `TRIAL.md` with the same headings, and keep your final reply to five lines.
