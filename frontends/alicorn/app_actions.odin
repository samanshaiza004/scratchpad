package main

import "core:fmt"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

application_menu_command :: proc(app: ^App, host: gui.Application_Context, command: alicorn.Action_ID) {
	rt := gui.runtime_of(host)
	if frame_defer_if_describing(app, rt, .Menu_Command, source_start=u64(command)) { return }
	previous_temp := context.temp_allocator
	context.temp_allocator = scratchpad_runtime_scratch_allocator(rt)
	defer context.temp_allocator = previous_temp
	if manual_folding_action(app, rt, string_for_action_id(command)) { return }
	if command == action_id_for(ACTION_PIN_SELECTION) { pinned_command(app, rt, "add"); return }
	if command == action_id_for(ACTION_PINNED_FOCUS) { pinned_focus_request(app); return }
	if command == action_id_for(ACTION_PINNED_TOGGLE) {
		if app.pinned.visible { if app.pinned.editing {pinned_edit_finish(app,rt);if app.pinned.editing{return}};app.pinned.visible=false; app.pinned.narrow_source=true; app.editor_focus_pending=true }
		else { pinned_focus_request(app) }
		return
	}
	if pinned_edit_command(app,rt,command) { return }
	zoom_actions := [3]string{ACTION_SEMANTIC_MORE, ACTION_SEMANTIC_LESS, ACTION_SEMANTIC_FULL}
	for action in zoom_actions {
		if command == action_id_for(action) { _ = semantic_zoom_action(app, rt, action); return }
	}
	if command == action_id_for(ACTION_WORKSPACE_RECENT) {
		app.recent_workspaces_open = true
		return
	}
	if command == action_id_for(ACTION_WORKSPACE_ADDRESS) {
		workspace_address_open_surface(app, rt)
		return
	}
	if command == action_id_for(ACTION_WORKSPACE_GO_TO_SYMBOL) {
		symbol_picker_open_surface(app, rt)
		return
	}
	if command == action_id_for(ACTION_WORKSPACE_SEARCH_OPEN) {
		workspace_search_open_surface(app)
		return
	}
	if command == action_id_for(ACTION_DOCUMENT_SHOW_TASKS) { workspace_projection_select(app, rt, "tasks"); return }
	if command == action_id_for(ACTION_DOCUMENT_SHOW_LINKS) { workspace_projection_select(app, rt, "links"); return }
	if command == action_id_for(ACTION_DOCUMENT_CLOSE) && app.workspace_search_mode {
		_ = workspace_search_close_tab(app, rt)
		return
	}
	if command == action_id_for(ACTION_VIEW_EDITOR_ZOOM_IN) || command == action_id_for(ACTION_VIEW_EDITOR_ZOOM_OUT) || command == action_id_for(ACTION_VIEW_EDITOR_ZOOM_RESET) {
		key := alicorn.Application_Key.Zoom_Reset
		if command == action_id_for(ACTION_VIEW_EDITOR_ZOOM_IN) { key = .Zoom_In }
		if command == action_id_for(ACTION_VIEW_EDITOR_ZOOM_OUT) { key = .Zoom_Out }
		if image_preview_handle_zoom_key(app, rt, key) { return }
	}
	if command == action_id_for(ACTION_VIEW_EDITOR_ZOOM_IN) { _ = editor_text_zoom_step(app, rt, 1); return }
	if command == action_id_for(ACTION_VIEW_EDITOR_ZOOM_OUT) { _ = editor_text_zoom_step(app, rt, -1); return }
	if command == action_id_for(ACTION_VIEW_EDITOR_ZOOM_RESET) { _ = editor_text_zoom_set(app, rt, 1); return }
	if command == action_id_for(ACTION_VIEW_THEME_WARM) { _ = scratchpad_theme_select(app, rt, .Warm); return }
	if command == action_id_for(ACTION_VIEW_THEME_COOL_LIGHT) { _ = scratchpad_theme_select(app, rt, .Cool_Light); return }
	if command == action_id_for(ACTION_VIEW_THEME_FLAT) { _ = scratchpad_theme_select(app, rt, .Flat); return }
	if command == action_id_for(ACTION_VIEW_THEME_RELIEF) { _ = scratchpad_theme_select(app, rt, .Workbench_Relief); return }
	if command == action_id_for(ACTION_VIEW_THEME_CHARCOAL_INK) { _ = scratchpad_theme_select(app, rt, .Charcoal_Ink); return }
	if command == action_id_for(ACTION_VIEW_COMMAND_PALETTE) { command_palette_open_surface(app, rt); return }
	if command == action_id_for(ACTION_VIEW_OPEN_TERMINAL) { scratchpad_terminal_open_beside(app, rt); return }
	if pane_command_run(app, rt, command) { return }
	if command == action_id_for(ACTION_DOCUMENT_CLOSE) {
		// Close closes what has the focus: a Git view or a terminal as well.
		if view, found := app_workbench_active_view(app); found && !floating_window_contains(app, view.resource.id) &&
		   (view.kind != .Editor || app_workbench_document_view_count(app, view.resource.id) > 1) {
			app.workbench_pending_close_view_id = view.id
			alicorn.invalidate_root(rt, "Scratchpad view closing")
			return
		}
	}
	if command == action_id_for(ACTION_DOCUMENT_GO_TO_LINE) { go_to_line_open_surface(app); return }
	if command == action_id_for(ACTION_DOCUMENT_TOGGLE_WRAP) { editor_toggle_wrap_mode(app); return }
	if command == action_id_for(ACTION_WORKSPACE_NEW_FILE) { dispatch_action(app, rt, ACTION_WORKSPACE_NEW_FILE); return }
	if command == action_id_for(ACTION_WORKSPACE_NEW_FOLDER) { dispatch_action(app, rt, ACTION_WORKSPACE_NEW_FOLDER); return }
	if command == action_id_for(ACTION_WORKSPACE_SETTINGS) { dispatch_action(app, rt, ACTION_WORKSPACE_SETTINGS); return }
	if scratchpad_terminal_clipboard_command(app, rt, command) { return }
	if command == action_id_for(ACTION_EDIT_UNDO) && find_text_field_history_command(app, rt, false) { return }
	if command == action_id_for(ACTION_EDIT_REDO) && find_text_field_history_command(app, rt, true) { return }
	if command == action_id_for(ACTION_EDIT_CUT) {
		if !find_text_field_clipboard_command(app, rt, ACTION_EDIT_CUT) && editor_command_focus_owned(app, rt) { editor_clipboard_command(app, rt, ACTION_EDIT_CUT) }
		return
	}
	if command == action_id_for(ACTION_EDIT_COPY) {
		if !find_text_field_clipboard_command(app, rt, ACTION_EDIT_COPY) && editor_command_focus_owned(app, rt) { editor_clipboard_command(app, rt, ACTION_EDIT_COPY) }
		return
	}
	if command == action_id_for(ACTION_EDIT_PASTE) { application_clipboard_paste(app, rt); return }
	if command == action_id_for(ACTION_EDIT_SELECT_ALL) {
		if !find_text_field_clipboard_command(app, rt, ACTION_EDIT_SELECT_ALL) && editor_command_focus_owned(app, rt) { editor_clipboard_command(app, rt, ACTION_EDIT_SELECT_ALL) }
		return
	}
	for action in app.backend.state.actions {
		if action_id_for(action.id) == command {
			dispatch_action(app, rt, action.id)
			return
		}
	}
}

