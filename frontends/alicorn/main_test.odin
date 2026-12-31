package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

@(private)
Workspace_File_Drag_Record :: struct {
	calls: int,
	path:  string,
}

// workspace_file_drag_record_start stands in for the native drag-out service.
// It records a borrowed path (the caller builds it with its temp allocator) and
// reports no native drag so the retained drag session stays alive for the internal drop
// path this fixture also exercises.
@(private)
workspace_file_drag_record_start :: proc(data: rawptr, paths: []string) -> alicorn.File_Drag_Outcome {
	record := cast(^Workspace_File_Drag_Record)data
	if record == nil || len(paths) == 0 { return .Unavailable }
	record.calls += 1
	record.path = paths[0]
	return .Unavailable
}

@(test)
test_rejected_editor_window_request_does_not_repeat_until_request_changes :: proc(t: ^testing.T) {
	app: App
	defer editor_window_rejection_clear(&app)
	request := bridge.Visible_Window_Request{
		document_id="doc-1",
		application_rev=12,
		editor_revision=3,
		start_line=10,
		anchor_byte=0,
		max_lines=bridge.MAX_VISIBLE_LINES,
		max_bytes=bridge.MAX_VISIBLE_BYTES,
	}
	set := editor_window_rejection_set(&app, request)
	testing.expect(t, set && editor_window_request_is_rejected(&app, request),
		"a rejected window request should be suppressed when the same request is rebuilt")

	scrolled := request
	scrolled.start_line += 1
	testing.expect(t, !editor_window_request_is_rejected(&app, scrolled),
		"moving to a different visible range should permit a fresh request")
	new_revision := request
	new_revision.editor_revision += 1
	testing.expect(t, !editor_window_request_is_rejected(&app, new_revision),
		"a changed authoritative editor revision should permit a fresh request")
	other_document := request
	other_document.document_id = "doc-2"
	testing.expect(t, !editor_window_request_is_rejected(&app, other_document),
		"switching documents should permit a fresh request")
	ready_tuple := request
	ready_tuple.include_presentation = true
	ready_tuple.presentation_revision = 3
	ready_tuple.presentation_ready = true
	testing.expect(t, !editor_window_request_is_rejected(&app, ready_tuple),
		"a ready metadata publication should make the pending request identity eligible again")
}

@(test)
test_pending_presentation_response_deduplicates_only_its_readiness_tuple :: proc(t: ^testing.T) {
	request := bridge.Visible_Window_Request{
		document_id="doc-md", editor_revision=7, include_presentation=true,
		presentation_revision=6, presentation_ready=false,
	}
	document := bridge.State_Document{
		id="doc-md", language="markdown", editor_revision=7,
		presentation_revision=6, presentation_ready=false,
	}
	pending_window := bridge.Visible_Window{document_id="doc-md", editor_revision=7, presentation_revision=6}
	testing.expect(t, editor_metadata_result_should_suppress_retry(request, document, pending_window),
		"an unchanged pending presentation tuple should not request metadata on every wake")
	document.presentation_revision = 7
	document.presentation_ready = true
	testing.expect(t, !editor_metadata_result_should_suppress_retry(request, document, pending_window),
		"a pending result delivered after the matching readiness publication must not suppress its refresh")
	ready_request := request
	ready_request.presentation_revision = 7
	ready_request.presentation_ready = true
	ready_window := bridge.Visible_Window{document_id="doc-md", editor_revision=7, presentation_revision=7, presentation_ready=true}
	testing.expect(t, !editor_metadata_result_should_suppress_retry(ready_request, document, ready_window),
		"an exact ready metadata result should not be marked as pending")
}


@(test)
test_recoverable_ime_text_survives_document_switch_and_blocks_close :: proc(t: ^testing.T) {
	app: App
	app.editor_views = make([dynamic]Editor_View_State, 0, allocator=context.allocator)
	app.editor_edits = make([dynamic]Editor_Edit_Intent, 0, allocator=context.allocator)
	defer {
		delete(app.editor_edits)
		editor_views_destroy(&app.editor_views)
		if len(app.error_message) > 0 { delete(app.error_message, context.allocator) }
		if len(app.close_document_id) > 0 { delete(app.close_document_id, context.allocator) }
	}
	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 320, 200})
	defer alicorn.destroy_runtime(&rt)
	index, ok := editor_view_ensure(&app.editor_views, "recoverable-doc", context.allocator)
	if !ok { testing.expect(t, false, "recovery view should be retained"); return }
	view := &app.editor_views[index]
	view.selection_anchor, view.caret_byte = 2, 4
	if !editor_preedit_update(view, "committed", 0, len("committed"), context.allocator) {
		testing.expect(t, false, "recovery fixture text should be retained")
		return
	}
	view.preedit_replace_start, view.preedit_replace_end = 2, 4
	view.preedit_recoverable = true
	editor_preedit_clear_for_document_switch(view, context.allocator)
	testing.expect(t, view.preedit_active && view.preedit_recoverable && string(view.preedit_text) == "committed",
		"switching away from a document must preserve its committed IME recovery text")
	request_close_document(&app, &rt, "recoverable-doc")
	testing.expect(t, view.preedit_active && view.preedit_recoverable && string(view.preedit_text) == "committed" &&
		app.close_document_id == "recoverable-doc" && strings.contains(app.error_message, "Copy or explicitly discard"),
		"closing a document with committed IME text must open an explicit copy-or-discard recovery prompt")
	close_after_save(&app, &rt)
	close_with_discard(&app, &rt)
	testing.expect(t, view.preedit_active && view.preedit_recoverable && string(view.preedit_text) == "committed",
		"save-and-close and discard-and-close backstops must preserve recovery until an explicit recovery choice")
	testing.expect(t, editor_discard_recoverable_preedit(&app, &rt, "recoverable-doc") && !view.preedit_active &&
		!view.preedit_recoverable && len(view.preedit_text) == 0 &&
		strings.contains(app.error_message, "explicitly discarded"),
		"the recovery prompt's explicit discard choice should clear only the held composition, not edit source bytes")
}

@(test)
test_edit_ack_identity_includes_document_instance :: proc(t: ^testing.T) {
	intent := Editor_Edit_Intent{sequence=12, document_id="same-id", document_instance_id=91}
	result := bridge.Editor_Edit_Lane_Result{
		sequence=12,
		document_id="same-id",
		source_instance=91,
		command=bridge.Backend_Command_Result{
			ok=true,
			edit=bridge.Edit_Ack{document_id="same-id", source_instance=91, editor_revision=1},
		},
	}
	testing.expect(t, editor_edit_ack_identity_matches(&intent, &result),
		"an acknowledgement must match the request and backend-confirmed source instance")
	result.source_instance = 92
	testing.expect(t, !editor_edit_ack_identity_matches(&intent, &result),
		"an acknowledgement from a reopened document instance must not match an older edit")
	result.source_instance = 91
	result.command.edit.source_instance = 92
	testing.expect(t, !editor_edit_ack_identity_matches(&intent, &result),
		"a successful response must confirm the instance actually edited, not only echo the request tag")
	result.command.edit.source_instance = 91
	result.document_id = "other-id"
	testing.expect(t, !editor_edit_ack_identity_matches(&intent, &result),
		"an acknowledgement for another document must not match even when sequence and instance agree")
}

@(test)
test_editor_window_rejects_same_revision_from_another_document_instance :: proc(t: ^testing.T) {
	view := Editor_View_State{document_id="same-id", document_instance_id=92}
	base := Editor_Window{document_id="same-id", document_instance_id=91, editor_revision=7}
	_, matches := editor_view_window(&view, &base, true, "same-id", 7)
	testing.expect(t, !matches,
		"a cached visible projection from a prior document instance must not be reused at the same revision")
	base.document_instance_id = 92
	_, matches = editor_view_window(&view, &base, true, "same-id", 7)
	testing.expect(t, matches, "the matching document instance should keep using its authoritative projection")
}

@(test)
test_uncommitted_ime_preedit_clears_on_document_switch :: proc(t: ^testing.T) {
	view := Editor_View_State{document_instance_id=17}
	defer editor_preedit_clear(&view)
	retained := editor_preedit_update(&view, "composing", 0, len("composing"))
	editor_preedit_clear_for_document_switch(&view)
	testing.expect(t, retained && !view.preedit_active && len(view.preedit_text) == 0 && !view.preedit_recoverable,
		"switching away should clear uncommitted platform composition")
}

@(test)
test_ime_cancel_clears_only_the_native_owner_preedit :: proc(t: ^testing.T) {
	app: App
	app.backend.started = true
	app.backend.state.active = "main-doc"
	app.editor_scroll_owner = 101
	app.editor_views = make([dynamic]Editor_View_State, 0, allocator=context.allocator)
	defer editor_views_destroy(&app.editor_views)
	main_index, main_ok := editor_view_ensure(&app.editor_views, "main-doc")
	other_index, other_ok := editor_view_ensure(&app.editor_views, "other-doc")
	if !main_ok || !other_ok {
		testing.expect(t, false, "both editor views should be retained")
		return
	}
	_ = editor_preedit_update(&app.editor_views[main_index], "main composition", 0, len("main composition"))
	_ = editor_preedit_update(&app.editor_views[other_index], "other composition", 0, len("other composition"))
	cleared := editor_preedit_cancel_for_owner(&app, 101)
	testing.expect(t, cleared && !app.editor_views[main_index].preedit_active,
		"a native cancel should clear the preedit owned by its active editor field")
	testing.expect(t, app.editor_views[other_index].preedit_active && string(app.editor_views[other_index].preedit_text) == "other composition",
		"a native cancel must not erase composition in another retained document view")
	testing.expect(t, !editor_preedit_cancel_for_owner(&app, 999),
		"an unrelated native owner must not clear any editor composition")
}

@(test)
test_rejected_ime_edit_chain_remains_recoverable_after_prune :: proc(t: ^testing.T) {
	app: App
	app.editor_views = make([dynamic]Editor_View_State, 0, allocator=context.allocator)
	app.editor_edits = make([dynamic]Editor_Edit_Intent, 0, allocator=context.allocator)
	defer {
		delete(app.editor_edits)
		editor_views_destroy(&app.editor_views)
	}
	view_index, view_ok := editor_view_ensure(&app.editor_views, "ime-doc")
	if !view_ok { testing.expect(t, false, "IME editor view should be retained"); return }
	app.editor_views[view_index].document_instance_id = 44
	first_id, _ := strings.clone("ime-doc", context.allocator)
	second_id, _ := strings.clone("ime-doc", context.allocator)
	first_bytes := []u8{'\xe3', '\x81', '\xab'}
	second_bytes := []u8{'\xe3', '\x81', '\xbb', '\xe3', '\x82', '\x93'}
	first_owned, _ := make([]u8, len(first_bytes), allocator=context.allocator)
	second_owned, _ := make([]u8, len(second_bytes), allocator=context.allocator)
	copy(first_owned, first_bytes)
	copy(second_owned, second_bytes)
	append(&app.editor_edits, Editor_Edit_Intent{
		sequence=1, document_id=first_id, document_instance_id=44,
		start_byte=5, end_byte=5, replacement=first_owned, recoverable_ime_commit=true,
	})
	append(&app.editor_edits, Editor_Edit_Intent{
		sequence=2, document_id=second_id, document_instance_id=44,
		start_byte=8, end_byte=8, replacement=second_owned, recoverable_ime_commit=true,
	})
	preserved := editor_recover_failed_edit_chain(&app, &app.editor_edits[0])
	view := &app.editor_views[view_index]
	testing.expect(t, preserved && len(app.editor_edits) == 0 && view.preedit_recoverable &&
		string(view.preedit_text) == "にほん" && view.preedit_replace_start == 5 &&
		view.preedit_document_instance_id == 44,
		"a rejected serial IME chain should retain committed text once, with its original source instance and range")
	editor_views_prune(&app)
	testing.expect(t, len(app.editor_views) == 1 && app.editor_views[0].preedit_recoverable,
		"pruning a closed document must not release its only recoverable committed text")
}

