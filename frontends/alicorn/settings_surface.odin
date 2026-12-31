package main

import "core:fmt"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"

Settings_Category :: enum { Appearance, Editor, Workspace, Accessibility }

SETTINGS_CATEGORY_NAMES :: [Settings_Category]string{
	.Appearance="Appearance", .Editor="Editor", .Workspace="Workspace", .Accessibility="Accessibility",
}
SETTINGS_EDITOR_PREVIEW :: "Aa Bb Cc    0O 1lI\nThe quick brown fox jumps over the lazy dog.\nfn main() { let total = 123.456; }"

// The Settings page uses intrinsic row and column sizing. Alicorn derives the
// scroll extent from the fit-content form in the same layout pass.
Settings_Form :: struct {
	ui: ^gui.UI,
	rt: ^alicorn.Runtime,
	scale, gap: f32,
}

settings_form_row :: proc(form: ^Settings_Form, height: f32 = alicorn.LAYOUT_SIZE_FIT_CONTENT, min_height: f32 = 0) -> alicorn.Layout_Style {
	return gui.layout_style(.Row, width=-1, height=height, min_height=min_height)
}

// settings_form_text is an explanation unless it is given a size and a weight.
settings_form_text :: proc(form: ^Settings_Form, key, value: string, size: f32 = 13, weight := alicorn.FONT_WEIGHT_REGULAR) {
	if form.ui == nil { return }
	role := alicorn.Style_Color_Role.Text if weight != alicorn.FONT_WEIGHT_REGULAR else .Muted_Text
	gui.text(form.ui, value, key=key, style=settings_form_row(form), text_style=alicorn.Text_Style{font_size=size, font_weight=weight, overflow=.Wrap}, color=gui.style_color(form.ui, role))
}

// settings_form_heading names a setting, and stands apart from the one above it.
settings_form_heading :: proc(form: ^Settings_Form, key, value: string) {
	if form.ui == nil { return }
	if gui.column(form.ui, key=gui.key_string(fmt.tprintf("%s-space", key)), width=1, height=8*form.scale, label="settings-heading-space") {}
	settings_form_text(form, key, value, 14, alicorn.FONT_WEIGHT_SEMIBOLD)
}

// settings_form_control is the size of a menu or a button that opens something.
settings_form_control :: proc(form: ^Settings_Form, height: f32) -> alicorn.Layout_Style {
	style := settings_form_row(form, height)
	style.max_width = 380*form.scale
	return style
}

settings_form_checkbox :: proc(form: ^Settings_Form, key, label: string, value: ^bool, disabled := false) -> bool {
	style := settings_form_row(form, min_height=34*form.scale)
	if form.ui == nil || value == nil { return false }
	return gui.checkbox(form.ui, label, value, key=gui.key_string(key), style=style, disabled=disabled)
}

settings_category_select :: proc(app: ^App, rt: ^alicorn.Runtime, category: Settings_Category) {
	if app.settings_category == category { return }
	app.settings_category = category
	if scroll, found := alicorn.node_by_key(rt, gui.key_string("scratchpad-settings-scroll"), .Scroll_Region); found {
		_ = alicorn.scroll_region_set_offset(rt, scroll, 0, "Scratchpad Settings category changed")
	}
}

