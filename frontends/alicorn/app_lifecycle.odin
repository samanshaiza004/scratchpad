package main

import "core:fmt"
import "core:strings"
import odin_runtime "base:runtime"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import theme "alicorn:theme"
import alikit "alikit:command_palette"
import bridge "./bridge"

// Backend start and stop, host callbacks, wakes and error notices.

start_backend :: proc(app: ^App) {
	if app == nil { return }
	loaded, load_error := bridge.backend_load(&app.backend, app.backend_library)
	if !loaded { set_startup_error(app, load_error); return }
	started, start_error := bridge.backend_start(&app.backend, app.workspace_path, app.waker.wake, app.waker.data)
	if !started { set_startup_error(app, start_error) } else {
		lane_started := bridge.visible_window_lane_start(
			&app.visible_window_lane,
			&app.backend,
			app.waker.wake,
			app.waker.data,
		)
		if !lane_started {
			_, _ = bridge.backend_stop(&app.backend)
			set_startup_error(app, "Could not start the bounded document-window worker.")
			return
		}
		edit_lane_started := bridge.editor_edit_lane_start(
			&app.editor_edit_lane,
			&app.backend,
			app.waker.wake,
			app.waker.data,
		)
		if !edit_lane_started {
			_ = bridge.visible_window_lane_stop(&app.visible_window_lane)
			_, _ = bridge.backend_stop(&app.backend)
			set_startup_error(app, "Could not start the serial editor edit worker.")
			return
		}
		quick_open_lane_started := bridge.workspace_files_lane_start(
			&app.quick_open.lane,
			&app.backend,
			app.waker.wake,
			app.waker.data,
		)
		if !quick_open_lane_started {
			_ = bridge.editor_edit_lane_stop(&app.editor_edit_lane)
			_ = bridge.visible_window_lane_stop(&app.visible_window_lane)
			_, _ = bridge.backend_stop(&app.backend)
			set_startup_error(app, "Could not start the asynchronous Quick Open file index worker.")
			return
		}
		workspace_browse_lane_started := bridge.workspace_browse_lane_start(
			&app.workspace_browse_lane,
			&app.backend,
			app.waker.wake,
			app.waker.data,
		)
		if !workspace_browse_lane_started {
			_ = bridge.workspace_files_lane_stop(&app.quick_open.lane)
			_ = bridge.editor_edit_lane_stop(&app.editor_edit_lane)
			_ = bridge.visible_window_lane_stop(&app.visible_window_lane)
			_, _ = bridge.backend_stop(&app.backend)
			set_startup_error(app, "Could not start the workspace address directory browser.")
			return
		}
		accessibility_lane_started := accessibility_source_lane_start(
			&app.accessibility_source_lane,
			&app.backend,
			app.waker.wake,
			app.waker.data,
		)
		if !accessibility_lane_started {
			_ = bridge.workspace_browse_lane_stop(&app.workspace_browse_lane)
			_ = bridge.workspace_files_lane_stop(&app.quick_open.lane)
			_ = bridge.editor_edit_lane_stop(&app.editor_edit_lane)
			_ = bridge.visible_window_lane_stop(&app.visible_window_lane)
			_, _ = bridge.backend_stop(&app.backend)
			set_startup_error(app, "Could not start the active-document accessibility source worker.")
			return
		}
	app.recovery_notice_dismissed = false
		set_error(app, "")
		tree_sync_workspace(app)
		if app.appearance_fixture_workbench && app.backend.state.has_workspace {
			// Exercise the real editor, title-bar tab and status strip in captures.
			opened := bridge.backend_command(&app.backend, "open_path", path=fmt.tprintf("%s/caliber.config.json", app.backend.state.workspace_root))
			if !opened.ok { set_error(app, opened.message) }
			bridge.backend_command_result_destroy(&opened, context.allocator)
		}
	}
}

