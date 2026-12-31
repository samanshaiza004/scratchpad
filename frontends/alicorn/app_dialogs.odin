package main

import "core:fmt"
import "core:strings"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

Shutdown_Intent :: enum {None, Quit_Application}
shutdown_has_uncommitted_work :: proc(app: ^App) -> bool {
	if app == nil { return false }
	if len(app.editor_edits) > 0 { return true }
	for document in app.backend.state.documents { if document.dirty { return true } }
	for view in app.editor_views {
		if view.preedit_active && view.preedit_recoverable { return true }
	}
	return false
}

shutdown_dirty_document_count :: proc(app: ^App) -> int {
	if app == nil { return 0 }
	count := 0
	for document in app.backend.state.documents { if document.dirty { count += 1 } }
	return count
}

shutdown_recoverable_document :: proc(app: ^App) -> string {
	if app == nil { return "" }
	for view in app.editor_views {
		if view.preedit_active && view.preedit_recoverable { return view.document_id }
	}
	return ""
}

shutdown_begin :: proc(app: ^App, intent: Shutdown_Intent) {
	if app == nil || intent == .None { return }
	app.shutdown_intent = intent
	app.shutdown_edit_failed = false
}

application_close_requested :: proc(app: ^App, host: gui.Application_Context) -> alicorn.Hosted_Close_Result {
	rt := gui.runtime_of(host)
	previous_temp := context.temp_allocator
	context.temp_allocator = scratchpad_runtime_scratch_allocator(rt)
	defer context.temp_allocator = previous_temp
	if app == nil || !app.backend.started { return .Allow }
	if app.shutdown_intent != .None { return .Defer }
	if !shutdown_has_uncommitted_work(app) { return .Allow }
	shutdown_begin(app, .Quit_Application)
	return .Defer
}

shutdown_cancel :: proc(app: ^App) {
	if app == nil { return }
	app.shutdown_intent = .None
	app.shutdown_edit_failed = false
}

shutdown_finish :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil { return }
	intent := app.shutdown_intent
	app.shutdown_intent = .None
	app.shutdown_edit_failed = false
	if intent == .Quit_Application {
		gui.quit(gui.Application_Context(rt))
	}
}

shutdown_advance :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || app.shutdown_intent == .None || app.shutdown_edit_failed || len(app.editor_edits) > 0 { return }
	if shutdown_dirty_document_count(app) > 0 || shutdown_recoverable_document(app) != "" { return }
	shutdown_finish(app, rt)
}

shutdown_save_all :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if frame_defer_if_describing(app, rt, .Shutdown_Save_All) { return }
	if app == nil || !app.backend.started || len(app.editor_edits) > 0 { return }
	document_ids := make([dynamic]string, 0, allocator=context.allocator)
	for document in app.backend.state.documents {
		if !document.dirty { continue }
		id, clone_error := strings.clone(document.id, context.allocator)
		if clone_error != nil {
			for owned_id in document_ids { delete(owned_id, context.allocator) }
			delete(document_ids)
			set_error(app, "Could not retain document identities while saving before shutdown.")
			return
		}
		append(&document_ids, id)
	}
	for id in document_ids {
		response := bridge.backend_command(&app.backend, "save_document", document_id=id)
		if !response.ok { handle_command_result(app, rt, &response) }
		ok := response.ok
		bridge.backend_command_result_destroy(&response, context.allocator)
		if !ok {
			for owned_id in document_ids { delete(owned_id, context.allocator) }
			delete(document_ids)
			return
		}
	}
	for owned_id in document_ids { delete(owned_id, context.allocator) }
	delete(document_ids)
	set_error(app, "")
	shutdown_advance(app, rt)
}

shutdown_discard_all :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || len(app.editor_edits) > 0 { return }
	for &view in app.editor_views {
		if view.preedit_active && view.preedit_recoverable {
			editor_preedit_clear(&view)
		}
	}
	shutdown_finish(app, rt)
}