@(test)
test_rejected_normal_head_preserves_queued_ime_commit_copy_only :: proc(t: ^testing.T) {
	app: App
	app.editor_views = make([dynamic]Editor_View_State, 0, allocator=context.allocator)
	app.editor_edits = make([dynamic]Editor_Edit_Intent, 0, allocator=context.allocator)
	defer {
		for index := len(app.editor_edits)-1; index >= 0; index -= 1 { editor_remove_edit(&app, index) }
		delete(app.editor_edits)
		editor_views_destroy(&app.editor_views)
	}
	view_index, view_ok := editor_view_ensure(&app.editor_views, "ime-after-normal-reject")
	if !view_ok { testing.expect(t, false, "IME editor view should be retained"); return }
	app.editor_views[view_index].document_instance_id = 61
	failed_id, _ := strings.clone("ime-after-normal-reject", context.allocator)
	queued_id, _ := strings.clone("ime-after-normal-reject", context.allocator)
	committed_text := "日本語"
	committed_bytes, _ := make([]u8, len(committed_text), allocator=context.allocator)
	mem.copy(rawptr(&committed_bytes[0]), rawptr(raw_data(committed_text)), len(committed_bytes))
	append(&app.editor_edits, Editor_Edit_Intent{
		sequence=1,
		document_id=failed_id,
		document_instance_id=61,
		start_byte=12,
		end_byte=13,
		// This ordinary deletion is not itself an IME recovery payload.
	})
	append(&app.editor_edits, Editor_Edit_Intent{
		sequence=2,
		document_id=queued_id,
		document_instance_id=61,
		start_byte=12,
		end_byte=12,
		replacement=committed_bytes,
		recoverable_ime_commit=true,
	})
	preserved := editor_recover_failed_edit_chain(&app, &app.editor_edits[0])
	view := &app.editor_views[view_index]
	testing.expect(t, preserved && len(app.editor_edits) == 0 && view.preedit_recoverable &&
		view.preedit_recovery_copy_only && string(view.preedit_text) == committed_text &&
		view.preedit_document_instance_id == 61,
		"a committed IME edit queued behind a rejected normal edit should remain available as copy-only recovery text")
}

@(test)
test_rejected_edit_chain_replays_caret_inserts_and_marks_unmappable_text_copy_only :: proc(t: ^testing.T) {
	app: App
	app.editor_views = make([dynamic]Editor_View_State, 0, allocator=context.allocator)
	app.editor_edits = make([dynamic]Editor_Edit_Intent, 0, allocator=context.allocator)
	defer {
		delete(app.editor_edits)
		editor_views_destroy(&app.editor_views)
	}
	view_index, view_ok := editor_view_ensure(&app.editor_views, "chain-doc")
	if !view_ok { testing.expect(t, false, "recovery view should be retained"); return }
	app.editor_views[view_index].document_instance_id = 18
	texts := [3]string{"()", "x", "y"}
	starts := [3]u64{20, 21, 90}
	for index in 0..<len(texts) {
		document_id, _ := strings.clone("chain-doc", context.allocator)
		bytes, _ := make([]u8, len(texts[index]), allocator=context.allocator)
		if len(bytes) > 0 { mem.copy(rawptr(&bytes[0]), rawptr(raw_data(texts[index])), len(bytes)) }
		append(&app.editor_edits, Editor_Edit_Intent{
			sequence=u64(index+1), document_id=document_id, document_instance_id=18,
			start_byte=starts[index], end_byte=starts[index], replacement=bytes,
			recoverable_ime_commit=true,
		})
	}
	preserved := editor_recover_failed_edit_chain(&app, &app.editor_edits[0])
	view := &app.editor_views[view_index]
	testing.expect(t, preserved && string(view.preedit_text) == "(x)y" && view.preedit_recovery_copy_only,
		"the failed replacement and an interior caret insertion should replay in order, then unmappable text should be retained as copy-only")
	editor_preedit_clear(view)
}

@(test)
test_copy_only_ime_recovery_accumulates_manual_payload :: proc(t: ^testing.T) {
	view := Editor_View_State{document_instance_id=18}
	defer editor_preedit_clear(&view)
	retained := editor_preedit_make_recoverable(&view, "first", 20, 20, context.allocator, 18)
	view.preedit_recovery_copy_only = true
	text := []u8{'s', 'e', 'c', 'o', 'n', 'd'}
	updated := editor_preedit_append_recovery(&view, string(text))
	testing.expect(t, retained && updated && view.preedit_recoverable && view.preedit_recovery_copy_only &&
		string(view.preedit_text) == "firstsecond",
		"copy-only recovery should continue retaining committed text without offering it as an automatic source replacement")
}

@(test)
test_discard_document_intents_keeps_a_borrowed_middle_id_alive :: proc(t: ^testing.T) {
	app: App
	app.editor_edits = make([dynamic]Editor_Edit_Intent, 0, allocator=context.allocator)
	defer {
		for index := len(app.editor_edits)-1; index >= 0; index -= 1 { editor_remove_edit(&app, index) }
		delete(app.editor_edits)
	}
	for sequence in 0..<3 {
		document_id, _ := strings.clone("borrowed-id", context.allocator)
		append(&app.editor_edits, Editor_Edit_Intent{
			sequence=u64(sequence+1), document_id=document_id, document_instance_id=44,
		})
	}
	borrowed_id := app.editor_edits[1].document_id
	editor_discard_matching_document_intents(&app, borrowed_id, 44, match_instance=true)
	testing.expect(t, len(app.editor_edits) == 0,
		"discarding a queue through a middle intent's borrowed ID must not invalidate comparisons for earlier matching intents")
}


ALICORN_TEST_UI_FONT_DATA :: #load("../../.deps/alicorn/assets/fonts/AtkinsonHyperlegibleNext-Variable.ttf")
ALICORN_TEST_MONO_FONT_DATA :: #load("../../.deps/alicorn/assets/fonts/AtkinsonHyperlegibleMono-Variable.ttf")

@(test)
test_macos_content_titlebar_uses_retained_tab_and_drag_regions :: proc(t: ^testing.T) {
	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 900, 600})
	defer alicorn.destroy_runtime(&rt)
	if !alicorn.text_engine_load_font(&rt.text_engine, ALICORN_TEST_UI_FONT_DATA) {
		testing.expect(t, false, "titlebar tabs should use the bundled application font")
		return
	}
	app: App
	documents := [1]bridge.State_Document{{id="doc-one", path="/workspace/One.md"}}
	app.backend.started = true
	app.backend.state.documents = documents[:]
	app.backend.state.active = "doc-one"
	testing.expect(t, scratchpad_workbench_test_initialize(&app), "titlebar tabs should use the initialized workbench model")
	defer scratchpad_workbench_test_destroy(&app)
	scratchpad_content_titlebar_metrics(&app, gui.Application_Context(&rt), alicorn.Window_Chrome_Metrics{
		header={0, 0, 900, SCRATCHPAD_CONTENT_TITLEBAR_HEIGHT},
		content_start_x=80,
		display_scale=2,
	})

	ui, ready := alicorn.begin_frame(&rt)
	testing.expect(t, ready, "titlebar fixture should begin a normal application description")
	if !ready { return }
	alicorn.container_begin(&ui, .Root, style=alicorn.layout_style(.Column, grow=1))
	scratchpad_content_titlebar_build(&app, &ui, 900)
	alicorn.container_end(&ui)
	alicorn.end_frame(&ui)

	layout := scratchpad_content_titlebar_layout(&app, gui.Application_Context(&rt))
	header, header_found := alicorn.node_info(&rt, layout.header)
	testing.expect(t, header_found && header.bounds == alicorn.Rect{0, 0, 900, SCRATCHPAD_CONTENT_TITLEBAR_HEIGHT},
		"the measured titlebar header should match the retained top-row bounds")
	testing.expect(t, len(layout.regions) == 3 &&
		layout.regions[0].kind == .Interactive &&
		layout.regions[1].kind == .Window_Drag &&
		layout.regions[2].kind == .Window_Drag,
		"native-light reservation and trailing blank space should remain draggable around the ordinary tab strip")
	if len(layout.regions) == 3 {
		leading, leading_found := alicorn.node_info(&rt, layout.regions[1].node)
		tabs, tabs_found := alicorn.node_info(&rt, layout.regions[0].node)
		trailing, trailing_found := alicorn.node_info(&rt, layout.regions[2].node)
		testing.expect(t, leading_found && tabs_found && trailing_found &&
			leading.bounds == alicorn.Rect{0, 0, 80, SCRATCHPAD_CONTENT_TITLEBAR_HEIGHT} &&
			tabs.bounds.x == 80 && tabs.bounds.w == 180 &&
			trailing.bounds.x == 260 && trailing.bounds.w == 640,
			"the public chrome layout should publish exact resolved node geometry without fixed window-offset guesses")
	}
}

@(test)
test_workbench_errors_use_non_reflowing_notice_overlay :: proc(t: ^testing.T) {
	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 900, 600})
	defer alicorn.destroy_runtime(&rt)
	fonts_loaded := alicorn.text_engine_load_font(&rt.text_engine, ALICORN_TEST_UI_FONT_DATA) &&
		alicorn.text_engine_load_font_role(&rt.text_engine, .Monospace, ALICORN_TEST_MONO_FONT_DATA)
	testing.expect(t, fonts_loaded, "error-banner appearance fixture should load the bundled fonts")
	if !fonts_loaded { return }

	app: App
	app.error_message = "The selected workspace file could not be opened."
	choices := [?]Scratchpad_Theme_Choice{.Warm, .Cool_Light}
	for choice in choices {
		app.theme_choice = choice
		alicorn.invalidate_root(&rt, "verify themed operation notice")
		_ = build_app(rawptr(&app), &rt, 900, 600, 1)
		flow_error_node_found := false
		for node_id in rt.order {
			node, found := rt.nodes[node_id]
			if found && node.label == "workbench-error" { flow_error_node_found = true; break }
		}
		testing.expect(t, !flow_error_node_found, "operation errors should not be ordinary workbench layout children")
		testing.expect(t, rt.notice_count == 1, "operation errors should use Alicorn's persistent notice queue")
	}
}


