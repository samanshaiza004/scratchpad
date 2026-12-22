package main

import "core:hash"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"

// A button is announced by its label. Give it a name of its own when the label
// is a symbol, or when several rows show the same word:
//
//	if button_named(ui, gui.button(ui, "×", key="close"), "Close Find") { ... }
//
// The button call is the argument, so the description applies to it. Describing
// replaces the button's states and actions, so pass the state the button was
// given.
button_named :: proc(ui: ^gui.UI, clicked: bool, name: string, state: alicorn.Button_State = {}) -> bool {
	states := alicorn.Semantic_States{}
	actions := alicorn.Semantic_Actions{.Press, .Focus}
	if state.disabled {
		states += {.Disabled}
		actions = {}
	}
	if state.selected { states += {.Selected} }
	_ = gui.semantic_describe(ui, .Button, name, states=states, actions=actions)
	return clicked
}

// A virtualized list describes only the rows in view. Publishing it as a
// collection tells assistive technology how long it is, which row is selected,
// and where each visible row falls in it.
QUICK_OPEN_SEMANTIC_NAMESPACE  :: u64(0x5343505100000001)
GIT_HISTORY_SEMANTIC_NAMESPACE :: u64(0x5343505100000002)

// list_semantic_id is the durable identity of a list (no name) or of one of its
// rows, so it follows the row as the list is filtered and re-ranked.
list_semantic_id :: proc(namespace: u64, name := "") -> alicorn.Semantic_ID {
	if name == "" { return {namespace=namespace, value=1} }
	return {namespace=namespace, value=max(hash.fnv64a(transmute([]u8)name), 2)}
}

// list_option adds the button just described to a collection.
list_option :: proc(
	ui: ^gui.UI, collection: alicorn.Semantic_Collection_Handle,
	position: int, id: alicorn.Semantic_ID, name: string, selected: bool,
) {
	_ = alicorn.semantic_collection_item(ui, collection, u64(position), alicorn.Semantic_Node_Description{
		id=id, role=.List_Box_Option, label=name,
		states=alicorn.Semantic_States{.Selected} if selected else {},
		actions={.Press, .Select, .Focus},
	})
}

// focus_return puts focus back where it was before an overlay took it. A modal
// keeps focus inside itself for as long as it is described, including the pass
// whose input closed it, so this waits until the overlay has left the tree.
// It returns false while it is waiting.
focus_return :: proc(rt: ^alicorn.Runtime, overlay, target: alicorn.Node_ID) -> bool {
	if overlay != 0 {
		if _, described := alicorn.node_info(rt, overlay); described { return false }
	}
	if target != 0 {
		if _, found := alicorn.node_info(rt, target); found { _ = alicorn.focus(rt, target) }
	}
	return true
}
