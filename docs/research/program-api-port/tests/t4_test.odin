package main
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"
import bridge "./bridge"
@(test)
accept_t4_recent_workspaces_filter :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !accept_open(&h, t, {{"small.txt", "hello\n"}}) { return }
	for name in ([]string{"alpha", "beta", "Gamma"}) {
		path := fmt.tprintf("%s/%s", h.workspace, name)
		_ = os.make_directory(path)
		workspace_address_request_switch(h.app, h.ui.runtime, path, false)
		if !app_harness_describe(&h) || !app_harness_settle(&h, name) { return }
	}
	accept_command(&h, action_id_for(ACTION_WORKSPACE_RECENT))
	app_harness_describe(&h); app_harness_describe(&h)
	accept_focused(&h, .Text_Field, "Filter workspaces")
	row :: proc(h: ^App_Harness, suffix: string) -> bool {
		for path in h.app.backend.state.recent_workspaces { if strings.has_suffix(path, suffix) { _, shown := accept_node(h, path, exact=true); return shown } }
		return false
	}
	testing.expect(t, row(&h, "alpha") && row(&h, "beta") && row(&h, "Gamma"), "every workspace is listed at first")
	_ = testui.step(&h.ui, {kind=.Text_Commit, text="zzz"}); app_harness_describe(&h)
	accept_shows(&h, "No matching workspaces.")
	_ = testui.step(&h.ui, {kind=.Key, key=.Select_All})
	_ = testui.step(&h.ui, {kind=.Text_Commit, text="a"}); app_harness_describe(&h)
	accept_hides(&h, "No matching workspaces.")
	_ = testui.step(&h.ui, {kind=.Key, key=.Select_All})
	_ = testui.step(&h.ui, {kind=.Text_Commit, text="GAMM"}); app_harness_describe(&h)
	testing.expect(t, row(&h, "Gamma") && !row(&h, "alpha") && !row(&h, "beta"), "the filter ignores case and hides the rest")
	app_harness_key(&h, .Down); app_harness_key(&h, .Up)
	app_harness_key(&h, .Return)
	app_harness_settle(&h, "open")
	testing.expect(t, strings.has_suffix(h.app.backend.state.workspace_root, "Gamma"), h.app.backend.state.workspace_root)
	testing.expect(t, !h.app.recent_workspaces_open, "opening closes the picker")
	accept_command(&h, action_id_for(ACTION_WORKSPACE_RECENT))
	app_harness_describe(&h); app_harness_describe(&h)
	testing.expect(t, row(&h, "alpha") && row(&h, "beta"), "reopening starts with an empty filter")
	app_harness_key(&h, .Escape)
	testing.expect(t, !h.app.recent_workspaces_open, "Escape closes it")
}