SCRATCHPAD_WORKBENCH_EXPECTED_COLORS :: [18]alicorn.Color{
	alicorn.Color{0.1176, 0.1098, 0.102, 1},
	alicorn.Color{0.1608, 0.149, 0.1412, 1},
	alicorn.Color{0.2196, 0.2039, 0.1922, 1},
	alicorn.Color{0.9686, 0.9569, 0.9333, 1},
	alicorn.Color{0.9255, 0.902, 0.8627, 1},
	alicorn.Color{0.6863, 0.6549, 0.6118, 1},
	alicorn.Color{0.9255, 0.5412, 0.2941, 1},
	alicorn.Color{0.9608, 0.6157, 0.3882, 1},
	alicorn.Color{0.8392, 0.4588, 0.2157, 1},
	alicorn.Color{0.1373, 0.0784, 0.0392, 1},
	alicorn.Color{0.9255, 0.5412, 0.2941, 0.28},
	alicorn.Color{0.9412, 0.6275, 0.4235, 1},
	alicorn.Color{0.498, 0.6627, 0.5412, 1},
	alicorn.Color{0.2902, 0.2706, 0.2549, 1},
	alicorn.Color{0.9373, 0.5608, 0.502, 1},
	alicorn.Color{0.5608, 0.749, 0.5843, 1},
	alicorn.Color{0.1608, 0.149, 0.1412, 0.01},
	alicorn.Color{0.3412, 0.3176, 0.2941, 1},
}

SCRATCHPAD_PAPER_EXPECTED_COLORS :: [18]alicorn.Color{
	alicorn.Color{0.9176, 0.8941, 0.851, 1},
	alicorn.Color{0.9843, 0.9765, 0.9608, 1},
	alicorn.Color{0.9216, 0.898, 0.8588, 1},
	alicorn.Color{0.9686, 0.9569, 0.9333, 1},
	alicorn.Color{0.1529, 0.1373, 0.1216, 1},
	alicorn.Color{0.3961, 0.3647, 0.3294, 1},
	alicorn.Color{0.698, 0.2863, 0.0588, 1},
	alicorn.Color{0.7412, 0.3137, 0.0706, 1},
	alicorn.Color{0.5882, 0.2314, 0.0392, 1},
	alicorn.Color{1, 1, 1, 1},
	alicorn.Color{0.9412, 0.6941, 0.5137, 0.45},
	alicorn.Color{0.7765, 0.3529, 0.1098, 1},
	alicorn.Color{0.2471, 0.4784, 0.3333, 1},
	alicorn.Color{0.8235, 0.7882, 0.7333, 1},
	alicorn.Color{0.6588, 0.2118, 0.1647, 1},
	alicorn.Color{0.2471, 0.4549, 0.2863, 1},
	alicorn.Color{0.9216, 0.898, 0.8588, 0.01},
	alicorn.Color{0.7647, 0.7255, 0.6667, 1},
}
@(test)
test_workbench_and_editor_use_registered_warm_palettes :: proc(t: ^testing.T) {
	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 640, 400})
	defer alicorn.destroy_runtime(&rt)
	app: App
	expect_fonts := alicorn.text_engine_load_font(&rt.text_engine, ALICORN_TEST_UI_FONT_DATA)
	testing.expect(t, expect_fonts, "warm palette integration test should load the UI font")
	if !expect_fonts { return }
	testing.expect(t, scratchpad_styles_ensure(&app, &rt), "Scratchpad should register both warm palettes for its runtime")
	workbench_expected := SCRATCHPAD_WORKBENCH_EXPECTED_COLORS
	paper_expected := SCRATCHPAD_PAPER_EXPECTED_COLORS
	for role in alicorn.Style_Color_Role {
		if role == .Count { continue }
		index := int(role)
		testing.expect(t, alicorn.style_theme_color(&rt, app.workbench_theme, role) == workbench_expected[index],
			"workbench theme must preserve the exact pre-compiler role colors")
		testing.expect(t, alicorn.style_theme_color(&rt, app.editor_theme, role) == paper_expected[index],
			"paper theme must preserve the exact pre-compiler role colors")
	}

	ui, should_build := alicorn.begin_frame(&rt)
	testing.expect(t, should_build, "warm palette fixture should build its first frame")
	if !should_build { return }
	root := alicorn.container_begin(&ui, .Root, key="palette-root", style=alicorn.layout_style(grow=1), color=alicorn.style_theme_color(&rt, app.workbench_theme, .Window_Background))
	workbench_scope := alicorn.style_environment_push(&ui, alicorn.Style_Environment{theme=app.workbench_theme})
	shell_text := alicorn.text_ex(&ui, "Workbench", key="palette-shell-text", explicit_key=true)
	editor_scope := alicorn.style_environment_push(&ui, alicorn.Style_Environment{theme=app.editor_theme})
	paper := alicorn.surface_begin(&ui, alicorn.surface_extension_color_role(scratchpad_editor_paper_surface_role()), key=alicorn.key_string("palette-paper"), style=alicorn.layout_style(width=300, height=220), material=app.paper_surface_material, physical_height=-0.75)
	paper_text := alicorn.text_ex(&ui, "Paper text", key="palette-paper-text", explicit_key=true)
	alicorn.surface_end(&ui)
	alicorn.style_environment_pop(&ui, editor_scope)
	alicorn.style_environment_pop(&ui, workbench_scope)
	alicorn.container_end(&ui)
	alicorn.end_frame(&ui)

	workbench_ink := alicorn.style_theme_color(&rt, app.workbench_theme, .Text)
	paper_ink := alicorn.style_theme_color(&rt, app.editor_theme, .Text)
	paper_color := alicorn.style_theme_color(&rt, app.editor_theme, .Editor_Background)
	testing.expect(t, root != 0 && paper != 0, "palette fixture should retain the shell and paper surfaces")
	testing.expect(t, rt.nodes[shell_text].color == workbench_ink && rt.nodes[paper_text].color == paper_ink,
		"text should resolve to the active workbench or paper theme role")
	paper_fill: alicorn.Color
	paper_paint_ok := false
	if len(rt.nodes[paper].paint) > 0 {
		paper_fill, paper_paint_ok = alicorn.paint_surface_color(rt.nodes[paper].paint[0])
	}
	testing.expect(t, paper_paint_ok && paper_fill == paper_color && paper_color.r > paper_ink.r,
		"the editor paper surface should be light with dark readable text")
	paper_role_color, paper_role_found := alicorn.style_extension_color(&rt, app.editor_theme, scratchpad_editor_paper_surface_role())
	testing.expect(t, paper_role_found && paper_role_color == paper_color,
		"Scratchpad's app-namespaced paper role should resolve to the paper surface token")
	testing.expect(t, paper_role_found && paper_fill == paper_role_color,
		"the paper surface paint fill should equal its resolved app-namespaced role")

	paper_paint: alicorn.Surface_Paint
	if len(rt.nodes[paper].paint) > 0 {
		paper_paint, paper_paint_ok = rt.nodes[paper].paint[0].payload.(alicorn.Surface_Paint)
	}
	testing.expect(t, paper_paint_ok &&
		paper_paint.material == app.paper_surface_material &&
		paper_paint.material != alicorn.MATERIAL_FLAT &&
		paper_paint.physical_height == -0.75,
		"the paper surface paint should retain its non-flat material and optical height")
	resolved_paper_material, paper_material_ok := alicorn.style_material_resolve(&rt, paper_paint.material)
	testing.expect(t, paper_material_ok &&
		resolved_paper_material.kind == .Analytic_Relief &&
		resolved_paper_material.bevel_strength > 0 &&
		resolved_paper_material.inner_shadow_strength > 0,
		"the paper material should resolve to its registered analytic relief treatment")

	paper_description, paper_description_found := rt.semantic_surfaces[paper]
	paper_role_retained := false
	if paper_description_found {
		switch retained_role in paper_description.role {
		case alicorn.Style_Color_Role:
			paper_role_retained = false
		case alicorn.Style_Extension_Color_Role_ID:
			paper_role_retained = retained_role == scratchpad_editor_paper_surface_role()
		}
	}
	testing.expect(t, paper_role_retained,
		"the retained surface description should preserve the app paper role identity")

	inspection := alicorn.inspect(&rt)
	testing.expect(t, strings.contains(inspection, "semantic surface: role=app.scratchpad.editor.paper_surface") &&
		strings.contains(inspection, "analytic-relief) height=-0.75") &&
		strings.contains(inspection, "resolution=read-only-target(cache=") &&
		strings.contains(inspection, "dependencies=paint,material"),
		"the inspector should explain paper-role provenance, material, optical height, and invalidation ownership")
	delete(inspection, context.allocator)

	cached_workbench_theme := app.workbench_theme
	cached_editor_theme := app.editor_theme
	cached_paper_material := app.paper_surface_material
	testing.expect(t, scratchpad_styles_ensure(&app, &rt) &&
		app.workbench_theme == cached_workbench_theme &&
		app.editor_theme == cached_editor_theme &&
		app.paper_surface_material == cached_paper_material,
		"reusing a Runtime should retain the registered theme and paper-material identities")
	testing.expect(t, rt.nodes[shell_text].style_environment.theme == app.workbench_theme &&
		rt.nodes[paper_text].style_environment.theme == app.editor_theme,
		"theme scopes should stay local and must not leak across the editor boundary")
}


