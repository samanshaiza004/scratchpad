package main

import "core:strings"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"
import alikit_tree "alikit:tree_view"

Deferred_Action_Kind :: enum {
	Action,
	Select_Document,
	Close_Document,
	Open_Path,
	Open_File_Reference,
	Workspace_Mutation,
	Close_After_Save,
	Close_With_Discard,
	Cancel_Close_Prompt,
	Save_As_Path,
	Save_Document,
	Conflict_Reload,
	Conflict_Keep_Mine,
	Theme_Select,
	Theme_Treatment,
	Theme_Import,
	Toggle_Semantic_Fold,
	Toggle_Manual_Fold,
	Pinned_Action,
	Git_Refresh,
	Git_Select_Commit,
	Git_Open_Diff,
	Workbench_Open_Beside,
	Git_Path_Mutation,
	Git_Commit,
	Drain_Edit_Queue,
	Shutdown_Save_All,
	Find_Replace_Current,
	Find_Replace_All,
	Save_As_Confirm,
	Save_As_Cancel,
	Workspace_Switch,
	Recent_Workspace_Open,
	Recent_Workspace_Clear,
	Structural_Navigate,
	Workspace_Mutation_Submit,
	Workspace_Mutation_Save_And_Trash,
	Show_Ignored_Files,
	Tree_Event,
	Search_Refresh,
	Search_Close_Tab,
	Menu_Command,
	Dispatch_Action,
}

Deferred_Action :: struct {
	kind:        Deferred_Action_Kind,
	value:       string,
	document_id: string,
	path:        string,
	relative_path: string,
	name:        string,
	disposition: string,
	workspace_root: string,
	git_kind: string,
	git_command: string,
	git_original_path: string,
	git_generation: u64,
	workbench_content_kind: Workbench_Content_Kind,
	workspace_mutation_kind: Workspace_Mutation_Kind,
	source_is_dir: bool,
	discard:     bool,
	git_untracked: bool,
	git_beside: bool,
	editor_revision: u64,
	source_instance_id: u64,
	source_start: u64,
	source_end: u64,
	source_line: u64,
}

MAX_DEFERRED_ACTIONS :: 64
deferred_action_enqueue :: proc(
	app: ^App,
	kind: Deferred_Action_Kind,
	value: string = "",
	path: string = "",
	disposition: string = "",
	relative_path: string = "",
	name: string = "",
	workspace_mutation_kind: Workspace_Mutation_Kind = .None,
	source_is_dir := false,
	discard := false,
	workspace_root := "",
	document_id := "",
	editor_revision: u64 = 0,
	source_start: u64 = 0,
	source_end: u64 = 0,
	source_line: u64 = 0,
	source_instance_id: u64 = 0,
) -> bool {
	if app == nil || len(app.deferred_actions) >= MAX_DEFERRED_ACTIONS { return false }
	action := Deferred_Action{kind=kind}
	if document_id != "" {
		copy, err := strings.clone(document_id, context.allocator)
		if err != nil { return false }
		action.document_id = copy
	}
	if len(value) > 0 {
		value_copy, err := strings.clone(value, context.allocator)
		if err != nil { deferred_action_destroy(&action); return false }
		action.value = value_copy
	}
	if len(path) > 0 {
		path_copy, err := strings.clone(path, context.allocator)
		if err != nil { deferred_action_destroy(&action); return false }
		action.path = path_copy
	}
	if len(relative_path) > 0 {
		path_copy, err := strings.clone(relative_path, context.allocator)
		if err != nil { deferred_action_destroy(&action); return false }
		action.relative_path = path_copy
	}
	if len(name) > 0 {
		name_copy, err := strings.clone(name, context.allocator)
		if err != nil { deferred_action_destroy(&action); return false }
		action.name = name_copy
	}
	if len(workspace_root) > 0 {
		root_copy, err := strings.clone(workspace_root, context.allocator)
		if err != nil { deferred_action_destroy(&action); return false }
		action.workspace_root = root_copy
	}
	action.workspace_mutation_kind = workspace_mutation_kind
	action.editor_revision = editor_revision
	action.source_instance_id = source_instance_id
	action.source_start = source_start
	action.source_end = source_end
	action.source_line = source_line
	action.source_is_dir = source_is_dir
	action.discard = discard
	if len(disposition) > 0 {
		disposition_copy, err := strings.clone(disposition, context.allocator)
		if err != nil { deferred_action_destroy(&action); return false }
		action.disposition = disposition_copy
	}
	append(&app.deferred_actions, action)
	return true
}

