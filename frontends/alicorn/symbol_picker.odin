package main

import "core:fmt"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import host "alicorn:native/sdl_gpu"
import bridge "./bridge"

SYMBOL_PICKER_ROW_HEIGHT :: f32(34)

symbol_picker_open_surface :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || rt == nil || !app.backend.started || app.shutdown_intent != .None ||
	   app.close_document_id != "" || app.workspace_mutation_kind != .None ||
	   app.settings_surface_open || app.recent_workspaces_open {
		return
	}
	if app.workspace_search_edit_active && !workspace_search_edit_finish(app, rt, refresh=false) {
		return
	}
	if app.command_palette_open { command_palette_close_surface(app, rt, false) }
	if app.quick_open.open { quick_open_close_surface(app, rt, false) }
	app.symbol_picker_previous_focus = alicorn.focused_node(rt)
	app.symbol_picker_previous_search_mode = app.workspace_search_mode
	app.symbol_picker_previous_projection_kind = app.structural_projection_kind
	app.symbol_picker_open = true
	app.symbol_picker_query_node = 0
	app.symbol_picker_overlay_node = 0
	app.symbol_picker_panel_node = 0
	app.symbol_picker_results_owner = 0
	app.symbol_picker_page_first = 0
	app.symbol_picker_selected_index = 0
	app.symbol_picker_focus_pending = true
	scratchpad_text_set(&app.symbol_picker_query, "")
	app.structural_projection_kind = "symbols"
	app.structural_view_scroll_owner = 0
	projection_sidebar_window_clear(app)
	alicorn.invalidate_root(rt, "Scratchpad Go to Symbol opened")
}

symbol_picker_close_surface :: proc(app: ^App, rt: ^alicorn.Runtime, restore_focus: bool) {
	if app == nil { return }
	app.symbol_picker_open = false
	app.symbol_picker_focus_pending = false
	app.symbol_picker_query_node = 0
	app.symbol_picker_panel_node = 0
	app.symbol_picker_results_owner = 0
	scratchpad_text_set(&app.symbol_picker_query, "")
	if app.symbol_picker_previous_projection_kind != "" {
		app.structural_projection_kind = app.symbol_picker_previous_projection_kind
	}
	app.structural_view_scroll_owner = 0
	projection_sidebar_window_clear(app)
	app.symbol_picker_restore_pending = restore_focus && app.symbol_picker_previous_focus != 0
	if restore_focus && app.symbol_picker_previous_focus == 0 && app.symbol_picker_previous_search_mode {
		app.workspace_search_focus_pending = true
	}
	if !app.symbol_picker_restore_pending { app.symbol_picker_previous_focus = 0 }
	app.symbol_picker_previous_search_mode = false
	app.symbol_picker_previous_projection_kind = ""
	if rt != nil { alicorn.invalidate_root(rt, "Scratchpad Go to Symbol closed") }
}

symbol_picker_filter_indices :: proc(app: ^App, allocator := context.temp_allocator) -> [dynamic]int {
	results := make([dynamic]int, 0, len(app.structural_view_window.segments), allocator=allocator)
	if app == nil || !app.structural_view_owned || !app.structural_view_window.ready { return results }
	for segment, index in app.structural_view_window.segments {
		label := segment.text
		if segment.section_context != "" { label = fmt.tprintf("%s  %s", segment.label, segment.section_context) }
		if label == "" { label = segment.label }
		if len(app.symbol_picker_query.text) > 0 {
			score := max(command_palette_field_score(app.symbol_picker_query.text, label),
				command_palette_field_score(app.symbol_picker_query.text, segment.label))
			if score < 0 { continue }
		}
		append(&results, index)
	}
	return results
}

symbol_picker_restore_focus_after_frame :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || rt == nil { return }
	if app.symbol_picker_restore_pending &&
	   focus_return(rt, app.symbol_picker_overlay_node, app.symbol_picker_previous_focus) {
		app.symbol_picker_restore_pending = false
		app.symbol_picker_previous_focus = 0
	}
	if !app.symbol_picker_open || !app.symbol_picker_focus_pending ||
	   app.symbol_picker_query_node == 0 { return }
	if alicorn.focus(rt, app.symbol_picker_query_node) {
		app.symbol_picker_focus_pending = false
	}
}