@(test)
test_workbench_accessibility_preferences_reach_recipe_and_material_consumers :: proc(t: ^testing.T) {
	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 640, 480})
	defer alicorn.destroy_runtime(&rt)
	app: App
	fonts_loaded := alicorn.text_engine_load_font(&rt.text_engine, ALICORN_TEST_UI_FONT_DATA)
	testing.expect(t, fonts_loaded, "accessibility dogfood fixture should load the UI font")
	if !fonts_loaded { return }
	if !scratchpad_styles_ensure(&app, &rt) { testing.expect(t, false, "accessibility dogfood fixture should register Scratchpad styles"); return }
	app.accessibility_appearance_override_enabled = true
	app.accessibility_appearance = alicorn.Accessibility_Appearance_Preferences{
		increased_contrast=true,
		reduce_motion=true,
		reduce_transparency=true,
		differentiate_without_color=true,
	}

	ui, should_build := alicorn.begin_frame(&rt)
	testing.expect(t, should_build, "accessibility dogfood fixture should build its first frame")
	if !should_build { return }
	alicorn.container_begin(&ui, .Root, key="appearance-root", style=alicorn.layout_style(grow=1), color=alicorn.style_theme_color(&rt, app.workbench_theme, .Window_Background))
	workbench_scope := alicorn.style_environment_push(&ui, scratchpad_workbench_style_environment(&app))
	workbench_text := alicorn.text_ex(&ui, "Workbench accessibility sample", key="appearance-workbench-text", explicit_key=true)
	_ = alicorn.button(
		&ui,
		"Selected state sample",
		key=alicorn.key_string("appearance-selected-button"),
		style=alicorn.layout_style(.Row, width=220, height=36),
		state=alicorn.Button_State{selected=true},
		variant=.Quiet,
	)
	surface := alicorn.surface_begin(
		&ui,
		alicorn.surface_core_color_role(.Subtle_Surface),
		key=alicorn.key_string("appearance-material-sample"),
		label="appearance-material-sample",
		style=alicorn.layout_style(.Column, width=240, height=64, padding=8),
		material=app.floating_surface_material,
		physical_height=0.5,
	)
	alicorn.text(&ui, "Surface alpha and relief")
	alicorn.surface_end(&ui)
	editor_scope := alicorn.style_environment_push(&ui, alicorn.Style_Environment{theme=app.editor_theme})
	editor_text := alicorn.text_ex(&ui, "Editor inherits appearance", key="appearance-editor-text", explicit_key=true)
	alicorn.style_environment_pop(&ui, editor_scope)
	alicorn.style_environment_pop(&ui, workbench_scope)
	alicorn.container_end(&ui)
	alicorn.end_frame(&ui)

	selected_button_node: alicorn.Node_ID
	for node_id in rt.order {
		if node, found := rt.nodes[node_id]; found && node.key == "appearance-selected-button" {
			selected_button_node = node_id
			break
		}
	}
	preferences := app.accessibility_appearance
	appearance_nodes := [4]alicorn.Node_ID{workbench_text, selected_button_node, surface, editor_text}
	for node_id in appearance_nodes {
		node, found := rt.nodes[node_id]
		testing.expect(t, found &&
			node.style_environment.accessibility.increased_contrast == preferences.increased_contrast &&
			node.style_environment.accessibility.reduce_motion == preferences.reduce_motion &&
			node.style_environment.accessibility.reduce_transparency == preferences.reduce_transparency &&
			node.style_environment.accessibility.differentiate_without_color == preferences.differentiate_without_color,
			"all four app appearance preferences should reach retained workbench and nested editor consumers")
	}
	button_underline_found := false
	if button_node, found := rt.nodes[selected_button_node]; found {
		button_style := alicorn.style_button_resolve_retained(&rt, button_node, alicorn.Button_Visual_State{selected=true})
		button_underline_found = button_style.selected_indicator == .Underline
	}
	testing.expect(t, button_underline_found,
		"differentiate-without-color should expose the generic selected-button underline in Scratchpad's style scope")

	surface_paint: alicorn.Surface_Paint
	surface_paint_found := false
	if len(rt.nodes[surface].paint) > 0 {
		surface_paint, surface_paint_found = rt.nodes[surface].paint[0].payload.(alicorn.Surface_Paint)
	}
	resolved_material, material_found := alicorn.style_material_resolve(&rt, surface_paint.material)
	testing.expect(t, surface_paint_found && surface_paint.fill.a == 1 &&
		surface_paint.material != app.floating_surface_material && material_found &&
		resolved_material.outer_shadow_strength == 0 && resolved_material.bevel_strength >= 0.75,
		"reduced transparency and increased contrast should adapt the real Scratchpad relief sample through Alicorn")
}

@(test)
test_workbench_uses_system_accessibility_appearance_by_default :: proc(t: ^testing.T) {
	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 640, 480})
	defer alicorn.destroy_runtime(&rt)
	app: App
	fonts_loaded := alicorn.text_engine_load_font(&rt.text_engine, ALICORN_TEST_UI_FONT_DATA)
	testing.expect(t, fonts_loaded, "system appearance fixture should load the UI font")
	if !fonts_loaded { return }
	if !scratchpad_styles_ensure(&app, &rt) { testing.expect(t, false, "system appearance fixture should register Scratchpad styles"); return }
	host_preferences := alicorn.Accessibility_Appearance_Preferences{
		increased_contrast=true,
		reduce_motion=true,
		differentiate_without_color=true,
	}
	testing.expect(t, alicorn.style_root_accessibility_set(&rt, host_preferences),
		"the fixture should install a simulated native host appearance")

	environment := scratchpad_workbench_style_environment(&app)
	testing.expect(t, !app.accessibility_appearance_override_enabled && !environment.accessibility_set,
		"the workbench should inherit Alicorn's host accessibility appearance unless an explicit app override is enabled")
	ui, should_build := alicorn.begin_frame(&rt)
	testing.expect(t, should_build, "system appearance fixture should build its first frame")
	if !should_build { return }
	workbench_scope := alicorn.style_environment_push(&ui, environment)
	text_node := alicorn.text_ex(&ui, "Host appearance is inherited", key="system-appearance-text", explicit_key=true)
	alicorn.style_environment_pop(&ui, workbench_scope)
	alicorn.end_frame(&ui)
	if node, found := rt.nodes[text_node]; found {
		testing.expect(t, node.style_environment.accessibility == host_preferences,
			"system preferences from Alicorn should flow through Scratchpad's theme-only workbench scope")
	} else {
		testing.expect(t, false, "system appearance fixture should retain its text node")
	}
}


@(test)
test_workbench_cleanup_keeps_actions_in_menus_and_settings :: proc(t: ^testing.T) {
	app: App
	app.backend.started = true
	app.editor_row_targets = make([dynamic]Editor_Row_Target, 0, allocator=context.temp_allocator)
	defer delete(app.editor_row_targets)
	testing.expect(t, scratchpad_workbench_test_initialize(&app), "workbench cleanup should initialize the empty pane group")
	defer scratchpad_workbench_test_destroy(&app)
	init_menus(&app)

	settings_item_found := false
	new_file_found := false
	new_folder_found := false
	refresh_found := false
	for item in app.workspace_items {
		if item.label == "Settings…" { settings_item_found = true }
		if item.label == "New File" { new_file_found = true }
		if item.label == "New Folder" { new_folder_found = true }
		if item.label == "Refresh Workspace" { refresh_found = true }
	}
	testing.expect(t, settings_item_found && new_file_found && new_folder_found && refresh_found,
		"workspace actions removed from the sidebar should remain available from the Workspace menu")

	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 900, 600})
	defer alicorn.destroy_runtime(&rt)
	fonts_loaded := alicorn.text_engine_load_font(&rt.text_engine, ALICORN_TEST_UI_FONT_DATA) &&
		alicorn.text_engine_load_font_role(&rt.text_engine, .Monospace, ALICORN_TEST_MONO_FONT_DATA)
	testing.expect(t, fonts_loaded, "workbench UI cleanup test should load the bundled UI fonts")
	if !fonts_loaded { return }

	_ = build_app(rawptr(&app), &rt, 900, 600, 1)
	start_file_found := false
	start_folder_found := false
	start_commands_found := false
	sidebar_recent_found := false
	for node_id in rt.order {
		node, found := rt.nodes[node_id]
		if !found { continue }
		if node.key == "start-open-file" { start_file_found = true }
		if node.key == "start-open-folder" { start_folder_found = true }
		if node.key == "start-command-palette" { start_commands_found = true }
		if node.key == "workspace-open-recent" { sidebar_recent_found = true }
		if node.key == "backend-stop" || node.key == "backend-start" || node.key == "workbench-toolbar" ||
		   node.key == "sidebar-refresh" || node.key == "sidebar-open-folder" ||
		   node.key == "workspace-mutation-create" || node.key == "workspace-show-ignored" {
			testing.expect(t, false, fmt.tprintf("obsolete persistent control remains in the empty shell: %s", node.key))
		}
	}
	testing.expect(t, start_file_found && start_folder_found && start_commands_found,
		"the fresh empty screen should expose Open File, Open Folder, and the command palette")
	testing.expect(t, !sidebar_recent_found,
		"recent workspaces should stay in global navigation instead of taking space from the workspace path")

	app.backend.state.has_workspace = true
	app.backend.state.workspace_root = "C:/scratchpad-test"
	alicorn.invalidate_root(&rt, "show a workspace with no active document")
	_ = build_app(rawptr(&app), &rt, 900, 600, 1)
	empty_workspace_quick_open_found := false
	empty_workspace_terminal_found := false
	for node_id in rt.order {
		node, found := rt.nodes[node_id]
		if found && node.key == "empty-editor-quick-open" {
			empty_workspace_quick_open_found = true
			testing.expect(t, node.kind == .Button && node.label == "Quick Open…",
				"Quick Open should be offered when a workspace has no open document")
		}
		if found && node.key == "empty-editor-open-terminal" { empty_workspace_terminal_found = true }
	}
	testing.expect(t, empty_workspace_quick_open_found,
		"a workspace without open documents should show Quick Open in the editor area")
	when SCRATCHPAD_TERMINAL_ENABLED {
		testing.expect(t, empty_workspace_terminal_found,
			"the terminal-enabled empty workspace should expose its experimental terminal entry")
	} else {
		testing.expect(t, !empty_workspace_terminal_found,
			"ordinary builds should not expose the experimental terminal entry")
	}

	app.settings_surface_open = true
	for category in Settings_Category {
		app.settings_category = category
		alicorn.invalidate_root(&rt, "show Settings category in workbench cleanup test")
		_ = build_app(rawptr(&app), &rt, 900, 600, 1)
		panel := settings_test_find_node(&rt, "", "scratchpad-settings")
		scroll := settings_test_find_node(&rt, "scratchpad-settings-scroll", "")
		done := settings_test_find_node(&rt, "settings-done", "")
		testing.expect(t, panel != 0 && scroll != 0 && done != 0,
			"each Settings page should retain its panel, scroll body and fixed Done action")
		switch category {
		case .Appearance:
			testing.expect(t, settings_test_find_node(&rt, "settings-color-theme", "") != 0 &&
				settings_test_find_node(&rt, "settings-surface-treatment", "") != 0,
				"Appearance should expose its color theme and independent surface treatment selectors")
		case .Editor:
			testing.expect(t, settings_test_find_node(&rt, "settings-editor-font-family", "") != 0, "Editor should expose the font picker")
		case .Workspace:
			testing.expect(t, settings_test_find_node(&rt, "settings-show-ignored-files", "") != 0 && settings_test_find_node(&rt, "workspace-show-ignored", "") == 0, "ignored-file visibility should be available in Settings")
		case .Accessibility:
			for key in ([4]string{"settings-accessibility-increased-contrast", "settings-accessibility-reduce-motion", "settings-accessibility-reduce-transparency", "settings-accessibility-differentiate-without-color"}) {
				testing.expect(t, settings_test_find_node(&rt, key, "") != 0, "Accessibility should expose the four appearance controls")
			}
		}
	}
}
tree_test_wake :: proc(data: rawptr) {}

backend_integration_test_mutex: sync.Mutex


