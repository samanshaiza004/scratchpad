package main

import "core:fmt"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

// Tabs and workspace tools sit in the window's own title bar where the platform
// supports it. Elsewhere they have rows of their own. Set it to false to build
// or test the Linux layout on another platform.
CUSTOM_TITLEBAR :: #config(SCRATCHPAD_CUSTOM_TITLEBAR, ODIN_OS == .Darwin || ODIN_OS == .Windows)

SCRATCHPAD_CONTENT_TITLEBAR_HEIGHT :: f32(42)
SCRATCHPAD_CONTENT_TITLEBAR_TAB_HEIGHT :: SCRATCHPAD_CONTENT_TITLEBAR_HEIGHT
SCRATCHPAD_CONTENT_TITLEBAR_MIN_TAB_WIDTH :: f32(136)
SCRATCHPAD_TAB_MAX_WIDTH :: f32(180)
SCRATCHPAD_CONTENT_TITLEBAR_DRAG_WIDTH :: f32(48)

// scratchpad_render describes the whole window. gui.run, webgpu.run and testui
// all call it inside the host-owned root. Post-layout work registers with
// gui.after_frame, so it runs after this same description pass on every host.
scratchpad_render :: proc(app: ^App, ctx: ^gui.UI) {
	// The host owns the thread temporary arena; applications must not reset it
	// because unrelated temporaries may live across a description pass (#313).
	rt := ctx.runtime
	previous_temp := context.temp_allocator
	context.temp_allocator = scratchpad_runtime_scratch_allocator(rt)
	defer context.temp_allocator = previous_temp
	if app.capture_chrome { scratchpad_capture_chrome(app, rt) }
	if !scratchpad_build_prepare(app, rt) { return }
	scratchpad_frame_adopt(app, rt)
	scratchpad_workbench_describe(app, ctx)
	_ = gui.after_frame(ctx, rawptr(app), scratchpad_after_frame)
}

// scratchpad_capture_chrome stands in for the window a capture does not have, so
// the title bar is drawn with the room a macOS window leaves for its buttons.
scratchpad_capture_chrome :: proc(app: ^App, rt: ^alicorn.Runtime) {
	when CUSTOM_TITLEBAR {
		viewport := alicorn.viewport_bounds(rt)
		app.window_chrome_metrics = alicorn.Window_Chrome_Metrics{
			header={0, 0, viewport.w, SCRATCHPAD_CONTENT_TITLEBAR_HEIGHT},
			content_start_x=78, content_end_x=viewport.w,
		}
	}
}

scratchpad_after_frame :: proc(state: rawptr, rt: ^alicorn.Runtime) {
	previous_temp := context.temp_allocator
	context.temp_allocator = scratchpad_runtime_scratch_allocator(rt)
	defer context.temp_allocator = previous_temp
	app := cast(^App)state
	if app == nil || rt == nil { return }
	scratchpad_frame_after(app, rt)
}

// scratchpad_build_prepare runs the application work a description depends on.
// It never reads the retained frame being described.
scratchpad_build_prepare :: proc(app: ^App, rt: ^alicorn.Runtime) -> bool {
	if app == nil || (app.backend.started && !app.workbench_model_ready) {
		fmt.eprintln("Scratchpad's workbench model must be initialized before building the active application.")
		return false
	}
	scratchpad_editor_font_apply_pending(app, rt)
	scratchpad_application_assets_release_retired(app, rt)
	scratchpad_image_preview_sync(app)
	session_ui_prepare(app, rt)
	session_ui_expand_focus_ancestors(app)
	app_workbench_sync_open_documents(app)
	app_workbench_view_scroll_capture_hidden(app, rt)
	pinned_refresh(app,rt)
	pinned_appearance_fixture_prepare(app,rt)
	return true
}

// Adopt reconciles retained text and asynchronous/application state before the
// immutable UI description starts.
scratchpad_frame_adopt :: proc(app: ^App, rt: ^alicorn.Runtime) {
	app.workspace_address_node = 0
	app.workspace_search_results_owner = 0
	clear(&app.workspace_search_pointer_targets)
	app.git.commit.message_node = 0
	app.git.history.filter_node = 0
	app.git.history.graph.node = 0
	app.git.history.list_node = 0
	git_workbench_sync_repository(app)
	git_diff_sync(app)
	terminal_frame_adopt(app)
	git_commit_sync(app)
	quick_open_sync(app)
	if active, found := find_document(&app.backend.state, app.backend.state.active); found &&
	   (active.view_kind == "image" || active.view_kind == "unsupported" || floating_window_contains(app, active.id)) {
		if app.find_open { find_close_surface(app) }
		app.editor_scroll_owner = 0
		app.editor_restore_scroll = false
		app.editor_restore_vertical = false
		app.editor_restore_horizontal = false
		app.editor_focus_pending = false
		app.editor_input_anchor_node = 0
		if floating_window_contains(app, active.id) { editor_accessibility_retire(app, rt) }
	}
	if !app_workbench_editor_rendered(app) {
		app.editor_scroll_owner = 0
		app.editor_input_anchor_node = 0
		editor_accessibility_retire(app, rt)
	}
	app.image_scroll_owner = 0
	if app.workspace_search_tab_open { workspace_search_start_query(app, rt) }
	if app.workspace_projection_mode {
		active, found := find_document(&app.backend.state, app.backend.state.active)
		if !found || active.language != "markdown" {
			app.workspace_projection_mode = false
			projection_sidebar_window_clear(app)
		}
	}
	if app.workspace_projection_mode || app.symbol_picker_open {
		requested_first := app.symbol_picker_page_first if app.symbol_picker_open else -1
		projection_sidebar_prepare(app, rt, requested_first)
	}
	clear(&app.editor_row_targets)
	app.editor_input_anchor_node = 0
	if !scratchpad_styles_ensure(app, rt) { set_error(app, "Could not initialize the warm style palette.") }
	if app.backend.started {
		sync_runtime_actions(app, rt)
		sync_menu_states(app, rt)
		find_sync_focused_edit_menu_states(app, rt)
		pinned_sync_menu_states(app,rt)
	}

	app.described_state_generation = app.backend.state_generation
}

