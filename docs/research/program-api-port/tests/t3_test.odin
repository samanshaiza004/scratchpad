package main
import "core:sync"
import "core:testing"
import "alicorn:testui"
@(test)
accept_t3_clear_recent_asks_first :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !accept_open(&h, t, {{"small.txt", "hello\n"}}) { return }
	accept_command(&h, action_id_for(ACTION_WORKSPACE_RECENT))
	if !app_harness_describe(&h) { return }
	count := len(h.app.backend.state.recent_workspaces)
	if !testing.expect(t, count > 0, "the harness workspace is recent") { return }
	QUESTION :: "Clear the recent workspaces list?"
	cancels := [2]bool{true, false}
	for escape in cancels {
		if !accept_click(&h, .Button, "Clear Recent") { return }
		app_harness_settle(&h, "ask")
		accept_shows(&h, QUESTION)
		testing.expect_value(t, len(h.app.backend.state.recent_workspaces), count)
		accept_focused(&h, .Button, "Cancel")
		if escape { app_harness_key(&h, .Escape) } else { accept_click(&h, .Button, "Cancel") }
		app_harness_settle(&h, "cancel")
		accept_hides(&h, QUESTION)
		testing.expect(t, h.app.recent_workspaces_open, "cancelling returns to Recent Workspaces")
		testing.expect_value(t, len(h.app.backend.state.recent_workspaces), count)
		accept_focused(&h, .Button, "Clear Recent")
	}
	accept_click(&h, .Button, "Clear Recent")
	app_harness_settle(&h, "ask")
	accept_click(&h, .Button, "Clear")
	app_harness_settle(&h, "clear")
	testing.expect_value(t, len(h.app.backend.state.recent_workspaces), 0)
	accept_hides(&h, QUESTION)
}