@(test)
test_workspace_directory_move_preserves_editor_views_tree_expansion_and_focus :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	workspace, workspace_error := os.make_directory_temp("", "scratchpad-alicorn-move-*", context.temp_allocator)
	if workspace_error != nil { testing.expect(t, false, "could not create a temporary workspace for mutation migration"); return }
	defer _ = os.remove_all(workspace)
	fixture_directories := [?]string{"src", "src/nested", "archive"}
	for directory in fixture_directories {
		if err := os.make_directory(fmt.tprintf("%s/%s", workspace, directory)); err != nil {
			testing.expect(t, false, fmt.tprintf("could not create mutation fixture directory %s", directory))
			return
		}
	}
	first_path := fmt.tprintf("%s/src/nested/first.txt", workspace)
	second_path := fmt.tprintf("%s/src/nested/second.txt", workspace)
	stable_path := fmt.tprintf("%s/stable.txt", workspace)
	collision_path := fmt.tprintf("%s/archive/stable.txt", workspace)
	move_file_path := fmt.tprintf("%s/move-me.txt", workspace)
	if err := os.write_entire_file_from_string(first_path, "first\n"); err != nil { testing.expect(t, false, "could not create first open fixture"); return }
	if err := os.write_entire_file_from_string(second_path, "second\n"); err != nil { testing.expect(t, false, "could not create second open fixture"); return }
	if err := os.write_entire_file_from_string(stable_path, "stable\n"); err != nil { testing.expect(t, false, "could not create unaffected sibling fixture"); return }
	if err := os.write_entire_file_from_string(collision_path, "keep destination\n"); err != nil { testing.expect(t, false, "could not create move collision fixture"); return }
	if err := os.write_entire_file_from_string(move_file_path, "move me\n"); err != nil { testing.expect(t, false, "could not create file drag fixture"); return }
	backend_library, found_library := os.lookup_env("SCRATCHPAD_BACKEND_LIBRARY", context.temp_allocator)
	if !found_library { testing.expect(t, false, "workspace mutation integration test requires the staged shared backend"); return }
	defer delete(backend_library, context.temp_allocator)
	app: App
	app.tree_directories = make([dynamic]Tree_Directory, 0, allocator=context.allocator)
	app.editor_views = make([dynamic]Editor_View_State, 0, allocator=context.allocator)
	app.editor_edits = make([dynamic]Editor_Edit_Intent, 0, allocator=context.allocator)
	app.deferred_actions = make([dynamic]Deferred_Action, 0, allocator=context.allocator)
	defer {
		for index := len(app.editor_edits)-1; index >= 0; index -= 1 { editor_remove_edit(&app, index) }
		delete(app.editor_edits)
		deferred_actions_clear(&app)
		delete(app.deferred_actions)
	}
	loaded, load_message := bridge.backend_load(&app.backend, backend_library)
	testing.expect(t, loaded, fmt.tprintf("shared backend should load for workspace mutation: %s", load_message))
	if !loaded { return }
	started, start_message := bridge.backend_start(&app.backend, workspace, tree_test_wake, nil, context.allocator)
	testing.expect(t, started, fmt.tprintf("shared backend should start for workspace mutation: %s", start_message))
	if !started { return }
	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 800, 600})
	defer tree_test_cleanup(t, &app, &rt)
	defer editor_views_destroy(&app.editor_views)
	tree_sync_workspace(&app, &rt)
	fixture_files := [?]string{first_path, second_path}
	for path in fixture_files {
		response := bridge.backend_command(&app.backend, "open_path", path=path)
		if !response.ok { testing.expect(t, false, fmt.tprintf("open mutation fixture failed: %s", response.message)) }
		bridge.backend_command_result_destroy(&response, context.allocator)
	}
	_ = tree_load_directory(&app, "src", true)
	nested_source_path := tree_normalize_separators("src/nested", tree_preferred_separator(&app))
	_ = tree_load_directory(&app, nested_source_path, true)
	alicorn.invalidate_root(&rt, "describe workspace before path mutation")
	if !test_render_workspace_tree(t, &app, &rt) { testing.expect(t, false, "workspace tree should build before path mutation"); return }
	stable_id, stable_found := test_workspace_tree_row(&rt, "stable.txt")
	testing.expect(t, stable_found, "unaffected root sibling should be present before the move")
	tree_scroll_owner := app.tree_scroll_owner
	rows := make([dynamic]Tree_Row, 0, allocator=context.temp_allocator)
	tree_flatten_directory(&app, "", 0, &rows)
	for row, index in rows {
		if tree_test_paths_equal(row.path, "src/nested") && row.is_dir {
			tree_set_focused_row(&app, &rt, row, index)
			break
		}
	}
	delete(rows)
	_ = application_key(&app, gui.Application_Context(&rt), .Right)
	testing.expect(t, tree_test_paths_equal(app.tree_focused_path, "src/nested/first.txt"), "Right on an expanded folder should focus its first child")
	_ = application_key(&app, gui.Application_Context(&rt), .Left)
	testing.expect(t, tree_test_paths_equal(app.tree_focused_path, "src/nested"), "Left on a child should focus its parent folder")
	_ = application_key(&app, gui.Application_Context(&rt), .Left)
	navigation_nested_index := tree_directory_index(&app, nested_source_path)
	testing.expect(t, navigation_nested_index >= 0 && !app.tree_directories[navigation_nested_index].expanded,
		fmt.tprintf("Left on an expanded folder should collapse it (focused=%s, expanded=%v, model=%d)",
			app.tree_focused_path,
			navigation_nested_index >= 0 && app.tree_directories[navigation_nested_index].expanded,
			u64(app.workspace_tree_state.model.focused_id)))
	_ = application_key(&app, gui.Application_Context(&rt), .Right)
	navigation_nested_index = tree_directory_index(&app, nested_source_path)
	testing.expect(t, navigation_nested_index >= 0 && app.tree_directories[navigation_nested_index].expanded, "Right on a collapsed folder should expand it")
	rows = make([dynamic]Tree_Row, 0, allocator=context.temp_allocator)
	tree_flatten_directory(&app, "", 0, &rows)
	for row, index in rows {
		if tree_test_paths_equal(row.path, "src/nested/first.txt") {
			tree_set_focused_row(&app, &rt, row, index)
			break
		}
	}
	delete(rows)
	_ = application_key(&app, gui.Application_Context(&rt), .Workspace_Rename)
	testing.expect(t, app.workspace_mutation_kind == .Rename && app.workspace_mutation_name.text == "first.txt",
		"F2 on the focused workspace item should open Rename with its current basename")
	workspace_mutation_cancel(&app, &rt)
	workspace_mutation_focus_after_frame(&app, &rt)
	if !test_render_workspace_tree(t, &app, &rt) { testing.expect(t, false, "workspace tree should build before context-menu invocation"); return }
	context_row, context_row_found := test_workspace_tree_row(&rt, "src/nested/first.txt")
	if !context_row_found { testing.expect(t, false, "context-menu target row should be realized"); return }
	context_bounds := rt.nodes[context_row].bounds
	context_x, context_y := context_bounds.x+context_bounds.w/2, context_bounds.y+context_bounds.h/2
	context_event := alicorn.Pointer_Event{kind=.Down, x=context_x, y=context_y, button=alicorn.POINTER_BUTTON_SECONDARY}
	context_target := alicorn.process_pointer(&rt, context_event)
	testing.expect(t, context_target == context_row,
		"Alicorn pointer hit testing should resolve the context-menu row")
	context_node_info, context_node_found := alicorn.node_info(&rt, context_target)
	testing.expect(t, context_node_found && context_node_info.active,
		"the context-menu pointer target should remain active after hit testing")
	application_pointer(
		&app,
		gui.Application_Context(&rt),
		context_event,
		context_target,
	)
	testing.expect(t, alicorn.context_menu_is_open(&rt) && app.workspace_context_target == .Item &&
		tree_test_paths_equal(app.workspace_context_path, "src/nested/first.txt"),
		"AliKit's stable item identity should target the matching Scratchpad context menu")
	if !test_render_workspace_tree(t, &app, &rt) { testing.expect(t, false, "context menu should describe after secondary-click"); return }
	rename_item := test_workspace_context_menu_item(&rt, "Rename")
	if rename_item == 0 { testing.expect(t, false, "workspace context menu should contain its registered Rename action"); return }
	testing.expect(t, !rt.nodes[rename_item].disabled, "Rename should be enabled for a workspace tree item")
	testing.expect(t, alicorn.context_menu_handle_key(&rt, .Activate), "Enter should activate the focused workspace context-menu action")
	if !test_render_workspace_tree(t, &app, &rt) { testing.expect(t, false, "Rename action should dispatch through the existing mutation flow"); return }
	testing.expect(t, app.workspace_mutation_kind == .Rename &&
		tree_test_paths_equal(app.workspace_mutation_source, "src/nested/first.txt") &&
		app.workspace_mutation_name.text == "first.txt",
		"context-menu Rename should open the existing dialog for the exact right-clicked item")
	workspace_mutation_cancel(&app, &rt)
	workspace_mutation_focus_after_frame(&app, &rt)
	if !test_render_workspace_tree(t, &app, &rt) { return }
	_ = application_key(&app, gui.Application_Context(&rt), .Context_Menu)
	testing.expect(t, alicorn.context_menu_is_open(&rt), "Shift+F10 should open the context menu for the focused tree item")
	testing.expect(t, tree_test_paths_equal(app.workspace_context_path, "src/nested/first.txt"),
		"keyboard invocation should preserve the focused semantic tree target")
	alicorn.context_menu_close(&rt)
	if !test_render_workspace_tree(t, &app, &rt) { return }
	for document in app.backend.state.documents {
		index, ok := editor_view_ensure(&app.editor_views, document.id)
		if !ok { testing.expect(t, false, "could not allocate a per-document editor view"); return }
		view := &app.editor_views[index]
		if strings.contains(document.path, "first.txt") {
			view.caret_byte, view.selection_anchor, view.scroll_y = 2, 1, 37
		} else {
			view.caret_byte, view.selection_anchor, view.scroll_y = 5, 3, 91
		}
	}
	rows = make([dynamic]Tree_Row, 0, allocator=context.temp_allocator)
	tree_flatten_directory(&app, "", 0, &rows)
	for row, index in rows {
		if tree_test_paths_equal(row.path, "src/nested/first.txt") {
			tree_set_focused_row(&app, &rt, row, index)
			break
		}
	}
	delete(rows)
	old_ids := make([dynamic]string, 0, allocator=context.temp_allocator)
	for document in app.backend.state.documents {
		id, clone_error := strings.clone(document.id, context.temp_allocator)
		if clone_error == nil { append(&old_ids, id) }
	}
	file_drag_record: Workspace_File_Drag_Record
	services: alicorn.Application_Host_Services
	services.file_drag = alicorn.File_Drag_Service{data=&file_drag_record, start=workspace_file_drag_record_start}
	alicorn.application_services_bind(&rt, &services)
	application_drag(&app, gui.Application_Context(&rt), alicorn.Drag_Event{
		kind=.Started,
		drag_type=SCRATCHPAD_DRAG_WORKSPACE,
		source=tree_semantic_id("src", true),
	})
	testing.expect(t, app.workspace_drag_kind == .Workspace && app.workspace_drag_source_path == "src",
		fmt.tprintf("drag should capture the src directory (kind=%v path=%s)", app.workspace_drag_kind, app.workspace_drag_source_path))
	expected_export := fmt.tprintf("%s%csrc", strings.trim_right(workspace, "/\\"), os.Path_Separator)
	testing.expect(t, file_drag_record.calls == 1 && os.is_absolute_path(file_drag_record.path) &&
		strings.has_suffix(file_drag_record.path, "src"),
		fmt.tprintf("a file/folder row drag should hand the native service its absolute path (calls=%d path=%s absolute=%t)",
			file_drag_record.calls, file_drag_record.path, os.is_absolute_path(file_drag_record.path)))
	testing.expect(t, len(file_drag_record.path) >= len(expected_export) &&
		strings.equal_fold(file_drag_record.path, expected_export),
		fmt.tprintf("the exported path should join the workspace root and the row's relative path (got=%s expected=%s)",
			file_drag_record.path, expected_export))
	drag_target_path, drag_target_found := workspace_drag_target_path(&app, tree_semantic_id("archive", true))
	defer delete(drag_target_path, context.allocator)
	drag_destination, drag_should_move := workspace_drag_move_destination(app.workspace_drag_source_path, drag_target_path, app.workspace_drag_source_is_dir, tree_preferred_separator(&app))
	expected_drag_destination := tree_normalize_separators("archive/src", tree_preferred_separator(&app))
	testing.expect(t, drag_target_found && drag_should_move && drag_destination == expected_drag_destination,
		fmt.tprintf("drag should resolve archive/src destination (target_found=%t target=%s move=%t destination=%s expected=%s sep=%c)", drag_target_found, drag_target_path, drag_should_move, drag_destination, expected_drag_destination, tree_preferred_separator(&app)))
	application_drag(&app, gui.Application_Context(&rt), alicorn.Drag_Event{
		kind=.Dropped,
		drag_type=SCRATCHPAD_DRAG_WORKSPACE,
		source=tree_semantic_id("src", true),
		target=tree_semantic_id("archive", true),
		position=.On,
	})
	move_state_changed, move_state_ok, move_state_message := bridge.backend_read_latest(&app.backend, context.temp_allocator)
	testing.expect(t, app.workspace_drag_kind == .None, "a completed tree drop should clear the retained application payload")
	testing.expect(t, app.error_message == "", fmt.tprintf("moving src into archive should succeed without a workspace error (got %s)", app.error_message))
	testing.expect(t, app.workspace_mutation_error == "", fmt.tprintf("workspace move should not report a mutation error (got %s)", app.workspace_mutation_error))
	testing.expect(t, len(app.editor_edits) == 0 && !app.workspace_mutation_queued,
		fmt.tprintf("workspace drop should execute immediately without pending editor edits (edits=%d queued=%t backend_started=%t)", len(app.editor_edits), app.workspace_mutation_queued, app.backend.started))
	moved_path_summary := ""
	for document in app.backend.state.documents { moved_path_summary = fmt.tprintf("%s | %s", moved_path_summary, document.path) }
	expected_moved_subpath := tree_normalize_separators("archive/src/nested", tree_preferred_separator(&app))
	testing.expect(t, strings.contains(moved_path_summary, expected_moved_subpath),
		fmt.tprintf("workspace drop should publish moved document paths (changed=%t read_ok=%t read_error=%s workspace=%s paths=%s)", move_state_changed, move_state_ok, move_state_message, app.backend.state.workspace_root, moved_path_summary))
	for id in old_ids {
		testing.expect(t, editor_view_find(app.editor_views[:], id) < 0, "old backend document identity should be replaced after a successful directory move")
	}
	for document in app.backend.state.documents {
		view_index := editor_view_find(app.editor_views[:], document.id)
		testing.expect(t, view_index >= 0, "each open descendant must retain its Alicorn view under the backend-assigned new document ID")
		if view_index < 0 { continue }
		view := app.editor_views[view_index]
		if strings.contains(document.path, "first.txt") {
			testing.expect(t, view.caret_byte == 2 && view.selection_anchor == 1 && view.scroll_y == 37, fmt.tprintf("the first document's independent caret, selection, and scroll state should migrate (caret=%d anchor=%d y=%v)", view.caret_byte, view.selection_anchor, view.scroll_y))
		} else if strings.contains(document.path, "second.txt") {
			testing.expect(t, view.caret_byte == 5 && view.selection_anchor == 3 && view.scroll_y == 91, "the second document's independent caret, selection, and scroll state should migrate")
		} else {
			testing.expect(t, false, fmt.tprintf("unexpected moved document path %s", document.path))
		}
	}
	testing.expect(t, tree_test_paths_equal(app.tree_focused_path, "archive/src/nested/first.txt"), fmt.tprintf("tree focus should follow a moved descendant by component-aware path remapping (got %s)", app.tree_focused_path))
	application_drag(&app, gui.Application_Context(&rt), alicorn.Drag_Event{
		kind=.Started,
		drag_type=SCRATCHPAD_DRAG_WORKSPACE,
		source=tree_semantic_id("stable.txt", false),
	})
	application_drag(&app, gui.Application_Context(&rt), alicorn.Drag_Event{
		kind=.Dropped,
		drag_type=SCRATCHPAD_DRAG_WORKSPACE,
		source=tree_semantic_id("stable.txt", false),
		target=tree_semantic_id("archive", true),
		position=.On,
	})
	testing.expect(t, strings.contains(app.error_message, "already exists"),
		fmt.tprintf("a rejected file drop should explain the destination collision in the workbench banner (got %s)", app.error_message))
	collision_entry := tree_normalize_separators("archive/stable.txt", tree_preferred_separator(&app))
	testing.expect(t, tree_directory_has_entry(&app, "", "stable.txt") && tree_directory_has_entry(&app, "archive", collision_entry),
		"a file-drop collision should preserve both source and destination entries")
	application_drag(&app, gui.Application_Context(&rt), alicorn.Drag_Event{
		kind=.Started,
		drag_type=SCRATCHPAD_DRAG_WORKSPACE,
		source=tree_semantic_id("move-me.txt", false),
	})
	application_drag(&app, gui.Application_Context(&rt), alicorn.Drag_Event{
		kind=.Dropped,
		drag_type=SCRATCHPAD_DRAG_WORKSPACE,
		source=tree_semantic_id("move-me.txt", false),
		target=tree_semantic_id("archive", true),
		position=.On,
	})
	moved_file_entry := tree_normalize_separators("archive/move-me.txt", tree_preferred_separator(&app))
	testing.expect(t, tree_directory_has_entry(&app, "archive", moved_file_entry) && !tree_directory_has_entry(&app, "", "move-me.txt"),
		"dropping a file onto a directory should move it under that directory")
	archive_path := tree_normalize_separators("archive/src", tree_preferred_separator(&app))
	nested_path := tree_normalize_separators("archive/src/nested", tree_preferred_separator(&app))
	archive_index := tree_directory_index(&app, archive_path)
	nested_index := tree_directory_index(&app, nested_path)
	testing.expect(t, archive_index >= 0 && app.tree_directories[archive_index].expanded, "the moved directory's expanded state should be preserved")
	testing.expect(t, nested_index >= 0 && app.tree_directories[nested_index].expanded, "the moved nested directory's expanded state should be preserved")
	testing.expect(t, app.tree_scroll_owner == tree_scroll_owner, "path mutation should preserve the durable workspace-tree scroll owner")
	alicorn.invalidate_root(&rt, "render migrated workspace tree")
	if test_render_workspace_tree(t, &app, &rt) {
		new_stable_id, still_found := test_workspace_tree_row(&rt, "stable.txt")
		testing.expect(t, stable_found && still_found && new_stable_id == stable_id, "unaffected sibling retained identity should survive path mutation")
		_, moved_file_visible := test_workspace_tree_row(&rt, "archive/src/nested/first.txt")
		testing.expect(t, moved_file_visible, "moved descendant should remain visible after expansion and focus restoration")
	}
	workspace_mutation_execute(&app, &rt, .Create_Folder, "", "notes", "", false, false, app.backend.state.workspace_root)
	testing.expect(t, tree_directory_has_entry(&app, "", "notes"), "new folder should appear after refreshing its parent listing")
	notes_path := tree_normalize_separators("notes", tree_preferred_separator(&app))
	workspace_mutation_execute(&app, &rt, .Create_File, notes_path, "new.txt", "", false, false, app.backend.state.workspace_root)
	created_document: ^bridge.State_Document
	for &document in app.backend.state.documents {
		if strings.contains(document.path, "notes") && strings.contains(document.path, "new.txt") { created_document = &document; break }
	}
	testing.expect(t, created_document != nil, "new file should use the normal create-and-open document flow")
	if created_document != nil {
		view_index, view_ok := editor_view_ensure(&app.editor_views, created_document.id)
		testing.expect(t, view_ok, "created document should get frontend-local view state")
		if view_ok {
			app.editor_views[view_index].caret_byte = 3
			app.editor_views[view_index].selection_anchor = 1
			app.editor_views[view_index].scroll_y = 23
		}
		old_created_id, id_clone_error := strings.clone(created_document.id, context.temp_allocator)
		new_file_path := tree_join_relative_path(notes_path, "new.txt")
		workspace_mutation_execute(&app, &rt, .Rename, new_file_path, "renamed.txt", "", false, false, app.backend.state.workspace_root)
		renamed_document: ^bridge.State_Document
		for &document in app.backend.state.documents {
			if strings.contains(document.path, "notes") && strings.contains(document.path, "renamed.txt") { renamed_document = &document; break }
		}
		testing.expect(t, renamed_document != nil, "rename should publish the new backend-owned document identity")
		if renamed_document != nil {
			renamed_view_index := editor_view_find(app.editor_views[:], renamed_document.id)
			testing.expect(t, renamed_view_index >= 0, "rename should migrate the created file's Alicorn view before pruning")
			if renamed_view_index >= 0 {
				renamed_view := app.editor_views[renamed_view_index]
				testing.expect(t, renamed_view.caret_byte == 3 && renamed_view.selection_anchor == 1 && renamed_view.scroll_y == 23, "rename should preserve the created file's local caret, selection, and scroll state")
			}
		}
		if id_clone_error == nil { delete(old_created_id, context.temp_allocator) }
	}
	workspace_mutation_begin(&app, &rt, .Create_File, notes_path, false)
	workspace_mutation_set_name(&app, "renamed.txt")
	workspace_mutation_submit(&app, &rt, false)
	testing.expect(t, app.workspace_mutation_kind == .Create_File && app.workspace_mutation_error != "", "a destination collision should keep the operation UI open with a useful error")
	workspace_mutation_cancel(&app, &rt)
	workspace_mutation_begin(&app, &rt, .Create_File, notes_path, false)
	workspace_mutation_set_name(&app, "renamed.txt")
	append(&app.editor_edits, Editor_Edit_Intent{})
	workspace_mutation_submit(&app, &rt, false)
	testing.expect(t, app.workspace_mutation_queued && app.workspace_mutation_kind == .Create_File && len(app.deferred_actions) == 1,
		"a workspace mutation should remain visible and cancellable while it waits behind pending editor edits")
	editor_remove_edit(&app, 0)
	deferred_actions_run(&app, &rt)
	testing.expect(t, !app.workspace_mutation_queued && app.workspace_mutation_kind == .Create_File && app.workspace_mutation_error != "",
		"a queued filesystem failure should return to its still-open form with a useful error")
	workspace_mutation_cancel(&app, &rt)
	trash_document: ^bridge.State_Document
	for &document in app.backend.state.documents {
		if strings.contains(document.path, "renamed.txt") { trash_document = &document; break }
	}
	if trash_document != nil {
		dirty_edit := bridge.backend_command(
			&app.backend,
			"replace_document",
			document_id=trash_document.id,
			editor_revision=trash_document.editor_revision,
			start_byte=0,
			end_byte=0,
			replacement=[]int{'x'},
		)
		testing.expect(t, dirty_edit.ok, "a temporary open document should become dirty for the queued-trash decision test")
		bridge.backend_command_result_destroy(&dirty_edit, context.allocator)
		trash_relative := tree_join_relative_path(notes_path, "renamed.txt")
		append(&app.editor_edits, Editor_Edit_Intent{})
		workspace_mutation_begin(&app, &rt, .Trash, trash_relative, false)
		workspace_mutation_submit(&app, &rt, false)
		editor_remove_edit(&app, 0)
		deferred_actions_run(&app, &rt)
		testing.expect(t, app.workspace_mutation_kind == .Trash && app.workspace_mutation_dirty && !app.workspace_mutation_queued &&
			workspace_mutation_dirty_document_count(&app) == 1,
			"a deferred dirty-trash rejection should restore the correct path and offer the explicit save/discard/cancel decision")
		workspace_mutation_cancel(&app, &rt)
	} else {
		testing.expect(t, false, "renamed fixture should remain open for the dirty-trash decision test")
	}
	for &id in old_ids { delete(id, context.temp_allocator) }
	delete(old_ids)
}