// Describe declares the retained tree. Mutations requiring backend commands or
// post-layout geometry stay in application callbacks and the after stage.
scratchpad_workbench_describe :: proc(app: ^App, ctx: ^gui.UI) {
	rt := ctx.runtime
	viewport := gui.viewport_bounds(ctx)
	logical_width, logical_height := int(viewport.w), int(viewport.h)
	dpi_scale := max(gui.display_scale(ctx), 1)
	root_gap := f32(8)
	when CUSTOM_TITLEBAR { root_gap = 0 }
	environment := gui.style_begin(ctx, scratchpad_workbench_style_environment(app))
	defer gui.style_end(ctx, environment)
	app.window_chrome_header_node = 0
	app.window_chrome_region_count = 0
	app.document_connected_tab_node = 0
	window_fill := alicorn.style_theme_color(rt, app.workbench_theme, .Window_Background)
	workbench, workbench_ok := gui.surface_begin(ctx, gui.layout_style(.Column, grow=1, gap=root_gap, clip=true), fill=window_fill, label="scratchpad-alicorn-workbench")
	if !workbench_ok { return }
	defer gui.surface_end(ctx, workbench)
	root := workbench.node
	ui := ctx
	when CUSTOM_TITLEBAR {
		// The workspace split owns both header and body columns. Its second pane
		// therefore places tabs and paper at the same X during retained drags.
		app.window_chrome_header_node = root
		if app.window_chrome_metrics.header.y > 0 {
			if gui.layout(ui, gui.layout_style(.Row, height=app.window_chrome_metrics.header.y), label="scratchpad-titlebar-safe-area") {
			}
		}
		if !app.backend.started || (!app.backend.state.has_workspace && len(app.backend.state.documents) == 0) {
			scratchpad_content_titlebar_build(app, ui, logical_width)
		}
	}

	if app.backend.started && !app.backend.state.has_workspace && len(app.backend.state.documents) == 0 {
		build_start_screen(app, ui)
	} else if app.backend.started {
		state := &app.backend.state
		sidebar_min_width := f32(180)
		editor_min_width := f32(480)
		// Native controls may reserve more than the ordinary sidebar minimum.
		when CUSTOM_TITLEBAR { sidebar_min_width = max(sidebar_min_width, app.window_chrome_metrics.content_start_x) }
		// Keep the editor inside the window even below the usual combined pane
		// minima; the tab scroller handles that width.
		editor_min_width = min(editor_min_width, max(f32(logical_width)-sidebar_min_width-2, 0))
		split_initial := state.sidebar_width
		if split_initial < 180 || split_initial > 2048 { split_initial = 250 }
		if app.workspace_split_restore_runtime != rt {
			app.workspace_split_restore_runtime = rt
			app.workspace_split_restore_token = alicorn.restore_token_next(rt)
			app.workspace_split_restore_complete = false
		}
		split_restore := alicorn.Split_Restore_Request{}
		if !app.workspace_split_restore_complete {
			split_restore = alicorn.Split_Restore_Request{token=app.workspace_split_restore_token, preferred_position=split_initial}
		}
		workspace_split, _ := gui.split_begin(
			ui,
			key=gui.key_string("scratchpad-workspace-editor-split"),
			axis=.Horizontal,
			initial=split_initial,
			min_first=sidebar_min_width,
			min_second=editor_min_width,
			style=gui.layout_style(.Row, grow=1, gap=2, clip=true),
			label="scratchpad-workspace-editor-split",
			restore=split_restore,
		)
		app.workspace_editor_split_node = workspace_split.id
		app.workspace_sidebar_width = workspace_split.position
		if gui.split_first(ui, workspace_split) {
			when CUSTOM_TITLEBAR {
				scratchpad_sidebar_titlebar_build(app, ui)
				app.workspace_search_edit_node = 0
			}
			if gui.surface(ui, gui.layout_style(.Column, grow=1, padding=8, gap=8, clip=true), role=.Window_Background, label="files-sidebar", material=scratchpad_structural_material(app), physical_height=scratchpad_optical_height(.Recessed)) {
				when !CUSTOM_TITLEBAR {
					_ = scratchpad_workspace_panel_tabs_build(app, ui,
						style=gui.layout_style(.Row, height=30, gap=4),
						button_height=28,
					)
					app.workspace_search_edit_node = 0
				}
				if !app.workspace_address_open {
					git_sidebar_navigation_build(app, ui)
				}
				if app.workspace_address_open {
					workspace_address_suggestions_build(app, ui)
				} else if app.git.sidebar_open {
					git_sidebar_build(app, ui)
				} else if app.workspace_projection_mode {
					projection_sidebar_build(app, ui)
				} else {
					build_workspace_tree(app, ui)
				}
			}
		}
		divider := gui.split_divider(ui, workspace_split, role=.Window_Background)
		when CUSTOM_TITLEBAR {
			// Native titlebar routing must leave the divider's full grab target
			// available to its ordinary retained Split interaction.
			scratchpad_content_titlebar_region_add(app, divider, .Interactive)
		}
		if gui.split_second(ui, workspace_split) {
			when CUSTOM_TITLEBAR {
				scratchpad_document_titlebar_build(app, ui, logical_width)
			}

			// The sheets keep a margin of desk on the right and below. On the left
			// the split's own gutter is the margin.
			if gui.row(ui, label="document-desk", grow=1, height=-1) {
			if gui.layout(ui, gui.layout_style(.Column, grow=1, gap=0), label="document-workbench") {
				if !workbench_group_split_has_multiple(app) {
					when !CUSTOM_TITLEBAR {
					if gui.surface(ui, gui.layout_style(.Row, height=scaled(ui, 42), gap=2, padding=5, clip=true), role=.Subtle_Surface, key=gui.key_string("document-tabs"), label="document-tabs", material=scratchpad_surface_material(app, app.raised_surface_material), physical_height=scratchpad_surface_height(app, 0.65)) {
						scratchpad_document_tabs_build(app, ui, width=0, height=scaled(ui, 32), compact=false, show_empty=true)
					}
					}
				}
				pinned_side_open := !app.workspace_search_mode && app.pinned.visible && !app.pinned.narrow_source && f32(logical_width)-app.workspace_sidebar_width >= 760
				show_source := app.workspace_search_mode || workbench_group_split_has_multiple(app) || !git_workbench_is_document(app) || !app.pinned.visible || pinned_side_open || app.pinned.narrow_source
				app.pinned.single_pane=app.pinned.visible && !pinned_side_open && !app.pinned.narrow_source
				if app.find_open && show_source {
					find_shape := alicorn.Surface_Shape{kind=.Rectangle}
					if scratchpad_find_editor_join_enabled(app) {
						find_shape = alicorn.surface_shape_rounded_corners(alicorn.Surface_Corner_Radii{
							top_left=0 if app.connected_tab_first else SCRATCHPAD_FIND_EDITOR_JOIN_RADIUS,
							top_right=SCRATCHPAD_FIND_EDITOR_JOIN_RADIUS,
						})
					}
					// Find is the head of the sheet, so it takes the editor's paper and ink.
					find_theme := gui.style_begin(ui, alicorn.Style_Environment{theme=app.editor_theme})
					defer gui.style_end(ui, find_theme)
					if gui.surface(ui, gui.layout_style(.Column, height=scaled(ui, 84), gap=2, padding=6), role=gui.surface_role(scratchpad_editor_paper_surface_role()), label="scratchpad-find-panel", shape=find_shape) {
						if gui.row(ui, label="scratchpad-find-bar", height=scaled(ui, 36), gap=6, align=.Center) {
							_ = find_query_build(app, ui)
							if button_named(ui, gui.button(ui, "Aa", key="find-match-case", width=scaled(ui, 38), height=scaled(ui, 28), text_style=TEXT_CONTROL, state=alicorn.Button_State{selected=app.find_match_case}, variant=.Toolbar), "Match case", alicorn.Button_State{selected=app.find_match_case}) {
								app.find_match_case = !app.find_match_case
								app.find_presentation.editor_revision = 0
								find_refresh_if_needed(app)
							}
							_ = gui.tooltip(ui, "Match case")
							if button_named(ui, gui.button(ui, "W", key="find-whole-word", width=scaled(ui, 34), height=scaled(ui, 28), text_style=TEXT_CONTROL, state=alicorn.Button_State{selected=app.find_whole_word}, variant=.Toolbar), "Match whole word", alicorn.Button_State{selected=app.find_whole_word}) {
								app.find_whole_word = !app.find_whole_word
								app.find_presentation.editor_revision = 0
								find_refresh_if_needed(app)
							}
							_ = gui.tooltip(ui, "Whole word")
							find_status := ""
							if app.find_query.text == "" { find_status = "Type to find" }
							else if app.find_error != "" { find_status = app.find_error }
							else if len(app.find_presentation.matches) == 0 { find_status = "No matches" }
							else {
								find_status = fmt.tprintf("%d of %d", app.find_presentation.active_match+1, len(app.find_presentation.matches))
								if app.find_presentation.truncated { find_status = fmt.tprintf("%s+", find_status) }
							}
							gui.text(ui, find_status, text_style=TEXT_SMALL, color=gui.style_color(ui, .Muted_Text))
							if button_named(ui, gui.button(ui, "↑", key="find-previous", width=scaled(ui, 34), height=scaled(ui, 28), text_style=TEXT_CONTROL, variant=.Toolbar), "Previous match") { _ = find_move_match(app, -1) }
							if button_named(ui, gui.button(ui, "↓", key="find-next", width=scaled(ui, 34), height=scaled(ui, 28), text_style=TEXT_CONTROL, variant=.Toolbar), "Next match") { _ = find_move_match(app, 1) }
							if button_named(ui, gui.button(ui, "×", key="find-close", width=scaled(ui, 30), height=scaled(ui, 28), text_style=TEXT_CONTROL, variant=.Toolbar), "Close Find") { find_close_surface(app) }
						}
						if gui.row(ui, label="scratchpad-replace-bar", height=scaled(ui, 34), gap=6, align=.Center) {
							find_text_history_initialize(&app.find_replace_edit_history, app.find_replace_text.text)
							replacement := scratchpad_text_field(ui, "Replace with", &app.find_replace_text, gui.key_string("scratchpad-find-replace-text"), gui.layout_style(.Row, grow=1, height=scaled(ui, 32)), TEXT_BODY, "Replace with")
							app.find_replace_node = replacement.node
							if replacement.changed { find_text_history_observe(&app.find_replace_edit_history, app.find_replace_text.text) }
							can_replace := app.find_query.text != "" && len(app.find_presentation.matches) > 0 && len(app.editor_edits) == 0 && !editor_active_preedit(app)
							if button_named(ui, gui.button(ui, "Replace", key="find-replace-current", width=scaled(ui, 82), height=scaled(ui, 28), text_style=TEXT_CONTROL, state=alicorn.Button_State{disabled=!can_replace}, variant=.Toolbar), "Replace this match", alicorn.Button_State{disabled=!can_replace}) {
								_ = find_replace_current(app, rt)
							}
							if button_named(ui, gui.button(ui, "All", key="find-replace-all", width=scaled(ui, 58), height=scaled(ui, 28), text_style=TEXT_CONTROL, state=alicorn.Button_State{disabled=!can_replace}, variant=.Toolbar), "Replace all matches", alicorn.Button_State{disabled=!can_replace}) {
								_ = find_replace_all(app, rt)
							}
							if app.find_replace_message != "" { gui.text(ui, app.find_replace_message) }
						}
					}
				}

				if !show_source { app.editor_scroll_owner=0; app.editor_input_anchor_node=0 }
				pinned_split: gui.Split
			pinned_first: gui.Scope
				if pinned_side_open {
					available := f32(logical_width)-app.workspace_sidebar_width
					pinned_width := app.pinned_pane_width
					if pinned_width < 280 || pinned_width > 2048 { pinned_width = 360 }
					pinned_split, _ = gui.split_begin(ui,key=gui.key_string("scratchpad-document-pinned-split"),axis=.Horizontal,
						initial=max(320,available-pinned_width),min_first=320,min_second=280,
						style=gui.layout_style(.Row,grow=1,gap=2,clip=true),label="document-source-and-pinned-references")
					app.pinned_pane_width=max(280,available-pinned_split.position)
					pinned_first, _ = gui.split_first_begin(ui,pinned_split)
				}
				workbench_content_width := f32(logical_width)-app.workspace_sidebar_width-SHEET_MARGIN
				if pinned_side_open { workbench_content_width = pinned_split.position }
				if show_source && app.pinned.visible && app.pinned.narrow_source {
					if gui.row(ui,label="pinned-return-banner",height=30,gap=6,align=.Center) {
						label:=fmt.tprintf("Pinned · %d ranges",len(app.pinned.snapshot.ranges))
						gui.text(ui,label,style=gui.layout_style(.Row,grow=1))
						if gui.button(ui,"Show Pinned",key="pinned-show-from-source",width=112,height=26,variant=.Toolbar) {
							app.pinned.narrow_source=false
							app.pinned.focus_pending=true
						}
					}
				}
				if show_source {
					editor_theme_scope := gui.style_begin(ui, alicorn.Style_Environment{theme=app.editor_theme})
					window := app_workbench_window(app)
					if window != nil {
						workbench_pane_render_node(
							app, ui, dpi_scale, workbench_content_width,
							f32(logical_height)-SCRATCHPAD_CONTENT_TITLEBAR_HEIGHT-SHEET_MARGIN,
							window.root_node_id,
						)
					}
					gui.style_end(ui, editor_theme_scope)
				}
				if pinned_side_open {
					gui.split_first_end(ui,pinned_split,pinned_first)
					gui.split_divider(ui, pinned_split, role=.Window_Background)
					pinned_second, _ := gui.split_second_begin(ui,pinned_split)
					pinned_surface_build(app,ui,dpi_scale)
					gui.split_second_end(ui,pinned_split,pinned_second)
					gui.split_end(ui,pinned_split)
				} else if app.pinned.visible && !show_source {
					pinned_surface_build(app,ui,dpi_scale)
				}
			}
			if gui.column(ui, label="document-desk-margin", width=SHEET_MARGIN, height=1) {}
			}
			if gui.row(ui, label="document-desk-margin", height=SHEET_MARGIN) {}
		}
		gui.split_end(ui, workspace_split)
	} else {
		if gui.layout(ui, gui.layout_style(.Column, grow=1, padding=24, gap=12), label="backend-starting-card", color=gui.style_color(ui, .Surface)) {
			gui.text(ui, "Starting Scratchpad…")
		}
	}
}

