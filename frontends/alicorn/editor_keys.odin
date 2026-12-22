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
	if view.pending_document_edge != .None && event.key != .Document_Start && event.key != .Document_End {
		view.pending_document_edge = .None
		view.pending_document_edge_shift = false
	}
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
				line_count := document.line_count
				if view.optimistic_pending_edits > 0 {
					if view.optimistic_line_delta < 0 {
						removed := u64(-view.optimistic_line_delta)
						line_count = line_count-removed if removed < line_count else 1
					} else {
						line_count += u64(view.optimistic_line_delta)
					}
				}
				target_line := u64(0) if event.key == .Document_Start else (line_count-1 if line_count > 0 else 0)
				target, target_found := editor_window_line(window, target_line)
				if !target_found {
					view.pending_document_edge = .Start if event.key == .Document_Start else .End
					view.pending_document_edge_shift = shift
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
			target_line := current_line
			target_visual_row := -1
			target_visual_y: f32 = 0
			if event.key == .Up || event.key == .Down {
				direction := -1 if event.key == .Up else 1
				next_visual_row := current_geometry.line_index+direction
				if next_visual_row >= 0 && next_visual_row < current_visual_rows {
					target_visual_row = next_visual_row
				} else if direction < 0 {
					target_line = current_line-1 if current_line > 0 else 0
				} else {
					line_count := document.line_count
					if view.optimistic_pending_edits > 0 {
						if view.optimistic_line_delta < 0 {
							removed := u64(-view.optimistic_line_delta)
						line_count = line_count-removed if removed < line_count else 1
						} else {
							line_count += u64(view.optimistic_line_delta)
						}
					}
					last_line := line_count-1 if line_count > 0 else 0
					target_line = min(current_line+1, last_line)
				}
			} else {
					geometry_index := editor_geometry_index(view)
					if !pinned_owner && geometry_index != nil && geometry_index.item_count > 0 && owner_found {
					page := max(owner_node.scroll_viewport_height-current_geometry.rect.h, current_geometry.rect.h)
						current_row := editor_geometry_row(view, int(current_line))
						current_content_y := alicorn.virtual_list_height_index_item_top(geometry_index, current_row) +
					                     current_geometry.rect.y + current_geometry.rect.h*0.5
					target_content_y := current_content_y-page if event.key == .Page_Up else current_content_y+page
						target_row := clamp(alicorn.virtual_list_height_index_item_at(geometry_index, target_content_y), 0, geometry_index.item_count-1)
						target_line = u64(editor_geometry_source_line(view, target_row))
						target_visual_y = target_content_y-alicorn.virtual_list_height_index_item_top(geometry_index, target_row)
						target_visual_y = min(max(target_visual_y, 0),
							max(alicorn.virtual_list_height_index_item_height(geometry_index, target_row)-0.5, 0))
				} else {
					step := u64(1)
					if owner_found {
					step = u64(max(int(owner_node.scroll_viewport_height/(EDITOR_ROW_HEIGHT*text_scale))-1, 1))
					}
					if event.key == .Page_Up {
						target_line = current_line-step if current_line > step else 0
					} else {
						line_count := document.line_count
						last_line := line_count-1 if line_count > 0 else 0
						target_line = min(current_line+step, last_line)
					}
				}
			}
			if !pinned_owner && manual_folding_projection_active(view) && target_visual_row < 0 &&
			   (event.key == .Up || event.key == .Down) {
				direction := -1 if event.key == .Up else 1
				visible_line, visible_found := manual_folding_adjacent_visible_line(view, current_line, direction)
				if !visible_found { return true }
				target_line = visible_line
			}
			target, target_found := editor_window_line(window, target_line)
			if !pinned_owner && !target_found && manual_folding_projection_active(view) {
				if cached := manual_folding_cached_window(view, target_line); cached != nil {
					window = cached
					target, target_found = editor_window_line(window, target_line)
				}
			}
			if !target_found {
				if pinned_owner {
					_ = pinned_edit_window_load(app, target_line, view.caret_byte)
					_ = pinned_edit_ensure_line_visible(app, rt, target_line)
				} else {
					_ = editor_ensure_line_visible(rt, view, owner, int(target_line), "Scratchpad requested the bounded window for vertical editor navigation")
				}
				alicorn.invalidate_root(rt, "Scratchpad vertical editor navigation reached the bounded source window edge")
				return true
			}
			target_node := alicorn.Node_ID(0)
			target_width := wrap_width
			target_display_line := target^
			target_target: Editor_Row_Target
			target_target_found := false
			target_origin_x: f32 = 0
			if !pinned_owner && editor_table_line_is_projected(window, target) && editor_table_line_fit(window, target, wrap_width, text_scale) {
				target_layout := editor_table_row_layout(window, target, wrap_width, text_scale=text_scale)
				target_cell_index := editor_table_cell_for_x(target_layout, view.preferred_x)
				if current_target_found && current_target.is_cell { target_cell_index = current_target.cell_index }
				if target_cell_index >= 0 && target_cell_index < len(target_layout.cells) {
					target_display_line = target_layout.cells[target_cell_index]
					target_width = target_layout.widths[target_cell_index]
					target_origin_x = target_layout.origins[target_cell_index]
					for candidate in app.editor_row_targets {
						if candidate.logical_line == target_line && candidate.is_cell && candidate.cell_index == target_cell_index {
							target_target, target_target_found = candidate, true
							break
						}
					}
				}
			}
			if !target_target_found && (pinned_owner || !current_target_found || !current_target.is_cell || !editor_table_line_is_projected(window, target)) {
				target_target, target_target_found = editor_row_target_for_source(rows, target_line, target.source_start)
				if target_target_found { target_display_line, _ = editor_display_line_for_target(window, target, target_target) }
			}
			if target_target_found {
				target_node = target_target.node
				if target_target.is_cell {
					target_width = target_target.cell_width
					target_origin_x = target_target.cell_origin_x
				}
			}
			mapped_visual_row := -1
			if event.key == .Up || event.key == .Down {
				if target_line != current_line {
					_, target_visual_rows, _, target_measured := editor_line_visual_caret_metrics(
						rt, window, &target_display_line, document.language, target_width, presentation_current,
						target_node, 0, .Leading, false, view.wrap_mode, text_scale,
					)
					if !target_measured { return true }
					mapped_visual_row = 0 if event.key == .Down else target_visual_rows-1
				} else {
					mapped_visual_row = target_visual_row
				}
			}
			target_visual_x := view.preferred_x
			if target_target_found && target_target.is_cell || target_origin_x > 0 {
				target_visual_x -= target_origin_x
			}
			mapped_caret, mapped_affinity, moved := editor_source_at_visual_point(
				rt, window, &target_display_line, document.language, target_width, presentation_current,
				target_node, target_visual_x, target_visual_y, mapped_visual_row, view.wrap_mode, text_scale,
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