stop_backend :: proc(app: ^App) -> (stopped: bool, message: string) {
	if app == nil { return false, "application state is unavailable" }
	if !image_preview_lane_stop(&app.image_preview_lane) { return false, "Image preview worker did not stop cleanly" }
	if !bridge.workspace_files_lane_stop(&app.quick_open.lane) {
		return false, "Quick Open file index worker did not join cleanly"
	}
	if !bridge.workspace_browse_lane_stop(&app.workspace_browse_lane) {
		return false, "workspace address directory browser did not join cleanly"
	}
	if !bridge.visible_window_lane_stop(&app.visible_window_lane) {
		return false, "visible-window worker did not join cleanly"
	}
	if !accessibility_source_lane_stop(&app.accessibility_source_lane) {
		return false, "accessibility source worker did not join cleanly"
	}
	if !editor_flush_pending_edits(app) {
		return false, "pending editor edits did not drain cleanly"
	}
	if !bridge.editor_edit_lane_stop(&app.editor_edit_lane) {
		return false, "editor edit worker did not join cleanly"
	}
	_, _, _ = bridge.backend_consume_wake(&app.backend)
	session_ui_capture(app, app.session_ui_runtime)
	documents := make([dynamic]bridge.Backend_Stop_Session_Document, 0, len(app.editor_views), allocator=context.temp_allocator)
	defer delete(documents)
	for &view in app.editor_views {
		if view.document_id == "" { continue }
		// With several views of a document, the one it is edited in speaks for it.
		if shown, found := app_workbench_document_view(app, view.document_id); found && u64(shown.id) != view.view_id { continue }
		append(&documents, bridge.Backend_Stop_Session_Document{
			id=view.document_id,
			anchor=int(view.selection_anchor),
			cursor=int(view.caret_byte),
			affinity=u8(view.caret_affinity),
			scroll_x=view.scroll_x,
			scroll_y=semantic_zoom_session_scroll(&view),
		})
	}
	session := bridge.Backend_Stop_Session{
		ui=app.session_ui,
		workbench=session_workbench_capture(app, context.temp_allocator),
		active=app.backend.state.active,
		sidebar_width=app.workspace_sidebar_width,
		pinned_pane_width=app.pinned_pane_width,
		documents=documents[:],
	}
	return bridge.backend_stop(&app.backend, session=&session)
}

application_start :: proc(app: ^App, host: gui.Application_Context) {
	waker := gui.waker(host)
	app.waker = waker
	app.theme_compiler.waker = waker
	start_backend(app)
	if app.selected_theme_id == SCRATCHPAD_THEME_BUILTIN_MOCHA {
		if !scratchpad_theme_compile_mocha_request(app) || !scratchpad_theme_pending_set(app, app.selected_theme_id) {
			scratchpad_theme_compiler_invalidate(&app.theme_compiler)
			scratchpad_theme_preference_fallback(app, "The saved theme could not be queued; Warm was restored.")
		}
	} else if strings.has_prefix(app.selected_theme_id, "user:") {
		if !scratchpad_theme_compile_installed_request(app, app.selected_theme_id) || !scratchpad_theme_pending_set(app, app.selected_theme_id) {
			scratchpad_theme_compiler_invalidate(&app.theme_compiler)
			scratchpad_theme_preference_fallback(app, "The selected theme is missing or could not be queued; Warm was restored.")
		}
	}
	if app.backend.started && app.live_theme.path != "" {
		scratchpad_live_theme_start(&app.live_theme, waker)
	}
	if app.appearance_fixture_workbench {
		// One fixture-only deadline lets document loading settle before the host
		// captures at one second. It adds no periodic wake to ordinary operation.
		_ = gui.schedule_after(host, .Opportunistic, 1_200_000_000)
	}
}

// The wake diagnostic fingerprint covers only the compact presentation
// readiness metadata consumed by the editor description. It deliberately
// avoids hashing source bytes or projection payloads.
application_projection_diagnostic_signature :: proc(state: ^bridge.State_Envelope) -> u64 {
	if state == nil { return 0 }
	hash := u64(14695981039346656037)
	prime := u64(1099511628211)
	hash = (hash ~ u64(len(state.documents))) * prime
	for document in state.documents {
		hash = (hash ~ u64(len(document.id))) * prime
		for index in 0..<len(document.id) {
			hash = (hash ~ u64(document.id[index])) * prime
		}
		hash = (hash ~ document.presentation_revision) * prime
		ready := u64(0)
		if document.presentation_ready { ready = 1 }
		hash = (hash ~ ready) * prime
	}
	return hash
}