// scratchpad_render_overlays describes context menus and modal surfaces above
// the workbench. Modal overlays cannot open inside a container, so they live in
// the host's overlay pass. Modals and menus take the theme the workbench
// opened on the root, so this pass opens no style scope of its own.
scratchpad_render_overlays :: proc(app: ^App, ctx: ^gui.UI) {
	rt := ctx.runtime
	previous_temp := context.temp_allocator
	context.temp_allocator = scratchpad_runtime_scratch_allocator(rt)
	defer context.temp_allocator = previous_temp
	if app.backend.started && !app.workbench_model_ready { return }
	ui := ctx

	if app.shutdown_intent == .None && app.close_document_id == "" && !app.save_as_confirmation_open && app.workspace_mutation_kind == .None && !app.settings_surface_open && !app.recent_workspaces_open && !app.command_palette_open && !app.quick_open.open && !app.symbol_picker_open {
		pinned_context_menu_build(app,ui)
		workspace_context_menu_build(app, ui)
	}

	if app.shutdown_intent != .None {
		build_shutdown_dialog(app, ui)
	} else if app.close_document_id != "" {
		if modal, modal_ok := gui.modal_begin(ui, gui.key_string("dirty-close-overlay"), gui.layout_style(.Column, grow=1, align=.Center, justify=.Center), backdrop_color=scratchpad_modal_overlay_color(app, ui)); modal_ok {
			defer gui.modal_end(ui, modal)
			dialog, _ := scratchpad_modal_surface_begin(ui, app, gui.key_string("dirty-close-dialog"), "dirty-close-dialog", gui.layout_style(.Column, width=440, height=FIT, padding=22, gap=10, clip=true))
			defer gui.surface_end(ui, dialog)
			recovery_pending := editor_document_has_recoverable_preedit(app, app.close_document_id)
			if recovery_pending {
				dialog_title(ui, "A committed text composition is waiting for recovery.")
				dialog_note(ui, "Copy it or explicitly discard it before closing this document.")
			} else {
				dialog_title(ui, "Save changes before closing?")
			}
			if document, found := find_document(&app.backend.state, app.close_document_id); found {
				dialog_path(ui, document_title(document.path))
			}
			if gui.row(ui, label="dirty-close-actions", height=scaled(ui, 44), gap=8, align=.End, justify=.End) {
				if recovery_pending {
					if gui.button(ui, "Copy Recovery", key="recovery-close-copy", width=130, height=32, text_style=TEXT_CONTROL) {
						if editor_copy_recoverable_preedit(app, rt, app.close_document_id) {
							if frame_deferred_action_schedule(app, .Close_Document, app.close_document_id) {
								clear_close_prompt(app)
							} else {
								set_error(app, "Could not queue document close until the current frame is complete.")
							}
						}
					}
					if gui.button(ui, "Discard Recovery", key="recovery-close-discard", width=140, height=32, text_style=TEXT_CONTROL) {
						if editor_discard_recoverable_preedit(app, rt, app.close_document_id) {
							if frame_deferred_action_schedule(app, .Close_Document, app.close_document_id) {
								clear_close_prompt(app)
							} else {
								set_error(app, "Could not queue document close until the current frame is complete.")
							}
						}
					}
				} else {
					if gui.button(ui, "Save & Close", key="dirty-close-save", width=130, height=32, text_style=TEXT_CONTROL, variant=.Primary) {
						if !frame_deferred_action_schedule(app, .Close_After_Save) {
							set_error(app, "Could not queue save-and-close until the current frame is complete.")
						}
					}
					if gui.button(ui, "Discard", key="dirty-close-discard", width=100, height=32, text_style=TEXT_CONTROL) {
						if !frame_deferred_action_schedule(app, .Close_With_Discard) {
							set_error(app, "Could not queue discard-and-close until the current frame is complete.")
						}
					}
				}
				if gui.button(ui, "Cancel", key="dirty-close-cancel", width=90, height=32, text_style=TEXT_CONTROL, variant=.Quiet) {
					if !frame_deferred_action_schedule(app, .Cancel_Close_Prompt) {
						set_error(app, "Could not queue close cancellation until the current frame is complete.")
					}
				}
			}
		}
	} else if app.save_as_confirmation_open {
		if modal, modal_ok := gui.modal_begin(ui, gui.key_string("save-as-confirmation-overlay"), gui.layout_style(.Column, grow=1, align=.Center, justify=.Center), backdrop_color=scratchpad_modal_overlay_color(app, ui)); modal_ok {
			defer gui.modal_end(ui, modal)
			dialog, _ := scratchpad_modal_surface_begin(ui, app, gui.key_string("save-as-confirmation-dialog"), "save-as-confirmation-dialog", gui.layout_style(.Column, width=480, height=FIT, padding=22, gap=10, clip=true))
			defer gui.surface_end(ui, dialog)
			dialog_title(ui, "Replace the existing file?")
			dialog_path(ui, app.save_as_confirmation_path)
			if gui.row(ui, label="save-as-confirmation-actions", height=scaled(ui, 44), gap=8, align=.End, justify=.End) {
				if gui.button(ui, "Replace", key="save-as-confirmation-replace", width=104, height=32, text_style=TEXT_CONTROL, variant=.Primary) {
					save_as_confirm_overwrite(app, rt)
				}
				if gui.button(ui, "Cancel", key="save-as-confirmation-cancel", width=90, height=32, text_style=TEXT_CONTROL, variant=.Quiet) {
					save_as_cancel_overwrite(app, rt)
				}
				// Replacing destroys the file's contents, so Cancel takes focus.
				_ = gui.initial_focus(ui)
			}
		}
	} else if app.workspace_mutation_kind != .None {
		workspace_mutation_build_dialog(app, ui)
	} else if app.go_to_line_open {
		if modal, modal_ok := gui.modal_begin(ui, gui.key_string("go-to-line-overlay"), gui.layout_style(.Column, grow=1, align=.Center, justify=.Center), backdrop_color=scratchpad_modal_overlay_color(app, ui)); modal_ok {
			defer gui.modal_end(ui, modal)
			dialog, _ := scratchpad_modal_surface_begin(ui, app, gui.key_string("go-to-line-dialog"), "go-to-line-dialog", gui.layout_style(.Column, width=420, height=FIT, padding=22, gap=10, clip=true))
			defer gui.surface_end(ui, dialog)
			dialog_title(ui, "Go to Line")
			app.go_to_line_query_node = scratchpad_text_field(ui, "Line number", &app.go_to_line_query, gui.key_string("go-to-line-query"), gui.layout_style(.Row, height=32), TEXT_BODY, "Line number").node
			if app.go_to_line_error != "" { dialog_note(ui, app.go_to_line_error, .Danger) }
			if gui.row(ui, label="go-to-line-actions", height=scaled(ui, 44), gap=8, align=.End, justify=.End) {
				if gui.button(ui, "Go", key="go-to-line-submit", width=80, height=32, text_style=TEXT_CONTROL, variant=.Primary) { _ = go_to_line_submit(app) }
				if gui.button(ui, "Cancel", key="go-to-line-cancel", width=88, height=32, text_style=TEXT_CONTROL, variant=.Quiet) { go_to_line_close(app, true) }
			}
		}
	} else if app.recent_workspaces_open {
		recent_workspaces_surface_build(app, ui)
	} else if app.settings_surface_open {
		settings_surface_build(app, ui, text_scale(ui))
		if app.editor_font_picker_open { scratchpad_editor_font_picker_build(app, ui) }
	} else if app.quick_open.open {
		quick_open_build(app, ui)
	} else if app.symbol_picker_open {
		symbol_picker_build(app, ui)
	} else if app.command_palette_open {
		command_palette_build(app, ui)
	}
}