deferred_action_destroy :: proc(action: ^Deferred_Action) {
	if action == nil { return }
	if len(action.value) > 0 { delete(action.value, context.allocator) }
	delete(action.document_id, context.allocator)
	if len(action.path) > 0 { delete(action.path, context.allocator) }
	if len(action.relative_path) > 0 { delete(action.relative_path, context.allocator) }
	if len(action.name) > 0 { delete(action.name, context.allocator) }
	if len(action.disposition) > 0 { delete(action.disposition, context.allocator) }
	if len(action.workspace_root) > 0 { delete(action.workspace_root, context.allocator) }
	if len(action.git_kind) > 0 { delete(action.git_kind, context.allocator) }
	if len(action.git_command) > 0 { delete(action.git_command, context.allocator) }
	if len(action.git_original_path) > 0 { delete(action.git_original_path, context.allocator) }
	action^ = Deferred_Action{}
}

// frame_deferred_action_schedule queues a command with copies of its arguments.
// A command that cannot be queued is lost, so the failure is always shown.
frame_deferred_action_schedule :: proc(
	app: ^App,
	kind: Deferred_Action_Kind,
	value: string = "",
	document_id: string = "",
	editor_revision: u64 = 0,
	source_instance_id: u64 = 0,
	source_start: u64 = 0,
	source_end: u64 = 0,
	source_line: u64 = 0,
	path: string = "",
	git_kind: string = "",
	git_command: string = "",
	git_original_path: string = "",
	git_generation: u64 = 0,
	workbench_content_kind: Workbench_Content_Kind = .Document,
	git_untracked := false,
	git_beside := false,
	discard := false,
	source_is_dir := false,
	workspace_root := "",
	workspace_mutation_kind: Workspace_Mutation_Kind = .None,
) -> bool {
	if app == nil { return false }
	if frame_deferred_action_append(app, kind,
		value=value,
		document_id=document_id,
		editor_revision=editor_revision,
		source_instance_id=source_instance_id,
		source_start=source_start,
		source_end=source_end,
		source_line=source_line,
		path=path,
		git_kind=git_kind,
		git_command=git_command,
		git_original_path=git_original_path,
		git_generation=git_generation,
		workbench_content_kind=workbench_content_kind,
		git_untracked=git_untracked,
		git_beside=git_beside,
		discard=discard,
		source_is_dir=source_is_dir,
		workspace_root=workspace_root,
		workspace_mutation_kind=workspace_mutation_kind,
	) { return true }
	set_error(app, "Scratchpad could not queue that command. Try it again.")
	return false
}

// deferred_action_coalesces lists the requests that mean the same when made
// twice in a row. Anything else may be a deliberate repeat.
deferred_action_coalesces :: proc(action: Deferred_Action) -> bool {
	#partial switch action.kind {
	case .Git_Refresh, .Search_Refresh, .Drain_Edit_Queue:
		return true
	case .Action:
		return action.value == ACTION_SEMANTIC_FULL
	}
	return false
}