scratchpad_test_recipe_button :: proc(rt: ^alicorn.Runtime, label: string) -> (variant: alicorn.Button_Variant, selected: bool, found: bool) {
	for node_id in rt.order {
		node, exists := rt.nodes[node_id]
		if exists && node.active && (node.kind == .Button || node.kind == .Tab) && node.label == label {
			return node.button_variant, node.selected, true
		}
	}
	// Composite TabBar labels live in retained Text children, so resolve the
	// owning Button when the visible label is not duplicated on its owner node.
	for text_id in rt.order {
		text_node, exists := rt.nodes[text_id]
		if !exists || !text_node.active || text_node.kind != .Text || text_node.text != label { continue }
		parent_id := text_node.parent
		for parent_id != 0 {
			parent, parent_exists := rt.nodes[parent_id]
			if !parent_exists { break }
			if parent.active && (parent.kind == .Button || parent.kind == .Tab) {
				return parent.button_variant, parent.selected, true
			}
			parent_id = parent.parent
		}
	}
	return .Default, false, false
}

scratchpad_test_tab_button_for_label :: proc(rt: ^alicorn.Runtime, label: string, semantic_id: alicorn.Semantic_ID) -> (variant: alicorn.Button_Variant, selected: bool, found: bool) {
	for node_id in rt.order {
		label_node, exists := rt.nodes[node_id]
		if !exists || !label_node.active || label_node.kind != .Text || label_node.text != label { continue }
		parent_id := label_node.parent
		for parent_id != 0 {
			parent, parent_exists := rt.nodes[parent_id]
			if !parent_exists { break }
			if parent.kind == .Button && parent.button_variant == .Tab {
				return parent.button_variant, parent.selected, parent.semantic_id == semantic_id
			}
			parent_id = parent.parent
		}
	}
	return .Default, false, false
}