// After runs only once end_frame has reconciled and laid out the described tree.
scratchpad_frame_after :: proc(app: ^App, rt: ^alicorn.Runtime) {
	app_workbench_view_close_pending_apply(app)
	scene_fixture_after_frame(app, rt)
	app_workbench_view_scroll_restore_after_frame(app, rt)
	app_workbench_view_focus_after_frame(app, rt)
	git_history_finalize_geometry(app, rt)
	if app.editor_row_trace.path != "" && app.editor_window_ready && len(app.editor_row_targets) > 0 {
		editor_row_trace_capture(
			&app.editor_row_trace,
			rt,
			app.editor_row_targets[:],
			app.editor_window.document_id,
			app.editor_window.editor_revision,
			app.editor_window.presentation_revision,
		)
	}
	if app.backend.state_generation != app.described_state_generation {
		app.state_replaced_during_description += 1
		scratchpad_diagnostic_event("command.replaced_state_during_description")
	}
	image_preview_after_frame(app, rt)
	if !app.workspace_split_restore_complete &&
	   app.workspace_split_restore_token != alicorn.RESTORE_TOKEN_NONE &&
	   app.workspace_editor_split_node != 0 {
		split_restore_state, found := alicorn.restore_state_query(
			rt, .Split, app.workspace_editor_split_node, app.workspace_split_restore_token,
		)
		if found && split_restore_state.outcome != .None &&
		   split_restore_state.outcome != .Requested && split_restore_state.outcome != .Deferred {
			app.workspace_split_restore_complete = true
		}
	}
	editor_view_restore_after_frame(app, rt, app.editor_scroll_owner)
	if app.editor_focus_pending && app.image_scroll_owner != 0 {
		if alicorn.focus(rt, app.image_scroll_owner) { app.editor_focus_pending = false }
	}
	scratchpad_error_notice_sync(app, rt)
	frame_deferred_action_run(app, rt)
	scratchpad_terminal_after_frame(app, rt)
	command_palette_restore_focus_after_frame(app, rt)
	workspace_address_restore_focus_after_frame(app, rt)
	find_restore_after_frame(app, rt)
	workspace_search_transition_after_frame(app, rt)
	workspace_search_edit_focus_transition(app, rt)
	workspace_mutation_focus_after_frame(app, rt)
	if app.go_to_line_open && app.go_to_line_focus_pending && app.go_to_line_query_node != 0 {
		if alicorn.focus(rt, app.go_to_line_query_node) {
			if text, found := alicorn.text_field_value(rt, app.go_to_line_query_node); found {
				_ = alicorn.set_text_selection(rt, app.go_to_line_query_node, 0, len(text))
			}
			app.go_to_line_focus_pending = false
		}
	}
	if app.editor_restore_scroll && app.editor_scroll_owner != 0 {
		if app.editor_restore_vertical {
			_ = alicorn.scroll_region_set_offset(rt, app.editor_scroll_owner, app.editor_restore_y, "restore per-document vertical view")
		}
		if app.editor_restore_horizontal {
			_ = alicorn.scroll_region_set_offset_x(rt, app.editor_scroll_owner, app.editor_restore_x, "restore per-document horizontal view")
		}
		app.editor_restore_scroll = false
		app.editor_restore_vertical = false
		app.editor_restore_horizontal = false
	}
	input_area_owner := app.editor_scroll_owner
	if app.pinned.editing && app.pinned.owner != 0 && alicorn.focused_node(rt) == app.pinned.owner {
		input_area_owner = app.pinned.owner
	}
	if app.editor_input_anchor_node != 0 && input_area_owner != 0 {
		geometry := alicorn.text_node_caret_geometry(
			rt,
			app.editor_input_anchor_node,
			alicorn.Text_Position{byte=app.editor_input_anchor_byte, affinity=app.editor_input_anchor_affinity},
		)
		if geometry.valid {
			area := alicorn.Text_Input_Area{
				rect=alicorn.Rect{geometry.rect.x, geometry.rect.y, 1, max(geometry.rect.h, EDITOR_ROW_HEIGHT*editor_text_scale_effective(app))},
				cursor_x=0,
			}
			_ = alicorn.text_input_target_area_set(rt, input_area_owner, area)
		}
	}
	editor_reveal_after_frame(app, rt)
	pinned_after_frame(app,rt)
	editor_focus_cue_after_frame(app, rt)
	if app.smoke && app.backend.started && app.backend.state.revision > 0 { app.smoke_rendered = true }
	session_ui_after_frame(app, rt)
	scratchpad_application_assets_build_completed(app)
}