symbol_picker_move_selection :: proc(app: ^App, rt: ^alicorn.Runtime, direction: int) {
	if app == nil || rt == nil { return }
	filtered := symbol_picker_filter_indices(app, context.temp_allocator)
	defer delete(filtered)
	if len(filtered) == 0 { return }
	view := alicorn.Roving_View{count=len(filtered)}
	move := alicorn.Roving_Move.Down if direction > 0 else .Up
	current := alicorn.roving_clamp(view, app.symbol_picker_selected_index)
	if current < 0 { current = 0 if direction > 0 else len(filtered)-1 }
	if proposed := alicorn.roving_propose(view, current, move); proposed >= 0 {
		app.symbol_picker_selected_index = proposed
	}
	if app.symbol_picker_results_owner != 0 {
		_ = alicorn.virtual_list_ensure_visible(rt, app.symbol_picker_results_owner,
			app.symbol_picker_selected_index, "Scratchpad Go to Symbol selection visibility")
	}
	alicorn.invalidate_root(rt, "Scratchpad Go to Symbol selection moved")
}

symbol_picker_build :: proc(app: ^App, ui: ^gui.UI, rt: ^alicorn.Runtime) {
	if app == nil || ui == nil || rt == nil || !app.symbol_picker_open { return }
	filtered := symbol_picker_filter_indices(app, alicorn.runtime_scratch_allocator(rt))
	defer delete(filtered)
	if len(filtered) == 0 { app.symbol_picker_selected_index = 0
	} else { app.symbol_picker_selected_index = clamp(app.symbol_picker_selected_index, 0, len(filtered)-1) }
	panel_height := f32(140)+f32(clamp(len(filtered), 1, 10))*SYMBOL_PICKER_ROW_HEIGHT
	if modal, modal_ok := gui.modal_begin(ui, gui.key_string("scratchpad-symbol-picker-overlay"), gui.layout_style(.Column, grow=1, padding=32, align=.Center, justify=.Center, clip=true), backdrop_color=scratchpad_modal_overlay_color(app, rt)); modal_ok {
		defer gui.modal_end(ui, modal)
		app.symbol_picker_overlay_node = gui.current_container(ui)
		if gui.surface(ui, gui.layout_style(.Column, width=760, max_width=760, max_height=520, height=panel_height, padding=14, gap=8, clip=true), role=.Surface, key=gui.key_string("scratchpad-symbol-picker-panel"), label="scratchpad-symbol-picker-panel", shape=scratchpad_surface_shape(app, 7), material=scratchpad_surface_material(app, app.floating_surface_material), physical_height=scratchpad_surface_height(app, 1), fill=scratchpad_modal_panel_fill(app, rt), backdrop_effect=scratchpad_modal_backdrop_effect(app, rt)) {
			app.symbol_picker_panel_node = gui.current_container(ui)
			_ = gui.interaction_scope(ui, app.symbol_picker_panel_node, rawptr(app), gui.Interaction_Scope_Options{
				// Return remains on the application-key path because selecting a symbol
				// can synchronously request its source location from the backend.
				keys={.Escape, .Up, .Down, .Page_Up, .Page_Down},
				modal=true,
				on_text_change=symbol_picker_scope_text_change,
			})
			for {
				event, found := gui.interaction_event_next(ui, app.symbol_picker_panel_node)
				if !found { break }
				if event.kind == .Key { _ = symbol_picker_handle_key(app, rt, event.key) }
			}
			if !app.symbol_picker_open {
				return
			}
			gui.text(ui, "Go to Symbol", style=gui.layout_style(.Row, height=24),
				text_style=alicorn.Text_Style{font_size=17, font_weight=alicorn.FONT_WEIGHT_MEDIUM})
			app.symbol_picker_query_node = scratchpad_text_field(ui, rt, "Filter document symbols", &app.symbol_picker_query,
				gui.key_string("scratchpad-symbol-picker-query"),
				gui.layout_style(.Row, height=40), SCRATCHPAD_PROMINENT_INPUT_TEXT_STYLE).node

			active, has_active := find_document(&app.backend.state, app.backend.state.active)
			if !has_active || active.path == "" || active.view_kind == "image" || active.view_kind == "unsupported" {
				gui.text(ui, "Open a text document to search its symbols.", style=gui.layout_style(.Row, height=24),
					color=gui.style_color(ui, .Muted_Text))
			} else if app.structural_view_error != "" {
				gui.text(ui, app.structural_view_error, style=gui.layout_style(.Row, height=24),
					color=gui.style_color(ui, .Muted_Text))
			} else if !app.structural_view_owned || !app.structural_view_window.ready {
				gui.text(ui, "Loading symbols…", style=gui.layout_style(.Row, height=24),
					color=gui.style_color(ui, .Muted_Text))
			} else if !app.structural_view_window.supported {
				gui.text(ui, "This document does not provide a symbol projection.", style=gui.layout_style(.Row, height=24),
					color=gui.style_color(ui, .Muted_Text))
			} else if len(filtered) == 0 {
				gui.text(ui, "No symbols match this query on the current page.", style=gui.layout_style(.Row, height=24),
					color=gui.style_color(ui, .Muted_Text))
			} else {
				list, _ := gui.virtual_list_begin(
					ui,
					len(filtered),
					SYMBOL_PICKER_ROW_HEIGHT,
					key=gui.key_string("scratchpad-symbol-picker-results"),
					style=gui.layout_style(grow=1, clip=true),
					label="Symbols in current document",
					focusable=true,
				)
				app.symbol_picker_results_owner = list.scroll.id
				for result_index := list.first; result_index < list.last; result_index += 1 {
					segment_index := filtered[result_index]
					if segment_index < 0 || segment_index >= len(app.structural_view_window.segments) { continue }
					segment := app.structural_view_window.segments[segment_index]
					label := segment.text
					if segment.section_context != "" && segment.label != "heading" {
						label = fmt.tprintf("%s  ·  %s", segment.label, segment.section_context)
					}
					if label == "" { label = segment.label }
					if gui.row(ui, key=gui.key_pair(segment.generation, u64(segment.ordinal)),
						label="symbol-picker-row", height=SYMBOL_PICKER_ROW_HEIGHT-2, gap=8, align=.Center) {
						if gui.button(ui, label,
							key=gui.key_pair(segment.generation, u64(segment.ordinal)+0x10000000),
							grow=1, height=SYMBOL_PICKER_ROW_HEIGHT-2,
							state=alicorn.Button_State{selected=result_index == app.symbol_picker_selected_index},
							variant=.Quiet,
							text_style=alicorn.Text_Style{overflow=.Ellipsis},
							content_style=gui.button_content_style(.Start, padding_x=8, padding_y=4),
						) {
							app.symbol_picker_selected_index = result_index
							if projection_sidebar_navigate(app, rt, segment, false) {
								app.workspace_search_mode = false
								app.workspace_projection_mode = false
								symbol_picker_close_surface(app, rt, false)
							}
						}
						gui.text(ui, fmt.tprintf("%d", segment.source_start_line),
							style=gui.layout_style(.Row, width=48),
							color=gui.style_color(ui, .Muted_Text),
							text_style=alicorn.Text_Style{font_size=12},
						)
					}
				}
				gui.virtual_list_end(ui, list)
			}

			window := &app.structural_view_window
			page_count := bridge.MAX_PROJECTION_WINDOW
			previous_enabled := window.first > 0
			next_enabled := window.first+len(window.segments) < window.total
			if gui.row(ui, label="symbol-picker-footer", height=24, gap=8, align=.Center) {
				first := window.first+1
				last := window.first+len(window.segments)
				if len(window.segments) == 0 { first = 0; last = 0 }
				hint := fmt.tprintf("%d symbols  ·  ↑↓ select  ·  Enter open  ·  Esc close", len(filtered))
				if window.total > page_count { hint = fmt.tprintf("%d–%d of %d  ·  PgUp/PgDn pages  ·  Esc close", first, last, window.total) }
				gui.text(ui, hint,
					style=gui.layout_style(.Row, grow=1),
					color=gui.style_color(ui, .Muted_Text),
					text_style=alicorn.Text_Style{font_size=12, overflow=.Ellipsis})
				if window.total > page_count && button_named(ui, gui.button(ui, "‹", key="symbol-picker-previous-page", width=28, height=24,
					state=alicorn.Button_State{disabled=!previous_enabled}, variant=.Toolbar), "Previous page of symbols", alicorn.Button_State{disabled=!previous_enabled}) {
					app.symbol_picker_page_first = max(window.first-page_count, 0)
					app.symbol_picker_selected_index = 0
					app.structural_view_scroll_owner = 0
					projection_sidebar_window_clear(app)
					alicorn.invalidate_root(rt, "Scratchpad Go to Symbol previous page")
				}
				if window.total > page_count && button_named(ui, gui.button(ui, "›", key="symbol-picker-next-page", width=28, height=24,
					state=alicorn.Button_State{disabled=!next_enabled}, variant=.Toolbar), "Next page of symbols", alicorn.Button_State{disabled=!next_enabled}) {
					app.symbol_picker_page_first = window.first+page_count
					app.symbol_picker_selected_index = 0
					app.structural_view_scroll_owner = 0
					projection_sidebar_window_clear(app)
					alicorn.invalidate_root(rt, "Scratchpad Go to Symbol next page")
				}
			}
		}
	}
}

