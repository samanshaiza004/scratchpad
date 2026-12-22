package main

import "core:fmt"
import "core:strings"
import alicorn "alicorn:runtime"
import bridge "./bridge"

// Adopting source windows the backend publishes.

editor_window_request_is_rejected :: proc(app: ^App, request: bridge.Visible_Window_Request) -> bool {
	return app != nil && app.editor_window_request_rejected &&
	       bridge.visible_window_request_equal(app.editor_window_rejected_request, request)
}

editor_window_rejection_clear :: proc(app: ^App) {
	if app == nil { return }
	if len(app.editor_window_rejected_request.document_id) > 0 {
		delete(app.editor_window_rejected_request.document_id, context.allocator)
	}
	app.editor_window_rejected_request = {}
	app.editor_window_request_rejected = false
}

editor_window_rejection_set :: proc(app: ^App, request: bridge.Visible_Window_Request) -> bool {
	if app == nil { return false }
	owned_document_id, clone_error := strings.clone(request.document_id, context.allocator)
	if clone_error != nil { return false }
	editor_window_rejection_clear(app)
	app.editor_window_rejected_request = request
	app.editor_window_rejected_request.document_id = owned_document_id
	app.editor_window_request_rejected = true
	return true
}

editor_metadata_result_should_suppress_retry :: proc(
	request: bridge.Visible_Window_Request,
	document: bridge.State_Document,
	window: bridge.Visible_Window,
) -> bool {
	return request.include_presentation &&
	       (request.document_instance_id == 0 || request.document_instance_id == document.instance_id) &&
	       request.editor_revision == document.editor_revision &&
	       request.presentation_revision == document.presentation_revision &&
	       request.presentation_ready == document.presentation_ready &&
	       !window.presentation_ready
}

editor_capture_source_anchor_before_publication :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || rt == nil || !app.editor_window_ready || app.editor_scroll_owner == 0 { return }
	window := &app.editor_window
	if window.document_id == "" || window.document_id != app.backend.state.active { return }
	document, found := find_document(&app.backend.state, window.document_id)
	if !found || document.editor_revision == window.editor_revision { return }
	view_index := editor_view_find(app.editor_views[:], window.document_id)
	if view_index < 0 { return }
	view := &app.editor_views[view_index]
	if view.optimistic_pending_edits > 0 { return }
	if view.viewport_anchor_skip_next_source_change {
		view.viewport_anchor_skip_next_source_change = false
		view.viewport_anchor_pending = false
		view.viewport_anchor_resolved = false
		return
	}
	if semantic_zoom_active(view) {
		view.viewport_anchor_pending, view.viewport_anchor_resolved = false, false
		return
	}
	geometry_index := editor_geometry_index(view)
	if geometry_index == nil || geometry_index.item_count <= 0 { return }
	scroll := alicorn.scroll_region_state(rt, app.editor_scroll_owner)
	if scroll.id == 0 { return }
	_, viewport_height := editor_wrap_viewport_size(app, rt, view, scroll)
	metrics := alicorn.virtual_list_variable_metrics(geometry_index, scroll.offset_y, viewport_height)
	anchor_row := clamp(metrics.first, 0, geometry_index.item_count-1)
	line_number := editor_geometry_source_line(view, anchor_row)
	line_window := window
	if _, line_available := editor_window_line(line_window, u64(line_number)); !line_available && manual_folding_projection_active(view) {
		if cached := manual_folding_cached_window(view, u64(line_number)); cached != nil { line_window = cached }
	}
	line, line_found := editor_window_line(line_window, u64(line_number))
	if !line_found { return }
	line_top := alicorn.virtual_list_height_index_item_top(geometry_index, anchor_row)
	view.viewport_anchor_byte = line.source_start
	view.viewport_anchor_revision = window.editor_revision
	view.viewport_anchor_line = u64(line_number)
	view.viewport_anchor_offset = scroll.offset_y-line_top
	view.viewport_anchor_pending = true
	view.viewport_anchor_resolved = false
}