build_startup_notice :: proc(app: ^App, ui: ^gui.UI) {
	if app == nil || ui == nil || app.recovery_notice_dismissed || app.backend.state.startup_notice == "" { return }
	if gui.layout(ui, gui.layout_style(.Column, height=72, padding=6, gap=4), label="scratchpad-startup-notice", color=gui.style_color(ui, .Subtle_Surface)) {
		gui.text(ui, app.backend.state.startup_notice, style=gui.layout_style(.Row, height=42), text_style=alicorn.Text_Style{overflow=.Wrap})
		if gui.button(ui, "Dismiss", key="scratchpad-startup-notice-dismiss", width=82, height=24) {
			app.recovery_notice_dismissed = true
		}
	}
}

scratchpad_content_titlebar_metrics :: proc(app: ^App, host: gui.Application_Context, metrics: alicorn.Window_Chrome_Metrics) {
	if app == nil { return }
	app.window_chrome_metrics = metrics
}

scratchpad_content_titlebar_layout :: proc(app: ^App, host: gui.Application_Context) -> alicorn.Window_Chrome_Layout {
	if app == nil { return {} }
	return alicorn.Window_Chrome_Layout{
		header=app.window_chrome_header_node,
		regions=app.window_chrome_regions[:app.window_chrome_region_count],
	}
}