build_shutdown_dialog :: proc(app: ^App, ui: ^gui.UI) {
	if app == nil || ui == nil { return }
	rt := gui.runtime_of(ui)
	if modal, modal_ok := gui.modal_begin(ui, gui.key_string("shutdown-overlay"), gui.layout_style(.Column, grow=1, align=.Center, justify=.Center), backdrop_color=scratchpad_modal_overlay_color(app, ui)); modal_ok {
		defer gui.modal_end(ui, modal)
		dialog, _ := scratchpad_modal_surface_begin(ui, app, gui.key_string("shutdown-dialog"), "shutdown-dialog", gui.layout_style(.Column, width=540, height=FIT, padding=22, gap=10, clip=true))
		defer gui.surface_end(ui, dialog)
		dialog_title(ui, "Save changes before closing Scratchpad?")
		if len(app.editor_edits) > 0 {
			dialog_note(ui, fmt.tprintf("Waiting for %d pending editor change(s) to finish.", len(app.editor_edits)))
		} else {
			dirty_count := shutdown_dirty_document_count(app)
			if dirty_count > 0 {
				dialog_note(ui, fmt.tprintf("%d modified document(s) have unsaved changes.", dirty_count))
			}
			if app.shutdown_edit_failed {
				dialog_note(ui, "An editor change could not be saved. Review the error above or explicitly discard it.")
			}
			recoverable_id := shutdown_recoverable_document(app)
			if recoverable_id != "" {
				if document, found := find_document(&app.backend.state, recoverable_id); found {
					dialog_note(ui, fmt.tprintf("Committed input in %s is waiting to be copied or discarded.", document_title(document.path)))
				} else {
					dialog_note(ui, "Committed input is waiting to be copied or discarded.")
				}
				if gui.row(ui, label="shutdown-recovery-actions", height=scaled(ui, 44), gap=8, align=.End, justify=.End) {
					if gui.button(ui, "Copy Recovery", key="shutdown-copy-recovery", width=135, height=32, text_style=TEXT_CONTROL) {
						_ = editor_copy_recoverable_preedit(app, rt, recoverable_id)
						shutdown_advance(app, rt)
					}
					if gui.button(ui, "Discard Recovery", key="shutdown-discard-recovery", width=145, height=32, text_style=TEXT_CONTROL) {
						_ = editor_discard_recoverable_preedit(app, rt, recoverable_id)
						shutdown_advance(app, rt)
					}
				}
			}
			if dirty_count > 0 {
				if gui.row(ui, label="shutdown-document-actions", height=scaled(ui, 44), gap=8, align=.End, justify=.End) {
					if gui.button(ui, "Save All", key="shutdown-save-all", width=115, height=32, text_style=TEXT_CONTROL, variant=.Primary) {
						shutdown_save_all(app, rt)
					}
					if gui.button(ui, "Discard All", key="shutdown-discard-all", width=115, height=32, text_style=TEXT_CONTROL) {
						shutdown_discard_all(app, rt)
					}
				}
			}
			if app.shutdown_edit_failed && dirty_count == 0 {
				if gui.button(ui, "Close Anyway", key="shutdown-edit-failure-discard", width=135, height=32, text_style=TEXT_CONTROL) {
					shutdown_discard_all(app, rt)
				}
			}
		}
		if gui.row(ui, label="shutdown-cancel-actions", height=scaled(ui, 44), gap=8, align=.End, justify=.End) {
			if gui.button(ui, "Cancel", key="shutdown-cancel", width=90, height=32, text_style=TEXT_CONTROL, variant=.Quiet) {
				shutdown_cancel(app)
			}
			// Without Save All, the first button would be one that loses work.
			if app.shutdown_edit_failed && shutdown_dirty_document_count(app) == 0 { _ = gui.initial_focus(ui) }
		}
	}
}