application_clipboard_paste :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if scratchpad_terminal_clipboard_command(app, rt, action_id_for(ACTION_EDIT_PASTE)) { return }
	if pinned_edit_command(app,rt,action_id_for(ACTION_EDIT_PASTE)) { return }
	if find_text_field_clipboard_command(app, rt, ACTION_EDIT_PASTE) { return }
	if editor_command_focus_owned(app, rt) { editor_clipboard_command(app, rt, ACTION_EDIT_PASTE) }
}

editor_command_focus_owned :: proc(app: ^App, rt: ^alicorn.Runtime) -> bool {
	if app == nil || rt == nil { return false }
	if app.pinned.editing && app.pinned.owner != 0 && alicorn.focused_node(rt) == app.pinned.owner { return true }
	return editor_owner_is_active(app, alicorn.focused_node(rt))
}

editor_toggle_wrap_mode :: proc(app: ^App) {
	if app == nil || !app.backend.started { return }
	document, found := find_document(&app.backend.state, app.backend.state.active)
	if !found { return }
	view_index, view_ok := app_editor_view_ensure(app, document.id)
	if !view_ok { set_error(app, "Could not retain this document's wrap preference."); return }
	view := &app.editor_views[view_index]
	switch view.wrap_mode {
	case .Auto: view.wrap_mode = .On
	case .On: view.wrap_mode = .Off
	case .Off: view.wrap_mode = .Auto
	}
	view.wrap_measurement_width = -1
}

editor_resolve_conflict :: proc(app: ^App, rt: ^alicorn.Runtime, document_id: string, keep_mine: bool) {
	if frame_defer_if_describing(app, rt, .Conflict_Keep_Mine if keep_mine else .Conflict_Reload, value=document_id) { return }
	if app == nil || rt == nil || document_id == "" { return }
	if len(app.editor_edits) > 0 {
		kind := Deferred_Action_Kind.Conflict_Reload
		if keep_mine { kind = .Conflict_Keep_Mine }
		if !deferred_action_enqueue(app, kind, value=document_id) {
			set_error(app, "Could not queue conflict resolution behind pending edits.")
		}
		return
	}
	editor_resolve_conflict_now(app, rt, document_id, keep_mine)
}

editor_resolve_conflict_now :: proc(app: ^App, rt: ^alicorn.Runtime, document_id: string, keep_mine: bool) {
	command := "reload_conflict"
	if keep_mine { command = "keep_mine_conflict" }
	response := bridge.backend_command(&app.backend, command, document_id=document_id)
	handle_command_result(app, rt, &response)
	bridge.backend_command_result_destroy(&response, context.allocator)
	deferred_actions_run(app, rt)
}