settings_surface_build :: proc(
	app: ^App, ui: ^gui.UI, text_scale: f32 = 1,
	navigation_style: Maybe(Settings_Navigation_Style) = nil,
) {
	if app == nil || ui == nil { return }
	rt := gui.runtime_of(ui)
	scale := max(text_scale, 1)
	viewport := alicorn.viewport_bounds(rt)
	outer_margin := max(12, 24/scale)
	panel_width := min(920*scale, max(viewport.w-2*outer_margin, 1))
	panel_height := min(680*scale, max(viewport.h-2*outer_margin, 1))
	padding := max(10, 20/scale)
	gap := max(8, 12/scale)
	control_height := 34*scale
	wide := panel_width >= 760*scale
	navigation_width := f32(184)*scale
	content_width := panel_width-2*padding
	if wide { content_width -= navigation_width+gap }
	// Always reserve the vertical scrollbar lane: switching pages cannot change
	// the width used for measurement or create a scrollbar/wrapping feedback loop.
	form_width := min(620*scale, max(content_width-32-alicorn.SCROLLBAR_THICKNESS, 1))
	names := SETTINGS_CATEGORY_NAMES

	modal_blur_enabled := !app.editor_font_picker_open
	if modal, modal_ok := gui.modal_begin(ui, gui.key_string("scratchpad-settings-overlay"), gui.layout_style(.Column, grow=1, align=.Center, justify=.Center), backdrop_color=scratchpad_modal_overlay_color(app, ui)); modal_ok {
		defer gui.modal_end(ui, modal)
		if gui.surface(ui, gui.layout_style(.Column, width=panel_width, height=panel_height, padding=padding, gap=gap, clip=true), role=.Surface, key=gui.key_string("scratchpad-settings"), label="scratchpad-settings", shape=scratchpad_surface_shape(app, PANEL_RADIUS), stroke=gui.border(1, gui.style_color(ui, .Border)), material=scratchpad_surface_material(app, app.floating_surface_material), physical_height=scratchpad_surface_height(app, 1), fill=scratchpad_modal_panel_fill(app, ui, translucent=modal_blur_enabled), backdrop_effect=scratchpad_modal_backdrop_effect(app, ui, enabled=modal_blur_enabled)) {
			if gui.row(ui, label="scratchpad-settings-header", height=36*scale, align=.Center) {
				if gui.column(ui, width=8, height=1, label="settings-heading-space") {}
				gui.text(ui, "Settings", key="settings-heading", style=gui.layout_style(.Row, grow=1), text_style=alicorn.Text_Style{font_size=20, font_weight=alicorn.FONT_WEIGHT_SEMIBOLD, overflow=.Ellipsis})
			}
			if gui.layout(ui, label="scratchpad-settings-body", style=gui.layout_style(wide ? .Row : .Column, grow=1, gap=gap, clip=true)) {
				if wide {
					if gui.column(ui, width=navigation_width, height=-1, gap=2, key=gui.key_string("settings-navigation"), label="settings-navigation") {
						style := navigation_style.? or_else settings_navigation_style(app, ui, control_height)
						for category in Settings_Category {
							if settings_navigation_button(ui, category, names[category], app.settings_category == category,
								navigation_width, style) {
								settings_category_select(app, rt, category)
							}
						}
					}
				} else {
					options: [4]alicorn.Select_Option
					for category in Settings_Category { options[int(category)] = alicorn.Select_Option{key=u64(category)+1, label=names[category]} }
					choice := gui.select(ui, "Settings category", options[:], u64(app.settings_category)+1, gui.key_string("settings-category-select"), style=gui.layout_style(.Row, width=-1, height=control_height))
					if choice.changed { settings_category_select(app, rt, Settings_Category(choice.selected_key-1)) }
				}
				form := Settings_Form{ui=ui, rt=rt, scale=scale, gap=max(8, 8*scale)}
				region, _ := gui.scroll_region_begin(ui,
					key=gui.key_string("scratchpad-settings-scroll"),
					content_height_auto=true,
					line_height=32,
					style=gui.layout_style(.Column, grow=1, padding=max(8, 16/scale), clip=true),
					label="scratchpad-settings-scroll",
					axes=.Vertical,
					scrollbars=.Auto,
					focusable=true,
				)
				if gui.layout(ui, gui.layout_style(.Column, width=form_width, height=alicorn.LAYOUT_SIZE_FIT_CONTENT, gap=form.gap), key=gui.key_string("settings-form"), label="settings-form") {
					settings_page_build(app, &form)
				}
				gui.scroll_region_end(ui, region)
			}
			// The note wraps, so the footer is as tall as it needs to be.
			if gui.layout(ui, gui.layout_style(.Row, height=FIT, min_height=control_height, gap=12, align=.Center), label="scratchpad-settings-footer") {
				gui.text(ui, "Theme previews are saved when you choose Done", key="settings-save-note", style=gui.layout_style(.Row, grow=1), text_style=TEXT_NOTE, color=gui.style_color(ui, .Muted_Text))
				if gui.button(ui, "Cancel", key="settings-cancel", text_style=TEXT_CONTROL, width=max(88, 80*scale), height=control_height, variant=.Quiet) {
					settings_surface_cancel(app, rt)
				}
				done_label := "Done"
				if app.theme_compile_pending { done_label = "Applying…" }
				if gui.button(ui, done_label, key="settings-done", text_style=TEXT_CONTROL, width=max(88, 80*scale), height=control_height, state=alicorn.Button_State{disabled=app.theme_compile_pending}, variant=.Primary) { settings_surface_close(app) }
			}
		}
	}
	if app.theme_customize_open { settings_theme_customize_dialog_build(app, ui, control_height) }
}