scratchpad_test_status_contents_fit :: proc(rt: ^alicorn.Runtime, status_id: alicorn.Node_ID) -> (bool, string) {
	status, ok := alicorn.node_info(rt, status_id)
	if !ok { return false, "missing status node" }
	right := status.bounds.x+status.bounds.w
	for id in rt.order {
		node, found := rt.nodes[id]
		if !found || !node.active || id == status_id || !alicorn.node_is_presentation_active(rt, id) { continue }
		ancestor := node.parent
		inside := false
		for ancestor != 0 {
			if ancestor == status_id { inside = true; break }
			parent, parent_found := rt.nodes[ancestor]
			if !parent_found { break }
			ancestor = parent.parent
		}
		if !inside { continue }
		bounds := node.bounds
		if bounds.x < status.bounds.x-1 || bounds.x+bounds.w > right+1 {
			parent, parent_found := rt.nodes[node.parent]
			return false, fmt.tprintf("%s at %v parent=%s %v exceeds %v", node.label, bounds, parent.label if parent_found else "?", parent.bounds if parent_found else alicorn.Rect{}, status.bounds)
		}
	}
	return true, ""
}

scratchpad_test_sidebar_titlebar_frame :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || rt == nil { return }
	ui, should_build := alicorn.begin_frame(rt)
	if !should_build { return }
	root := alicorn.container_begin(&ui, .Root, label="sidebar-titlebar-focus-fixture-root",
		key=alicorn.key_string("sidebar-titlebar-focus-fixture-root"),
		style=alicorn.layout_style(.Column, grow=1))
	pane := alicorn.container_begin(&ui, .Container, label="sidebar-titlebar-focus-fixture-pane",
		key=alicorn.key_string("sidebar-titlebar-focus-fixture-pane"),
		style=alicorn.layout_style(.Column, width=app.workspace_sidebar_width, grow=1))
	scratchpad_sidebar_titlebar_build(app, &ui)
	alicorn.container_end(&ui)
	alicorn.container_end(&ui)
	_ = root
	_ = pane
	alicorn.end_frame(&ui)
}

@(test)
test_workspace_titlebar_switcher_keeps_focus_and_fits_safe_area :: proc(t: ^testing.T) {
	app: App
	app.window_chrome_metrics = alicorn.Window_Chrome_Metrics{
		header={0, 0, 900, SCRATCHPAD_CONTENT_TITLEBAR_HEIGHT},
		content_start_x=80,
		display_scale=1,
	}
	app.workspace_sidebar_width = 180
	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 900, 120})
	defer alicorn.destroy_runtime(&rt)
	if !alicorn.text_engine_load_font(&rt.text_engine, ALICORN_TEST_UI_FONT_DATA) {
		testing.expect(t, false, "workspace titlebar controls should use the bundled application font")
		return
	}
	app.window_chrome_region_count = 0
	scratchpad_test_sidebar_titlebar_frame(&app, &rt)
	path_id := connected_titlebar_test_key(&rt, "workspace-panel-root-path")
	search_id := connected_titlebar_test_key(&rt, "workspace-panel-search")
	drag_id := connected_titlebar_test_node(&rt, "scratchpad-titlebar-sidebar-drag-space")
	path, path_found := rt.nodes[path_id]
	search, search_found := rt.nodes[search_id]
	drag, drag_found := rt.nodes[drag_id]
	text_id := connected_titlebar_test_key(&rt, "workspace-panel-root-path-text")
	path_text, path_text_found := rt.nodes[text_id]
	interactive_path, interactive_search, draggable_tail := false, false, false
	for region in app.window_chrome_regions[:app.window_chrome_region_count] {
		if region.node == path_id && region.kind == .Interactive { interactive_path = true }
		if region.node == search_id && region.kind == .Interactive { interactive_search = true }
		if region.node == drag_id && region.kind == .Window_Drag { draggable_tail = true }
	}
	expected_x := f32(8)
	when ODIN_OS == .Darwin { expected_x = app.window_chrome_metrics.content_start_x }
	testing.expect(t, path_found && path_text_found && path_text.kind == .Button && search_found && drag_found && search.label == "Search Workspace" &&
		path_text.label == "No workspace open" && path.bounds.x >= expected_x && path.bounds.w > 0 && search.bounds.w > 0 &&
		path.bounds.x+path.bounds.w <= search.bounds.x+1 && abs(search.bounds.x+search.bounds.w-drag.bounds.x) < 1 &&
		abs(drag.bounds.x+drag.bounds.w-app.workspace_sidebar_width) < 1 && interactive_path && interactive_search && draggable_tail &&
		connected_titlebar_test_key(&rt, "workspace-go-to-symbol") == 0,
		fmt.tprintf("narrow sidebar should show the clipped workspace path beside Search and retain caption drag regions: path=%v search=%v drag=%v pathLabel=%q pathFound=%t searchFound=%t dragFound=%t pathInteractive=%t searchInteractive=%t draggableTail=%t",
			path.bounds, search.bounds, drag.bounds, path_text.label, path_found, search_found, drag_found, interactive_path, interactive_search, draggable_tail))
	testing.expect(t, alicorn.focus(&rt, search_id), "Search should remain keyboard-focusable in the titlebar")
	app.workspace_search_mode = true
	app.window_chrome_region_count = 0
	alicorn.invalidate_root(&rt, "open workspace search")
	scratchpad_test_sidebar_titlebar_frame(&app, &rt)
	search, search_found = rt.nodes[search_id]
	testing.expect(t, search_found && search.active && rt.focused == search_id,
		"opening Workspace Search should preserve the titlebar action's retained focus")
}

