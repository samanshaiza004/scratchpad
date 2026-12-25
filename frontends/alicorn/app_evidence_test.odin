package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"
import "alicorn:testui/capture"

// Evidence of what a harness test did: pictures and element trees on request, and
// a report of the window as it stood when a test first failed. They go to
// SCRATCHPAD_HEADLESS_DIR, which `alicorn-dev test` sets to out/headless.

App_Harness_Evidence :: struct {
	test: string,
	steps: [dynamic]string,
	reported: bool,
}

@(private="file")
evidence_path :: proc(h: ^App_Harness, name: string) -> string {
	directory := os.get_env("SCRATCHPAD_HEADLESS_DIR", context.temp_allocator)
	return fmt.tprintf("%s/%s/%s", directory if directory != "" else "out/headless", h.evidence.test, name)
}

// Writes <name>.png and <name>.json from one frame, once running transitions
// have ended. The picture needs a graphics driver but no display.
app_harness_capture :: proc(h: ^App_Harness, name: string, loc := #caller_location) -> bool {
	for elapsed := 0; elapsed < 2000 && alicorn.motion_activity(h.ui.runtime).active_owners > 0; elapsed += 16 {
		if !app_harness_expect_ok(h, "finish a transition", testui.advance_time(&h.ui, 16_000_000)) { return false }
	}
	path := evidence_path(h, name)
	problem := capture.take(&h.ui, path)
	return testing.expectf(h.t, problem == "", "capture %s: %s", path, problem, loc=loc)
}

// Expects nothing left to do but blink the caret: no wake waiting, no running
// transition, and no work scheduled for later.
app_harness_expect_settled :: proc(h: ^App_Harness, what: string, loc := #caller_location) -> bool {
	if !app_harness_settle(h, what) { return false }
	work := testui.scheduled_work(&h.ui)
	settled := work.kinds <= {.Caret_Blink} && !testui.wake_pending(&h.ui)
	if !settled { app_harness_report(h, fmt.tprintf("%s: still scheduled: %v", what, work.kinds)) }
	return testing.expectf(h.t, settled, "%s: still scheduled: %v, the next in %d ms", what, work.kinds, (work.next_ns-min(work.next_ns, h.ui.now_ns))/1_000_000, loc=loc)
}

app_harness_note_step :: proc(h: ^App_Harness, what: string, status: testui.Status) {
	append(&h.evidence.steps, fmt.aprintf("%v  %s", status, what))
}

// Writes what the window showed at the first failure, and the steps before it.
app_harness_report :: proc(h: ^App_Harness, reason: string) {
	if h.evidence.reported || h.ui.runtime == nil { return }
	h.evidence.reported = true
	path := evidence_path(h, "failure")
	problem := capture.take(&h.ui, path, {problem=reason})
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&sb, "%s\n\nsteps, oldest first:", reason)
	for step in h.evidence.steps { fmt.sbprintfln(&sb, "  %s", step) }
	work := testui.scheduled_work(&h.ui)
	fmt.sbprintfln(&sb, "\nclosed: %v\nwake waiting: %v\nscheduled: %v\napplication error: %q", testui.closed(&h.ui), testui.wake_pending(&h.ui), work.kinds, h.app.error_message)
	if request, open := testui.pending_dialog(&h.ui); open { fmt.sbprintfln(&sb, "panel: %v %q", request.kind, request.title) }
	fmt.sbprintfln(&sb, "last turn: %s", testui.last_turn_diagnostic(&h.ui))
	if problem != "" { fmt.sbprintfln(&sb, "no picture: %s", problem) }
	fmt.sbprintln(&sb, "\nnamed elements:")
	snapshot := alicorn.semantic_snapshot_borrow(h.ui.runtime, context.temp_allocator)
	for node in snapshot.nodes { if node.label != "" { fmt.sbprintfln(&sb, "  %v %q", node.role, node.label) } }
	if directory := strings.trim_suffix(path, "/failure"); !os.exists(directory) { _ = os.make_directory_all(directory) }
	_ = os.write_entire_file_from_string(fmt.tprintf("%s.txt", path), strings.to_string(sb))
	fmt.eprintfln("what the window showed: %s.txt, .png and .json", path)
}

app_harness_evidence_destroy :: proc(h: ^App_Harness) {
	for step in h.evidence.steps { delete(step) }
	delete(h.evidence.steps)
}