dispatch_action :: proc(app: ^App, rt: ^alicorn.Runtime, action_id: string) {
	if frame_defer_if_describing(app, rt, .Dispatch_Action, value=action_id) { return }
	if app == nil || rt == nil { return }
	if action_id == ACTION_DOCUMENT_SHOW_TASKS { workspace_projection_select(app, rt, "tasks"); return }
	if action_id == ACTION_DOCUMENT_SHOW_LINKS { workspace_projection_select(app, rt, "links"); return }
	if action_id == ACTION_PIN_SELECTION { pinned_command(app,rt,"add"); return }
	if action_id == ACTION_PINNED_FOCUS { pinned_focus_request(app); return }
	if action_id == ACTION_PINNED_TOGGLE {
		if app.pinned.visible { if app.pinned.editing {pinned_edit_finish(app,rt);if app.pinned.editing{return}};app.pinned.visible=false; app.pinned.narrow_source=true; app.editor_focus_pending=true }
		else { pinned_focus_request(app) }
		return
	}
	if pinned_edit_command(app,rt,action_id_for(action_id)) { return }
	if semantic_zoom_action(app, rt, action_id) { return }
	if manual_folding_action(app, rt, action_id) { return }
	if action_id == ACTION_VIEW_THEME_WARM { _ = scratchpad_theme_select(app, rt, .Warm); return }
	if action_id == ACTION_VIEW_THEME_COOL_LIGHT { _ = scratchpad_theme_select(app, rt, .Cool_Light); return }
	if action_id == ACTION_VIEW_THEME_FLAT { _ = scratchpad_theme_select(app, rt, .Flat); return }
	if action_id == ACTION_VIEW_THEME_RELIEF { _ = scratchpad_theme_select(app, rt, .Workbench_Relief); return }
	if action_id == ACTION_VIEW_THEME_CHARCOAL_INK { _ = scratchpad_theme_select(app, rt, .Charcoal_Ink); return }
	if !app.backend.started { return }
	if action_id == ACTION_FILE_QUICK_OPEN {
		quick_open_open_surface(app, rt)
		return
	}
	if action_id == ACTION_EDIT_PASTE {
		application_clipboard_paste(app, rt)
		return
	}
	if action_id == ACTION_EDIT_CUT || action_id == ACTION_EDIT_COPY || action_id == ACTION_EDIT_PASTE || action_id == ACTION_EDIT_SELECT_ALL {
		if find_text_field_clipboard_command(app, rt, action_id) { return }
		if !editor_command_focus_owned(app, rt) { return }
	}
	if action_id == ACTION_EDIT_UNDO || action_id == ACTION_EDIT_REDO {
		if find_text_field_history_command(app, rt, action_id == ACTION_EDIT_REDO) { return }
		if !editor_command_focus_owned(app, rt) { return }
	}
	switch action_id {
	case ACTION_WORKSPACE_NEW_FILE:
		workspace_mutation_open_create(app, rt, .Create_File)
		return
	case ACTION_WORKSPACE_NEW_FOLDER:
		workspace_mutation_open_create(app, rt, .Create_Folder)
		return
	case ACTION_WORKSPACE_SETTINGS:
		if !scratchpad_theme_preview_begin(app) {
			set_error(app, "Could not open Settings because the current theme could not be retained for Cancel.")
			return
		}
		settings_surface_show(app)
		return
	}
	if editor_active_preedit(app) && (action_id == ACTION_EDIT_UNDO || action_id == ACTION_EDIT_REDO || action_id == ACTION_SELECTION_EXPAND) {
		set_error(app, "Finish or cancel the active text composition before changing editor history or expanding selection.")
		return
	}
	if len(app.editor_edits) > 0 && (action_id == ACTION_EDIT_UNDO || action_id == ACTION_EDIT_REDO) {
		// The current published action state can still say disabled while a
		// local edit is waiting for acknowledgement. Queue history navigation
		// behind that edit so the refreshed state decides whether it is enabled.
		if !deferred_action_enqueue(app, .Action, value=action_id, document_id=app.backend.state.active) {
			set_error(app, "Could not queue Undo/Redo behind pending editor edits.")
		}
		return
	}
	entry, found := find_action(&app.backend.state, action_id)
	if !found || (!entry.visible && app.editor_visible_window_lane_override == nil) { return }
	markdown_selection_command := action_id == ACTION_DOCUMENT_FORMAT ||
	                     action_id == ACTION_ITEM_TOGGLE ||
	                     action_id == ACTION_MARKDOWN_TOGGLE_STRONG ||
	                     action_id == ACTION_MARKDOWN_TOGGLE_EMPHASIS ||
	                     action_id == ACTION_MARKDOWN_TOGGLE_STRIKE ||
	                     action_id == ACTION_MARKDOWN_TOGGLE_INLINE_CODE ||
	                     action_id == ACTION_MARKDOWN_INSERT_LINK ||
	                     action_id == ACTION_MARKDOWN_HEADING_1 ||
	                     action_id == ACTION_MARKDOWN_HEADING_2 ||
	                     action_id == ACTION_MARKDOWN_HEADING_3 ||
	                     action_id == ACTION_MARKDOWN_TOGGLE_BULLETED_LIST ||
	                     action_id == ACTION_MARKDOWN_TOGGLE_NUMBERED_LIST ||
	                     action_id == ACTION_MARKDOWN_TOGGLE_QUOTE ||
	                     action_id == ACTION_MARKDOWN_INSERT_TASK ||
	                     action_id == ACTION_MARKDOWN_INSERT_CODE_BLOCK ||
	                     action_id == ACTION_MARKDOWN_SET_FENCE_LANGUAGE ||
	                     action_id == ACTION_MARKDOWN_INSERT_TABLE ||
	                     action_id == ACTION_MARKDOWN_INSERT_DIVIDER ||
	                     action_id == ACTION_MARKDOWN_TABLE_NEXT ||
	                     action_id == ACTION_MARKDOWN_TABLE_PREVIOUS ||
	                     action_id == ACTION_MARKDOWN_TABLE_ENTER
	if markdown_selection_command {
		document, document_found := find_document(&app.backend.state, app.backend.state.active)
		if !document_found || document.language != "markdown" { return }
	} else if !entry.enabled && app.editor_visible_window_lane_override == nil {
		return
	}
	if (action_id == ACTION_FILE_SAVE || action_id == ACTION_FILE_SAVE_AS) &&
	   !editor_held_text_settle_before_save(app, rt, app.backend.state.active) { return }
	if len(app.editor_edits) > 0 {
		if !deferred_action_enqueue(app, .Action, value=action_id, document_id=app.backend.state.active) {
			set_error(app, "Could not queue the command behind pending editor edits.")
		}
		return
	}
	if document, found := find_document(&app.backend.state, app.backend.state.active); found {
		if view_index := editor_view_find(app.editor_views[:], document.id); view_index >= 0 {
			editor_undo_group_break(&app.editor_views[view_index])
		}
	}
	command_token := action_id_for(action_id)
	cause := alicorn.cause_begin(rt, .Application, "Scratchpad semantic action", command_token)
	alicorn.trace_action(rt, command_token, entry.title)
	switch action_id {
	case ACTION_FILE_OPEN:
		request_file_dialog(app, rt, .Open_File, "Open File")
	case ACTION_FILE_SAVE_AS:
		if app.backend.state.active != "" {
			request_file_dialog(app, rt, .Save_File, "Save As")
		}
	case ACTION_WORKSPACE_OPEN:
		request_file_dialog(app, rt, .Open_Folder, "Open Folder")
	case ACTION_FILE_SAVE:
		if app.backend.state.active != "" {
			response := bridge.backend_command(&app.backend, "save_document", document_id=app.backend.state.active)
			handle_command_result(app, rt, &response)
			bridge.backend_command_result_destroy(&response, context.allocator)
		}
	case ACTION_EDIT_UNDO, ACTION_EDIT_REDO:
		previous_editor_revision: u64 = 0
		if document, found := find_document(&app.backend.state, app.backend.state.active); found {
			previous_editor_revision = document.editor_revision
			if i := editor_view_find(app.editor_views[:], document.id); i >= 0 { semantic_zoom_reveal_input(app, rt, &app.editor_views[i]) }
		}
		response := bridge.backend_command(&app.backend, action_id, document_id=app.backend.state.active)
		handle_command_result(app, rt, &response)
		if response.ok && response.editor_selection.editor_revision != 0 &&
		   response.editor_selection.editor_revision != previous_editor_revision {
			if view_index := editor_view_find(app.editor_views[:], response.editor_selection.document_id); view_index >= 0 {
				view := &app.editor_views[view_index]
				view.viewport_anchor_skip_next_source_change = true
				view.viewport_anchor_pending = false
				view.viewport_anchor_resolved = false
			}
		}
		if response.ok && response.editor_selection.document_id != "" {
			editor_apply_backend_selection(app, rt, response.editor_selection)
		}
		bridge.backend_command_result_destroy(&response, context.allocator)
	case ACTION_DOCUMENT_FORMAT, ACTION_ITEM_TOGGLE, ACTION_MARKDOWN_TOGGLE_STRONG, ACTION_MARKDOWN_TOGGLE_EMPHASIS,
		 ACTION_MARKDOWN_TOGGLE_STRIKE, ACTION_MARKDOWN_TOGGLE_INLINE_CODE, ACTION_MARKDOWN_INSERT_LINK,
		 ACTION_MARKDOWN_HEADING_1, ACTION_MARKDOWN_HEADING_2, ACTION_MARKDOWN_HEADING_3,
		 ACTION_MARKDOWN_TOGGLE_BULLETED_LIST, ACTION_MARKDOWN_TOGGLE_NUMBERED_LIST, ACTION_MARKDOWN_TOGGLE_QUOTE,
		 ACTION_MARKDOWN_INSERT_TASK, ACTION_MARKDOWN_INSERT_CODE_BLOCK, ACTION_MARKDOWN_SET_FENCE_LANGUAGE,
		 ACTION_MARKDOWN_INSERT_TABLE, ACTION_MARKDOWN_INSERT_DIVIDER, ACTION_MARKDOWN_SMART_PASTE,
		 ACTION_EDIT_DELETE_LINE,
		 ACTION_EDIT_INDENT_LINES, ACTION_EDIT_OUTDENT_LINES, ACTION_EDIT_INSERT_LINE_ABOVE,
		 ACTION_EDIT_INSERT_LINE_BELOW, ACTION_EDIT_MOVE_LINE_UP, ACTION_EDIT_MOVE_LINE_DOWN,
		 ACTION_EDIT_DUPLICATE_LINE, ACTION_EDIT_JOIN_LINES, ACTION_COMMENT_TOGGLE, ACTION_SELECTION_EXPAND,
		 ACTION_MARKDOWN_TABLE_NEXT, ACTION_MARKDOWN_TABLE_PREVIOUS, ACTION_MARKDOWN_TABLE_ENTER:
		document, found := find_document(&app.backend.state, app.backend.state.active)
		if !found { break }
		view_index, view_ok := app_editor_view_ensure(app, document.id)
		if !view_ok {
			set_error(app, "Could not retain the active editor selection for the command.")
			break
		}
		view := &app.editor_views[view_index]
		semantic_zoom_reveal_input(app, rt, view)
		clipboard_text := ""
		if action_id == ACTION_MARKDOWN_SMART_PASTE {
			text, clipboard_ok := gui.clipboard_get(gui.Application_Context(rt), context.allocator)
			if !clipboard_ok {
				set_error(app, "Could not read text from the system clipboard.")
				break
			}
			defer delete(text, context.allocator)
			if len(text) > int(bridge.MAX_EDIT_BYTES) {
				set_error(app, "Clipboard text exceeds the 128 KiB per-edit limit.")
				break
			}
			clipboard_text = string(text)
		}
		response := bridge.backend_command(
			&app.backend,
			"execute_command",
			action_id=action_id,
			argument=clipboard_text,
			document_id=document.id,
			editor_revision=document.editor_revision,
			editor_anchor_byte=view.selection_anchor,
			editor_cursor_byte=view.caret_byte,
		)
		handle_command_result(app, rt, &response)
		if action_id == ACTION_DOCUMENT_FORMAT && response.ok &&
		   response.editor_selection.editor_revision != 0 && response.editor_selection.editor_revision != document.editor_revision {
			view.viewport_anchor_skip_next_source_change = true
			view.viewport_anchor_pending = false
			view.viewport_anchor_resolved = false
		}
		if action_id == ACTION_DOCUMENT_FORMAT && response.ok && response.command_outcome == "no_op" {
			set_error(app, "Table is already aligned.")
		}
		if response.ok && response.editor_selection.document_id != "" {
			selection_only := response.command_outcome == "selection_only"
			editor_apply_backend_selection(app, rt, response.editor_selection, selection_only)
		}
		bridge.backend_command_result_destroy(&response, context.allocator)
	case ACTION_DOCUMENT_CLOSE:
		request_close_document(app, rt, app.backend.state.active)
	case ACTION_TAB_NEXT:
		navigate_tab(app, rt, 1)
	case ACTION_TAB_PREVIOUS:
		navigate_tab(app, rt, -1)
	case ACTION_WORKSPACE_REFRESH:
		response := bridge.backend_command(&app.backend, "refresh_workspace", include_ignored=app.show_ignored_files)
		if response.ok {
			quick_open_invalidate_index(app)
			tree_clear_directories(app)
			if response.directory_listing_owned {
				if !tree_store_listing(app, response.directory_listing, true) { set_error(app, "Could not retain the refreshed workspace listing.") }
			} else {
				set_error(app, "Scratchpad did not return the refreshed workspace listing.")
			}
			sync_runtime_actions(app, rt)
			sync_menu_states(app, rt)
		} else {
			handle_command_result(app, rt, &response)
		}
		bridge.backend_command_result_destroy(&response, context.allocator)
	case:
		set_error(app, fmt.tprintf("Action %s is not available in the Alicorn shell yet", action_id))
	}
	alicorn.cause_end(rt, cause)
}

