package main

import alicorn "alicorn:runtime"

// Application key routing: which surface a key belongs to.

// activates_focused_control reports that Enter or Space belongs to the focused
// button or checkbox, so a surface must decline it instead of claiming it.
activates_focused_control :: proc(rt: ^alicorn.Runtime, key: alicorn.Application_Key) -> bool {
	if key != .Return && key != .Toggle { return false }
	info, found := alicorn.node_info(rt, alicorn.focused_node(rt))
	return found && (info.kind == .Button || (info.kind == .Checkbox && key == .Toggle))
}

// picker_activate_focused presses a picker's focused button. Declining the key
// is not enough: the pickers' key scopes see Enter before the button does.
picker_activate_focused :: proc(rt: ^alicorn.Runtime, key: alicorn.Application_Key) -> bool {
	if !activates_focused_control(rt, key) { return false }
	return alicorn.activate_focused(rt, .Space if key == .Toggle else .Enter)
}

// picker_focus_query returns focus to a picker's query field when an arrow moves
// the highlight, so Enter never acts on a row left focused by an earlier Tab.
picker_focus_query :: proc(rt: ^alicorn.Runtime, key: alicorn.Application_Key, query_node: alicorn.Node_ID) {
	if (key == .Up || key == .Down) && query_node != 0 && alicorn.focused_node(rt) != query_node {
		_ = alicorn.focus(rt, query_node)
	}
}