application_install_view_visible_window :: proc(
	app: ^App,
	rt: ^alicorn.Runtime,
	result: ^bridge.Visible_Window_Lane_Result,
) -> (installed, changed: bool) {
	if app == nil || result == nil || result.request.view_id == 0 { return false, false }
	view_index := editor_view_find_by_id(app.editor_views[:], result.request.view_id)
	if view_index < 0 { return false, false }
	view := &app.editor_views[view_index]
	if result.generation != view.source_request_generation ||
	   result.request.view_lifecycle_generation != view.lifecycle_generation ||
	   result.request.document_id != view.document_id {
		return false, false
	}
	document, document_found := find_document(&app.backend.state, result.request.document_id)
	if !document_found || document.instance_id != result.request.document_instance_id ||
	   document.editor_revision != result.request.editor_revision {
		return false, false
	}
	if result.window_owned {
		if result.window.document_id != document.id || result.window.editor_revision != document.editor_revision {
			return false, false
		}
		window, converted, conversion_error := editor_window_from_visible(&result.window)
		if !converted {
			if len(view.source_window_error) > 0 { delete(view.source_window_error, context.allocator) }
			view.source_window_error, _ = strings.clone(conversion_error, context.allocator)
			return false, true
		}
		window.document_instance_id = document.instance_id
		if result.request.has_source_anchor {
			if window.has_source_anchor {
				view.viewport_anchor_byte = window.source_anchor_byte
				view.viewport_anchor_line = window.source_anchor_line
				view.viewport_anchor_revision = window.editor_revision
				view.viewport_anchor_resolved = true
			} else {
				view.viewport_anchor_pending = false
				view.viewport_anchor_resolved = false
			}
		}
		if view.optimistic_pending_edits > 0 {
			if editor_window_chase_pending_edits(app, &window, view) {
				editor_window_destroy(&view.optimistic_window)
				view.optimistic_window = window
				view.optimistic_window_ready = true
			} else {
				_ = editor_view_request_rejection_set(view, result.request)
				editor_window_destroy(&window)
				return false, false
			}
		} else {
			if !window.presentation_ready {
				carried := false
				if view.optimistic_window_ready {
					carried = editor_window_carry_matching_presentation(&window, &view.optimistic_window)
				}
				if !carried && view.source_window_ready {
					_ = editor_window_carry_matching_presentation(&window, &view.source_window)
				}
			}
			if view.authoritative_revision != 0 && view.authoritative_revision != window.editor_revision {
				editor_wrap_heights_reset(view, int(document.line_count), editor_text_scale_effective(app))
			}
			view.authoritative_revision = window.editor_revision
			editor_window_destroy(&view.source_window)
			view.source_window = window
			view.source_window_ready = true
			// The exact publication carries the parser's tokens for this revision.
			// Keep a locally rebased optimistic snapshot only until the asynchronous
			// projection catches up: both snapshots share editor_revision, so leaving
			// the stale one installed would shadow the real spans during painting.
			if view.optimistic_window_ready &&
			   view.source_window.presentation_ready && !view.source_window.presentation_stale {
				editor_window_destroy(&view.optimistic_window)
				view.optimistic_window_ready = false
			}
			if view.position_reconcile_pending {
				_ = editor_view_reconcile_positions(view, &view.source_window)
			}
		}
		if view.focused {
			visible := &view.source_window
			if view.optimistic_pending_edits > 0 && view.optimistic_window_ready {
				visible = &view.optimistic_window
			}
			copy, copied, _ := editor_window_clone(visible)
			if copied {
				editor_window_destroy(&app.editor_window)
				app.editor_window = copy
				app.editor_window_ready = true
			}
		}
		if result.request.include_presentation && editor_metadata_result_should_suppress_retry(result.request, document, result.window) {
			_ = editor_view_request_rejection_set(view, result.request)
		} else {
			editor_view_request_rejection_clear(view)
		}
		if len(view.source_window_error) > 0 { delete(view.source_window_error, context.allocator) }
		view.source_window_error = ""
		if strings.has_prefix(app.error_message, "Edit was not accepted; reloading authoritative text:") {
			set_error(app, "")
		}
		return true, true
	}
	if result.error != "" {
		if len(view.source_window_error) > 0 { delete(view.source_window_error, context.allocator) }
		view.source_window_error, _ = strings.clone(result.error, context.allocator)
		_ = editor_view_request_rejection_set(view, result.request)
		return false, len(view.source_window_error) > 0
	}
	return false, false
}