sync_runtime_actions :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || rt == nil { return }
	composition_active := editor_active_preedit(app)
	active, has_active := find_document(&app.backend.state, app.backend.state.active)
	own_window := app.editor_visible_window_lane_override != nil
	for action in app.backend.state.actions {
		if action.id == "" || action.title == "" { continue }
		enabled := action.enabled
		if action.id == ACTION_DOCUMENT_FORMAT {
			enabled = false
			if document, found := find_document(&app.backend.state, app.backend.state.active); found {
				enabled = document.language == "markdown"
			}
		}
		if own_window {
			// The backend publishes its actions for the main window's document.
			// In a document's own window each command decides for itself.
			enabled = has_active
			if action.id == ACTION_EDIT_UNDO { enabled = active.can_undo }
			if action.id == ACTION_EDIT_REDO { enabled = active.can_redo }
		}
		if action.id == ACTION_EDIT_UNDO && editor_has_pending_active_document_edit(app) { enabled = true }
		if composition_active && (action.id == ACTION_EDIT_UNDO || action.id == ACTION_EDIT_REDO || action.id == ACTION_SELECTION_EXPAND) { enabled = false }
		accepted := alicorn.action_update(rt,
			alicorn.Action_Descriptor{id=action_id_for(action.id), name=action.id, label=action.title},
			alicorn.Action_State{enabled=enabled, checked=action.checked},
		)
		if !accepted { set_error(app, fmt.tprintf("Alicorn rejected action metadata for %s", action.id)) }
	}
}

sync_menu_states :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil { return }
	if app.editor_visible_window_lane_override != nil && app.floating_window != nil {
		// A turn of the document's own window decides for that window's menu only.
		edit_menu_states_sync(app, rt, app.floating_window.edit_items[:])
		return
	}
	for &item in app.file_items {
		if item.kind != .Command { continue }
		item.state = menu_action_state(&app.backend.state, item.command)
	}
	// Some commands belong to the frontend, so the backend's action list has no
	// state for them and they must be decided here.
	active, has_active := find_document(&app.backend.state, app.backend.state.active)
	has_text_document := has_active && (active.view_kind == "" || active.view_kind == "text")
	for &item in app.workspace_items {
		if item.kind != .Command { continue }
		switch {
		case item.command == action_id_for(ACTION_WORKSPACE_GO_TO_SYMBOL):
			item.state = alicorn.Action_State{enabled=app.backend.started && has_text_document}
		case item.command == action_id_for(ACTION_WORKSPACE_ADDRESS), item.command == action_id_for(ACTION_WORKSPACE_RECENT):
			item.state = alicorn.Action_State{enabled=app.backend.started}
		case item.command == action_id_for(ACTION_WORKSPACE_SEARCH_OPEN):
			item.state = alicorn.Action_State{enabled=app.backend.started && app.backend.state.has_workspace}
		case item.command == action_id_for(ACTION_WORKSPACE_NEW_FILE), item.command == action_id_for(ACTION_WORKSPACE_NEW_FOLDER):
			item.state = alicorn.Action_State{enabled=app.backend.started && app.backend.state.has_workspace}
		case item.command == action_id_for(ACTION_WORKSPACE_SETTINGS):
			item.state = alicorn.Action_State{enabled=true}
		case:
			item.state = menu_action_state(&app.backend.state, item.command)
		}
	}
	for &item in app.document_items {
		if item.kind != .Command { continue }
		item.state = menu_action_state(&app.backend.state, item.command)
	}
	active_document, has_document := find_document(&app.backend.state, app.backend.state.active)
	has_text := has_document && (active_document.view_kind == "" || active_document.view_kind == "text")
	for &item in app.document_items {
		if item.kind == .Command && item.command == action_id_for(ACTION_DOCUMENT_FORMAT) {
			item.state.enabled = has_text && active_document.language == "markdown"
		} else if item.kind == .Command && item.command == action_id_for(ACTION_DOCUMENT_GO_TO_LINE) {
			item.state.enabled = has_text
		} else if item.kind == .Command && item.command == action_id_for(ACTION_DOCUMENT_TOGGLE_WRAP) {
			item.state.enabled = has_text
		}
	}
	active_view: ^Editor_View_State
	if has_text {
		if view_index := editor_view_find(app.editor_views[:], active_document.id); view_index >= 0 {
			active_view = &app.editor_views[view_index]
		}
	}
	for &item in app.document_items {
		if item.kind != .Command { continue }
		action := string_for_action_id(item.command)
		if action == ACTION_EDITOR_TOGGLE_FOLD || action == ACTION_EDITOR_FOLD_ALL || action == ACTION_EDITOR_UNFOLD_ALL {
			item.state = alicorn.Action_State{enabled=has_text && manual_folding_menu_enabled(active_view, active_document, action)}
		}
	}
	edit_menu_states_sync(app, rt, app.edit_items[:])
}

