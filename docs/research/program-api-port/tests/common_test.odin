package main
import "core:fmt"
import "core:strings"
import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"

accept_node :: proc(h: ^App_Harness, text: string, exact := false) -> (alicorn.Node_Presentation, bool) {
	order, _ := alicorn.retained_node_order(h.ui.runtime)
	for id in order {
		node, found := alicorn.node_presentation(h.ui.runtime, id)
		if !found { continue }
		if exact { if node.text == text || node.label == text { return node, true } }
		else if strings.contains(node.text, text) || strings.contains(node.label, text) { return node, true }
	}
	return {}, false
}
accept_shows :: proc(h: ^App_Harness, text: string, loc := #caller_location) -> bool {
	_, found := accept_node(h, text)
	return testing.expectf(h.t, found, "the screen should show %q", text, loc=loc)
}
accept_hides :: proc(h: ^App_Harness, text: string, loc := #caller_location) -> bool {
	_, found := accept_node(h, text)
	return testing.expectf(h.t, !found, "the screen should not show %q", text, loc=loc)
}
accept_find :: proc(h: ^App_Harness, role: alicorn.Semantic_Role, name: string) -> testui.Find_Result {
	return testui.find(&h.ui, {role=role, name=name, match_role=true, match_name=true})
}
accept_click :: proc(h: ^App_Harness, role: alicorn.Semantic_Role, name: string, loc := #caller_location) -> bool {
	found := accept_find(h, role, name)
	defer testui.destroy_find_result(&found)
	if !testing.expectf(h.t, found.match == .Unique, "one %v named %q: %v", role, name, found.match, loc=loc) { return false }
	status := testui.click(&h.ui, &found.element)
	// Scroll to a control outside the visible part of its page, as a person would.
	for tick := 0; status == .Not_Hit_Testable && tick < 40; tick += 1 {
		bounds := alicorn.viewport_bounds(h.ui.runtime)
		_ = testui.step(&h.ui, {kind=.Scroll, scroll={x=bounds.w*0.6, y=bounds.h*0.5, delta_y=60 if tick < 20 else -60}})
		_ = testui.refresh(&h.ui)
		again := accept_find(h, role, name)
		if again.match == .Unique { status = testui.click(&h.ui, &again.element) }
		testui.destroy_find_result(&again)
	}
	ok := testing.expectf(h.t, status == .Ok, "click %q: %v (%s)", name, status, testui.last_turn_diagnostic(&h.ui), loc=loc)
	return app_harness_deliver_wakes(h) && ok
}
accept_focused :: proc(h: ^App_Harness, role: alicorn.Semantic_Role, name: string, loc := #caller_location) -> bool {
	found := accept_find(h, role, name)
	defer testui.destroy_find_result(&found)
	return testing.expectf(h.t, found.match == .Unique && found.element.focused, "%q should be focused (%v)", name, found.match, loc=loc)
}
accept_settings :: proc(h: ^App_Harness) -> bool {
	accept_command(h, action_id_for(ACTION_WORKSPACE_SETTINGS))
	h.app.settings_category = .Editor
	return app_harness_describe(h) && app_harness_settle(h, "settings")
}