application_selection_diagnostic_revision_advance :: proc(app: ^App) {
	if app == nil { return }
	if app.selection_diagnostic_revision < 0xFFFF_FFFF_FFFF_FFFF {
		app.selection_diagnostic_revision += 1
	}
}

application_wake :: proc(app: ^App, host: gui.Application_Context) {
	rt := gui.runtime_of(host)
	previous_temp := context.temp_allocator
	context.temp_allocator = scratchpad_runtime_scratch_allocator(rt)
	defer context.temp_allocator = previous_temp
	for state in app.terminals { if terminal_snapshot_adopt(state) { alicorn.invalidate_root(rt, "Terminal output") } }
	if !app.backend.started { return }
	app.smoke_wake_observed = true
	if candidate, found := scratchpad_theme_compiler_take(&app.theme_compiler); found {
		app.theme_compile_pending = false
		if candidate.valid {
			if candidate.install && !scratchpad_theme_install_candidate(app, &candidate) {
				message := "The theme compiled, but Scratchpad could not install it in the local theme folder."
				set_error(app, message)
				scratchpad_theme_compile_error_set(app, message)
			} else if scratchpad_theme_candidate_apply(app, rt, &candidate) {
				scratchpad_theme_compile_error_set(app, "")
				if !app.theme_preview_active { scratchpad_preferences_save(app) }
				if app.theme_preview_restore_pending {
					app.theme_preview_restore_pending = false
					settings_surface_close(app, accept_preview=true)
				}
			} else {
				message := "Alicorn could not safely apply the selected theme to every open window."
				set_error(app, message)
				scratchpad_theme_compile_error_set(app, message)
				if !app.custom_theme_ready && candidate.id == app.theme_compile_requested_id {
					scratchpad_theme_preference_fallback(app, "The saved theme could not be applied; Warm was restored.")
				}
			}
		} else {
			set_error(app, candidate.diagnostic)
			scratchpad_theme_compile_error_set(app, candidate.diagnostic)
			if !app.custom_theme_ready && app.selected_theme_id == candidate.id {
				scratchpad_theme_preference_fallback(app, "The saved theme could not be loaded; Warm was restored.")
			}
			if app.theme_preview_restore_pending {
				app.theme_preview_restore_pending = false
				app.theme_preview_active = false
				set_error(app, "The previous theme could not be restored; Scratchpad kept the last valid appearance.")
				settings_surface_close(app, accept_preview=false)
			}
		}
		if len(app.theme_compile_requested_id) > 0 { delete(app.theme_compile_requested_id, context.allocator) }
		app.theme_compile_requested_id = ""
		scratchpad_theme_candidate_destroy(&candidate, odin_runtime.heap_allocator())
	}
	if app.live_theme.path != "" {
		scratchpad_live_theme_adopt(&app.live_theme)
		_ = scratchpad_live_theme_apply(
			app, rt, &app.live_theme_applied_theme_id,
			&app.live_theme_applied_signature, "primary",
		)
		if floating := app.floating_window; floating != nil && floating.runtime != nil {
			floating_app, floating_scope := floating_editor_scope_enter(floating, floating.runtime)
			if floating_app != nil {
				_ = scratchpad_live_theme_apply(
					floating_app, floating.runtime, &floating.live_theme_applied_theme_id,
					&floating.live_theme_applied_signature, "secondary",
				)
				floating_editor_scope_leave(floating, floating_app, &floating_scope)
			}
		}
	}
	if !bridge.editor_edit_lane_is_active(&app.editor_edit_lane) {
		application_scope: alicorn.Application_Mutation_Scope
		projection_scope: alicorn.Application_Mutation_Scope
		before_application_revision := u64(0)
		before_publication_revision := u64(0)
		before_projection_signature := u64(0)
		when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED {
			before_application_revision = app.backend.state.application_rev
			before_publication_revision = app.backend.state.revision
			before_projection_signature = application_projection_diagnostic_signature(&app.backend.state)
		}
		changed, ok, message := bridge.backend_consume_wake(&app.backend)
		if !ok { set_error(app, message); return }
		if changed {
			when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED {
				if before_application_revision != app.backend.state.application_rev {
					application_scope = alicorn.application_mutation_begin(
						rt, "backend document-state adoption", .Description,
						before_application_revision, "Caliber state publication adopted by the frontend",
					)
				}
				after_projection_signature := application_projection_diagnostic_signature(&app.backend.state)
				if before_projection_signature != after_projection_signature {
					projection_scope = alicorn.application_mutation_begin(
						rt, "derived editor projection adoption", .Description,
						before_publication_revision, "document presentation metadata changed",
					)
				}
			}
			editor_capture_source_anchor_before_publication(app, rt)
			editor_panes_before_publication(app, rt)
			if floating := app.floating_window; floating != nil {
				floating_app, floating_scope := floating_editor_scope_enter(floating, floating.runtime)
				if floating_app != nil {
					editor_capture_source_anchor_before_publication(floating_app, floating.runtime)
					editor_window_rejection_clear(floating_app)
					floating_editor_scope_leave(floating, floating_app, &floating_scope)
				}
			}
			sync_runtime_actions(app, rt)
			sync_menu_states(app, rt)
			tree_sync_workspace(app, rt)
			editor_views_prune(app)
			editor_window_rejection_clear(app)
			when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED {
				alicorn.application_mutation_end(rt, &projection_scope, app.backend.state.revision)
				alicorn.application_mutation_end(rt, &application_scope, app.backend.state.application_rev)
			}
		}
	}
	image_preview_take_completion(app, rt)
	_ = workspace_search_sync_wake(app)
	quick_open_take_completion(app)
	workspace_address_take_completion(app)
	if floating := app.floating_window; floating != nil && !document_is_open(&app.backend.state, floating.document_id) {
		floating.return_to_tabs = false
		gui.close_window(gui.Application_Context(rt))
	}
	application_visible_window_wake(app, rt, &app.visible_window_lane)
	if floating := app.floating_window; floating != nil && floating.visible_window_lane.thread != nil {
		floating_app, floating_scope := floating_editor_scope_enter(floating, floating.runtime)
		if floating_app != nil {
			application_visible_window_wake(floating_app, floating.runtime, &floating.visible_window_lane)
			editor_accessibility_take_completion(floating_app)
			editor_accessibility_requests_drain(floating_app, floating.runtime)
			floating_editor_scope_leave(floating, floating_app, &floating_scope)
		}
	}
	edit_result, edit_found := bridge.editor_edit_lane_take(&app.editor_edit_lane)
	if edit_found {
		floating := app.floating_window
		if floating != nil && len(app.editor_edits) > 0 && app.editor_edits[0].document_id == floating.document_id {
			floating_app, floating_scope := floating_editor_scope_enter(floating, floating.runtime)
			if floating_app != nil {
				editor_handle_edit_result(floating_app, floating.runtime, &edit_result, run_deferred=false)
				floating_editor_scope_leave(floating, floating_app, &floating_scope)
				sync_runtime_actions(app, rt)
				sync_menu_states(app, rt)
				if len(app.editor_edits) == 0 { deferred_actions_run(app, rt) }
			}
		} else { editor_handle_edit_result(app, rt, &edit_result) }
		bridge.editor_edit_lane_result_destroy(&edit_result, app.editor_edit_lane.allocator)
	}
	editor_accessibility_take_completion(app)
	editor_accessibility_requests_drain(app, rt)
	shutdown_advance(app, rt)
}

