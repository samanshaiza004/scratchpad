package main
import "core:sync"
import "core:testing"
import "alicorn:testui"
@(test)
accept_t1_setting_shows_file_size :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !accept_open(&h, t, {{"small.txt", "hello world\n"}}) || !app_harness_open_file(&h, "small.txt") { return }
	accept_hides(&h, "12 bytes")
	if !accept_settings(&h) { return }
	if !accept_click(&h, .Checkbox, "Show file size in status bar") { return }
	accept_shows(&h, "12 bytes")
	box := accept_find(&h, .Checkbox, "Show file size in status bar")
	testing.expect(t, .Checked in box.element.states, "the checkbox reports that it is checked")
	testui.destroy_find_result(&box)
	accept_click(&h, .Button, "Done")
	accept_shows(&h, "12 bytes")
	if !accept_settings(&h) { return }
	accept_click(&h, .Checkbox, "Show file size in status bar")
	accept_hides(&h, "12 bytes")
}