frame_deferred_action_append :: proc(
	app: ^App,
	kind: Deferred_Action_Kind,
	value: string = "",
	document_id: string = "",
	editor_revision: u64 = 0,
	source_instance_id: u64 = 0,
	source_start: u64 = 0,
	source_end: u64 = 0,
	source_line: u64 = 0,
	path: string = "",
	git_kind: string = "",
	git_command: string = "",
	git_original_path: string = "",
	git_generation: u64 = 0,
	workbench_content_kind: Workbench_Content_Kind = .Document,
	git_untracked := false,
	git_beside := false,
	discard := false,
	source_is_dir := false,
	workspace_root := "",
	workspace_mutation_kind: Workspace_Mutation_Kind = .None,
) -> bool {
	if len(app.frame_deferred) >= MAX_DEFERRED_ACTIONS { return false }
	action := Deferred_Action{kind=kind}
	if len(value) > 0 {
		value_copy, err := strings.clone(value, context.allocator)
		if err != nil { return false }
		action.value = value_copy
	}
	if document_id != "" {
		copy, err := strings.clone(document_id, context.allocator)
		if err != nil { deferred_action_destroy(&action); return false }
		action.document_id = copy
	}
	if len(path) > 0 {
		copy, err := strings.clone(path, context.allocator)
		if err != nil { deferred_action_destroy(&action); return false }
		action.path = copy
	}
	if len(git_kind) > 0 {
		copy, err := strings.clone(git_kind, context.allocator)
		if err != nil { deferred_action_destroy(&action); return false }
		action.git_kind = copy
	}
	if len(git_command) > 0 {
		copy, err := strings.clone(git_command, context.allocator)
		if err != nil { deferred_action_destroy(&action); return false }
		action.git_command = copy
	}
	if len(git_original_path) > 0 {
		copy, err := strings.clone(git_original_path, context.allocator)
		if err != nil { deferred_action_destroy(&action); return false }
		action.git_original_path = copy
	}
	action.git_generation = git_generation
	action.editor_revision = editor_revision
	action.source_instance_id = source_instance_id
	action.source_start = source_start
	action.source_end = source_end
	action.source_line = source_line
	action.workbench_content_kind = workbench_content_kind
	action.git_untracked = git_untracked
	action.git_beside = git_beside
	action.discard = discard
	action.source_is_dir = source_is_dir
	action.workspace_mutation_kind = workspace_mutation_kind
	if len(workspace_root) > 0 {
		copy, err := strings.clone(workspace_root, context.allocator)
		if err != nil { deferred_action_destroy(&action); return false }
		action.workspace_root = copy
	}
	// Only a repeat of the newest request may be dropped: dropping an older one
	// would reorder the sequence, so that A, B, A would end on B.
	if count := len(app.frame_deferred); count > 0 && deferred_action_coalesces(action) &&
	   deferred_action_equal(app.frame_deferred[count-1], action) {
		deferred_action_destroy(&action)
		return true
	}
	if _, err := append(&app.frame_deferred, action); err != nil {
		deferred_action_destroy(&action)
		return false
	}
	return true
}

deferred_action_equal :: proc(a, b: Deferred_Action) -> bool {
	return a.kind == b.kind && a.value == b.value && a.document_id == b.document_id &&
		a.path == b.path && a.workspace_root == b.workspace_root &&
		a.git_kind == b.git_kind && a.git_command == b.git_command &&
		a.git_original_path == b.git_original_path &&
		a.git_generation == b.git_generation &&
		a.workbench_content_kind == b.workbench_content_kind &&
		a.workspace_mutation_kind == b.workspace_mutation_kind &&
		a.source_is_dir == b.source_is_dir && a.discard == b.discard &&
		a.git_untracked == b.git_untracked && a.git_beside == b.git_beside &&
		a.editor_revision == b.editor_revision && a.source_instance_id == b.source_instance_id &&
		a.source_start == b.source_start && a.source_end == b.source_end &&
		a.source_line == b.source_line
}