settings_page_build :: proc(app: ^App, form: ^Settings_Form) {
	ui, rt := form.ui, form.rt
	control_height := 34*form.scale
	switch app.settings_category {
	case .Appearance:
		settings_form_text(form, "settings-page-title", "Appearance", 20, alicorn.FONT_WEIGHT_SEMIBOLD)
		settings_form_text(form, "settings-appearance-note", "Choose the colors and surface treatment used by the workbench and document editor.")
		settings_form_heading(form, "settings-theme-heading", "Color theme")
		style := settings_form_control(form, control_height)
		if ui != nil {
			options := make([]alicorn.Select_Option, 4+len(app.installed_themes), context.temp_allocator)
			options[0] = {key=1, label="Warm"}
			options[1] = {key=2, label="Cool Light"}
			options[2] = {key=3, label="Charcoal & Ink"}
			options[3] = {key=4, label="Catppuccin Mocha"}
			for entry, index in app.installed_themes {
				options[4+index] = {key=u64(5+index), label=entry.name}
			}
			selected_id := app.selected_theme_id
			if app.theme_compile_pending && app.theme_compile_requested_id != "" { selected_id = app.theme_compile_requested_id }
			selected_key: u64 = 1
			for index in 0..<4 {
				ids := [?]string{SCRATCHPAD_THEME_BUILTIN_WARM, SCRATCHPAD_THEME_BUILTIN_COOL, SCRATCHPAD_THEME_BUILTIN_CHARCOAL, SCRATCHPAD_THEME_BUILTIN_MOCHA}
				if selected_id == ids[index] { selected_key = u64(index+1) }
			}
			for entry, index in app.installed_themes { if selected_id == entry.id { selected_key = u64(index+5) } }
			choice := gui.select(ui, "Color theme", options, selected_key, gui.key_string("settings-color-theme"), style=style)
			if choice.changed {
				selected := ""
				if choice.selected_key >= 1 && choice.selected_key <= 4 {
					ids := [?]string{SCRATCHPAD_THEME_BUILTIN_WARM, SCRATCHPAD_THEME_BUILTIN_COOL, SCRATCHPAD_THEME_BUILTIN_CHARCOAL, SCRATCHPAD_THEME_BUILTIN_MOCHA}
					selected = ids[choice.selected_key-1]
				} else {
					index := int(choice.selected_key-5)
					if index >= 0 && index < len(app.installed_themes) { selected = app.installed_themes[index].id }
				}
				if selected != "" && !frame_deferred_action_schedule(app, .Theme_Select, selected) { set_error(app, "Could not queue the selected color theme.") }
			}
		}
		if app.theme_compile_pending {
			pending_name := app.theme_compile_requested_id
			pending_label := fmt.tprintf("Loading theme… %s", pending_name)
			settings_form_text(form, "settings-theme-pending", pending_label)
		}
		if app.theme_compile_error != "" { settings_form_text(form, "settings-theme-error", app.theme_compile_error) }
		settings_form_heading(form, "settings-surface-treatment-heading", "Surface treatment")
		style = settings_form_control(form, control_height)
		if ui != nil {
			options := [?]alicorn.Select_Option{{key=1, label="Standard"}, {key=2, label="Flat"}, {key=3, label="Workbench Relief"}}
			choice := gui.select(ui, "Surface treatment", options[:], u64(app.surface_treatment)+1, gui.key_string("settings-surface-treatment"), style=style)
			if choice.changed {
				values := [?]string{"standard", "flat", "workbench-relief"}
				if !frame_deferred_action_schedule(app, .Theme_Treatment, values[choice.selected_key-1]) { set_error(app, "Could not queue the surface treatment.") }
			}
		}
		settings_form_text(form, "settings-theme-treatment-note", "Color themes and surface depth are independent. Installed themes are local JSON files.")
		style = settings_form_row(form, control_height)
		if ui != nil {
			if gui.row(ui, label="settings-theme-actions", height=control_height, gap=8, align=.Start) {
				if gui.button(ui, "Reload themes", key="settings-theme-reload", text_style=TEXT_CONTROL, height=control_height) {
					if !scratchpad_theme_catalog_reload(app) { set_error(app, "Could not reload the local theme folder.") }
				}
				if gui.button(ui, "Import…", key="settings-theme-import", text_style=TEXT_CONTROL, height=control_height) {
					if !frame_deferred_action_schedule(app, .Theme_Import) { set_error(app, "Could not open the theme import dialog.") }
				}
				if gui.button(ui, "Duplicate & customize…", key="settings-theme-customize", text_style=TEXT_CONTROL, height=control_height) {
					settings_theme_customize_open(app)
				}
			}
		}
		settings_form_text(form, "settings-theme-format-note", "Themes use Alicorn's versioned JSON color format. Scratchpad ignores surface materials so Flat and Relief remain independent.")
	case .Editor:
		settings_form_text(form, "settings-page-title", "Editor", 20, alicorn.FONT_WEIGHT_SEMIBOLD)
		settings_form_heading(form, "settings-semantic-zoom-label", "Semantic zoom wheel gesture")
		zoom_style := settings_form_control(form, control_height)
		if ui != nil {
			options := [?]alicorn.Select_Option{{key=1, label="Ctrl/Cmd + Alt/Option + wheel"}, {key=2, label="Ctrl/Cmd + Shift + wheel"}, {key=3, label="Disabled"}}
			choice := gui.select(ui, "Semantic zoom wheel gesture", options[:], u64(app.semantic_zoom_wheel)+1, gui.key_string("settings-semantic-zoom-wheel"), style=zoom_style)
			if choice.changed { app.semantic_zoom_wheel = Semantic_Zoom_Wheel(choice.selected_key-1); scratchpad_preferences_save(app) }
		}
		settings_form_text(form, "settings-semantic-zoom-note", "Changes source visibility through Full, Focus, Skim, and Overview. Font zoom keeps its existing shortcuts.")
		settings_form_text(form, "settings-editor-font-note", "Choose a font for your documents. The workbench font stays the same.")
		settings_form_heading(form, "settings-editor-font-family-label", "Font family")
		family := app.editor_font_family
		if family == "" { family = "Atkinson Hyperlegible Mono" }
		style := settings_form_control(form, control_height)
		if ui != nil {
			style.padding, style.gap, style.align = 10*form.scale, 10*form.scale, .Center
			button, button_open := gui.button_begin(ui, "", key=gui.key_string("settings-editor-font-family"), style=style, variant=.Default)
			if button_open {
				_ = gui.semantic_describe(ui, .Button, fmt.tprintf("Choose editor font family: %s", family), actions=alicorn.Semantic_Actions{.Press})
				gui.text(ui, family, key="settings-editor-font-family-value", style=gui.layout_style(.Row, grow=1), text_style=TEXT_PICKER)
				_ = gui.icon(ui, .Chevron_Down, key=gui.key_string("settings-editor-font-family-chevron"), size=14*form.scale)
				gui.button_end(ui, button)
			}
			if button.activated { scratchpad_editor_font_picker_open(app) }
		}
		settings_form_heading(form, "settings-editor-font-size-label", "Font size")
		size_control_height := control_height
		style = settings_form_control(form, size_control_height)
		size := scratchpad_editor_font_size(app)
		if ui != nil {
			style.gap, style.align = 8, .Center
			if gui.layout(ui, label="settings-editor-font-size-controls", style=style) {
				if button_named(ui, gui.button(ui, "−", key="settings-editor-font-size-down", text_style=TEXT_CONTROL, width=control_height, height=control_height, state=alicorn.Button_State{disabled=size <= EDITOR_FONT_SIZE_MIN}), "Decrease editor font size", alicorn.Button_State{disabled=size <= EDITOR_FONT_SIZE_MIN}) { _ = scratchpad_editor_font_request(app, app.editor_font_family, max(EDITOR_FONT_SIZE_MIN, size-1)) }
				if gui.layout(ui, gui.layout_style(.Row, grow=1, height=size_control_height, align=.Center, justify=.Center), label="settings-editor-font-size-display") {
					gui.text(ui, fmt.tprintf("%.1f px", size), key="settings-editor-font-size-value", style=gui.layout_style(.Row, width=FIT, height=FIT), text_style=TEXT_PICKER)
				}
				if button_named(ui, gui.button(ui, "+", key="settings-editor-font-size-up", text_style=TEXT_CONTROL, width=control_height, height=control_height, state=alicorn.Button_State{disabled=size >= EDITOR_FONT_SIZE_MAX}), "Increase editor font size", alicorn.Button_State{disabled=size >= EDITOR_FONT_SIZE_MAX}) { _ = scratchpad_editor_font_request(app, app.editor_font_family, min(EDITOR_FONT_SIZE_MAX, size+1)) }
			}
		}
		style = settings_form_row(form)
		style.direction, style.padding, style.gap = .Column, 16, 12
		if gui.surface(ui, style, role=.Subtle_Surface, key=gui.key_string("settings-editor-font-preview-surface"), label="settings-editor-font-preview-surface", shape=scratchpad_surface_shape(app, SHEET_RADIUS), material=scratchpad_surface_material(app, app.raised_surface_material), physical_height=scratchpad_surface_height(app, 0.25)) {
			gui.text(ui, "Preview", key="settings-editor-font-preview-label", style=gui.layout_style(.Row, width=-1, height=FIT), text_style=TEXT_LABEL)
			gui.text(ui, SETTINGS_EDITOR_PREVIEW, key="settings-editor-font-preview", style=gui.layout_style(.Row, width=-1, height=alicorn.LAYOUT_SIZE_FIT_CONTENT), font=.Monospace, text_style=alicorn.Text_Style{font_size=size, overflow=.Wrap})
		}
		style = settings_form_row(form, control_height)
		if ui != nil {
			style.width = alicorn.LAYOUT_SIZE_FIT_CONTENT
			style.max_width = max(180, 150*form.scale)
			if gui.button(ui, "Reset to default", key="settings-editor-font-reset", text_style=TEXT_CONTROL, style=style) { _ = scratchpad_editor_font_request(app, "", EDITOR_FONT_SIZE_DEFAULT) }
		}
	case .Workspace:
		settings_form_text(form, "settings-page-title", "Workspace", 20, alicorn.FONT_WEIGHT_SEMIBOLD)
		settings_form_text(form, "settings-workspace-note", "Control which files are visible in the file tree.")
		show_ignored_files := app.show_ignored_files
		if settings_form_checkbox(form, "settings-show-ignored-files", "Show ignored files", &show_ignored_files, !app.backend.started || !app.backend.state.has_workspace) {
			tree_set_show_ignored_files(app, rt, show_ignored_files)
		}
		settings_form_text(form, "settings-workspace-search-note", "Workspace search continues to honor ignore rules.")
	case .Accessibility:
		settings_form_text(form, "settings-page-title", "Accessibility", 20, alicorn.FONT_WEIGHT_SEMIBOLD)
		settings_form_text(form, "settings-accessibility-override-note", "Follow your system appearance preferences, or adjust them for Scratchpad.")
		use_system_preferences := !app.accessibility_appearance_override_enabled
		if settings_form_checkbox(form, "settings-accessibility-use-system", "Use system accessibility preferences", &use_system_preferences) {
			app.accessibility_appearance_override_enabled = !use_system_preferences
		}
		observation := alicorn.style_root_accessibility_observation_get(rt)
		preferences := app.accessibility_appearance
		if !app.accessibility_appearance_override_enabled { preferences = observation.preferences }
		disabled := !app.accessibility_appearance_override_enabled
		increased_contrast := preferences.increased_contrast
		reduce_motion := preferences.reduce_motion
		reduce_transparency := preferences.reduce_transparency
		differentiate_without_color := preferences.differentiate_without_color
		contrast_changed := settings_form_checkbox(form, "settings-accessibility-increased-contrast", "Increase contrast", &increased_contrast, disabled)
		motion_changed := settings_form_checkbox(form, "settings-accessibility-reduce-motion", "Reduce motion", &reduce_motion, disabled)
		transparency_changed := settings_form_checkbox(form, "settings-accessibility-reduce-transparency", "Reduce transparency", &reduce_transparency, disabled)
		differentiate_changed := settings_form_checkbox(form, "settings-accessibility-differentiate-without-color", "Differentiate without color", &differentiate_without_color, disabled)
		if contrast_changed || motion_changed || transparency_changed || differentiate_changed {
			app.accessibility_appearance = alicorn.Accessibility_Appearance_Preferences{increased_contrast=increased_contrast, reduce_motion=reduce_motion, reduce_transparency=reduce_transparency, differentiate_without_color=differentiate_without_color}
		}
		settings_form_text(form, "settings-accessibility-scope-note", "These controls affect Scratchpad only. Your operating system settings are unchanged.")
	}
}

