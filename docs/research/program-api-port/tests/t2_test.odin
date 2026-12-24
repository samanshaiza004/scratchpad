package main
import "core:sync"
import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"
@(test)
accept_t2_copy_file_name :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !accept_open(&h, t, {{"small.txt", "hello\n"}}) { return }
	clipboard := Editor_Test_Clipboard{read_ok=true, write_ok=true}
	accept_services(&h, {data=rawptr(&clipboard), get_text=editor_test_clipboard_get_text, set_text=editor_test_clipboard_set_text}, {})
	if !app_harness_describe(&h) { return }
	find :: proc(app: ^App) -> (alicorn.Menu_Item, bool) {
		for menu in app.menus { if menu.label != "Document" { continue }; for item in menu.items { if item.label == "Copy File Name" { return item, true } } }
		return {}, false
	}
	item, found := find(h.app)
	if !testing.expect(t, found, "the Document menu has Copy File Name") { return }
	testing.expect(t, !item.state.enabled, "it is disabled with no document")
	testing.expect_value(t, item.shortcut, alicorn.Menu_Shortcut{'C', {.Primary, .Shift}})
	if !app_harness_open_file(&h, "small.txt") { return }
	item, _ = find(h.app)
	testing.expect(t, item.state.enabled, "it is enabled with a document")
	accept_command(&h, item.command)
	app_harness_describe(&h)
	testing.expect_value(t, clipboard.last_write, "small.txt")
	writes := clipboard.writes
	accept_command(&h, action_id_for(ACTION_VIEW_COMMAND_PALETTE))
	app_harness_describe(&h); app_harness_describe(&h)
	_ = testui.step(&h.ui, {kind=.Text_Commit, text="copy file name"})
	app_harness_describe(&h)
	app_harness_key(&h, .Return)
	app_harness_settle(&h, "palette")
	testing.expect(t, clipboard.writes == writes+1 && clipboard.last_write == "small.txt", "the palette runs it")
}
