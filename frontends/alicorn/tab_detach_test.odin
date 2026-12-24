package main

import "core:testing"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

tab_detach_test_open :: proc(data: rawptr, description: alicorn.Hosted_Window_Description) -> bool {
	requests := cast(^int)data
	requests^ += 1
	// Reject the request after observing it so this test needs no native window.
	return false
}

// Exercise the retained drag and application callback together: a preview box
// alone does not prove that a magnetic strip breakout reaches the window service.
@(test)
test_tab_drag_beyond_strip_requests_window :: proc(t: ^testing.T) {
	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 640, 480})
	defer alicorn.destroy_runtime(&rt)
	documents := [?]bridge.State_Document{{id="detached-document", path="document.txt", view_kind="text"}}
	app := App{}
	app.backend.started = true
	app.backend.state.documents = documents[:]
	app.backend.state.active = documents[0].id
	testing.expect(t, scratchpad_workbench_test_initialize(&app), "the tab fixture should initialize its workbench model")
	defer {
		workspace_drag_clear(&app)
		scratchpad_workbench_test_destroy(&app)
	}
	requests := 0
	services: alicorn.Application_Host_Services
	services.windows = alicorn.Hosted_Window_Service{data=rawptr(&requests), open=tab_detach_test_open}
	alicorn.application_services_bind(&rt, &services)
	ui, should_build := alicorn.begin_frame(&rt)
	if !should_build { testing.expect(t, false, "the tab should be described"); return }
	alicorn.container_begin_simple(&ui, .Root, style=alicorn.layout_style(.Row, width=640, height=480))
	tab, _ := alicorn.button_ex(&ui, "document.txt", key="detach-test-tab", style=alicorn.layout_style(width=160, height=40))
	_ = alicorn.drag_source(&ui, SCRATCHPAD_DRAG_TABS, document_tab_semantic_id(documents[0].id), tracking=alicorn.DRAG_TRACKING_HORIZONTAL_MAGNETIC)
	alicorn.container_end(&ui)
	alicorn.end_frame(&ui)
	node, found := alicorn.node_info(&rt, tab)
	if !found { testing.expect(t, false, "the draggable tab should be retained"); return }
	x := node.bounds.x+10
	y := node.bounds.y+10
	_ = alicorn.process_pointer(&rt, alicorn.Pointer_Event{kind=.Down, x=x, y=y, button=alicorn.POINTER_BUTTON_PRIMARY})
	tearoff_y := node.bounds.y+node.bounds.h+alicorn.DRAG_TRACKING_HORIZONTAL_MAGNETIC.detach_distance+1
	_ = alicorn.process_pointer(&rt, alicorn.Pointer_Event{kind=.Move, x=200, y=tearoff_y})
	started, pending := alicorn.drag_event_take(&rt)
	testing.expect(t, pending && started.kind == .Started, "the drag must cross the ordinary start threshold")
	application_drag(&app, gui.Application_Context(&rt), started)
	testing.expect(t, app.workspace_drag_source_document_id == documents[0].id, "drag start should retain the logical document identity")
	_ = alicorn.process_pointer(&rt, alicorn.Pointer_Event{kind=.Up, x=200, y=tearoff_y, button=alicorn.POINTER_BUTTON_PRIMARY})
	released, released_pending := alicorn.drag_event_take(&rt)
	testing.expect(t, released_pending && released.kind == .Cancelled && released.has_pointer_position &&
		released.presentation_state == .Detached && released.pointer_x == 200,
		"a release past the strip's breakout threshold should carry detached state and raw pointer coordinates")
	application_drag(&app, gui.Application_Context(&rt), released)
	testing.expect(t, requests == 1, "releasing a detached tab inside the application window must request a floating window")
	testing.expect(t, app.workspace_drag_kind == .None && app.workspace_drag_source_document_id == "", "release must clear the drag source even if the host rejects the request")
	// Escape/focus cancellation has no release position and must not detach.
	application_drag(&app, gui.Application_Context(&rt), started)
	application_drag(&app, gui.Application_Context(&rt), alicorn.Drag_Event{kind=.Cancelled})
	testing.expect(t, requests == 1, "cancelling a drag without a pointer release must not open a window")
}
