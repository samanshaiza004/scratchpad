package main
import "core:sync"
import "core:testing"
import "alicorn:testui"
@(test)
accept_t7_stepper :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !accept_open(&h, t, {{"small.txt", "hello\n"}}) || !accept_settings(&h) { return }
	accept_shows(&h, "4 columns")
	accept_click(&h, .Button, "Increase tab width")
	accept_shows(&h, "5 columns")
	app_harness_key(&h, .Up)
	accept_shows(&h, "6 columns")
	app_harness_key(&h, .Down)
	accept_shows(&h, "5 columns")
	for _ in 0..<3 { accept_click(&h, .Button, "Increase tab width") }
	accept_shows(&h, "8 columns")
	limit := accept_find(&h, .Button, "Increase tab width")
	testing.expect(t, .Disabled in limit.element.states, "Increase is disabled at the maximum")
	testui.destroy_find_result(&limit)
	accept_click(&h, .Button, "Decrease tab width")
	accept_shows(&h, "7 columns")
	before := scratchpad_editor_font_size(h.app)
	accept_click(&h, .Button, "Increase editor font size")
	app_harness_settle(&h, "font")
	testing.expect_value(t, scratchpad_editor_font_size(h.app), before+1)
}