symbol_picker_handle_key :: proc(app: ^App, rt: ^alicorn.Runtime, key: alicorn.Application_Key) -> bool {
	if app == nil || rt == nil || !app.symbol_picker_open { return false }
	filtered := symbol_picker_filter_indices(app, context.temp_allocator)
	defer delete(filtered)
	#partial switch key {
	case .Escape:
		symbol_picker_close_surface(app, rt, true)
		return true
	case .Up:
		symbol_picker_move_selection(app, rt, -1)
		return true
	case .Down:
		symbol_picker_move_selection(app, rt, 1)
		return true
	case .Page_Up:
		app.symbol_picker_page_first = max(app.symbol_picker_page_first-bridge.MAX_PROJECTION_WINDOW, 0)
		app.structural_view_scroll_owner = 0
		projection_sidebar_window_clear(app)
		alicorn.invalidate_root(rt, "Scratchpad Go to Symbol previous page")
		return true
	case .Page_Down:
		if app.structural_view_owned && app.structural_view_window.first+len(app.structural_view_window.segments) < app.structural_view_window.total {
			app.symbol_picker_page_first = app.structural_view_window.first+bridge.MAX_PROJECTION_WINDOW
			app.structural_view_scroll_owner = 0
			projection_sidebar_window_clear(app)
			alicorn.invalidate_root(rt, "Scratchpad Go to Symbol next page")
		}
		return true
	case .Return:
		if len(filtered) == 0 || !app.structural_view_owned { return true }
		app.symbol_picker_selected_index = clamp(app.symbol_picker_selected_index, 0, len(filtered)-1)
		segment_index := filtered[app.symbol_picker_selected_index]
		if segment_index >= 0 && segment_index < len(app.structural_view_window.segments) {
			segment := app.structural_view_window.segments[segment_index]
			if projection_sidebar_navigate(app, rt, segment, false) {
				app.workspace_search_mode = false
				app.workspace_projection_mode = false
				symbol_picker_close_surface(app, rt, false)
			}
		}
		return true
	case:
		return true
	}
}