// frame_defer_if_describing is how a command stays safe to call from anywhere.
// A command that replaces backend state calls it first and returns when it is
// true: the running description still borrows that state, so the command is
// queued with owned copies of its arguments and runs after the frame.
frame_defer_if_describing :: proc(
	app: ^App,
	rt: ^alicorn.Runtime,
	kind: Deferred_Action_Kind,
	value: string = "",
	path: string = "",
	document_id: string = "",
	editor_revision: u64 = 0,
	source_start: u64 = 0,
	source_end: u64 = 0,
	source_line: u64 = 0,
	discard := false,
	source_is_dir := false,
	workspace_root := "",
	workspace_mutation_kind: Workspace_Mutation_Kind = .None,
) -> bool {
	if app == nil || rt == nil || !alicorn.description_is_open(rt) { return false }
	_ = frame_deferred_action_schedule(app, kind, value=value, path=path, document_id=document_id,
		editor_revision=editor_revision, source_start=source_start, source_end=source_end,
		source_line=source_line, discard=discard, source_is_dir=source_is_dir,
		workspace_root=workspace_root, workspace_mutation_kind=workspace_mutation_kind)
	// No invalidation here: a description that asks again each pass would never
	// settle. The drain asks for the next one.
	return true
}

// frame_deferred_action_run runs what was queued, in order. A command scheduled
// while this runs waits for the next frame.
frame_deferred_action_run :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || len(app.frame_deferred) == 0 { return }
	pending := app.frame_deferred
	app.frame_deferred = {}
	defer delete(pending)
	for &action in pending {
		frame_deferred_action_apply(app, rt, &action)
		deferred_action_destroy(&action)
	}
	alicorn.invalidate_root(rt, "Scratchpad ran deferred commands")
}

frame_deferred_actions_clear :: proc(app: ^App) {
	if app == nil { return }
	for &action in app.frame_deferred { deferred_action_destroy(&action) }
	delete(app.frame_deferred)
	app.frame_deferred = {}
}

