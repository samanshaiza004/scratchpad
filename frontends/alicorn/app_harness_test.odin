package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import "alicorn:testui"
import bridge "./bridge"

// The whole application on testui: the render procedures and callbacks the
// host is given, the real backend, and its worker threads.

App_Harness :: struct {
	t: ^testing.T,
	app: ^App,
	ui: testui.Test_Handle(App),
	workspace: string,
	binding_keys: [3][1]alicorn.Binding_Key,
	binding_strokes: [3][1][]alicorn.Binding_Key,
	bindings: [3]alicorn.Command_Binding,
	wakes: int,
	descriptions: int,
	evidence: App_Harness_Evidence,
}

App_Harness_File :: struct { name, text: string }

// F1 to F3 open the views under test, through the command path menus use.
APP_HARNESS_GO_TO_SYMBOL :: testui.Key.F1
APP_HARNESS_SHOW_TASKS :: testui.Key.F2
APP_HARNESS_SHOW_LINKS :: testui.Key.F3

@(private="file") current_harness: ^App_Harness

// The caller holds backend_integration_test_mutex. Close a harness even when
// opening it failed.
app_harness_open :: proc(
	h: ^App_Harness,
	t: ^testing.T,
	files: []App_Harness_File,
	// Fail any turn that leaves the screen different from a fresh description.
	// It describes twice, so only a test that counts work turns it off.
	check_stale := true,
	loc := #caller_location,
) -> bool {
	h.t = t
	h.evidence.test = loc.procedure
	current_harness = h
	// Preferences, session, recovery and logs must not be the person's own.
	if os.get_env(SCRATCHPAD_CONFIG_DIR_ENV, context.temp_allocator) == "" {
		testing.expect(t, false, "these tests need SCRATCHPAD_CONFIG_DIR; run them with tools/alicorn.sh test")
		return false
	}
	workspace, workspace_error := os.make_directory_temp("", "scratchpad-harness-*", context.allocator)
	if workspace_error != nil { testing.expect(t, false, "the workspace should be created"); return false }
	h.workspace = workspace
	for file in files {
		if os.write_entire_file_from_string(fmt.tprintf("%s/%s", workspace, file.name), file.text) != nil {
			testing.expectf(t, false, "%s should be written", file.name)
			return false
		}
	}
	library, found := os.lookup_env("SCRATCHPAD_BACKEND_LIBRARY", context.temp_allocator)
	if !found { testing.expect(t, false, "these tests need the staged backend"); return false }

	app := new(App)
	h.app = app
	if !testing.expect(t, application_create(app), "the workbench should be created") { return false }
	app.backend_library = strings.clone(library)
	app.workspace_path = strings.clone(workspace)

	keys := [?]alicorn.Key_Spec{.F1, .F2, .F3}
	actions := [?]string{ACTION_WORKSPACE_GO_TO_SYMBOL, ACTION_DOCUMENT_SHOW_TASKS, ACTION_DOCUMENT_SHOW_LINKS}
	for &binding, index in h.bindings {
		h.binding_keys[index] = {{key=keys[index]}}
		h.binding_strokes[index] = {h.binding_keys[index][:]}
		binding = {command=action_id_for(actions[index]), strokes=h.binding_strokes[index][:], scope="Global", preempt_text=true}
	}
	program := scratchpad_program(app)
	program.render = app_harness_render
	program.bindings = {bindings=h.bindings[:]}
	program.on_command = application_menu_command
	status: testui.Status
	h.ui, status = testui.open(app, program, width=1200, height=760, check_stale=check_stale)
	if !testing.expect(t, app.backend.started, app.error_message) { return false }
	return app_harness_expect_ok(h, "open Scratchpad", status) && app_harness_settle(h, "startup")
}

app_harness_close :: proc(h: ^App_Harness) {
	if h.app != nil {
		// No test may leave a description reading state a command has freed.
		testing.expectf(h.t, h.app.state_replaced_during_description == 0,
			"%d descriptions had backend state replaced underneath them", h.app.state_replaced_during_description)
		// Closing stops the application, as its host does.
		if h.ui.runtime != nil { testui.close(&h.ui) } else { application_stop(h.app) }
		delete(h.app.backend_library)
		delete(h.app.workspace_path)
		free(h.app)
	}
	if h.workspace != "" {
		_ = os.remove_all(h.workspace)
		delete(h.workspace)
	}
	app_harness_evidence_destroy(h)
	current_harness = nil
}

app_harness_render :: proc(app: ^App, ui: ^gui.UI) {
	current_harness.descriptions += 1
	scratchpad_render(app, ui)
}

app_harness_expect_ok :: proc(h: ^App_Harness, what: string, status: testui.Status) -> bool {
	app_harness_note_step(h, what, status)
	if status != .Ok { app_harness_report(h, fmt.tprintf("%s: %v (%s)", what, status, testui.last_turn_diagnostic(&h.ui))) }
	return testing.expectf(h.t, status == .Ok, "%s: %v (%s)", what, status, testui.last_turn_diagnostic(&h.ui))
}