application_dialog :: proc(app: ^App, host: gui.Application_Context, result: ^alicorn.File_Dialog_Result) {
	rt := gui.runtime_of(host)
	previous_temp := context.temp_allocator
	context.temp_allocator = scratchpad_runtime_scratch_allocator(rt)
	defer context.temp_allocator = previous_temp
	if result == nil { return }
	if result.status == .Error {
		was_theme_import := app.dialog_action == ACTION_THEME_IMPORT
		app.dialog_action = ""
		clear_dialog_document(app)
		set_error(app, result.error)
		if was_theme_import { scratchpad_theme_compile_error_set(app, result.error) }
		deferred_actions_run(app, rt)
		return
	}
	if result.status != .Accepted || len(result.paths) == 0 {
		app.dialog_action = ""
		clear_dialog_document(app)
		deferred_actions_run(app, rt)
		return
	}
	path := result.paths[0]
	if app.dialog_action == ACTION_THEME_IMPORT {
		app.dialog_action = ""
		if !scratchpad_theme_request_import(app, path) {
			message := "Could not queue this theme for validation. Check the file size and local theme limit."
			set_error(app, message)
			scratchpad_theme_compile_error_set(app, message)
		} else {
			set_error(app, "")
		}
		return
	}
	if app.dialog_action == ACTION_FILE_SAVE_AS {
		if len(app.editor_edits) > 0 {
			if !deferred_action_enqueue(app, .Save_As_Path, value=app.dialog_document_id, path=path) {
				set_error(app, "Could not queue the selected Save As destination behind pending edits.")
			}
		} else {
			save_as_to_path(app, rt, app.dialog_document_id, path)
		}
		app.dialog_action = ""
		clear_dialog_document(app)
		deferred_actions_run(app, rt)
		return
	}
	if app.dialog_action == ACTION_WORKSPACE_OPEN {
		app.dialog_action = ""
		clear_dialog_document(app)
		workspace_address_request_switch(app, rt, path, false)
		deferred_actions_run(app, rt)
		return
	}
	if len(app.editor_edits) > 0 {
		if !deferred_action_enqueue(app, .Open_Path, path=path) {
			set_error(app, "Could not queue the selected file behind pending edits.")
		}
	} else {
		open_path, clone_error := strings.clone(path, context.allocator)
		if clone_error != nil {
			set_error(app, "Could not retain the selected file path.")
		} else {
			open_path_from_dialog(app, rt, open_path)
		}
	}
	app.dialog_action = ""
	clear_dialog_document(app)
	deferred_actions_run(app, rt)
}

clear_dialog_document :: proc(app: ^App) {
	if app == nil { return }
	if len(app.dialog_document_id) > 0 { delete(app.dialog_document_id, context.allocator) }
	app.dialog_document_id = ""
}

save_as_to_path :: proc(app: ^App, rt: ^alicorn.Runtime, document_id, path: string) {
	if app == nil || rt == nil || !app.backend.started || document_id == "" || path == "" { return }
	instance_id := save_as_instance(app, document_id)
	response := bridge.backend_command(&app.backend, "save_as_document", document_id=document_id, path=path)
	if !response.ok && response.code == "save_as_destination_exists" && response.save_as_conflict.token != 0 {
		save_as_confirmation_clear(app)
		app.save_as_confirmation_document_id, _ = strings.clone(document_id, context.allocator)
		app.save_as_confirmation_path, _ = strings.clone(response.save_as_conflict.path, context.allocator)
		if app.save_as_confirmation_document_id != "" && app.save_as_confirmation_path != "" {
			app.save_as_confirmation_token = response.save_as_conflict.token
			app.save_as_confirmation_open = true
			set_error(app, "")
		} else {
			save_as_confirmation_clear(app)
			set_error(app, "Could not retain the Save As overwrite confirmation.")
		}
	} else {
		if response.ok { editor_migrate_after_save_as(app, document_id, instance_id) }
		handle_command_result(app, rt, &response)
	}
	bridge.backend_command_result_destroy(&response, context.allocator)
}

save_as_confirm_overwrite :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app != nil && frame_defer_if_describing(app, rt, .Save_As_Confirm, source_start=app.save_as_confirmation_token) { return }
	if app == nil || rt == nil || !app.save_as_confirmation_open || app.save_as_confirmation_token == 0 { return }
	instance_id := save_as_instance(app, app.save_as_confirmation_document_id)
	response := bridge.backend_command(
		&app.backend, "confirm_save_as",
		document_id=app.save_as_confirmation_document_id,
		save_as_token=app.save_as_confirmation_token,
	)
	if response.ok { editor_migrate_after_save_as(app, app.save_as_confirmation_document_id, instance_id) }
	save_as_confirmation_clear(app)
	handle_command_result(app, rt, &response)
	bridge.backend_command_result_destroy(&response, context.allocator)
	deferred_actions_run(app, rt)
}

save_as_cancel_overwrite :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app != nil && frame_defer_if_describing(app, rt, .Save_As_Cancel, source_start=app.save_as_confirmation_token) { return }
	if app == nil || rt == nil || !app.save_as_confirmation_open { return }
	response := bridge.backend_command(
		&app.backend, "cancel_save_as",
		document_id=app.save_as_confirmation_document_id,
		save_as_token=app.save_as_confirmation_token,
		read_latest_after=false,
	)
	bridge.backend_command_result_destroy(&response, context.allocator)
	save_as_confirmation_clear(app)
	deferred_actions_run(app, rt)
}