application_scheduled_wake :: proc(app: ^App, host: gui.Application_Context, class: alicorn.Scheduled_Wake_Class) {
	rt := gui.runtime_of(host)
	previous_temp := context.temp_allocator
	context.temp_allocator = scratchpad_runtime_scratch_allocator(rt)
	defer context.temp_allocator = previous_temp
	if app != nil { scene_fixture_scheduled_wake(app, rt) }
	if class != .Frequent { return }
	if app == nil || !app.backend.started { return }
	if app.pinned.editing {
		if view_index := editor_view_find(app.editor_views[:], app.pinned.edit_document_id); view_index >= 0 {
			view := &app.editor_views[view_index]
			if view.dragging_selection && view.drag_pointer_valid {
				_ = editor_update_pinned_pointer_selection(app, rt, view)
				return
			}
		}
		editor_schedule_selection_autoscroll(app, rt, false)
		return
	}
	if document, found := find_document(&app.backend.state, app.backend.state.active); found {
		if view_index := editor_view_find(app.editor_views[:], document.id); view_index >= 0 {
			view := &app.editor_views[view_index]
			if view.dragging_selection && view.drag_pointer_valid {
				_ = editor_update_pointer_selection(app, rt, view)
				return
			}
		}
	}
	editor_schedule_selection_autoscroll(app, rt, false)
}

