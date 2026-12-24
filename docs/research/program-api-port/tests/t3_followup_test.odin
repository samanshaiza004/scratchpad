package main
import "core:strings"
import "core:sync"
import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"
accept_hosted_find :: proc(hosted: ^alicorn.Hosted_Runtime, text: string, role: alicorn.Semantic_Role = .Button) -> (alicorn.Semantic_Node, bool) {
	snapshot, _ := alicorn.hosted_runtime_semantic_snapshot(hosted, context.temp_allocator)
	for node in snapshot.nodes { if node.role == role && node.label == text { return node, true } }
	return {}, false
}
accept_hosted_text :: proc(hosted: ^alicorn.Hosted_Runtime, text: string) -> bool {
	rt, _ := alicorn.hosted_runtime_borrow(hosted)
	order, _ := alicorn.retained_node_order(rt)
	for id in order { node, found := alicorn.node_presentation(rt, id); if found && strings.contains(node.text, text) { return true } }
	return false
}
@(test)
accept_t8_return_to_tabs_asks_first :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !accept_open(&h, t, {{"small.txt", "hello\n"}, {"other.txt", "other\n"}}) || !app_harness_open_file(&h, "small.txt") { return }
	description: alicorn.Hosted_Window_Description
	accept_services(&h, {}, {data=rawptr(&description), open=floating_test_accept_open})
	id := strings.clone(h.app.backend.state.active, context.temp_allocator)
	if !testing.expect(t, floating_window_open(h.app, h.ui.runtime, id), "floats") { return }
	hosted: alicorn.Hosted_Runtime
	floating_test_show(t, description, &hosted)
	defer alicorn.hosted_runtime_destroy(&hosted)
	now: u64 = 2
	closes := 0
	child_services: Accept_Child_Services
	child, _ := alicorn.hosted_runtime_borrow(&hosted)
	accept_child_windows(&h, child, &child_services, {data=rawptr(&closes), close=proc(data: rawptr) { (cast(^int)data)^ += 1 }})
	frame :: proc(hosted: ^alicorn.Hosted_Runtime, now: ^u64) { for _ in 0..<3 { now^ += 1_000_000_000; _ = alicorn.hosted_runtime_step(hosted, now^) } }
	focused :: proc(hosted: ^alicorn.Hosted_Runtime, name: string) -> bool {
		rt, _ := alicorn.hosted_runtime_borrow(hosted)
		node, found := alicorn.node_presentation(rt, alicorn.focused_node(rt))
		return found && node.label == name
	}
	press :: proc(t: ^testing.T, hosted: ^alicorn.Hosted_Runtime, now: ^u64, name: string) -> bool {
		node, found := accept_hosted_find(hosted, name)
		if !testing.expectf(t, found, "the floating window has %q", name) { return false }
		x, y := node.bounds.x+node.bounds.w/2, node.bounds.y+node.bounds.h/2
		_, _ = alicorn.hosted_runtime_pointer(hosted, {kind=.Down, x=x, y=y, button=alicorn.POINTER_BUTTON_PRIMARY})
		_, _ = alicorn.hosted_runtime_pointer(hosted, {kind=.Up, x=x, y=y, button=alicorn.POINTER_BUTTON_PRIMARY})
		frame(hosted, now)
		return true
	}
	QUESTION :: "Return this document to the main window?"
	for escape in ([2]bool{true, false}) {
		if !press(t, &hosted, &now, "Return to tabs") { return }
		testing.expect(t, accept_hosted_text(&hosted, QUESTION), "the floating window asks")
		app_harness_describe(&h)
		accept_hides(&h, QUESTION)
		testing.expect(t, closes == 0, "nothing happens until Return")
		testing.expect(t, focused(&hosted, "Cancel"), "Cancel is focused")
		if escape { _, _ = alicorn.hosted_runtime_application_key(&hosted, .Escape, {pressed=true}); frame(&hosted, &now) } else { press(t, &hosted, &now, "Cancel") }
		testing.expect(t, !accept_hosted_text(&hosted, QUESTION), "cancelling closes the question")
		testing.expect(t, focused(&hosted, "Return to tabs"), "focus returns to the button")
		testing.expect(t, closes == 0, "the document still floats")
	}
	press(t, &hosted, &now, "Return to tabs")
	press(t, &hosted, &now, "Return")
	testing.expect(t, closes == 1, "Return closes the floating window once")
}