// Alicorn moves focus into the Settings modal and returns it on close.
settings_surface_show :: proc(app: ^App) {
	app.settings_surface_open = true
}

settings_surface_close :: proc(app: ^App, accept_preview := true) {
	if app == nil || !app.settings_surface_open { return }
	if accept_preview && app.theme_compile_pending { return }
	if accept_preview { scratchpad_theme_preview_accept(app) }
	else if app.theme_preview_active {
		app.theme_preview_active = false
		delete(app.theme_preview_original_id, context.allocator)
		delete(app.theme_preview_original_name, context.allocator)
		app.theme_preview_original_id, app.theme_preview_original_name = "", ""
	}
	app.settings_surface_open = false
}

settings_surface_cancel :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || rt == nil || !app.settings_surface_open { return }
	if app.theme_customize_open {
		app.theme_customize_open = false
		return
	}
	scratchpad_theme_preview_cancel(app, rt)
	if !app.theme_preview_restore_pending { settings_surface_close(app, accept_preview=false) }
}

settings_surface_handle_key :: proc(app: ^App, rt: ^alicorn.Runtime, key: alicorn.Application_Key) -> bool {
	if app == nil || !app.settings_surface_open { return false }
	#partial switch key {
	case .Escape:
		settings_surface_cancel(app, rt)
		return true
	case .Return, .Toggle:
		// Declined so the focused control activates.
		return false
	case:
		return true
	}
}