app_harness_key :: proc(h: ^App_Harness, key: testui.Key) -> bool {
	return app_harness_expect_ok(h, fmt.tprintf("press %v", key), testui.step(&h.ui, {kind=.Key, key=key}))
}

app_harness_describe :: proc(h: ^App_Harness) -> bool {
	return app_harness_expect_ok(h, "describe again", testui.refresh(&h.ui))
}

app_harness_open_file :: proc(h: ^App_Harness, name: string) -> bool {
	opened := bridge.backend_command(&h.app.backend, "open_path", path=fmt.tprintf("%s/%s", h.workspace, name))
	defer bridge.backend_command_result_destroy(&opened, context.allocator)
	if !testing.expectf(h.t, opened.ok, "open %s: %s", name, opened.message) { return false }
	handle_command_result(h.app, h.ui.runtime, &opened)
	return app_harness_describe(h) && app_harness_settle(h, name)
}

// Every command this process has sent to the backend, from any thread.
app_harness_backend_commands :: proc(h: ^App_Harness) -> u64 {
	sync.mutex_lock(&h.app.backend.command_mutex)
	defer sync.mutex_unlock(&h.app.backend.command_mutex)
	return h.app.backend.request_id
}

// Expects an application that has settled to do nothing at all.
app_harness_expect_idle :: proc(h: ^App_Harness, what: string, period := 400*time.Millisecond) {
	wakes, descriptions, commands := h.wakes, h.descriptions, app_harness_backend_commands(h)
	started := time.tick_now()
	for time.tick_since(started) < period {
		delivered, ok := app_harness_deliver_wake(h)
		if !ok { return }
		if !delivered { time.sleep(time.Millisecond) }
	}
	wakes, descriptions, commands = h.wakes-wakes, h.descriptions-descriptions, app_harness_backend_commands(h)-commands
	testing.expectf(h.t, wakes == 0 && descriptions == 0 && commands == 0,
		"%s: %d wakes, %d descriptions and %d backend commands in %v without any input", what, wakes, descriptions, commands, period)
}

@(private="file")
app_harness_deliver_wake :: proc(h: ^App_Harness) -> (delivered, ok: bool) {
	if !testui.wake_pending(&h.ui) { return false, true }
	h.wakes += 1
	return true, app_harness_expect_ok(h, "wake", testui.wake(&h.ui))
}

// Delivers the wakes that have already arrived, without waiting for more.
app_harness_deliver_wakes :: proc(h: ^App_Harness) -> bool {
	for {
		delivered, ok := app_harness_deliver_wake(h)
		if !delivered || !ok { return ok }
	}
}

// Delivers wakes as a host does until none has arrived for a while and no
// structural view is waiting for the parser. An application that keeps waking
// itself, or waits for ever, fails here instead of hanging.
app_harness_settle :: proc(h: ^App_Harness, what: string, quiet := 150*time.Millisecond, limit := 5*time.Second) -> bool {
	started := time.tick_now()
	last := started
	wakes, descriptions, commands := h.wakes, h.descriptions, app_harness_backend_commands(h)
	waiting := true
	for waiting || time.tick_since(last) < quiet {
		if time.tick_since(started) > limit {
			app_harness_report(h, fmt.tprintf("%s: not idle after %v", what, limit))
			return testing.expectf(h.t, false,
				"%s: not idle after %v (waiting for the parser: %v), having taken %d wakes, %d descriptions and %d backend commands", what, limit, waiting,
				h.wakes-wakes, h.descriptions-descriptions, app_harness_backend_commands(h)-commands)
		}
		delivered, ok := app_harness_deliver_wake(h)
		if !ok { return false }
		waiting = h.app.structural_view_owned && !h.app.structural_view_window.ready
		if delivered { last = time.tick_now() } else { time.sleep(time.Millisecond) }
	}
	return true
}

// Tests that build their own runtime call the host callbacks directly. A host
// describes the window after each of these, so they request that here.
test_host_describes_next :: proc(rt: ^alicorn.Runtime) {
	alicorn.invalidate_root(rt, "the host describes after a callback")
}

test_host_key :: proc(app: ^App, rt: ^alicorn.Runtime, key: alicorn.Application_Key) -> bool {
	handled := application_key(app, gui.Application_Context(rt), key)
	if handled { test_host_describes_next(rt) }
	return handled
}

test_host_text_input :: proc(app: ^App, rt: ^alicorn.Runtime, owner: alicorn.Node_ID, event: alicorn.Hosted_Text_Input_Event) {
	editor_text_input(app, gui.Application_Context(rt), owner, event)
	test_host_describes_next(rt)
}

test_host_wake :: proc(app: ^App, rt: ^alicorn.Runtime) {
	application_wake(app, gui.Application_Context(rt))
	test_host_describes_next(rt)
}