frame_deferred_action_apply :: proc(app: ^App, rt: ^alicorn.Runtime, action: ^Deferred_Action) {
	#partial switch action.kind {
	case .Select_Document:
		select_document(app, rt, action.value)
	case .Close_Document:
		request_close_document(app, rt, action.value)
	case .Open_Path:
		quick_open_open_path(app, rt, action.value)
	case .Open_File_Reference:
		_ = file_reference_open(app, rt, {path=action.value, line=action.source_line, column=action.source_start})
	case .Save_As_Path:
		save_as_to_path(app, rt, action.value, action.path)
	case .Toggle_Semantic_Fold:
		semantic_zoom_toggle_fold(app, rt, action.document_id, action.editor_revision, action.source_start)
	case .Toggle_Manual_Fold:
		manual_folding_toggle(app, rt, action.document_id, action.source_instance_id, action.editor_revision, action.source_start)
	case .Pinned_Action:
		pinned_apply_deferred(app, rt, action^)
	case .Theme_Select:
		_ = scratchpad_theme_request_select(app, rt, action.value, persist=!app.theme_preview_active)
	case .Theme_Treatment:
		treatment, valid := scratchpad_surface_treatment_parse(action.value)
		if valid { _ = scratchpad_surface_treatment_select(app, rt, treatment, persist=!app.theme_preview_active) }
	case .Theme_Import:
		request_theme_import_dialog(app, rt)
	case .Git_Refresh:
		git_refresh(app)
	case .Git_Select_Commit:
		git_select_commit(app, action.value)
	case .Git_Open_Diff:
		if git_deferred_diff_matches_repository(app, action.document_id) {
			git_open_diff(app, rt, action.git_kind, action.path, action.value,
				untracked=action.git_untracked, beside=action.git_beside)
		}
	case .Workbench_Open_Beside:
		if action.workbench_content_kind == .Terminal {
			scratchpad_terminal_open_beside(app, rt)
		} else {
			git_workbench_open_beside(app, rt, action.workbench_content_kind)
		}
	case .Git_Path_Mutation:
		git_path_mutation(app, action.git_command, action.path, action.git_original_path, action.git_generation)
	case .Git_Commit:
		git_commit(app, action.value)
	case .Close_After_Save:
		close_after_save(app, rt)
	case .Close_With_Discard:
		close_with_discard(app, rt)
	case .Save_Document:
		floating_window_save(app, rt, action.value)
	case .Conflict_Reload:
		editor_resolve_conflict(app, rt, action.value, false)
	case .Conflict_Keep_Mine:
		editor_resolve_conflict(app, rt, action.value, true)
	case .Menu_Command:
		application_menu_command(app, gui.Application_Context(rt), alicorn.Action_ID(action.source_start))
	case .Dispatch_Action:
		dispatch_action(app, rt, action.value)
	case .Drain_Edit_Queue:
		deferred_actions_run(app, rt)
	case .Shutdown_Save_All:
		shutdown_save_all(app, rt)
	case .Find_Replace_Current:
		_ = find_replace_current(app, rt)
	case .Find_Replace_All:
		_ = find_replace_all(app, rt)
	case .Save_As_Confirm:
		if action.source_start == app.save_as_confirmation_token { save_as_confirm_overwrite(app, rt) }
	case .Save_As_Cancel:
		if action.source_start == app.save_as_confirmation_token { save_as_cancel_overwrite(app, rt) }
	case .Workspace_Switch:
		workspace_address_request_switch(app, rt, action.path, action.discard)
	case .Recent_Workspace_Open:
		recent_workspace_open(app, rt, action.path)
	case .Recent_Workspace_Clear:
		recent_workspace_clear(app, rt)
	case .Structural_Navigate:
		segment := bridge.Semantic_View_Segment{
			status="current",
			document_id=action.document_id,
			source_revision=action.editor_revision,
			start_byte=auto_cast action.source_start,
		}
		_ = projection_sidebar_navigate(app, rt, segment, action.discard)
	case .Workspace_Mutation_Submit:
		if action.workspace_mutation_kind == app.workspace_mutation_kind { workspace_mutation_submit(app, rt, action.discard) }
	case .Workspace_Mutation_Save_And_Trash:
		workspace_mutation_save_and_trash(app, rt)
	case .Show_Ignored_Files:
		tree_set_show_ignored_files(app, rt, action.discard)
	case .Tree_Event:
		if action.workspace_root == app.tree_root_path {
			workspace_tree_apply_deferred(app, rt, alikit_tree.Event_Kind(action.source_start), action.path, action.source_is_dir)
		}
	case .Search_Refresh:
		workspace_search_start_query(app, rt, action.discard)
	case .Search_Close_Tab:
		_ = workspace_search_close_tab(app, rt)
	case .Cancel_Close_Prompt:
		clear_close_prompt(app)
		deferred_actions_run(app, rt)
	case .Action:
		if !manual_folding_run_action(app, rt, action.value, action.document_id,
			action.source_instance_id, action.editor_revision) {
			application_menu_command(app, gui.Application_Context(rt), action_id_for(action.value))
		}
	case:
		set_error(app, "Scratchpad received an unsupported deferred frame action.")
	}
}

deferred_actions_clear :: proc(app: ^App) {
	if app == nil { return }
	for index := len(app.deferred_actions)-1; index >= 0; index -= 1 {
		deferred_action_destroy(&app.deferred_actions[index])
	}
	clear(&app.deferred_actions)
}