// edit_menu_items is the Edit menu of both windows.
edit_menu_items :: proc() -> [11]alicorn.Menu_Item {
	return [11]alicorn.Menu_Item{
		{kind=.Command, command=scratchpad_global_command_id(.Undo), label="Undo", shortcut=scratchpad_global_command_shortcut(.Undo)},
		{kind=.Command, command=scratchpad_global_command_id(.Redo), label="Redo", shortcut=scratchpad_global_command_shortcut(.Redo)},
		{kind=.Separator},
		{kind=.Command, command=scratchpad_global_command_id(.Cut), label="Cut", shortcut=scratchpad_global_command_shortcut(.Cut)},
		{kind=.Command, command=scratchpad_global_command_id(.Copy), label="Copy", shortcut=scratchpad_global_command_shortcut(.Copy)},
		{kind=.Command, command=scratchpad_global_command_id(.Paste), label="Paste", shortcut=scratchpad_global_command_shortcut(.Paste)},
		{kind=.Separator},
		{kind=.Command, command=scratchpad_global_command_id(.Select_All), label="Select All", shortcut=scratchpad_global_command_shortcut(.Select_All)},
		{kind=.Command, command=scratchpad_global_command_id(.Expand_Selection), label="Expand Selection", shortcut=scratchpad_global_command_shortcut(.Expand_Selection)},
		{kind=.Separator},
		{kind=.Command, command=scratchpad_global_command_id(.Delete_Line), label="Delete Line", shortcut=scratchpad_global_command_shortcut(.Delete_Line)},
	}
}

// edit_menu_states_sync decides which editing commands the active document allows.
edit_menu_states_sync :: proc(app: ^App, rt: ^alicorn.Runtime, items: []alicorn.Menu_Item) {
	composition_active := editor_active_preedit(app)
	active_document, has_document := find_document(&app.backend.state, app.backend.state.active)
	has_text := has_document && (active_document.view_kind == "" || active_document.view_kind == "text")
	active_view: ^Editor_View_State
	active_window: ^Editor_Window
	window_matches := false
	if has_text {
		if view_index := editor_view_find(app.editor_views[:], active_document.id); view_index >= 0 {
			active_view = &app.editor_views[view_index]
			active_window, window_matches = editor_view_window(
				active_view,
				&app.editor_window,
				app.editor_window_ready,
				active_document.id,
				active_document.editor_revision,
			)
		}
	}
	selection_nonempty := active_view != nil && active_view.selection_anchor != active_view.caret_byte
	selection_available := false
	if selection_nonempty && window_matches {
		_, selection_available = editor_selected_source_bytes(active_window, active_view.selection_anchor, active_view.caret_byte)
		if selection_available {
			selected_bytes, _ := editor_selected_source_bytes(active_window, active_view.selection_anchor, active_view.caret_byte)
			selection_available = editor_source_bytes_valid_utf8(selected_bytes)
		}
	}
	for &item in items {
		if item.kind != .Command { continue }
		switch string_for_action_id(item.command) {
		case ACTION_EDIT_UNDO:
			// From the document, because the backend publishes its actions for the
			// main window's document only.
			item.state = alicorn.Action_State{enabled=has_text && active_document.can_undo}
			if editor_has_pending_active_document_edit(app) { item.state.enabled = true }
		case ACTION_EDIT_REDO:
			item.state = alicorn.Action_State{enabled=has_text && active_document.can_redo}
		case ACTION_EDIT_COPY:
			item.state = alicorn.Action_State{enabled=selection_nonempty && selection_available}
		case ACTION_EDIT_CUT:
			item.state = alicorn.Action_State{enabled=selection_nonempty && selection_available}
		case ACTION_EDIT_PASTE:
			paste_range_available := false
			if active_view != nil && window_matches {
				start_byte := min(active_view.selection_anchor, active_view.caret_byte)
				end_byte := max(active_view.selection_anchor, active_view.caret_byte)
				window_end := active_window.start_byte+u64(len(active_window.source))
				paste_range_available = start_byte >= active_window.start_byte && end_byte <= window_end
			}
			item.state = alicorn.Action_State{enabled=has_text && paste_range_available && alicorn.application_services(rt).clipboard_text.get_text != nil}
		case ACTION_EDIT_SELECT_ALL:
			item.state = alicorn.Action_State{enabled=has_text && editor_current_byte_length(app, active_document) > 0}
		case ACTION_EDIT_DELETE_LINE:
			item.state = alicorn.Action_State{enabled=has_text}
		case ACTION_SELECTION_EXPAND:
			item.state = alicorn.Action_State{enabled=has_text}
		}
		if composition_active {
			switch string_for_action_id(item.command) {
			case ACTION_EDIT_UNDO, ACTION_EDIT_REDO, ACTION_EDIT_CUT, ACTION_EDIT_PASTE, ACTION_EDIT_SELECT_ALL, ACTION_SELECTION_EXPAND:
				item.state.enabled = false
			case ACTION_EDIT_COPY:
				item.state = alicorn.Action_State{enabled=active_view != nil && len(active_view.preedit_text) > 0 && alicorn.application_services(rt).clipboard_text.set_text != nil}
			}
		}
	}
}

