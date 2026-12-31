package main

import "core:fmt"
import "core:os"
import "core:strings"
import "alicorn:testui/capture"

main :: proc() {
	// Before anything, the logs included, is written to a profile.
	if !scratchpad_profile_is_safe() {
		fmt.eprintln("Scratchpad will not run an automated session without SCRATCHPAD_CONFIG_DIR.")
		os.exit(1)
	}
	mem_track_install()
	context.allocator = mem_track_startup_allocator(context.allocator)
	context.assertion_failure_proc = scratchpad_consumer_diagnostics_begin()
	defer scratchpad_consumer_diagnostics_end()
	defer mem_track_finish()
	app: App
	if !application_create(&app) {
		fmt.eprintln("Could not create Scratchpad's primary workbench window.")
		os.exit(1)
	}
	if config_root, config_error := scratchpad_config_root(context.allocator); config_error == nil {
		preferences_directory, preferences_path, ok := scratchpad_theme_preferences_location(config_root, context.allocator)
		delete(config_root, context.allocator)
		if ok {
			app.theme_preferences_directory = preferences_directory
			app.theme_preferences_path = preferences_path
			theme_parts := [2]string{preferences_directory, "themes"}
			app.theme_directory, _ = os.join_path(theme_parts[:], context.allocator)
			_ = scratchpad_theme_catalog_reload(&app)
			if preferences, found := scratchpad_user_preferences_load(preferences_path, context.allocator); found {
				theme_preference_fallback := false
				if preferences.version == SCRATCHPAD_USER_PREFERENCES_VERSION {
					name := "Warm"
					selected_theme_id := preferences.color_theme
					theme_found := false
					switch preferences.color_theme {
					case SCRATCHPAD_THEME_BUILTIN_WARM: app.theme_choice, name, theme_found = .Warm, "Warm", true
					case SCRATCHPAD_THEME_BUILTIN_COOL: app.theme_choice, name, theme_found = .Cool_Light, "Cool Light", true
					case SCRATCHPAD_THEME_BUILTIN_CHARCOAL: app.theme_choice, name, theme_found = .Charcoal_Ink, "Charcoal & Ink", true
					case SCRATCHPAD_THEME_BUILTIN_MOCHA: app.theme_choice, name, theme_found = .Warm, "Catppuccin Mocha", true
				case:
					app.theme_choice = .Warm
					if strings.has_prefix(preferences.color_theme, "user:") {
						for entry in app.installed_themes {
							if entry.id == preferences.color_theme { name, theme_found = entry.name, true; break }
						}
					}
					}
					if !theme_found {
						selected_theme_id = SCRATCHPAD_THEME_BUILTIN_WARM
						name = "Warm"
						app.theme_choice = .Warm
						theme_preference_fallback = true
					}
					_ = scratchpad_theme_selection_set(&app, selected_theme_id, name)
					if treatment, valid := scratchpad_surface_treatment_parse(preferences.surface_treatment); valid {
						app.surface_treatment = treatment
						if treatment == .Flat { app.theme_choice = .Flat }
						if treatment == .Workbench_Relief { app.theme_choice = .Workbench_Relief }
					}
				} else {
					legacy_choice, _ := scratchpad_theme_choice_parse(preferences.theme)
					switch legacy_choice {
					case .Warm:
						app.theme_choice = .Warm
						_ = scratchpad_theme_selection_set(&app, SCRATCHPAD_THEME_BUILTIN_WARM, "Warm")
					case .Cool_Light:
						app.theme_choice = .Cool_Light
						_ = scratchpad_theme_selection_set(&app, SCRATCHPAD_THEME_BUILTIN_COOL, "Cool Light")
					case .Charcoal_Ink:
						app.theme_choice = .Charcoal_Ink
						_ = scratchpad_theme_selection_set(&app, SCRATCHPAD_THEME_BUILTIN_CHARCOAL, "Charcoal & Ink")
					case .Flat:
						app.theme_choice, app.surface_treatment = .Warm, .Flat
						_ = scratchpad_theme_selection_set(&app, SCRATCHPAD_THEME_BUILTIN_WARM, "Warm")
					case .Workbench_Relief:
						app.theme_choice, app.surface_treatment = .Warm, .Workbench_Relief
						_ = scratchpad_theme_selection_set(&app, SCRATCHPAD_THEME_BUILTIN_WARM, "Warm")
					case:
						app.theme_choice = .Warm
						_ = scratchpad_theme_selection_set(&app, SCRATCHPAD_THEME_BUILTIN_WARM, "Warm")
					}
				}
				app.editor_text_scale = preferences.editor_font_size/EDITOR_FONT_SIZE_DEFAULT
				app.semantic_zoom_wheel = preferences.semantic_zoom_wheel
				app.editor_font_pending_family = preferences.editor_font_family
				preferences.editor_font_family = "" // Ownership transferred to the pending font selection.
				app.editor_font_pending_size = preferences.editor_font_size
				app.editor_font_pending = app.editor_font_pending_family != ""
				if theme_preference_fallback {
					set_error(&app, "The saved color theme was unavailable; Warm was restored.")
					scratchpad_preferences_save(&app)
				}
				delete(preferences.theme, context.allocator)
				delete(preferences.color_theme, context.allocator)
				delete(preferences.surface_treatment, context.allocator)
				delete(preferences.editor_font_family, context.allocator)
			}
		}
	}
	if library, found := os.lookup_env("SCRATCHPAD_BACKEND_LIBRARY", context.allocator); found { app.backend_library = library }
	if workspace, found := os.lookup_env("SCRATCHPAD_ALICORN_WORKSPACE", context.allocator); found { app.workspace_path = workspace }
	if live_theme_path, found := os.lookup_env(SCRATCHPAD_LIVE_EDITOR_THEME_ENV, context.allocator); found {
		if live_theme_path != "" {
			app.live_theme.path = live_theme_path
			fmt.println("[scratchpad-live-theme] watching editor theme: ", live_theme_path)
		} else {
			delete(live_theme_path, context.allocator)
		}
	}
	if smoke, found := os.lookup_env("SCRATCHPAD_ALICORN_SMOKE", context.allocator); found { app.smoke = smoke == "1" || smoke == "true" }
	if row_trace_path, found := os.lookup_env("SCRATCHPAD_EDITOR_ROW_TRACE_PATH", context.allocator); found {
		_ = editor_row_trace_init(&app.editor_row_trace, row_trace_path, context.allocator)
		delete(row_trace_path, context.allocator)
	}
	if mode, found := os.lookup_env("SCRATCHPAD_ALICORN_SMOKE_SESSION_MODE", context.allocator); found { app.smoke_session_mode = mode }
	if workspace, found := os.lookup_env("SCRATCHPAD_ALICORN_SMOKE_EXPECT_WORKSPACE", context.allocator); found { app.smoke_session_expected_workspace = workspace }
	if active, found := os.lookup_env("SCRATCHPAD_ALICORN_SMOKE_EXPECT_ACTIVE", context.allocator); found { app.smoke_session_expected_active = active }
	if first, found := os.lookup_env("SCRATCHPAD_ALICORN_SMOKE_EXPECT_FIRST", context.allocator); found { app.smoke_session_expected_first = first }
	if second, found := os.lookup_env("SCRATCHPAD_ALICORN_SMOKE_EXPECT_SECOND", context.allocator); found { app.smoke_session_expected_second = second }
	if preview, found := os.lookup_env("SCRATCHPAD_ALICORN_SMOKE_EXPECT_PREVIEW", context.allocator); found { app.smoke_session_expected_preview = preview }
	// Reproducible appearance capture: select an in-memory theme and open the
	// real Settings scene without writing a user preference.
	if fixture, found := os.lookup_env("SCRATCHPAD_APPEARANCE_FIXTURE", context.allocator); found {
		defer delete(fixture, context.allocator)
		name := fixture
		workbench := strings.has_prefix(fixture, "workbench-")
		if workbench { name = fixture[len("workbench-"):] }
		theme, valid := scratchpad_theme_choice_parse(name)
		if name == "relief" { theme, valid = .Workbench_Relief, true }
		if name == "contrast" { theme, valid = .Flat, true }
		if valid {
			app.appearance_fixture_workbench = workbench
			app.theme_choice = .Flat if name == "contrast" else theme
			app.settings_surface_open = !app.appearance_fixture_workbench
			app.settings_category = .Editor
			if name == "contrast" {
				app.accessibility_appearance_override_enabled = true
				app.accessibility_appearance = {increased_contrast=true, reduce_transparency=true}
			}
		}
	}
	if fixture, found := os.lookup_env("SCRATCHPAD_PINNED_FIXTURE", context.allocator); found {
		defer delete(fixture, context.allocator)
		app.appearance_fixture_pinned = fixture == "1" || fixture == "true"
	}
	scene_fixture_initialize(&app)
	if capture_requested() {
		app.capture_chrome = true
		if capture.command_line(&app, scratchpad_program(&app), 1200, 760) { return }
	}
	run_scratchpad_application(&app)
	if app.smoke {
		session_passed := len(app.smoke_session_mode) == 0 || app.smoke_session_passed
		passed := app.smoke_rendered && app.smoke_wake_observed && app.smoke_shutdown && session_passed
		fmt.println("alicorn-smoke", "publication_rendered", app.smoke_rendered, "wake_observed", app.smoke_wake_observed, "ordered_shutdown", app.smoke_shutdown, "session_restore", session_passed)
		if len(app.smoke_session_mode) > 0 {
			fmt.println("alicorn-smoke-session", app.smoke_session_mode, "passed", app.smoke_session_passed)
		}
		if !passed { os.exit(1) }
	}
}

capture_requested :: proc() -> bool {
	for argument in os.args { if argument == "--capture" { return true } }
	return false
}

// application_create gives a zeroed App its lists, defaults and menus. Saved
// preferences and the environment are applied afterwards.
application_create :: proc(app: ^App) -> bool {
	app.tree_directories = make([dynamic]Tree_Directory)
	app.retired_brand_marks = make([dynamic]Scratchpad_Image_Retirement)
	app.workspace_search_selected = -1
	app.workspace_search_pointer_targets = make([dynamic]Workspace_Search_Pointer_Target)
	app.editor_views = make([dynamic]Editor_View_State)
	app.editor_row_targets = make([dynamic]Editor_Row_Target)
	app.editor_edits = make([dynamic]Editor_Edit_Intent)
	app.deferred_actions = make([dynamic]Deferred_Action)
	app.editor_text_scale = 1
	app.theme_choice = .Warm
	app.surface_treatment = .Standard
	app.selected_theme_id = strings.clone(SCRATCHPAD_THEME_BUILTIN_WARM)
	app.selected_theme_name = strings.clone("Warm")
	if !app_workbench_initialize(app) { return false }
	init_menus(app)
	return true
}