scratchpad_content_titlebar_region_add :: proc(
	app: ^App,
	node: alicorn.Node_ID,
	kind: alicorn.Window_Chrome_Region_Kind,
) {
	if app == nil || node == 0 || app.window_chrome_region_count >= len(app.window_chrome_regions) { return }
	// Interactive targets win where their enlarged grab bounds meet blank
	// titlebar space (notably the workspace divider).
	insert := app.window_chrome_region_count
	if kind == .Interactive {
		for region, index in app.window_chrome_regions[:app.window_chrome_region_count] {
			if region.kind == .Window_Drag { insert = index; break }
		}
	}
	for index := app.window_chrome_region_count; index > insert; index -= 1 {
		app.window_chrome_regions[index] = app.window_chrome_regions[index-1]
	}
	app.window_chrome_regions[insert] = alicorn.Window_Chrome_Region{node=node, kind=kind}
	app.window_chrome_region_count += 1
}

Workspace_Panel_Tabs_Nodes :: struct {
	row:           alicorn.Node_ID,
	workspace_path: alicorn.Node_ID,
	search:         alicorn.Node_ID,
}

scratchpad_workspace_panel_tabs_build :: proc(
	app: ^App,
	ui: ^gui.UI,
	style: alicorn.Layout_Style,
	button_height: f32,
	register_chrome_regions := false,
) -> Workspace_Panel_Tabs_Nodes {
	result := Workspace_Panel_Tabs_Nodes{}
	if app == nil || ui == nil { return result }
	rt := gui.runtime_of(ui)
	row, row_open := gui.layout_begin(ui, style, key=gui.key_string("workspace-panel-tabs"), label="workspace-panel-tabs")
	if !row_open { return result }
	result.row = row.node
	// Put the current workspace path in the top utility bar. This region stays
	// a native drag target; the path is informational and clipped when needed.
	if gui.layout(ui, gui.layout_style(.Row, grow=1, height=button_height), key=gui.key_string("workspace-panel-root-path"), label="workspace-panel-root-path") {
		result.workspace_path = gui.current_container(ui)
		path := app.backend.state.workspace_root if app.backend.state.has_workspace else "No workspace open"
		if app.workspace_address_open {
			app.workspace_address_node = scratchpad_text_field(ui, "Workspace address", &app.workspace_address_query,
				gui.key_string("workspace-panel-root-path-text"),
				gui.layout_style(.Row, grow=1, height=button_height, clip=true),
				alicorn.Text_Style{font_size=12, overflow=.Ellipsis}).node
		} else {
			// The folder's name is what a person looks for. The whole path is the
			// button's spoken name and its tooltip.
			name, _ := path_split(path)
			button, open := gui.button_begin(ui, path, key=gui.key_string("workspace-panel-root-path-text"),
				style=gui.layout_style(.Row, grow=1, height=button_height, padding=6, gap=4, align=.Center, clip=true),
				presentation=.Surface, look=look_icon())
			if open {
				gui.text(ui, name if name != "" else path, style=gui.layout_style(.Row, grow=1, height=FIT), text_style=TEXT_STRONG, color=gui.style_color(ui, .Text))
				gui.button_end(ui, button)
			}
			if button.activated { workspace_address_open_surface(app, rt) }
		}
		if register_chrome_regions { scratchpad_content_titlebar_region_add(app, result.workspace_path, .Interactive) }
		workspace_address_shortcut := "Ctrl+L"
		when ODIN_OS == .Darwin { workspace_address_shortcut = "⌘L" }
		_ = gui.tooltip(ui, fmt.tprintf("%s · %s", path, workspace_address_shortcut))
	}
	search_clicked: bool
	result.search, search_clicked = glyph_button_node(ui, "Search Workspace", .Search, gui.key_string("workspace-panel-search"), 30)
	if register_chrome_regions { scratchpad_content_titlebar_region_add(app, result.search, .Interactive) }
	_ = gui.tooltip(ui, fmt.tprintf("Search Workspace · %s", shortcut_label("Ctrl/Cmd+Shift+F")))
	if search_clicked {
		workspace_search_open_surface(app)
	}
	gui.layout_end(ui, row)
	if app.workspace_address_open && result.workspace_path != 0 {
		_ = gui.interaction_scope(ui, result.workspace_path, rawptr(app), gui.Interaction_Scope_Options{
			keys={.Escape, .Up, .Down},
			on_text_change=workspace_address_scope_text_change,
		})
		for {
			event, found := gui.interaction_event_next(ui, result.workspace_path)
			if !found { break }
			if event.kind == .Key { _ = workspace_address_handle_key(app, rt, event.key) }
		}
	}
	return result
}