application_visible_window_wake :: proc(app: ^App, rt: ^alicorn.Runtime, lane: ^bridge.Visible_Window_Lane) {
	for {
		window_result, window_found := bridge.visible_window_lane_take(lane)
		if !window_found { break }
		if window_result.request.view_id != 0 {
			installed, changed := application_install_view_visible_window(app, rt, &window_result)
			bridge.visible_window_lane_result_destroy(&window_result, lane.allocator)
			if installed || changed { alicorn.invalidate_root(rt, "Scratchpad view-scoped bounded source window completed") }
			continue
		}
		installed := false
		visible_error_changed := false
		active, active_found := find_document(&app.backend.state, app.backend.state.active)
		if window_result.generation == app.editor_request_generation && window_result.window_owned {
			if active_found && window_result.window.document_id == active.id &&
			   (window_result.request.document_instance_id == 0 || window_result.request.document_instance_id == active.instance_id) &&
			   window_result.window.editor_revision == active.editor_revision {
				view_index := editor_view_find(app.editor_views[:], active.id)
				pending_edits := view_index >= 0 && app.editor_views[view_index].optimistic_pending_edits > 0
				window, converted, conversion_error := editor_window_from_visible(&window_result.window)
				if view_index >= 0 && window_result.request.has_source_anchor {
					view := &app.editor_views[view_index]
					if converted && window.has_source_anchor {
						view.viewport_anchor_byte = window.source_anchor_byte
						view.viewport_anchor_line = window.source_anchor_line
						view.viewport_anchor_revision = window.editor_revision
						view.viewport_anchor_resolved = true
					} else if converted {
						view.viewport_anchor_pending = false
						view.viewport_anchor_resolved = false
					}
				}
				if converted && pending_edits {
					view := &app.editor_views[view_index]
					window.document_instance_id = active.instance_id
					if editor_window_chase_pending_edits(app, &window, view) {
						editor_window_destroy(&view.optimistic_window)
						view.optimistic_window = window
						view.optimistic_window_ready = true
						installed = true
						editor_window_rejection_clear(app)
						if len(app.editor_window_error) > 0 { delete(app.editor_window_error, context.allocator) }
						app.editor_window_error = ""
					} else {
						// A parser response outside the bounded optimistic source window
						// cannot be safely chased. Keep the current text and retry after
						// the edit queue or request window changes.
						_ = editor_window_rejection_set(app, window_result.request)
						editor_window_destroy(&window)
					}
				} else if converted {
					window.document_instance_id = active.instance_id
						if view_index >= 0 {
							view := &app.editor_views[view_index]
							if !window.presentation_ready {
								carried := false
								if view.optimistic_window_ready {
									carried = editor_window_carry_matching_presentation(&window, &view.optimistic_window)
								}
								if !carried && view.source_window_ready {
									_ = editor_window_carry_matching_presentation(&window, &view.source_window)
								}
							}
							if view.optimistic_window_ready {
								editor_window_destroy(&view.optimistic_window)
								view.optimistic_window_ready = false
							}
						}
						advancing_long_line := app.editor_window_ready &&
						                       app.editor_window.document_id == window.document_id &&
						                       app.editor_window.editor_revision == window.editor_revision &&
						                       app.editor_window.start_line == window.start_line &&
						                       window.start_byte > app.editor_window.start_byte &&
						                       window.line_byte_length == app.editor_window.line_byte_length
						editor_window_destroy(&app.editor_window)
						app.editor_window = window
						app.editor_window_ready = true
						if view_index >= 0 {
							view := &app.editor_views[view_index]
							// Ordinary accepted edits already shift/retire sparse geometry
							// in editor_wrap_heights_apply_edit. A revision that arrived with
							// no pending edit and no matching acknowledgement is an untracked
							// replacement (for example, reload or external change), so discard
							// geometry that can no longer be trusted.
							if view.optimistic_pending_edits == 0 && view.authoritative_revision != 0 &&
							   view.authoritative_revision != window.editor_revision {
								editor_wrap_heights_reset(view, int(active.line_count), editor_text_scale_effective(app))
							}
							view.authoritative_revision = window.editor_revision
							if view.position_reconcile_pending {
								_ = editor_view_reconcile_positions(view, &app.editor_window)
							}
						}
						if advancing_long_line && app.editor_scroll_owner != 0 {
							_ = alicorn.scroll_region_set_offset_x(rt, app.editor_scroll_owner, 0, "advance bounded long-line chunk")
						}
						editor_window_rejection_clear(app)
						if editor_metadata_result_should_suppress_retry(window_result.request, active, window_result.window) {
							// Prevent an unchanged not-ready result from causing a request on
							// every retained frame. A later state publication clears this
							// request identity and allows the exact revision to be retried.
							_ = editor_window_rejection_set(app, window_result.request)
						}
						if len(app.editor_window_error) > 0 { delete(app.editor_window_error, context.allocator) }
						app.editor_window_error = ""
						installed = true
						if strings.has_prefix(app.error_message, "Edit was not accepted; reloading authoritative text:") {
							set_error(app, "")
						}
				} else if pending_edits && editor_metadata_result_should_suppress_retry(window_result.request, active, window_result.window) {
					// Parser work has not caught this revision yet. Keep the optimistic
					// text and avoid retrying the same not-ready response every frame.
					_ = editor_window_rejection_set(app, window_result.request)
				} else {
					_ = editor_window_rejection_set(app, window_result.request)
					if len(app.editor_window_error) > 0 { delete(app.editor_window_error, context.allocator) }
					app.editor_window_error, _ = strings.clone(conversion_error, context.allocator)
					visible_error_changed = true
				}
			} else if active_found && window_result.window.document_id == active.id {
				_ = editor_window_rejection_set(app, window_result.request)
				if len(app.editor_window_error) > 0 { delete(app.editor_window_error, context.allocator) }
				message := fmt.tprintf(
					"response revision %d does not match published editor revision %d",
					window_result.window.editor_revision,
					active.editor_revision,
				)
				owned_error, clone_error := strings.clone(message, context.allocator)
				if clone_error == nil { app.editor_window_error = owned_error }
				visible_error_changed = true
			}
		} else if window_result.generation == app.editor_request_generation && window_result.error != "" {
			_ = editor_window_rejection_set(app, window_result.request)
			if len(app.editor_window_error) > 0 { delete(app.editor_window_error, context.allocator) }
			app.editor_window_error, _ = strings.clone(window_result.error, context.allocator)
			visible_error_changed = true
		}
		bridge.visible_window_lane_result_destroy(&window_result, lane.allocator)
		if installed || visible_error_changed {
			alicorn.invalidate_root(rt, "Scratchpad bounded editor window completed")
		}
	}
}