save_as_confirmation_clear :: proc(app: ^App) {
	if app == nil { return }
	if len(app.save_as_confirmation_document_id) > 0 { delete(app.save_as_confirmation_document_id, context.allocator) }
	if len(app.save_as_confirmation_path) > 0 { delete(app.save_as_confirmation_path, context.allocator) }
	app.save_as_confirmation_document_id = ""
	app.save_as_confirmation_path = ""
	app.save_as_confirmation_token = 0
	app.save_as_confirmation_open = false
}

// save_as_instance is the document's identity while it is open, which Save As
// leaves alone although it changes the document's id.
save_as_instance :: proc(app: ^App, document_id: string) -> u64 {
	document, found := find_document(&app.backend.state, document_id)
	return document.instance_id if found else 0
}

editor_migrate_after_save_as :: proc(app: ^App, old_id: string, instance_id: u64) {
	if app == nil || old_id == "" || instance_id == 0 { return }
	// The person may have moved to another document while the panel was open, so
	// the active document is not necessarily the one that was saved.
	for document in app.backend.state.documents {
		if document.instance_id != instance_id { continue }
		if document.id != old_id { editor_document_rekey(app, old_id, document) }
		return
	}
}

// editor_document_rekey moves what the interface keeps for a document to its new
// id, after Save As or a rename. The document stays the same one: it keeps its
// tab, its view and the keyboard focus.
editor_document_rekey :: proc(app: ^App, old_id: string, document: bridge.State_Document) {
	if app == nil || old_id == "" || document.id == "" { return }
	if index := editor_view_find(app.editor_views[:], old_id); index >= 0 {
		if app.workbench_model_ready && !app_workbench_view_resource_rekey(
			app, app.editor_views[index].view_id, document.id, document.instance_id,
		) {
			set_error(app, "The document's new name could not be given to its tab.")
		}
		editor_document_id_replace(&app.editor_views[index].document_id, document.id)
	}
	if app.floating_window != nil && app.floating_window.document_id == old_id {
		editor_document_id_replace(&app.floating_window.document_id, document.id)
	}
	if app.editor_presented_document_id == old_id {
		editor_document_id_replace(&app.editor_presented_document_id, document.id)
	}
	if app.editor_window_ready && app.editor_window.document_id == old_id {
		editor_window_destroy(&app.editor_window)
		app.editor_window_ready = false
		app.editor_request_generation += 1
		editor_window_rejection_clear(app)
	}
}

editor_document_id_replace :: proc(id: ^string, new_id: string) {
	copy, err := strings.clone(new_id, context.allocator)
	if err != nil { return }
	delete(id^, context.allocator)
	id^ = copy
}

open_path_from_dialog :: proc(app: ^App, rt: ^alicorn.Runtime, path: string) {
	defer delete(path, context.allocator)
	if app.workspace_search_mode && !workspace_search_deactivate(app, rt) {
		set_error(app, "Finish the current Search edit before opening another file.")
		return
	}
	if action, found := find_action(&app.backend.state, app.dialog_action); found {
		cause := alicorn.cause_begin(rt, .Application, "native file dialog selection", action_id_for(action.id))
		alicorn.trace_action(rt, action_id_for(action.id), action.title)
		response := bridge.backend_command(&app.backend, "open_path", path=path)
		handle_command_result(app, rt, &response)
		bridge.backend_command_result_destroy(&response, context.allocator)
		alicorn.cause_end(rt, cause)
	} else {
		set_error(app, "The file dialog completed without a matching Scratchpad action.")
	}
}