string_for_action_id :: proc(id: alicorn.Action_ID) -> string {
	if id == action_id_for(ACTION_EDIT_UNDO) { return ACTION_EDIT_UNDO }
	if id == action_id_for(ACTION_EDIT_REDO) { return ACTION_EDIT_REDO }
	if id == action_id_for(ACTION_EDIT_CUT) { return ACTION_EDIT_CUT }
	if id == action_id_for(ACTION_EDIT_COPY) { return ACTION_EDIT_COPY }
	if id == action_id_for(ACTION_EDIT_PASTE) { return ACTION_EDIT_PASTE }
	if id == action_id_for(ACTION_EDIT_SELECT_ALL) { return ACTION_EDIT_SELECT_ALL }
	if id == action_id_for(ACTION_EDIT_DELETE_LINE) { return ACTION_EDIT_DELETE_LINE }
	if id == action_id_for(ACTION_EDIT_INDENT_LINES) { return ACTION_EDIT_INDENT_LINES }
	if id == action_id_for(ACTION_EDIT_OUTDENT_LINES) { return ACTION_EDIT_OUTDENT_LINES }
	if id == action_id_for(ACTION_EDIT_INSERT_LINE_ABOVE) { return ACTION_EDIT_INSERT_LINE_ABOVE }
	if id == action_id_for(ACTION_EDIT_INSERT_LINE_BELOW) { return ACTION_EDIT_INSERT_LINE_BELOW }
	if id == action_id_for(ACTION_EDIT_MOVE_LINE_UP) { return ACTION_EDIT_MOVE_LINE_UP }
	if id == action_id_for(ACTION_EDIT_MOVE_LINE_DOWN) { return ACTION_EDIT_MOVE_LINE_DOWN }
	if id == action_id_for(ACTION_EDIT_DUPLICATE_LINE) { return ACTION_EDIT_DUPLICATE_LINE }
	if id == action_id_for(ACTION_EDIT_JOIN_LINES) { return ACTION_EDIT_JOIN_LINES }
	if id == action_id_for(ACTION_DOCUMENT_CLOSE) { return ACTION_DOCUMENT_CLOSE }
	if id == action_id_for(ACTION_DOCUMENT_FORMAT) { return ACTION_DOCUMENT_FORMAT }
	if id == action_id_for(ACTION_DOCUMENT_GO_TO_LINE) { return ACTION_DOCUMENT_GO_TO_LINE }
	if id == action_id_for(ACTION_EDITOR_TOGGLE_FOLD) { return ACTION_EDITOR_TOGGLE_FOLD }
	if id == action_id_for(ACTION_EDITOR_FOLD_ALL) { return ACTION_EDITOR_FOLD_ALL }
	if id == action_id_for(ACTION_EDITOR_UNFOLD_ALL) { return ACTION_EDITOR_UNFOLD_ALL }
	if id == action_id_for(ACTION_MARKDOWN_TABLE_NEXT) { return ACTION_MARKDOWN_TABLE_NEXT }
	if id == action_id_for(ACTION_MARKDOWN_TABLE_PREVIOUS) { return ACTION_MARKDOWN_TABLE_PREVIOUS }
	if id == action_id_for(ACTION_MARKDOWN_TABLE_ENTER) { return ACTION_MARKDOWN_TABLE_ENTER }
	if id == action_id_for(ACTION_MARKDOWN_ENTER) { return ACTION_MARKDOWN_ENTER }
	if id == action_id_for(ACTION_MARKDOWN_TOGGLE_STRONG) { return ACTION_MARKDOWN_TOGGLE_STRONG }
	if id == action_id_for(ACTION_MARKDOWN_TOGGLE_EMPHASIS) { return ACTION_MARKDOWN_TOGGLE_EMPHASIS }
	if id == action_id_for(ACTION_MARKDOWN_TOGGLE_STRIKE) { return ACTION_MARKDOWN_TOGGLE_STRIKE }
	if id == action_id_for(ACTION_MARKDOWN_TOGGLE_INLINE_CODE) { return ACTION_MARKDOWN_TOGGLE_INLINE_CODE }
	if id == action_id_for(ACTION_MARKDOWN_INSERT_LINK) { return ACTION_MARKDOWN_INSERT_LINK }
	if id == action_id_for(ACTION_MARKDOWN_HEADING_1) { return ACTION_MARKDOWN_HEADING_1 }
	if id == action_id_for(ACTION_MARKDOWN_HEADING_2) { return ACTION_MARKDOWN_HEADING_2 }
	if id == action_id_for(ACTION_MARKDOWN_HEADING_3) { return ACTION_MARKDOWN_HEADING_3 }
	if id == action_id_for(ACTION_MARKDOWN_TOGGLE_BULLETED_LIST) { return ACTION_MARKDOWN_TOGGLE_BULLETED_LIST }
	if id == action_id_for(ACTION_MARKDOWN_TOGGLE_NUMBERED_LIST) { return ACTION_MARKDOWN_TOGGLE_NUMBERED_LIST }
	if id == action_id_for(ACTION_MARKDOWN_TOGGLE_QUOTE) { return ACTION_MARKDOWN_TOGGLE_QUOTE }
	if id == action_id_for(ACTION_MARKDOWN_INSERT_TASK) { return ACTION_MARKDOWN_INSERT_TASK }
	if id == action_id_for(ACTION_MARKDOWN_INSERT_CODE_BLOCK) { return ACTION_MARKDOWN_INSERT_CODE_BLOCK }
	if id == action_id_for(ACTION_MARKDOWN_SET_FENCE_LANGUAGE) { return ACTION_MARKDOWN_SET_FENCE_LANGUAGE }
	if id == action_id_for(ACTION_MARKDOWN_INSERT_TABLE) { return ACTION_MARKDOWN_INSERT_TABLE }
	if id == action_id_for(ACTION_MARKDOWN_INSERT_DIVIDER) { return ACTION_MARKDOWN_INSERT_DIVIDER }
	if id == action_id_for(ACTION_MARKDOWN_SMART_PASTE) { return ACTION_MARKDOWN_SMART_PASTE }
	if id == action_id_for(ACTION_COMMENT_TOGGLE) { return ACTION_COMMENT_TOGGLE }
	if id == action_id_for(ACTION_WORKSPACE_RENAME) { return ACTION_WORKSPACE_RENAME }
	if id == action_id_for(ACTION_WORKSPACE_MOVE) { return ACTION_WORKSPACE_MOVE }
	if id == action_id_for(ACTION_WORKSPACE_TRASH) { return ACTION_WORKSPACE_TRASH }
	if id == action_id_for(ACTION_SELECTION_EXPAND) { return ACTION_SELECTION_EXPAND }
	return ""
}

menu_action_state :: proc(state: ^bridge.State_Envelope, id: alicorn.Action_ID) -> alicorn.Action_State {
	for action in state.actions {
		if action_id_for(action.id) == id { return alicorn.Action_State{enabled=action.visible && action.enabled, checked=action.checked} }
	}
	return alicorn.Action_State{}
}

action_enabled :: proc(state: ^bridge.State_Envelope, id: string) -> bool {
	for action in state.actions {
		if action.id == id { return action.visible && action.enabled }
	}
	return false
}

find_action :: proc(state: ^bridge.State_Envelope, id: string) -> (action: bridge.Action_State, found: bool) {
	for action in state.actions { if action.id == id { return action, true } }
	return
}

action_id_for :: proc(name: string) -> alicorn.Action_ID {
	hash: u32 = 2_166_136_261
	for character in name {
		hash = (hash ~ u32(character)) * 16_777_619
	}
	if hash == 0 { hash = 1 }
	return alicorn.Action_ID(hash)
}

Scratchpad_Global_Command :: enum {
	File_Open,
	Quick_Open,
	Save,
	Save_As,
	Close_Document,
	Undo,
	Redo,
	Cut,
	Copy,
	Paste,
	Select_All,
	Expand_Selection,
	Delete_Line,
	Go_To_Symbol,
	Workspace_Address,
	Workspace_Search,
	Workspace_Refresh,
	Go_To_Line,
	Pin_Selection,
	Markdown_Strong,
	Markdown_Emphasis,
	Semantic_More,
	Semantic_Less,
	Semantic_Full,
	Editor_Zoom_In,
	Editor_Zoom_Out,
	Editor_Zoom_Reset,
	Command_Palette,
	Find,
	Workspace_Rename,
	Find_Next,
	Find_Previous,
	Next_Document,
	Previous_Document,
	Context_Menu,
}

Scratchpad_Global_Command_Binding :: struct {
	command: Scratchpad_Global_Command,
	action_id: string,
	application_key: alicorn.Application_Key,
	has_application_key: bool,
	shortcut: alicorn.Menu_Shortcut,
	has_shortcut: bool,
}