git_sidebar_navigation_build :: proc(app: ^App, ui: ^gui.UI) {
	if app == nil || ui == nil { return }
	if gui.surface(ui, gui.layout_style(.Row, height=scaled(ui, 32), padding=3, gap=2, align=.Center), role=.Surface, label="workspace-sidebar-navigation",
		shape={kind=.Rounded_Rectangle, corner_radius=ROW_RADIUS+3}) {
		if gui.button(ui, "Files", key=gui.key_string("workspace-sidebar-files"), grow=1, height=scaled(ui, 26),
			state=alicorn.Button_State{selected=!app.git.sidebar_open}, look=look_segment(), text_style=TEXT_STRONG) {
			if app.git.sidebar_open {
				app.git.sidebar_open = false
			}
		}
		if gui.button(ui, "Git", key=gui.key_string("workspace-sidebar-git"), grow=1, height=scaled(ui, 26),
			state=alicorn.Button_State{selected=app.git.sidebar_open}, look=look_segment(), text_style=TEXT_STRONG) {
			if !app.git.sidebar_open {
				app.git.sidebar_open = true
				app.workspace_projection_mode = false
			}
		}
		_ = gui.tooltip(ui, "Local Source Control")
	}
}

workspace_projection_select :: proc(app: ^App, rt: ^alicorn.Runtime, kind: string) {
	if app == nil || rt == nil { return }
	document, found := find_document(&app.backend.state, app.backend.state.active)
	if !found || document.language != "markdown" { return }
	if !workspace_search_deactivate(app, rt) { return }
	changed := !app.workspace_projection_mode || app.structural_projection_kind != kind
	app.workspace_projection_mode = true
	if changed {
		app.structural_projection_kind = kind
		app.structural_view_scroll_owner = 0
		projection_sidebar_window_clear(app)
	}
}

scratchpad_sidebar_titlebar_build :: proc(app: ^App, ui: ^gui.UI) {
	if app == nil || ui == nil || app.window_chrome_metrics.header.h <= 0 { return }
	metrics := app.window_chrome_metrics
	header: alicorn.Node_ID
	// This is in the first Split pane. Let cross-axis stretch use the
	// resolved pane width so retained splitter drags resize the switcher
	// without an application description or stale sidebar-width snapshot.
	if gui.layout(ui, gui.layout_style(.Row, height=metrics.header.h, gap=0, align=.Center, clip=true), label="scratchpad-titlebar-sidebar-band") {
		header = gui.current_container(ui)
		if header == 0 { return }
		leading_width := f32(8)
		when ODIN_OS == .Darwin {
			// AppKit owns the traffic-light rectangles; content_start_x already
			// includes their right edge and a small native safe-area gap.
			leading_width = max(metrics.content_start_x, f32(8))
		}
		leading: alicorn.Node_ID
		if gui.layout(ui, gui.layout_style(.Row, width=leading_width, height=metrics.header.h), label="scratchpad-titlebar-sidebar-leading-reserve") {
			leading = gui.current_container(ui)
			when ODIN_OS == .Windows {
				// The small left inset is ordinary titlebar background and remains a
				// useful native drag target beside the workspace controls.
				scratchpad_content_titlebar_region_add(app, leading, .Window_Drag)
			}
		}
		tabs := scratchpad_workspace_panel_tabs_build(
			app,
			ui,
			style=gui.layout_style(.Row, grow=1, height=32, gap=2, align=.Center, clip=true),
			button_height=30,
			register_chrome_regions=true,
		)
		_ = tabs
		drag_space: alicorn.Node_ID
		if gui.layout(ui, gui.layout_style(.Row, width=8, height=metrics.header.h), label="scratchpad-titlebar-sidebar-drag-space") {
			drag_space = gui.current_container(ui)
			scratchpad_content_titlebar_region_add(app, drag_space, .Window_Drag)
		}
	}
}

// This header is the first child of the same Split pane as document-surface.
// A retained splitter drag therefore moves both at once, without re-description
// or a previous-frame geometry snapshot in the application.
scratchpad_document_titlebar_build :: proc(app: ^App, ui: ^gui.UI, logical_width: int) {
	if app == nil || ui == nil || app.window_chrome_metrics.header.h <= 0 { return }
	metrics := app.window_chrome_metrics
	header: alicorn.Node_ID
	if gui.layout(ui, gui.layout_style(.Row, height=metrics.header.h, gap=0, align=.Center, clip=true), label="scratchpad-content-titlebar") {
		header = gui.current_container(ui)
		visible_tabs := 0
		if window := app_workbench_window(app); window != nil && len(window.groups) == 1 {
			visible_tabs = app_workbench_tab_count(app, window.groups[0].id)
		}
		if visible_tabs > 0 {
			tabs: alicorn.Node_ID
			if gui.layout(ui, gui.layout_style(.Row, grow=1, max_width=f32(visible_tabs)*180,
					height=metrics.header.h, align=.Center, clip=true), label="scratchpad-titlebar-tabs-region") {
				tabs = gui.current_container(ui)
				scratchpad_content_titlebar_region_add(app, tabs, .Interactive)
				scratchpad_document_tabs_build(app, ui, width=0, height=metrics.header.h, compact=true, show_empty=false)
			}
		}
		// The native controls retain their host-owned rectangles. Reserving their
		// measured width here also leaves a usable blank drag target beside tabs.
		right_reserve := f32(0)
		if metrics.content_end_x > 0 { right_reserve = max(f32(logical_width)-metrics.content_end_x, 0) }
		if gui.layout(ui, gui.layout_style(.Row, width=SCRATCHPAD_CONTENT_TITLEBAR_DRAG_WIDTH+right_reserve, height=metrics.header.h), label="scratchpad-titlebar-trailing-reservation") {
		}
	}
	scratchpad_content_titlebar_region_add(app, header, .Window_Drag)
}