deferred_actions_run :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if frame_defer_if_describing(app, rt, .Drain_Edit_Queue) { return }
	if app == nil || rt == nil || !app.backend.started || len(app.editor_edits) > 0 || app.dialog_action != "" || app.save_as_confirmation_open {
		return
	}
	if app.close_document_id != "" {
		// A close decision owns the modal until Save & Close or Discard is
		// chosen. Let that decision pass queued work so it cannot deadlock
		// behind actions that the modal itself prevents from running.
		close_action_index := -1
		for action, index in app.deferred_actions {
			if action.kind == .Close_After_Save || action.kind == .Close_With_Discard {
				close_action_index = index
				break
			}
		}
		if close_action_index < 0 { return }
		if close_action_index > 0 {
			close_action := app.deferred_actions[close_action_index]
			for index := close_action_index; index > 0; index -= 1 {
				app.deferred_actions[index] = app.deferred_actions[index-1]
			}
			app.deferred_actions[0] = close_action
		}
	}
	for len(app.deferred_actions) > 0 {
		action := app.deferred_actions[0]
		ordered_remove(&app.deferred_actions, 0)
		#partial switch action.kind {
		case .Action:
			if action.document_id != "" && !document_is_open(&app.backend.state, action.document_id) { deferred_action_destroy(&action); continue }
			if floating := app.floating_window; floating != nil && action.document_id == floating.document_id {
				floating_app, scope := floating_editor_scope_enter(floating, floating.runtime)
				if floating_app != nil { dispatch_action(floating_app, floating.runtime, action.value); floating_editor_scope_leave(floating, floating_app, &scope) }
			} else {
				if action.document_id != "" && document_is_open(&app.backend.state, action.document_id) && action.document_id != app.backend.state.active { select_document(app, rt, action.document_id) }
				dispatch_action(app, rt, action.value)
			}
		case .Save_Document:
			floating_window_save(app, rt, action.value)
		case .Select_Document:
			select_document(app, rt, action.value)
		case .Close_Document:
			request_close_document(app, rt, action.value)
		case .Open_Path:
			if action.disposition != "" {
				response := bridge.backend_command(&app.backend, "open_path", path=action.path, disposition=action.disposition)
				handle_command_result(app, rt, &response)
				bridge.backend_command_result_destroy(&response, context.allocator)
			} else {
				response := bridge.backend_command(&app.backend, "open_path", path=action.path)
				handle_command_result(app, rt, &response)
				bridge.backend_command_result_destroy(&response, context.allocator)
			}
		case .Save_As_Path:
			save_as_to_path(app, rt, action.value, action.path)
		case .Conflict_Reload:
			editor_resolve_conflict_now(app, rt, action.value, false)
		case .Conflict_Keep_Mine:
			editor_resolve_conflict_now(app, rt, action.value, true)
		case .Toggle_Semantic_Fold:
			semantic_zoom_toggle_fold(app, rt, action.document_id, action.editor_revision, action.source_start)
		case .Toggle_Manual_Fold:
			manual_folding_toggle(app, rt, action.document_id, action.source_instance_id, action.editor_revision, action.source_start)
		case .Pinned_Action:
			pinned_apply_deferred(app, rt, action)
		case .Theme_Select:
			_ = scratchpad_theme_request_select(app, rt, action.value, persist=!app.theme_preview_active)
		case .Theme_Treatment:
			treatment, valid := scratchpad_surface_treatment_parse(action.value)
			if valid { _ = scratchpad_surface_treatment_select(app, rt, treatment, persist=!app.theme_preview_active) }
		case .Theme_Import:
			request_theme_import_dialog(app, rt)
		case .Git_Refresh:
			git_refresh(app)
		case .Git_Select_Commit:
			git_select_commit(app, action.value)
		case .Git_Open_Diff:
			if git_deferred_diff_matches_repository(app, action.document_id) {
				git_open_diff(app, rt, action.git_kind, action.path, action.value,
					untracked=action.git_untracked, beside=action.git_beside)
			}
		case .Workbench_Open_Beside:
			if action.workbench_content_kind == .Terminal {
				scratchpad_terminal_open_beside(app, rt)
			} else {
				git_workbench_open_beside(app, rt, action.workbench_content_kind)
			}
		case .Git_Path_Mutation:
			git_path_mutation(app, action.git_command, action.path, action.git_original_path, action.git_generation)
		case .Git_Commit:
			git_commit(app, action.value)
		case .Workspace_Mutation:
			app.workspace_mutation_queued = false
			workspace_mutation_execute(
				app,
				rt,
				action.workspace_mutation_kind,
				action.path,
				action.name,
				action.relative_path,
				action.source_is_dir,
				action.discard,
				action.workspace_root,
			)
		case .Close_After_Save:
			close_after_save(app, rt)
		case .Close_With_Discard:
			close_with_discard(app, rt)
		case .Cancel_Close_Prompt:
			clear_close_prompt(app)
		}
		deferred_action_destroy(&action)
		if app.dialog_action != "" || app.close_document_id != "" || app.save_as_confirmation_open || app.workspace_mutation_kind != .None { break }
	}
}