// This table is the shared vocabulary for stable app-wide commands. Native
// hosts translate physical shortcuts to Application_Key where appropriate;
// menu-only shortcuts use the same typed command record for displayed command
// IDs and accelerator metadata. Contextual/editor commands remain app policy.
SCRATCHPAD_GLOBAL_COMMAND_BINDINGS :: [?]Scratchpad_Global_Command_Binding{
	{.File_Open, ACTION_FILE_OPEN, {}, false, alicorn.Menu_Shortcut{'O', {.Primary}}, true},
	{.Quick_Open, ACTION_FILE_QUICK_OPEN, {}, false, alicorn.Menu_Shortcut{'P', {.Primary}}, true},
	{.Save, ACTION_FILE_SAVE, {}, false, alicorn.Menu_Shortcut{'S', {.Primary}}, true},
	{.Save_As, ACTION_FILE_SAVE_AS, {}, false, alicorn.Menu_Shortcut{'S', {.Primary, .Shift}}, true},
	{.Close_Document, ACTION_DOCUMENT_CLOSE, {}, false, alicorn.Menu_Shortcut{'W', {.Primary}}, true},
	{.Undo, ACTION_EDIT_UNDO, {}, false, alicorn.Menu_Shortcut{'Z', {.Primary}}, true},
	{.Redo, ACTION_EDIT_REDO, {}, false, alicorn.Menu_Shortcut{'Z', {.Primary, .Shift}}, true},
	{.Cut, ACTION_EDIT_CUT, {}, false, alicorn.Menu_Shortcut{'X', {.Primary}}, true},
	{.Copy, ACTION_EDIT_COPY, {}, false, alicorn.Menu_Shortcut{'C', {.Primary}}, true},
	{.Paste, ACTION_EDIT_PASTE, {}, false, alicorn.Menu_Shortcut{'V', {.Primary}}, true},
	{.Select_All, ACTION_EDIT_SELECT_ALL, {}, false, alicorn.Menu_Shortcut{'A', {.Primary}}, true},
	{.Expand_Selection, ACTION_SELECTION_EXPAND, {}, false, alicorn.Menu_Shortcut{'E', {.Primary, .Alt}}, true},
	{.Delete_Line, ACTION_EDIT_DELETE_LINE, {}, false, alicorn.Menu_Shortcut{'K', {.Primary, .Shift}}, true},
	{.Go_To_Symbol, ACTION_WORKSPACE_GO_TO_SYMBOL, {}, false, alicorn.Menu_Shortcut{'O', {.Primary, .Shift}}, true},
	{.Workspace_Address, ACTION_WORKSPACE_ADDRESS, {}, false, alicorn.Menu_Shortcut{'L', {.Primary}}, true},
	{.Workspace_Search, ACTION_WORKSPACE_SEARCH_OPEN, .Workspace_Search, true, alicorn.Menu_Shortcut{'F', {.Primary, .Shift}}, true},
	{.Workspace_Refresh, ACTION_WORKSPACE_REFRESH, {}, false, alicorn.Menu_Shortcut{'R', {.Primary, .Shift}}, true},
	{.Go_To_Line, ACTION_DOCUMENT_GO_TO_LINE, {}, false, alicorn.Menu_Shortcut{'G', {.Primary}}, true},
	{.Pin_Selection, ACTION_PIN_SELECTION, {}, false, alicorn.Menu_Shortcut{'P', {.Primary, .Alt}}, true},
	{.Markdown_Strong, ACTION_MARKDOWN_TOGGLE_STRONG, {}, false, alicorn.Menu_Shortcut{'B', {.Primary}}, true},
	{.Markdown_Emphasis, ACTION_MARKDOWN_TOGGLE_EMPHASIS, {}, false, alicorn.Menu_Shortcut{'I', {.Primary}}, true},
	{.Semantic_More, ACTION_SEMANTIC_MORE, {}, false, alicorn.Menu_Shortcut{'+', {.Primary, .Alt}}, true},
	{.Semantic_Less, ACTION_SEMANTIC_LESS, {}, false, alicorn.Menu_Shortcut{'-', {.Primary, .Alt}}, true},
	{.Semantic_Full, ACTION_SEMANTIC_FULL, {}, false, alicorn.Menu_Shortcut{'0', {.Primary, .Alt}}, true},
	{.Editor_Zoom_In, ACTION_VIEW_EDITOR_ZOOM_IN, .Zoom_In, true, alicorn.Menu_Shortcut{'+', {.Primary}}, true},
	{.Editor_Zoom_Out, ACTION_VIEW_EDITOR_ZOOM_OUT, .Zoom_Out, true, alicorn.Menu_Shortcut{'-', {.Primary}}, true},
	{.Editor_Zoom_Reset, ACTION_VIEW_EDITOR_ZOOM_RESET, .Zoom_Reset, true, alicorn.Menu_Shortcut{'0', {.Primary}}, true},
	{.Command_Palette, ACTION_VIEW_COMMAND_PALETTE, .Open_Command_Palette, true, alicorn.Menu_Shortcut{'P', {.Primary, .Shift}}, true},
	{.Find, "", .Find, true, {}, false},
	{.Workspace_Rename, "", .Workspace_Rename, true, {}, false},
	{.Find_Next, "", .Find_Next, true, {}, false},
	{.Find_Previous, "", .Find_Previous, true, {}, false},
	{.Next_Document, ACTION_TAB_NEXT, .Tab_Next, true, {}, false},
	{.Previous_Document, ACTION_TAB_PREVIOUS, .Tab_Previous, true, {}, false},
	{.Context_Menu, "", .Context_Menu, true, {}, false},
}

scratchpad_global_binding :: proc(command: Scratchpad_Global_Command) -> (binding: Scratchpad_Global_Command_Binding, found: bool) {
	for candidate in SCRATCHPAD_GLOBAL_COMMAND_BINDINGS {
		if candidate.command == command { return candidate, true }
	}
	return
}

scratchpad_global_command_for_key :: proc(key: alicorn.Application_Key) -> (command: Scratchpad_Global_Command, found: bool) {
	for binding in SCRATCHPAD_GLOBAL_COMMAND_BINDINGS {
		if binding.has_application_key && binding.application_key == key { return binding.command, true }
	}
	return
}

scratchpad_global_command_for_action :: proc(action_id: string) -> (command: Scratchpad_Global_Command, found: bool) {
	for binding in SCRATCHPAD_GLOBAL_COMMAND_BINDINGS {
		if binding.action_id != "" && binding.action_id == action_id { return binding.command, true }
	}
	return
}

scratchpad_global_command_id :: proc(command: Scratchpad_Global_Command) -> alicorn.Action_ID {
	binding, found := scratchpad_global_binding(command)
	if !found || binding.action_id == "" { return 0 }
	return action_id_for(binding.action_id)
}

scratchpad_global_command_shortcut :: proc(command: Scratchpad_Global_Command) -> alicorn.Menu_Shortcut {
	binding, found := scratchpad_global_binding(command)
	if !found || !binding.has_shortcut { return {} }
	return binding.shortcut
}

scratchpad_global_shortcut_for_action :: proc(action_id: string) -> alicorn.Menu_Shortcut {
	command, found := scratchpad_global_command_for_action(action_id)
	if !found { return {} }
	return scratchpad_global_command_shortcut(command)
}