application_key :: proc(app: ^App, rt: ^alicorn.Runtime, key: alicorn.Application_Key) -> bool {
	previous_temp := context.temp_allocator
	context.temp_allocator = scratchpad_runtime_scratch_allocator(rt)
	defer context.temp_allocator = previous_temp
	if !app.command_palette_open && !app.quick_open.open && !app.symbol_picker_open &&
	   !app.settings_surface_open && !app.go_to_line_open && app.workspace_mutation_kind == .None {
		workbench_group_activate_from_focus(app, rt)
	}
	if app.shutdown_intent != .None {
		if key == .Escape { shutdown_cancel(app, rt); return true }
		return key != .Return && !activates_focused_control(rt, key)
	}
	if app.save_as_confirmation_open {
		if key == .Escape { save_as_cancel_overwrite(app, rt); return true }
		// Enter on Cancel must cancel, so a focused button keeps the key.
		if activates_focused_control(rt, key) { return false }
		if key == .Return { save_as_confirm_overwrite(app, rt); return true }
		return true
	}
	if app.close_document_id != "" {
		if key == .Escape {
			clear_close_prompt(app)
			deferred_actions_run(app, rt)
			alicorn.invalidate_root(rt, "dirty close cancelled by Escape")
			return true
		}
		return key != .Return && !activates_focused_control(rt, key)
	}
	if app.recent_workspaces_open {
		if key == .Escape {
			app.recent_workspaces_open = false
			alicorn.invalidate_root(rt, "Scratchpad closed recent workspaces with Escape")
		}
		return !activates_focused_control(rt, key)
	}
	if app.workspace_address_open {
		if activates_focused_control(rt, key) { return false }
		return workspace_address_handle_key(app, rt, key)
	}
	if app.command_palette_open {
		return command_palette_handle_key(app, rt, key)
	}
	if app.quick_open.open { return quick_open_handle_key(app, rt, key) }
	if app.symbol_picker_open { return symbol_picker_handle_key(app, rt, key) }
	if app.go_to_line_open {
		if key == .Escape { go_to_line_close(app, rt, true); return true }
		if activates_focused_control(rt, key) { return false }
		if key == .Return { return go_to_line_submit(app, rt) }
		return true
	}
	if app.workspace_mutation_kind != .None {
		return workspace_mutation_handle_key(app, rt, key)
	}
	if app.editor_font_picker_open { return scratchpad_editor_font_picker_handle_key(app, rt, key) }
	if app.settings_surface_open {
		return settings_surface_handle_key(app, rt, key)
	}
	if app.pinned.editing && key == .Escape {
		if index := editor_view_find(app.editor_views[:], app.pinned.edit_document_id); index >= 0 {
			view := &app.editor_views[index]
			if view.preedit_active {
				if view.preedit_recoverable {
					set_error(app, "Copy or explicitly discard the committed IME recovery text before leaving pinned editing.")
				} else {
					editor_preedit_clear(view)
					editor_resume_text_input_target(app, rt, app.pinned.edit_document_id)
					set_error(app, "")
				}
				sync_menu_states(app)
				sync_runtime_actions(app, rt)
				alicorn.invalidate_root(rt, "Scratchpad handled Escape during pinned text composition")
				return true
			}
		}
		pinned_edit_finish(app,rt)
		return true
	}
	if pinned_key(app,rt,key) { return true }
	if global_command, found := scratchpad_global_command_for_key(key); found {
		#partial switch global_command {
		case .Next_Document:
			navigate_tab(app, rt, 1)
			return true
		case .Previous_Document:
			navigate_tab(app, rt, -1)
			return true
		case .Editor_Zoom_In, .Editor_Zoom_Out, .Editor_Zoom_Reset:
			if image_preview_handle_zoom_key(app, rt, key) { return true }
			if global_command == .Editor_Zoom_In { return editor_text_zoom_step(app, rt, 1) }
			if global_command == .Editor_Zoom_Out { return editor_text_zoom_step(app, rt, -1) }
			return editor_text_zoom_set(app, rt, 1)
		case .Command_Palette:
			command_palette_open_surface(app, rt)
			return true
		case .Context_Menu:
			if app.workspace_search_mode && workspace_search_context_menu_open_selected(app, rt) { return true }
			return workspace_context_menu_open_focused(app, rt)
		case .Workspace_Rename:
			if app.tree_scroll_owner != 0 && alicorn.focused_node(rt) == app.tree_scroll_owner && app.tree_focused_path != "" {
				workspace_mutation_open_selected(app, rt, .Rename)
				return true
			}
			return false
		case .Find:
			if document, found := find_document(&app.backend.state, app.backend.state.active); found && (document.view_kind == "image" || document.view_kind == "unsupported") { return true }
			find_open_surface(app)
			alicorn.invalidate_root(rt, "Scratchpad Find opened")
			return true
		case .Workspace_Search:
			workspace_search_open_surface(app, rt)
			return true
		case:
			// Find navigation deliberately stays below workspace-search and Git
			// history routing so the active result list keeps precedence.
		}
	}
	if key == .Escape && app.workspace_search_edit_active &&
	   alicorn.focused_node(rt) == app.workspace_search_edit_node {
		return workspace_search_edit_finish(app, rt, refresh=true)
	}
	if app.workspace_search_mode && alicorn.focused_node(rt) == app.workspace_search_query_node {
		#partial switch key {
		case .Up:
			return workspace_search_move_selection(app, rt, -1)
		case .Down:
			return workspace_search_move_selection(app, rt, 1)
		case .Find_Next:
			return workspace_search_move_selection(app, rt, 1)
		case .Find_Previous:
			return workspace_search_move_selection(app, rt, -1)
		case:
		}
	}
	if git_history_handle_key(app, rt, key) { return true }
	if global_command, found := scratchpad_global_command_for_key(key); found && global_command == .Find_Next {
		return find_move_match(app, rt, 1)
	}
	if global_command, found := scratchpad_global_command_for_key(key); found && global_command == .Find_Previous {
		return find_move_match(app, rt, -1)
	}
	if key == .Escape && app.find_open {
		find_close_surface(app)
		alicorn.invalidate_root(rt, "Scratchpad Find closed")
		return true
	}
	if key == .Escape && app.workspace_search_mode {
		_ = workspace_search_close_tab(app, rt)
		return true
	}
	if key == .Return && app.find_open && alicorn.focused_node(rt) == app.find_query_node {
		// Let the native controlled-field path own Return, including IME,
		// modifier and repeat checks. Consume its one-shot response in build.
		return false
	}
	if key == .Return && app.find_open && alicorn.focused_node(rt) == app.find_replace_node {
		return find_replace_current(app, rt)
	}
	if key == .Return && app.workspace_search_mode && alicorn.focused_node(rt) == app.workspace_search_query_node {
		if len(app.workspace_search_view.results) > 0 {
			index := app.workspace_search_selected
			if index < 0 || index >= len(app.workspace_search_view.results) { index = 0 }
			return workspace_search_edit_begin(app, rt, index)
		}
		if !app.workspace_search_view.done { workspace_search_start_query(app, rt) }
		return true
	}
	if key == .Return && app.pinned.editing && app.pinned.owner != 0 && alicorn.focused_node(rt) == app.pinned.owner {
		if editor_active_preedit(app) { return false }
		return editor_insert_newline(app, rt)
	}
	if key == .Return && app.editor_scroll_owner != 0 && alicorn.focused_node(rt) == app.editor_scroll_owner {
		if editor_active_preedit(app) { return false }
		if document, found := find_document(&app.backend.state, app.backend.state.active); found && document.language == "markdown" {
			if view_index := editor_view_find(app.editor_views[:], document.id); view_index >= 0 {
				view := &app.editor_views[view_index]
				window, window_matches := editor_view_window(view, &app.editor_window, app.editor_window_ready, document.id, document.editor_revision)
				if window_matches && editor_cursor_in_markdown_table(window, view.caret_byte) {
					dispatch_action(app, rt, ACTION_MARKDOWN_TABLE_ENTER)
					return true
				}
			}
		}
		return editor_insert_newline(app, rt)
	}
	if app.tree_scroll_owner != 0 && alicorn.focused_node(rt) == app.tree_scroll_owner {
		return workspace_tree_handle_key(app, rt, key)
	}
	return false
}