set_error :: proc(app: ^App, message: string) {
	if app == nil || app.error_message == message { return }
	if len(app.error_message) > 0 { delete(app.error_message, context.allocator) }
	app.error_message = ""
	if len(message) > 0 { app.error_message, _ = strings.clone(message, context.allocator) }
	// An error can be the only result of input that nothing handled, or of work
	// that runs after a frame.
	if app.primary_runtime != nil { alicorn.invalidate_root(app.primary_runtime, "Scratchpad error message changed") }
}

set_startup_error :: proc(app: ^App, message: string) {
	scratchpad_consumer_startup_error(message)
	set_error(app, message)
}

application_stop :: proc(app: ^App) {
	scratchpad_theme_compiler_stop(&app.theme_compiler)
	scratchpad_live_theme_stop(&app.live_theme)
	editor_row_trace_finish(&app.editor_row_trace)
	if len(app.smoke_session_mode) > 0 {
		app.smoke_session_passed = smoke_session_validate(app)
	}
	pinned_destroy(&app.pinned)
	projection_sidebar_destroy(app)
	find_text_history_destroy(&app.find_query_edit_history)
	find_text_history_destroy(&app.find_replace_edit_history)
	image_preview_views_destroy(app)
	if len(app.image_preview_document_id) > 0 { delete(app.image_preview_document_id, context.allocator) }
	if len(app.image_preview_error) > 0 { delete(app.image_preview_error, context.allocator) }
	delete(app.retired_brand_marks)
	app.retired_brand_marks = {}
	if app.backend.started {
		stopped, message := stop_backend(app)
		app.smoke_shutdown = stopped && !app.backend.started && app.backend.waiter.thread == nil && app.backend.state_leases == 0 && app.backend.resource_leases == 0 && app.visible_window_lane.thread == nil && app.editor_edit_lane.thread == nil && app.quick_open.lane.thread == nil && app.workspace_browse_lane.thread == nil && app.accessibility_source_lane.thread == nil && app.image_preview_lane.thread == nil
		if !stopped { fmt.eprintln("Scratchpad backend shutdown error:", message) }
	} else {
		app.smoke_shutdown = true
	}
	file_reference_reveal_clear(app)
	// The saved session names the terminals, so they go after it is written.
	scratchpad_terminals_destroy(app)
	editor_accessibility_projection_destroy(&app.accessibility_projection)
	if len(app.accessibility_source_error) > 0 { delete(app.accessibility_source_error, context.allocator) }
	if len(app.accessibility_source_error_document_id) > 0 { delete(app.accessibility_source_error_document_id, context.allocator) }
	app.accessibility_source_error = ""
	app.accessibility_source_error_document_id = ""
	app.accessibility_source_error_instance_id = 0
	app.accessibility_source_error_revision = 0
	tree_clear_directories(app)
	if len(app.tree_root_path) > 0 { delete(app.tree_root_path, context.allocator) }
	app.tree_root_path = ""
	delete(app.session_ui.tree_path, context.allocator)
	tree_clear_focused_path(app)
	app.tree_scroll_owner = 0
	if len(app.workbench_last_active_document_id) > 0 {
		delete(app.workbench_last_active_document_id, app.workbench_model.allocator)
	}
	app.workbench_last_active_document_id = ""
	editor_panes_destroy(app)
	workbench_layout_history_destroy(&app.workbench_layouts)
	for &layout in app.workbench_arrangements { workbench_layout_destroy(&layout) }
	editor_window_destroy(&app.editor_window)
	editor_views_destroy(&app.editor_views)
	workbench_model_destroy(&app.workbench_model)
	app.workbench_model_ready = false
	delete(app.editor_row_targets)
	app.editor_row_targets = {}
	for index := len(app.editor_edits)-1; index >= 0; index -= 1 { editor_remove_edit(app, index) }
	delete(app.editor_edits)
	app.editor_edits = {}
	deferred_actions_clear(app)
	delete(app.deferred_actions)
	app.deferred_actions = {}
	frame_deferred_actions_clear(app)
	if len(app.editor_presented_document_id) > 0 { delete(app.editor_presented_document_id, context.allocator) }
	app.editor_presented_document_id = ""
	if len(app.editor_window_error) > 0 { delete(app.editor_window_error, context.allocator) }
	app.editor_window_error = ""
	editor_window_rejection_clear(app)
	workspace_mutation_clear(app)
	workspace_context_menu_clear(app)
	find_presentation_destroy(&app.find_presentation, context.allocator)
	workspace_search_view_destroy(&app.workspace_search_view, app.workspace_search_view.allocator)
	workspace_search_edit_clear(app)
	delete(app.workspace_search_pointer_targets)
	app.workspace_search_pointer_targets = {}
	gui.text_buffer_destroy(&app.git.commit.message)
	if len(app.git.commit.submitted) > 0 { delete(app.git.commit.submitted, context.allocator) }
	if len(app.git.history.selected_commit) > 0 { delete(app.git.history.selected_commit, context.allocator) }
	if len(app.git.repository_root) > 0 { delete(app.git.repository_root, context.allocator) }
	gui.text_buffer_destroy(&app.git.history.filter)
	if len(app.git.history.graph.filter) > 0 { delete(app.git.history.graph.filter, context.allocator) }
	if len(app.git.diff.text) > 0 { delete(app.git.diff.text, context.allocator) }
	delete(app.git.diff.lines)
	delete(app.git.diff.hunks)
	app.git.commit.submitted = ""
	app.git.history.selected_commit = ""
	app.git.repository_root = ""
	app.git.history.graph.filter = ""
	app.git.diff.text = ""
	app.git.diff.lines = {}
	app.git.diff.hunks = {}
	app.git.diff.scroll_node = 0
	app.git.diff.content_width = 0
	app.workspace_search_context_menu_open = false
	app.workspace_search_context_generation = 0
	app.workspace_search_context_projection_key = 0
	workspace_search_restore_selection_clear(app)
	find_discard_saved_selection(app)
	alicorn.text_field_buffer_destroy(&app.find_query)
	gui.text_buffer_destroy(&app.find_replace_text)
	find_set_message(&app.find_replace_message, "")
	find_set_message(&app.find_error, "")
	alikit.destroy(&app.command_palette_component)
	quick_open_destroy(app)
	workspace_address_browse_clear(app)
	workspace_address_confirmation_clear(app)
	gui.text_buffer_destroy(&app.workspace_address_query)
	find_set_message(&app.workspace_address_error, "")
	scratchpad_editor_font_destroy(app)
	gui.text_buffer_destroy(&app.workspace_search_query)
	gui.text_buffer_destroy(&app.symbol_picker_query)
	find_set_message(&app.workspace_search_started_query, "")
	find_set_message(&app.workspace_search_started_root, "")
	find_set_message(&app.workspace_search_error, "")
	if len(app.theme_preferences_directory) > 0 { delete(app.theme_preferences_directory, context.allocator) }
	if len(app.theme_preferences_path) > 0 { delete(app.theme_preferences_path, context.allocator) }
	if len(app.theme_directory) > 0 { delete(app.theme_directory, context.allocator) }
	scratchpad_theme_selection_destroy(app)
	if len(app.theme_compile_requested_id) > 0 { delete(app.theme_compile_requested_id, context.allocator) }
	if len(app.theme_compile_error) > 0 { delete(app.theme_compile_error, context.allocator) }
	if len(app.theme_preview_original_id) > 0 { delete(app.theme_preview_original_id, context.allocator) }
	if len(app.theme_preview_original_name) > 0 { delete(app.theme_preview_original_name, context.allocator) }
	alicorn.text_field_buffer_destroy(&app.theme_customize_name)
	alicorn.text_field_buffer_destroy(&app.theme_customize_hex)
	scratchpad_theme_catalog_clear(app)
	if app.custom_theme_ready { theme.theme_runtime_style_theme_destroy(&app.custom_theme_style, odin_runtime.heap_allocator()) }
	app.theme_preferences_directory = ""
	app.theme_preferences_path = ""
	app.theme_directory = ""
}