scratchpad_content_titlebar_build :: proc(app: ^App, ui: ^gui.UI, logical_width: int) {
	if app == nil || ui == nil { return }
	app.window_chrome_header_node = 0
	app.window_chrome_region_count = 0
	metrics := app.window_chrome_metrics
	if metrics.header.h <= 0 { return }
	window_width := f32(max(logical_width, 0))
	leading_width := clamp(metrics.content_start_x, 0, window_width)
	content_end_x := metrics.content_end_x
	if content_end_x <= 0 { content_end_x = window_width }
	content_end_x = clamp(content_end_x, leading_width, window_width)
	available_width := max(content_end_x-leading_width, 0)
	header: alicorn.Node_ID
	if gui.layout(ui, gui.layout_style(.Row, height=metrics.header.h, gap=0, align=.Center, clip=true), label="scratchpad-content-titlebar") {
		header = gui.current_container(ui)
		app.window_chrome_header_node = header

		leading_drag: alicorn.Node_ID
		if gui.layout(ui, gui.layout_style(.Row, width=leading_width, height=metrics.header.h), label="scratchpad-titlebar-leading-drag") {
			leading_drag = gui.current_container(ui)
			scratchpad_content_titlebar_region_add(app, leading_drag, .Window_Drag)
		}
		middle: alicorn.Node_ID
		if gui.layout(ui, gui.layout_style(.Row, width=available_width, height=metrics.header.h, align=.Center, clip=true), label="scratchpad-titlebar-content-band") {
			middle = gui.current_container(ui)

			visible_tabs := 0
			if window := app_workbench_window(app); window != nil && len(window.groups) == 1 {
				visible_tabs = app_workbench_tab_count(app, window.groups[0].id)
			}
			drag_reserve := min(160, available_width*0.2)
			tab_width := min(f32(visible_tabs)*scaled(ui, SCRATCHPAD_TAB_MAX_WIDTH), max(available_width-drag_reserve, 0))
			if visible_tabs > 0 && tab_width > 0 {
				tab_region: alicorn.Node_ID
				if gui.layout(ui, gui.layout_style(.Row, width=tab_width, height=metrics.header.h, align=.Center, clip=true), label="scratchpad-titlebar-tabs-region") {
					tab_region = gui.current_container(ui)
					scratchpad_content_titlebar_region_add(app, tab_region, .Interactive)
					scratchpad_document_tabs_build(
						app, ui, width=tab_width,
						height=metrics.header.h,
						compact=true,
						show_empty=false,
					)
				}
			}

			trailing_drag: alicorn.Node_ID
			if gui.layout(ui, gui.layout_style(.Row, grow=1, height=metrics.header.h), label="scratchpad-titlebar-trailing-drag") {
				trailing_drag = gui.current_container(ui)
				scratchpad_content_titlebar_region_add(app, trailing_drag, .Window_Drag)
			}
		}
	}
}

scratchpad_document_tabs_build :: proc(
	app: ^App,
	ui: ^gui.UI,
	width, height: f32,
	compact: bool,
	show_empty: bool,
) {
	if app == nil || ui == nil { return }
	window := app_workbench_window(app)
	if window == nil || len(window.groups) != 1 {
		if show_empty && (window == nil || len(window.groups) == 0) {
			gui.text(ui, "No views open", style=gui.layout_style(.Row, grow=1, height=height))
		}
		return
	}
	scratchpad_workbench_group_tabs_build(
		app, ui, window.groups[0].id, width, height, compact, show_empty,
	)
}

scratchpad_document_tab_selection_is_noop :: proc(
	app: ^App,
	group_id: Pane_Group_ID,
	view_id: View_ID,
	document_id: string,
) -> bool {
	if app == nil || document_id == "" || app.workspace_search_mode { return false }
	if app.pinned.visible && app.pinned.single_pane { return false }
	window := app_workbench_window(app)
	if window == nil || window.focused_group_id != group_id { return false }
	group_index := workbench_group_find(window, group_id)
	view_index := workbench_view_find(window, view_id)
	if group_index < 0 || view_index < 0 || window.groups[group_index].active_view_id != view_id { return false }
	view := window.views[view_index]
	return view.kind == .Editor && view.resource.id == document_id && app.backend.state.active == document_id
}

scratchpad_document_tabs_reorder_motion :: proc(
	app: ^App,
	ui: ^gui.UI,
	documents: []bridge.State_Document,
	tab_document_indices: []int,
	tab_nodes: []alicorn.Node_ID,
	enabled: bool,
) {
	if app == nil || ui == nil || len(tab_nodes) != len(tab_document_indices) { return }
	rt := gui.runtime_of(ui)
	if app.workspace_drag_motion_reset_pending {
		intent := gui.Motion_Intent.Settle
		if app.workspace_drag_motion_reset_snap { intent = .Snap }
		for node in tab_nodes {
			_ = gui.motion(ui, node, gui.Motion_Target{
				translation={}, clip_policy=gui.Motion_Clip_Policy.Follow_Visual,
				has_translation=true,
			}, intent)
		}
		app.document_tab_reorder_motion_cleanup_needed = false
		app.document_tab_reorder_motion_signature = 0
		app.workspace_drag_motion_reset_pending = false
		app.workspace_drag_motion_reset_snap = false
	}
	if !enabled || app.workspace_drag_kind != .Tabs || app.workspace_drag_source_document_id == "" { return }

	order := make([dynamic]string, 0, len(tab_document_indices), allocator=context.temp_allocator)
	defer delete(order)
	for index in tab_document_indices { append(&order, documents[index].id) }
	if app.workspace_drag_target.namespace == TAB_SEMANTIC_NAMESPACE &&
		(app.workspace_drag_position == .Before || app.workspace_drag_position == .After) {
		target_id := ""
		for document in documents {
			if document_tab_semantic_id(document.id) == app.workspace_drag_target {
				target_id = document.id
				break
			}
		}
		if target_id != "" {
			proposed, _ := workspace_tab_order_after_drop(
				documents,
				app.workspace_drag_source_document_id,
				target_id,
				app.workspace_drag_position,
				context.temp_allocator,
			)
			if len(proposed) == len(order) {
				copy(order[:], proposed[:])
			}
			delete(proposed)
		}
	}

	stride: f32 = 0
	if len(tab_nodes) > 1 {
		first, first_ok := alicorn.node_info(rt, tab_nodes[0])
		second, second_ok := alicorn.node_info(rt, tab_nodes[1])
		if first_ok && second_ok { stride = second.bounds.x-first.bounds.x }
	}
	signature := workspace_tab_reorder_order_signature(order[:], stride)
	signature = scratchpad_motion_policy_hash_u64(
		signature,
		scratchpad_motion_policy_signature(app, rt, app.workbench_theme),
	)
	if signature == app.document_tab_reorder_motion_signature { return }

	any_offset := false
	for node, index in tab_nodes {
		document_id := documents[tab_document_indices[index]].id
		if document_id == app.workspace_drag_source_document_id { continue }
		delta := workspace_tab_reorder_translation(order[:], document_id, index, stride)
		if delta != 0 { any_offset = true }
		_ = gui.motion(ui, node, gui.Motion_Target{
			translation=gui.Motion_Vector2{x=f64(delta)},
			clip_policy=gui.Motion_Clip_Policy.Follow_Visual,
			has_translation=true,
		}, .Settle)
	}
	app.document_tab_reorder_motion_signature = signature
	if any_offset { app.document_tab_reorder_motion_cleanup_needed = true }
}

workspace_tab_reorder_order_signature :: proc(order: []string, stride: f32) -> u64 {
	hash: u64 = 14_695_981_039_346_656_037
	for id in order {
		for character in id { hash = (hash ~ u64(character)) * 1_099_511_628_211 }
		hash = (hash ~ 0xff) * 1_099_511_628_211
	}
	hash = (hash ~ u64(transmute(u32)stride)) * 1_099_511_628_211
	if hash == 0 { hash = 1 }
	return hash
}