symbol_picker_pointer :: proc(app: ^App, rt: ^alicorn.Runtime, event: alicorn.Pointer_Event, target: alicorn.Node_ID) -> bool {
	if app == nil || rt == nil || !app.symbol_picker_open { return false }
	if event.kind == .Down && event.button == alicorn.POINTER_BUTTON_PRIMARY && target == app.symbol_picker_overlay_node {
		panel, found := alicorn.node_info(rt, app.symbol_picker_panel_node)
		inside := found && event.x >= panel.bounds.x && event.x < panel.bounds.x+panel.bounds.w &&
			event.y >= panel.bounds.y && event.y < panel.bounds.y+panel.bounds.h
		if !inside { symbol_picker_close_surface(app, rt, true) }
	}
	return true
}

symbol_picker_text_change :: proc(state: rawptr, rt: ^alicorn.Runtime, change: alicorn.Text_Change, invalidate := true) {
	app := cast(^App)state
	if app == nil || rt == nil || !app.symbol_picker_open || change.node != app.symbol_picker_query_node || !change.changed { return }
	scratchpad_text_set(&app.symbol_picker_query, change.text)
	app.symbol_picker_selected_index = 0
	if app.symbol_picker_results_owner != 0 {
		_ = alicorn.virtual_list_ensure_visible(rt, app.symbol_picker_results_owner, 0,
			"Scratchpad Go to Symbol query reset visibility")
	}
	if invalidate { alicorn.invalidate_root(rt, "Scratchpad Go to Symbol query changed") }
}

symbol_picker_scope_text_change :: proc(state: rawptr, rt: ^alicorn.Runtime, change: alicorn.Text_Change) -> bool {
	app := cast(^App)state
	if app == nil || rt == nil || !app.symbol_picker_open || change.node != app.symbol_picker_query_node || !change.changed { return false }
	symbol_picker_text_change(state, rt, change, invalidate=false)
	return true
}
