package main

import alicorn "alicorn:runtime"

// Keys while the editor owns text input.

// Read-only movement stays entirely in the Alicorn frontend. It translates a
// caret through the bounded visible projection and never dispatches a Caliber
// document mutation.
editor_text_key :: proc(
	app: ^App,
	rt: ^alicorn.Runtime,
	owner: alicorn.Node_ID,
	event: alicorn.Application_Text_Key_Event,
) -> bool {
	previous_temp := context.temp_allocator
	context.temp_allocator = scratchpad_runtime_scratch_allocator(rt)
	defer context.temp_allocator = previous_temp
	if app != nil && app.command_palette_open && owner != app.command_palette_component.query_node {
		// The command palette takes ownership immediately, even before its field
		// has been described and focused. Never let a key edit the underlying file.
		return true
	}
	if app == nil || owner == 0 || !app.backend.started { return false }
	pinned_owner := app.pinned.editing && owner == app.pinned.owner
	if !pinned_owner && owner != app.editor_scroll_owner { return false }
	defer pinned_edit_selection_sync(app)
	document_id := app.backend.state.active
	if pinned_owner { document_id = app.pinned.edit_document_id }
	document, found := find_document(&app.backend.state, document_id)
	if !found { return false }
	view_index, view_ok := app_editor_view_ensure(app, document.id)
	if !view_ok { return false }
	view := &app.editor_views[view_index]
	if !pinned_owner {
		if semantic_zoom_navigation_key(app, rt, owner, document, view, event) { return true }
		semantic_zoom_reveal_input(app, rt, view)
	}
	rows := app.editor_row_targets[:]
	if pinned_owner { rows = app.pinned.edit_row_targets[:] }
	window, window_matches := editor_view_window(view, &app.editor_window, app.editor_window_ready, document.id, document.editor_revision)
	if !pinned_owner && manual_folding_projection_active(view) {
		_, caret_in_window := editor_line_for_source(window, view.caret_byte)
		if !window_matches || !caret_in_window {
			if cached := manual_folding_window_for_byte(view, document.id, document.editor_revision, view.caret_byte); cached != nil {
				window, window_matches = cached, true
			}
		}
	}
	if !window_matches { return false }
	if view.preedit_active {
		// The platform IME owns navigation/commit keys while it has an active
		// composition. Tab is consumed specifically to prevent the native host
		// from moving focus away before it can deliver the corresponding commit.
		if event.key == .Tab { return true }
		return false
	}
	if !pinned_owner && editor_pending_move_step(app, rt, view, owner, document, event) { return true }
	view.pending_move = {}
	if event.key == .Tab {
		if event.control || event.alt || event.super { return false }
		table_action := ACTION_MARKDOWN_TABLE_NEXT
		if event.shift { table_action = ACTION_MARKDOWN_TABLE_PREVIOUS }
		if !pinned_owner && document.language == "markdown" && editor_cursor_in_markdown_table(window, view.caret_byte) {
			dispatch_action(app, rt, table_action)
			return true
		}
		// A collapsed Tab inserts one indentation unit. A non-empty selection
		// indents every touched logical line as one source replacement; Shift+Tab
		// outdents every touched line (or the caret's line) in the same way.
		tab_indent := EDITOR_TAB_INSERT
		if !event.shift {
			if view.selection_anchor != view.caret_byte {
				projection := editor_line_indent_projection(
					window,
					view.selection_anchor,
					view.caret_byte,
					tab_indent[:],
					false,
				)
				defer delete(projection.replacement)
				if !projection.ok {
					set_error(app, "The selected lines are not fully present in the bounded editor window; move them into view before indenting.")
					alicorn.invalidate_root(rt, "Scratchpad deferred indentation outside the authoritative source window")
					return true
				}
				if projection.changed {
					return editor_apply_local_replace(
						app, rt, projection.start_byte, projection.end_byte,
						projection.replacement, projection.anchor_byte, projection.caret_byte,
					)
				}
				return true
			}
			start_byte := min(view.selection_anchor, view.caret_byte)
			end_byte := max(view.selection_anchor, view.caret_byte)
			caret := start_byte+u64(len(EDITOR_TAB_INSERT))
			return editor_apply_local_replace(app, rt, start_byte, end_byte, tab_indent[:], caret, caret)
		}
		projection := editor_line_indent_projection(
			window,
			view.selection_anchor,
			view.caret_byte,
			tab_indent[:],
			true,
		)
		defer delete(projection.replacement)
		if !projection.ok {
			set_error(app, "The selected lines are not fully present in the bounded editor window; move them into view before outdenting.")
			alicorn.invalidate_root(rt, "Scratchpad deferred outdent outside the authoritative source window")
			return true
		}
		if projection.changed {
			_ = editor_apply_local_replace(
				app, rt, projection.start_byte, projection.end_byte,
				projection.replacement, projection.anchor_byte, projection.caret_byte,
			)
		}
		return true
	}
	if event.control || event.alt || event.super {
		#partial switch event.key {
		case .Word_Left, .Word_Right, .Line_Start, .Line_End, .Document_Start, .Document_End,
			.Delete_Word_Backward, .Delete_Word_Forward, .Delete_Line_Backward, .Delete_Line_Forward:
		case:
			return false
		}
	}
	if event.key == .Backspace || event.key == .Delete ||
	   event.key == .Delete_Word_Backward || event.key == .Delete_Word_Forward ||
	   event.key == .Delete_Line_Backward || event.key == .Delete_Line_Forward {
		if event.key == .Backspace && view.selection_anchor == view.caret_byte && view.auto_pair_valid &&
		   view.caret_byte == view.auto_pair_closer_byte && view.caret_byte > window.start_byte {
			local := int(view.caret_byte-window.start_byte)
			if local > 0 && local < len(window.source) {
				opener, closer := window.source[local-1], window.source[local]
				if editor_pair_closer_for_opener(opener) == closer {
					_ = editor_apply_local_replace(app, rt, view.caret_byte-1, view.caret_byte+1, {}, view.caret_byte-1, view.caret_byte-1)
					view.auto_pair_valid = false
					return true
				}
			}
		}
		start_byte := view.caret_byte
		end_byte := view.caret_byte
		if view.selection_anchor != view.caret_byte {
			start_byte = min(view.selection_anchor, view.caret_byte)
			end_byte = max(view.selection_anchor, view.caret_byte)
		} else {
			line, line_found := editor_line_for_source(window, view.caret_byte)
			if !line_found { return true }
			#partial switch event.key {
			case .Backspace:
				if view.caret_byte > line.source_start {
					previous, _, moved := editor_move_horizontal(line, view.caret_byte, view.caret_affinity, -1)
					if !moved { return true }
					start_byte = previous
				} else if line.logical_line > window.start_line {
					if previous, found := editor_window_line(window, line.logical_line-1); found {
						start_byte = previous.source_end
					} else { return true }
				} else {
					return true
				}
			case .Delete:
				if view.caret_byte < line.source_end {
					next, _, moved := editor_move_horizontal(line, view.caret_byte, view.caret_affinity, 1)
					if !moved { return true }
					end_byte = next
				} else if next, found := editor_window_line(window, line.logical_line+1); found {
					end_byte = next.source_start
				} else {
					return true
				}
			case .Delete_Word_Backward:
				move := editor_move_word_source
				if event.control && event.alt { move = editor_move_subword_source }
				previous, _, moved := move(window, view.caret_byte, view.caret_affinity, -1)
				if !moved { return true }
				start_byte = previous
			case .Delete_Word_Forward:
				move := editor_move_word_source
				if event.control && event.alt { move = editor_move_subword_source }
				next, _, moved := move(window, view.caret_byte, view.caret_affinity, 1)
				if !moved { return true }
				end_byte = next
			case .Delete_Line_Backward:
				start_byte = line.source_start
			case .Delete_Line_Forward:
				end_byte = line.source_end
				if end_byte == view.caret_byte {
					if next, next_found := editor_window_line(window, line.logical_line+1); next_found {
						end_byte = next.source_start
					}
				}
			case:
				return false
			}
		}
		if start_byte < end_byte {
			_ = editor_apply_local_replace(app, rt, start_byte, end_byte, {}, start_byte, start_byte)
		}
		return true
	}
	old_caret := view.caret_byte
	old_affinity := view.caret_affinity
	next_caret := old_caret
	next_affinity := old_affinity
	shift := event.shift
	selection_exists := view.selection_anchor != view.caret_byte
	leftward := event.key == .Left || event.key == .Word_Left
	rightward := event.key == .Right || event.key == .Word_Right
	move_word := editor_move_word_source
	if event.control && event.alt && (event.key == .Word_Left || event.key == .Word_Right) {
		move_word = editor_move_subword_source
	}
	if !shift && selection_exists && (leftward || rightward) {
		boundary := view.selection_anchor
		boundary_affinity := view.anchor_affinity
		if (leftward && view.caret_byte < view.selection_anchor) || (rightward && view.caret_byte > view.selection_anchor) {
			boundary, boundary_affinity = view.caret_byte, view.caret_affinity
		}
		if event.key == .Word_Left || event.key == .Word_Right {
			direction := -1 if leftward else 1
			moved_caret, moved_affinity, moved := move_word(window, boundary, boundary_affinity, direction)
			if moved { next_caret, next_affinity = moved_caret, moved_affinity }
		} else {
			next_caret, next_affinity = boundary, boundary_affinity
		}
	} else {
		line, line_found := editor_line_for_source(window, old_caret)
		if !line_found { return false }
		#partial switch event.key {
		case .Left, .Right, .Word_Left, .Word_Right:
			direction := -1 if leftward else 1
			if event.key == .Word_Left || event.key == .Word_Right {
				moved_caret, moved_affinity, moved := move_word(window, old_caret, old_affinity, direction)
				if !moved { return true }
				next_caret, next_affinity = moved_caret, moved_affinity
			} else if direction < 0 && old_caret == line.source_start {
				for index := len(window.lines)-1; index >= 0; index -= 1 {
					candidate := &window.lines[index]
					if candidate.logical_line+1 == line.logical_line {
						next_caret = candidate.source_end
						next_affinity = .Trailing
						break
					}
				}
			} else if direction > 0 && old_caret == line.source_end {
				for candidate in window.lines {
					if candidate.logical_line == line.logical_line+1 {
						next_caret = candidate.source_start
						next_affinity = .Leading
						break
					}
				}
			} else {
				moved_caret, moved_affinity, moved := editor_move_horizontal(line, old_caret, old_affinity, direction)
				if !moved { return false }
				next_caret, next_affinity = moved_caret, moved_affinity
			}
		case .Home, .Line_Start:
			// Home and End intentionally target logical source-line boundaries;
			// wrapping changes visual rows, never the meaning of these commands.
			next_caret = editor_normalize_source_position(line, line.source_start)
			next_affinity = .Leading
		case .End, .Line_End:
			next_caret = editor_normalize_source_position(line, line.source_end)
			next_affinity = .Trailing
		case .Document_Start, .Document_End:
			if pinned_owner {
				target_byte := app.pinned.edit_start_byte if event.key == .Document_Start else app.pinned.edit_end_byte
				pin, pin_found := pinned_edit_range(&app.pinned)
				if !pin_found { return true }
				target_line := u64(max(pin.first_line, 0))
				if event.key == .Document_End && pin.line_count > 0 {
					target_line = u64(max(pin.first_line+pin.line_count-1, 0))
				}
				if _, target_found := editor_line_for_source(window, target_byte); !target_found {
					_ = pinned_edit_window_load(app, target_line, target_byte)
					_ = pinned_edit_ensure_line_visible(app, rt, target_line)
					alicorn.invalidate_root(rt, "Pinned caret requested a bounded source window")
					return true
				}
				next_caret = target_byte
				next_affinity = .Leading if event.key == .Document_Start else .Trailing
			} else {
				line_count := editor_view_line_count(view, document.line_count)
				target_line := u64(0) if event.key == .Document_Start else (line_count-1 if line_count > 0 else 0)
				target, target_found := editor_window_line(window, target_line)
				if !target_found {
					caret, _, _, _ := editor_line_visual_caret_metrics(
						rt, window, line, document.language, 0, false, 0, old_caret, old_affinity,
						text_scale=editor_text_scale_effective(app),
					)
					view.pending_move = {
						kind=.Document_Start if event.key == .Document_Start else .Document_End,
						shift=shift, caret_height=caret.rect.h,
					}
					_ = editor_ensure_line_visible(rt, view, owner, int(target_line), "Scratchpad editor moved to document edge")
					view.preferred_x_set = false
					alicorn.invalidate_root(rt, "Scratchpad editor requested a bounded document-edge window")
					return true
				}
				if event.key == .Document_Start {
					next_caret = editor_normalize_source_position(target, target.source_start)
					next_affinity = .Leading
				} else {
					next_caret = editor_normalize_source_position(target, target.source_end)
					next_affinity = .Trailing
				}
			}
		case .Up, .Down, .Page_Up, .Page_Down:
			current_line := line.logical_line
			owner_node, owner_found := alicorn.node_info(rt, owner)
			text_scale := editor_text_scale_effective(app)
			gutter_width := editor_line_number_gutter_width(document.line_count, text_scale)
			if pinned_owner { gutter_width = 0 }
			wrap_width := f32(0)
			if owner_found { wrap_width = max(owner_node.scroll_viewport_width-gutter_width-16*text_scale, 80*text_scale) }
			presentation_current := window.presentation_ready &&
			                       (window.presentation_stale ||
			                        (window.presentation_revision == window.editor_revision &&
			                         document.presentation_ready &&
			                         document.presentation_revision == window.presentation_revision))
			current_target, current_target_found := editor_row_target_for_source(rows, current_line, old_caret)
			current_display_line := line^
			current_node := alicorn.Node_ID(0)
			current_width := wrap_width
			if current_target_found {
				current_node = current_target.node
				if current_target.is_cell { current_width = current_target.cell_width }
				if target_display, target_display_ok := editor_display_line_for_target(window, line, current_target); target_display_ok {
					current_display_line = target_display
				}
			}
			current_geometry, current_visual_rows, _, current_measured := editor_line_visual_caret_metrics(
				rt, window, &current_display_line, document.language, current_width, presentation_current,
				current_node, old_caret, old_affinity, true, view.wrap_mode, text_scale,
			)
			if !current_measured || !current_geometry.valid { return true }
			if !view.preferred_x_set {
				view.preferred_x = current_geometry.rect.x
				if current_target_found && current_target.is_cell { view.preferred_x += current_target.cell_origin_x }
				view.preferred_x_set = true
			}
			vertical := Editor_Vertical_Target{line=current_line, visual_row=EDITOR_VISUAL_ROW_AT_Y}
			line_count := editor_view_line_count(view, document.line_count)
			direction := -1 if event.key == .Up || event.key == .Page_Up else 1
			if event.key == .Up || event.key == .Down {
				next_visual_row := current_geometry.line_index+direction
				if next_visual_row >= 0 && next_visual_row < current_visual_rows {
					vertical.visual_row = next_visual_row
				} else {
					next_line, next_found := editor_next_line(view, current_line, direction, line_count, !pinned_owner)
					if !next_found { return true }
					vertical.line = next_line
					if next_line != current_line { vertical.visual_row = 0 if direction > 0 else EDITOR_VISUAL_ROW_LAST }
				}
			} else {
				viewport_height := owner_node.scroll_viewport_height if owner_found else 0
				vertical = editor_page_target(
					view, current_line, current_geometry.rect.y+current_geometry.rect.h*0.5, current_geometry.rect.h,
					viewport_height, line_count, text_scale, direction, !pinned_owner,
				)
			}
			target, target_found := editor_window_line(window, vertical.line)
			if !pinned_owner && !target_found && manual_folding_projection_active(view) {
				if cached := manual_folding_cached_window(view, vertical.line); cached != nil {
					window = cached
					target, target_found = editor_window_line(window, vertical.line)
				}
			}
			if !target_found {
				if pinned_owner {
					_ = pinned_edit_window_load(app, vertical.line, view.caret_byte)
					_ = pinned_edit_ensure_line_visible(app, rt, vertical.line)
					alicorn.invalidate_root(rt, "Pinned vertical navigation reached the bounded source window edge")
				} else {
					editor_pending_move_set(rt, view, owner, vertical, current_geometry.rect.h, shift)
				}
				return true
			}
			mapped_caret, mapped_affinity, moved := editor_vertical_caret(
				app, rt, view, window, target, vertical, rows, current_target, current_target_found,
				document.language, wrap_width, presentation_current, text_scale, pinned_owner,
			)
			if !moved { return true }
			next_caret, next_affinity = mapped_caret, mapped_affinity
		case .Backspace, .Delete, .Delete_Word_Backward, .Delete_Word_Forward,
			.Delete_Line_Backward, .Delete_Line_Forward, .Tab:
			// Handled by the replacement path above; keep the navigation switch
			// exhaustive as the generic text-input key set grows.
			return true
		case:
			return false
		}
	}
	if event.key == .Left || event.key == .Right || event.key == .Word_Left || event.key == .Word_Right ||
	   event.key == .Home || event.key == .End || event.key == .Line_Start || event.key == .Line_End ||
	   event.key == .Document_Start || event.key == .Document_End {
		view.preferred_x_set = false
	}
	if next_caret == old_caret && next_affinity == old_affinity { return true }
	selection_scope: alicorn.Application_Mutation_Scope
	when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED {
		selection_scope = alicorn.application_mutation_begin(
			rt, "active editor selection", .Description, app.selection_diagnostic_revision,
			"keyboard caret navigation",
		)
	}
	editor_undo_group_break(view)
	if !shift {
		view.selection_anchor = next_caret
		view.anchor_affinity = next_affinity
	}
	view.caret_byte = next_caret
	view.caret_affinity = next_affinity
	if !pinned_owner && manual_folding_projection_active(view) {
		manual_folding_reveal_range(app, rt, view, next_caret, next_caret)
	}
	when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED {
		application_selection_diagnostic_revision_advance(app)
	}
	if target_line, target_found := editor_line_for_source(window, next_caret); target_found {
		if pinned_owner {
			pinned_edit_ensure_line_visible(app, rt, target_line.logical_line)
		} else {
			_ = editor_ensure_line_visible(rt, view, owner, int(target_line.logical_line), "Scratchpad editor caret moved outside the viewport")
		}
		if caret_target, target_available := editor_row_target_for_source(rows, target_line.logical_line, next_caret); target_available {
			if display_line, display_ok := editor_display_line_for_target(window, target_line, caret_target); display_ok {
			if geometry := alicorn.text_node_caret_geometry(rt, caret_target.node, alicorn.Text_Position{byte=editor_source_to_display(&display_line, next_caret), affinity=next_affinity}); geometry.valid {
				if owner_node, owner_found := alicorn.node_info(rt, owner); owner_found {
					top, bottom := owner_node.scroll_viewport_bounds.y, owner_node.scroll_viewport_bounds.y+owner_node.scroll_viewport_height
					next_y := owner_node.scroll_offset_y
					if geometry.rect.y < top { next_y -= top-geometry.rect.y }
					if geometry.rect.y+geometry.rect.h > bottom { next_y += geometry.rect.y+geometry.rect.h-bottom }
					_ = alicorn.scroll_region_set_offset(rt, owner, next_y, "Scratchpad editor caret followed vertically across visual rows")
					left, right := owner_node.bounds.x, owner_node.bounds.x+owner_node.scroll_viewport_width
					next_x := owner_node.scroll_offset_x
					if geometry.rect.x < left { next_x -= left-geometry.rect.x }
					if geometry.rect.x+geometry.rect.w > right { next_x += geometry.rect.x+geometry.rect.w-right }
					_ = alicorn.scroll_region_set_offset_x(rt, owner, next_x, "Scratchpad editor caret followed horizontally")
				}
			}
			}
		}
	}
	alicorn.invalidate_root(rt, "Scratchpad read-only editor caret navigation")
	when alicorn.APP_MUTATION_DIAGNOSTICS_ENABLED {
		alicorn.application_mutation_end(rt, &selection_scope, app.selection_diagnostic_revision)
	}
	return true
}