init_menus :: proc(app: ^App) {
	if app.editor_text_scale <= 0 { app.editor_text_scale = 1 }
	app.file_items = [7]alicorn.Menu_Item{
		{kind=.Command, command=scratchpad_global_command_id(.File_Open), label="Open File…", state=alicorn.Action_State{enabled=true}, shortcut=scratchpad_global_command_shortcut(.File_Open)},
		{kind=.Command, command=scratchpad_global_command_id(.Quick_Open), label="Quick Open…", state=alicorn.Action_State{enabled=true}, shortcut=scratchpad_global_command_shortcut(.Quick_Open)},
		{kind=.Command, command=action_id_for(ACTION_WORKSPACE_OPEN), label="Open Folder…", state=alicorn.Action_State{enabled=true}},
		{kind=.Separator},
		{kind=.Command, command=scratchpad_global_command_id(.Save), label="Save", shortcut=scratchpad_global_command_shortcut(.Save)},
		{kind=.Command, command=scratchpad_global_command_id(.Save_As), label="Save As…", shortcut=scratchpad_global_command_shortcut(.Save_As)},
		{kind=.Command, command=scratchpad_global_command_id(.Close_Document), label="Close", shortcut=scratchpad_global_command_shortcut(.Close_Document)},
	}
	app.edit_items = edit_menu_items()
	app.workspace_items = [10]alicorn.Menu_Item{
		{kind=.Command, command=action_id_for(ACTION_WORKSPACE_NEW_FILE), label="New File"},
		{kind=.Command, command=action_id_for(ACTION_WORKSPACE_NEW_FOLDER), label="New Folder"},
		{kind=.Command, command=scratchpad_global_command_id(.Go_To_Symbol), label="Go to Symbol…", state=alicorn.Action_State{enabled=true}, shortcut=scratchpad_global_command_shortcut(.Go_To_Symbol)},
		{kind=.Separator},
		{kind=.Command, command=scratchpad_global_command_id(.Workspace_Address), label="Go to Workspace…", state=alicorn.Action_State{enabled=true}, shortcut=scratchpad_global_command_shortcut(.Workspace_Address)},
		{kind=.Command, command=scratchpad_global_command_id(.Workspace_Search), label="Search Workspace…", state=alicorn.Action_State{enabled=true}, shortcut=scratchpad_global_command_shortcut(.Workspace_Search)},
		{kind=.Command, command=action_id_for(ACTION_WORKSPACE_RECENT), label="Open Recent Workspace…", state=alicorn.Action_State{enabled=true}},
		{kind=.Command, command=scratchpad_global_command_id(.Workspace_Refresh), label="Refresh Workspace", shortcut=scratchpad_global_command_shortcut(.Workspace_Refresh)},
		{kind=.Separator},
		{kind=.Command, command=action_id_for(ACTION_WORKSPACE_SETTINGS), label="Settings…"},
	}
	app.document_items = [16]alicorn.Menu_Item{
		{kind=.Command, command=scratchpad_global_command_id(.Next_Document), label="Next Document"},
		{kind=.Command, command=scratchpad_global_command_id(.Previous_Document), label="Previous Document"},
		{kind=.Separator},
		{kind=.Command, command=action_id_for(ACTION_DOCUMENT_FORMAT), label="Format Table"},
		{kind=.Command, command=scratchpad_global_command_id(.Go_To_Line), label="Go to Line…", shortcut=scratchpad_global_command_shortcut(.Go_To_Line)},
		{kind=.Command, command=action_id_for(ACTION_DOCUMENT_TOGGLE_WRAP), label="Cycle Word Wrap"},
		{kind=.Command, command=scratchpad_global_command_id(.Pin_Selection), label="Pin Selection", shortcut=scratchpad_global_command_shortcut(.Pin_Selection)},
		{kind=.Separator},
		{kind=.Command, command=scratchpad_global_command_id(.Markdown_Strong), label="Strong", shortcut=scratchpad_global_command_shortcut(.Markdown_Strong)},
		{kind=.Command, command=scratchpad_global_command_id(.Markdown_Emphasis), label="Emphasis", shortcut=scratchpad_global_command_shortcut(.Markdown_Emphasis)},
		{kind=.Command, command=action_id_for(ACTION_MARKDOWN_TOGGLE_INLINE_CODE), label="Inline Code"},
		{kind=.Command, command=action_id_for(ACTION_MARKDOWN_INSERT_TASK), label="Task Checkbox"},
		{kind=.Separator},
		{kind=.Command, command=action_id_for(ACTION_EDITOR_TOGGLE_FOLD), label="Toggle Fold at Cursor"},
		{kind=.Command, command=action_id_for(ACTION_EDITOR_FOLD_ALL), label="Fold All"},
		{kind=.Command, command=action_id_for(ACTION_EDITOR_UNFOLD_ALL), label="Unfold All"},
	}
	app.view_items = [17]alicorn.Menu_Item{
		{kind=.Command, command=scratchpad_global_command_id(.Semantic_More), label="More Semantic Detail", state=alicorn.Action_State{enabled=true}, shortcut=scratchpad_global_command_shortcut(.Semantic_More)},
		{kind=.Command, command=scratchpad_global_command_id(.Semantic_Less), label="Less Semantic Detail", state=alicorn.Action_State{enabled=true}, shortcut=scratchpad_global_command_shortcut(.Semantic_Less)},
		{kind=.Command, command=scratchpad_global_command_id(.Semantic_Full), label="Full Source", state=alicorn.Action_State{enabled=true}, shortcut=scratchpad_global_command_shortcut(.Semantic_Full)},
		{kind=.Command, command=scratchpad_global_command_id(.Editor_Zoom_In), label="Zoom In", state=alicorn.Action_State{enabled=true}, shortcut=scratchpad_global_command_shortcut(.Editor_Zoom_In)},
		{kind=.Command, command=scratchpad_global_command_id(.Editor_Zoom_Out), label="Zoom Out", state=alicorn.Action_State{enabled=true}, shortcut=scratchpad_global_command_shortcut(.Editor_Zoom_Out)},
		{kind=.Command, command=scratchpad_global_command_id(.Editor_Zoom_Reset), label="Reset Zoom", state=alicorn.Action_State{enabled=true}, shortcut=scratchpad_global_command_shortcut(.Editor_Zoom_Reset)},
		{kind=.Separator},
		{kind=.Command, command=scratchpad_global_command_id(.Command_Palette), label="Command Palette…", state=alicorn.Action_State{enabled=true}, shortcut=scratchpad_global_command_shortcut(.Command_Palette)},
		{kind=.Command, command=action_id_for(ACTION_PINNED_FOCUS), label="Focus Pinned References", state=alicorn.Action_State{enabled=true}},
		{kind=.Command, command=action_id_for(ACTION_PINNED_TOGGLE), label="Toggle Pinned References", state=alicorn.Action_State{enabled=true}},
		{kind=.Separator},
		{kind=.Command, command=action_id_for(ACTION_VIEW_THEME_WARM), label="Use Warm Theme", state=alicorn.Action_State{enabled=true}},
		{kind=.Command, command=action_id_for(ACTION_VIEW_THEME_COOL_LIGHT), label="Use Cool Light Theme", state=alicorn.Action_State{enabled=true}},
		{kind=.Command, command=action_id_for(ACTION_VIEW_THEME_FLAT), label="Use Flat Workbench", state=alicorn.Action_State{enabled=true}},
		{kind=.Command, command=action_id_for(ACTION_VIEW_THEME_RELIEF), label="Use Workbench Relief (Experimental)", state=alicorn.Action_State{enabled=true}},
		{kind=.Command, command=action_id_for(ACTION_VIEW_THEME_CHARCOAL_INK), label="Use Charcoal & Ink Theme", state=alicorn.Action_State{enabled=true}},
		{kind=.Command, command=action_id_for(ACTION_VIEW_OPEN_TERMINAL), label="Open Terminal", state=alicorn.Action_State{enabled=true}},
	}
	for command, index in PANE_COMMANDS {
		app.pane_items[index] = {kind=.Command, command=action_id_for(command.id), label=command.label, state={enabled=true}, shortcut=command.shortcut}
		if command.label == "" { app.pane_items[index] = {kind=.Separator} }
	}
	app.menus = [6]alicorn.Menu{
		{label="File", items=app.file_items[:]},
		{label="Edit", items=app.edit_items[:]},
		{label="Workspace", items=app.workspace_items[:]},
		{label="Document", items=app.document_items[:]},
		{label="View", items=app.view_items[:]},
		{label="Panes", items=app.pane_items[:]},
	}
}
