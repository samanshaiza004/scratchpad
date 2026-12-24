package main
import "core:strings"
import "core:sync"
import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"
Accept_Windows :: struct { opened: int, last: alicorn.Hosted_Window_Description }
@(test)
accept_t5_open_in_new_window :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !accept_open(&h, t, {{"small.txt", "hello\n"}, {"other.txt", "other\n"}}) || !app_harness_open_file(&h, "other.txt") { return }
	windows: Accept_Windows
	accept_services(&h, {}, {data=rawptr(&windows), open=proc(data: rawptr, d: alicorn.Hosted_Window_Description) -> bool {
		w := cast(^Accept_Windows)data; w.opened += 1; w.last = d; return true
	}})
	defer if h.app.floating_window != nil && windows.opened > 0 { floating_test_stop(windows.last) }
	node, found := accept_node(&h, "small.txt", exact=true)
	if !testing.expect(t, found, "the tree lists small.txt") { return }
	x, y := node.bounds.x+node.bounds.w/2, node.bounds.y+node.bounds.h/2
	_ = testui.step(&h.ui, {kind=.Pointer, pointer={kind=.Down, x=x, y=y, button=alicorn.POINTER_BUTTON_SECONDARY}})
	_ = testui.step(&h.ui, {kind=.Pointer, pointer={kind=.Up, x=x, y=y, button=alicorn.POINTER_BUTTON_SECONDARY}})
	app_harness_describe(&h)
	accept_shows(&h, "Rename")
	if !accept_click(&h, .Menu_Item, "Open in New Window") { return }
	app_harness_settle(&h, "open window")
	testing.expect_value(t, windows.opened, 1)
	testing.expect(t, strings.contains(windows.last.title, "small.txt"), windows.last.title)
	if !testing.expect(t, h.app.floating_window != nil, "the document floats") { return }
	document, open := find_document(&h.app.backend.state, h.app.floating_window.document_id)
	testing.expect(t, open && strings.has_suffix(document.path, "small.txt"), "the floating document is small.txt")
	accept_hides(&h, "Rename")
}