// Apply every still-unacknowledged local edit that follows an authoritative
// parser window, so a useful Goldmark result can catch up with the text already
// visible in Alicorn. Edit coordinates are revision-scoped and applied in queue
// order, matching the serial backend lane.
editor_window_chase_pending_edits :: proc(
	app: ^App,
	window: ^Editor_Window,
	view: ^Editor_View_State,
) -> bool {
	if app == nil || window == nil || view == nil || !view.optimistic_window_ready ||
	   !window.presentation_ready || window.presentation_revision != window.editor_revision {
		return false
	}
	base_revision := window.editor_revision
	for intent in app.editor_edits {
		if intent.document_id != window.document_id ||
		   (window.document_instance_id != 0 && intent.document_instance_id != window.document_instance_id) ||
		   intent.base_editor_revision < base_revision { continue }
		next, replaced, _ := editor_window_replace_bytes(
			window,
			intent.start_byte,
			intent.end_byte,
			intent.replacement,
		)
		if !replaced { return false }
		editor_window_destroy(window)
		window^ = next
	}
	target := &view.optimistic_window
	if target.document_id != window.document_id || target.start_line != window.start_line ||
	   target.end_line != window.end_line || target.start_byte != window.start_byte ||
	   len(target.source) != len(window.source) {
		return false
	}
	for index in 0..<len(window.source) {
		if target.source[index] != window.source[index] { return false }
	}
	return true
}