@(test)
test_scratchpad_buttons_use_explicit_recipe_intents :: proc(t: ^testing.T) {
	app: App
	app.backend.started = true
	app.backend.state.has_workspace = true
	app.backend.state.workspace_root = "C:/recipe-fixture"
	documents := [?]bridge.State_Document{{
		id="recipe-doc", path="notes.md", status="synced", preview=false,
		editor_revision=1, line_count=0, language="markdown",
	}}
	app.backend.state.documents = documents[:]
	app.backend.state.active = "recipe-doc"
	testing.expect(t, scratchpad_workbench_test_initialize(&app), "recipe dogfood should initialize workbench view identity")
	app.tree_root_path = app.backend.state.workspace_root
	app.tree_directories = make([dynamic]Tree_Directory, 0, allocator=context.allocator)
	entries := [?]bridge.Directory_Entry{{name="sample.md", path="sample.md", dir=false}}
	append(&app.tree_directories, Tree_Directory{path="", entries=entries[:], expanded=true})
	app.editor_views = make([dynamic]Editor_View_State, 0, allocator=context.allocator)
	app.editor_edits = make([dynamic]Editor_Edit_Intent, 0, allocator=context.allocator)
	app.editor_row_targets = make([dynamic]Editor_Row_Target, 0, allocator=context.allocator)
	app.find_open = true
	app.find_match_case = true
	app.find_presentation = Find_Presentation{
		document_id="recipe-doc", editor_revision=1, query="", match_case=true,
		active_match=-1,
	}
	app.workspace_mutation_kind = .Create_File
	scratchpad_text_set(&app.workspace_mutation_name, "draft.md")
	init_menus(&app)

	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 900, 600})
	app.window_chrome_metrics = alicorn.Window_Chrome_Metrics{
		header={0, 0, 900, SCRATCHPAD_CONTENT_TITLEBAR_HEIGHT},
		content_start_x=80,
		display_scale=1,
	}
	defer {
		scratchpad_workbench_test_destroy(&app)
		if len(app.editor_presented_document_id) > 0 { delete(app.editor_presented_document_id, context.allocator) }
		editor_views_destroy(&app.editor_views)
		delete(app.editor_edits)
		delete(app.editor_row_targets)
		delete(app.tree_directories)
		alicorn.destroy_runtime(&rt)
	}
	fonts_loaded := alicorn.text_engine_load_font(&rt.text_engine, ALICORN_TEST_UI_FONT_DATA) &&
		alicorn.text_engine_load_font_role(&rt.text_engine, .Monospace, ALICORN_TEST_MONO_FONT_DATA)
	testing.expect(t, fonts_loaded, "recipe dogfood test should load the bundled UI fonts")
	if !fonts_loaded { return }

	_ = build_app(rawptr(&app), &rt, 900, 600, 1)
	tab_variant, tab_selected, tab_found := scratchpad_test_tab_button_for_label(&rt, "notes.md", document_tab_semantic_id("recipe-doc"))
	tab_bar_found := false
	tab_bar_fills_viewport := false
	for node_id in rt.order {
		node, exists := rt.nodes[node_id]
		if exists && node.active && node.kind == .Scroll_Region && node.label == "tab-bar" {
			tab_bar_found = true
			tab_bar_fills_viewport = node.bounds.w > 0 && abs(node.bounds.w-node.scroll_viewport_width) < 1
			break
		}
	}
	tree_variant, _, tree_found := scratchpad_test_recipe_button(&rt, "sample.md")
	find_variant, find_selected, find_found := scratchpad_test_recipe_button(&rt, "Aa")
	primary_variant, _, primary_found := scratchpad_test_recipe_button(&rt, "Create")
	sidebar_id, panel_tabs_id, workspace_path_id, workspace_path_text_id: alicorn.Node_ID
	sidebar_titlebar_id: alicorn.Node_ID
	workspace_title_label_found := false
	status_bar_id, status_responsive_id: alicorn.Node_ID
	wrap_semantic_id, goto_semantic_id: alicorn.Semantic_ID
	for node_id in rt.order {
		node, found := rt.nodes[node_id]
		if !found || !node.active { continue }
		if node.label == "files-sidebar" { sidebar_id = node_id }
		if node.label == "workspace-panel-tabs" { panel_tabs_id = node_id }
		if node.key == "workspace-panel-root-path" { workspace_path_id = node_id }
		if node.key == "workspace-panel-root-path-text" { workspace_path_text_id = node_id }
		if node.label == "scratchpad-titlebar-sidebar-band" { sidebar_titlebar_id = node_id }
		if node.kind == .Text && node.text == "Workspace" { workspace_title_label_found = true }
		if node.label == "document-status-bar" { status_bar_id = node_id }
		if node.label == "document-status-responsive" { status_responsive_id = node_id }
		if node.kind == .Button && node.label == "Wrap: Auto" && alicorn.node_is_presentation_active(&rt, node_id) { wrap_semantic_id = node.semantic_id }
		if node.kind == .Button && node.label == "Go to Line…" && alicorn.node_is_presentation_active(&rt, node_id) { goto_semantic_id = node.semantic_id }
	}

	testing.expect(t, connected_titlebar_test_key(&rt, "workspace-panel-files") == 0,
		"the file tree should need no persistent Explorer button")
	testing.expect(t, connected_titlebar_test_key(&rt, "workspace-go-to-symbol") == 0 &&
		workspace_path_text_id != 0 && rt.nodes[workspace_path_text_id].kind == .Button &&
		rt.nodes[workspace_path_text_id].label == app.backend.state.workspace_root &&
		connected_titlebar_test_node(&rt, "workspace-root-row") == 0,
		fmt.tprintf("the current workspace path should move into the top utility bar: textNode=%d kind=%v label=%q root=%q oldRow=%d symbol=%d",
			workspace_path_text_id, rt.nodes[workspace_path_text_id].kind, rt.nodes[workspace_path_text_id].label,
			app.backend.state.workspace_root, connected_titlebar_test_node(&rt, "workspace-root-row"),
			connected_titlebar_test_key(&rt, "workspace-go-to-symbol")))
	testing.expect(t, tab_found && tab_variant == .Tab && tab_selected,
		"the active document should be represented by a selected semantic Tab control")
	testing.expect(t, tab_bar_found && tab_bar_fills_viewport,
		"the composite tab bar should size its scroll viewport from the resolved workbench width on its first description")
	testing.expect(t, tree_found && tree_variant == .Quiet,
		"the workspace tree item should retain Quiet recipe intent")
	testing.expect(t, find_found && find_variant == .Toolbar && find_selected,
		"the selected Match Case find control should retain Toolbar recipe intent and selected state")
	testing.expect(t, primary_found && primary_variant == .Primary,
		"the workspace mutation confirmation should retain Primary recipe intent")
	testing.expect(t, sidebar_id != 0 && panel_tabs_id != 0 && workspace_path_id != 0,
		"the compact workspace sidebar should retain its tools and top-bar path")
	if sidebar_id != 0 && panel_tabs_id != 0 && workspace_path_id != 0 {
		sidebar_style := rt.nodes[sidebar_id].style
		tabs_style := rt.nodes[panel_tabs_id].style
		path_style := rt.nodes[workspace_path_id].style
		testing.expect(t, sidebar_style.padding == 8 && sidebar_style.gap == 8,
			"the workspace sidebar should use compact outer padding and section spacing")
			when CUSTOM_TITLEBAR {
				testing.expect(t, tabs_style.height == 32 && tabs_style.gap == 2 && path_style.height == 30,
					"the titlebar path and workspace actions should share the compact titlebar row")
			} else {
				testing.expect(t, tabs_style.height == 30 && tabs_style.gap == 4 && path_style.height == 28,
					"Linux should keep the workspace path in its compact top utility row")
			}
	}
	when CUSTOM_TITLEBAR {
		titlebar, titlebar_found := rt.nodes[sidebar_titlebar_id]
		tabs, tabs_found := rt.nodes[panel_tabs_id]
		pane, pane_found := rt.nodes[titlebar.parent]
		testing.expect(t, titlebar_found && tabs_found && tabs.parent == sidebar_titlebar_id &&
			titlebar.bounds.h == SCRATCHPAD_CONTENT_TITLEBAR_HEIGHT &&
			pane_found && abs(titlebar.bounds.w-pane.bounds.w) < 1 && !workspace_title_label_found,
			"the sidebar titlebar should fill its pane and contain the workspace tools")
	} else {
		tabs, tabs_found := rt.nodes[panel_tabs_id]
		sidebar, sidebar_found := rt.nodes[sidebar_id]
		testing.expect(t, tabs_found && sidebar_found && tabs.parent == sidebar_id,
			"Linux should keep the workspace tools in the sidebar body")
	}
	status_bar, status_bar_found := rt.nodes[status_bar_id]
	wrap_semantic, wrap_semantic_found := alicorn.semantic_node_lookup(&rt, wrap_semantic_id)
	goto_semantic, goto_semantic_found := alicorn.semantic_node_lookup(&rt, goto_semantic_id)
	testing.expect(t, status_bar_found && status_bar.style.height == alicorn.LAYOUT_SIZE_FIT_CONTENT &&
		status_bar.style.min_height == 32 && status_bar.bounds.h >= 32,
		"the editor status toolbar should opt into Row content-height measurement and contain its padded controls")
	adaptive := alicorn.adaptive_selection_state(&rt, status_responsive_id)
	wide_fits, wide_overflow := scratchpad_test_status_contents_fit(&rt, status_bar_id)
	testing.expect(t, status_responsive_id != 0 && adaptive.valid && adaptive.selected_name == "Wide" && wide_fits,
		fmt.tprintf("wide status should fit: owner=%d valid=%t selection=%s available=%.1f bar=%v fit=%t %s", status_responsive_id, adaptive.valid, adaptive.selected_name, adaptive.available_width, status_bar.bounds, wide_fits, wide_overflow))
	testing.expect(t, wrap_semantic_found && wrap_semantic.role == .Button &&
		goto_semantic_found && goto_semantic.role == .Button,
		"the measured toolbar should keep Wrap and Go to Line available as semantic controls")

	inspection := alicorn.inspect(&rt)
	testing.expect(t, strings.contains(inspection, "button recipe: variant=tab") &&
		strings.contains(inspection, "button recipe: variant=quiet") &&
		strings.contains(inspection, "button recipe: variant=toolbar") &&
		strings.contains(inspection, "button recipe: variant=primary"),
		"the Alicorn inspector should explain the resolved recipe provenance for dogfood controls")
	delete(inspection, context.allocator)

	// The editor pane, not the outer window, determines whether its status row
	// can show every action. At this width the adaptive region should use its
	// compact form and keep the Go to Line menu command available elsewhere.
	rt.viewport = alicorn.Rect{0, 0, 820, 600}
	app.window_chrome_metrics.header = alicorn.Rect{0, 0, 820, SCRATCHPAD_CONTENT_TITLEBAR_HEIGHT}
	alicorn.invalidate_root(&rt, "status responsive-width regression")
	_ = build_app(rawptr(&app), &rt, 820, 600, 1)
	status_bar_id, status_responsive_id = 0, 0
	for node_id in rt.order {
		node, found := rt.nodes[node_id]
		if !found || !node.active { continue }
		if node.label == "document-status-bar" { status_bar_id = node_id }
		if node.label == "document-status-responsive" { status_responsive_id = node_id }
	}
	adaptive = alicorn.adaptive_selection_state(&rt, status_responsive_id)
	compact_goto_visible := false
	for node_id in rt.order {
		node, found := rt.nodes[node_id]
		if found && node.kind == .Button && node.label == "Go to Line…" && alicorn.node_is_presentation_active(&rt, node_id) {
			compact_goto_visible = true
		}
	}
	compact_fits, compact_overflow := scratchpad_test_status_contents_fit(&rt, status_bar_id)
	testing.expect(t, adaptive.valid && adaptive.selected_name == "Compact" &&
		!compact_goto_visible && compact_fits,
		fmt.tprintf("compact status should fit: valid=%t selection=%s available=%.1f bar=%v goto=%t fit=%t %s", adaptive.valid, adaptive.selected_name, adaptive.available_width, rt.nodes[status_bar_id].bounds, compact_goto_visible, compact_fits, compact_overflow))
}