request_file_dialog :: proc(app: ^App, rt: ^alicorn.Runtime, kind: alicorn.File_Dialog_Kind, title: string) {
	app.dialog_sequence += 1
	app.dialog_action = ACTION_WORKSPACE_OPEN
	location := app.backend.state.workspace_root
	if kind == .Open_File { app.dialog_action = ACTION_FILE_OPEN }
	if kind == .Save_File {
		app.dialog_action = ACTION_FILE_SAVE_AS
		clear_dialog_document(app)
		copy, clone_error := strings.clone(app.backend.state.active, context.allocator)
		if clone_error != nil {
			app.dialog_action = ""
			set_error(app, "Could not retain the active document for Save As.")
			return
		}
		app.dialog_document_id = copy
		// Start beside the document, with its name filled in.
		if document, found := find_document(&app.backend.state, copy); found && document.path != "" { location = document.path }
	}
	request := alicorn.File_Dialog_Request{
		id=alicorn.Dialog_ID(app.dialog_sequence),
		kind=kind,
		title=title,
		initial_location=location,
		allow_many=false,
	}
	if !gui.open_file_dialog(gui.Application_Context(rt), request) {
		app.dialog_action = ""
		clear_dialog_document(app)
		set_error(app, "The native file dialog could not be opened.")
		deferred_actions_run(app, rt)
	}
}

request_theme_import_dialog :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || rt == nil { return }
	app.dialog_sequence += 1
	app.dialog_action = ACTION_THEME_IMPORT
	request := alicorn.File_Dialog_Request{
		id=alicorn.Dialog_ID(app.dialog_sequence),
		kind=.Open_File,
		title="Import Color Theme",
		initial_location=app.theme_directory,
		allow_many=false,
	}
	if !gui.open_file_dialog(gui.Application_Context(rt), request) {
		app.dialog_action = ""
		message := "The native theme import dialog could not be opened."
		set_error(app, message)
		scratchpad_theme_compile_error_set(app, message)
	}
}

request_close_document :: proc(app: ^App, rt: ^alicorn.Runtime, document_id: string) {
	if frame_defer_if_describing(app, rt, .Close_Document, value=document_id) { return }
	if document_id == "" { return }
	if editor_document_has_recoverable_preedit(app, document_id) {
		if app.close_document_id != document_id {
			clear_close_prompt(app)
			app.close_document_id, _ = strings.clone(document_id, context.allocator)
		}
		set_error(app, "Copy or explicitly discard the committed IME recovery text before closing this document.")
		return
	}
	if len(app.editor_edits) > 0 {
		if !deferred_action_enqueue(app, .Close_Document, value=document_id) {
			set_error(app, "Could not queue the document close behind pending edits.")
		}
		return
	}
	response := bridge.backend_command(&app.backend, "close_document", document_id=document_id)
	handle_command_result(app, rt, &response)
	bridge.backend_command_result_destroy(&response, context.allocator)
}

close_after_save :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if editor_document_has_recoverable_preedit(app, app.close_document_id) {
		set_error(app, "Copy the committed IME recovery text with Edit > Copy before closing this document.")
		return
	}
	if len(app.editor_edits) > 0 {
		if !deferred_action_enqueue(app, .Close_After_Save) {
			set_error(app, "Could not queue save-and-close behind pending edits.")
		}
		return
	}
	document_id, clone_err := strings.clone(app.close_document_id, context.allocator)
	if clone_err != nil { set_error(app, "Could not retain the pending document identity."); return }
	saved := bridge.backend_command(&app.backend, "save_document", document_id=document_id)
	if !saved.ok {
		handle_command_result(app, rt, &saved)
		bridge.backend_command_result_destroy(&saved, context.allocator)
		delete(document_id, context.allocator)
		return
	}
	bridge.backend_command_result_destroy(&saved, context.allocator)
	closed := bridge.backend_command(&app.backend, "close_document", document_id=document_id)
	handle_command_result(app, rt, &closed)
	bridge.backend_command_result_destroy(&closed, context.allocator)
	delete(document_id, context.allocator)
	deferred_actions_run(app, rt)
}

close_with_discard :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if editor_document_has_recoverable_preedit(app, app.close_document_id) {
		set_error(app, "Copy the committed IME recovery text with Edit > Copy before closing this document.")
		return
	}
	if len(app.editor_edits) > 0 {
		if !deferred_action_enqueue(app, .Close_With_Discard) {
			set_error(app, "Could not queue discard-and-close behind pending edits.")
		}
		return
	}
	response := bridge.backend_command(&app.backend, "close_document", document_id=app.close_document_id, discard=true)
	handle_command_result(app, rt, &response)
	bridge.backend_command_result_destroy(&response, context.allocator)
	deferred_actions_run(app, rt)
}

clear_close_prompt :: proc(app: ^App) {
	if app == nil { return }
	if len(app.close_document_id) > 0 { delete(app.close_document_id, context.allocator) }
	app.close_document_id = ""
}
