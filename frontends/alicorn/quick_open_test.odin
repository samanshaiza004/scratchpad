package main

import "core:fmt"
import "core:slice"
import "core:testing"
import "core:strings"
import "core:time"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"

@(test)
test_quick_open_resolves_workspace_relative_paths_before_opening :: proc(t: ^testing.T) {
	root := "workspace-root"
	resolved, ok := quick_open_workspace_path(root, "alicorn-history/.gitmodules", context.temp_allocator)
	defer delete(resolved, context.temp_allocator)
	testing.expect(t, ok && strings.has_prefix(resolved, root),
		"Quick Open paths should be resolved against the active workspace instead of the process working directory")
	testing.expect(t, strings.contains(resolved, "alicorn-history") && strings.contains(resolved, ".gitmodules"),
		"resolving a Quick Open result should preserve its workspace-relative path")
}

@(test)
test_quick_open_matches_basenames_paths_and_multiple_terms :: proc(t: ^testing.T) {
	readme := "docs/README.md"
	config := "frontends/alicorn/caliber.config.json"
	other := "docs/RESEARCH.md"

	testing.expect(t, quick_open_match_score("readme", readme) >= 0,
		"Quick Open should match a filename without requiring its directory")
	testing.expect(t, quick_open_match_score("front alicorn config", config) >= 0,
		"separate fuzzy terms should match across a relative path")
	testing.expect(t, quick_open_match_score("missing-file", readme) < 0,
		"a path missing a query term should not be returned")
	testing.expect(t, quick_open_match_score("", readme) == 0,
		"an empty query should keep the stable backend path ordering")
}

@(test)
test_quick_open_filter_orders_by_match_then_source_order :: proc(t: ^testing.T) {
	paths := [?]string{
		"src/README.md.backup",
		"README.md",
		"docs/README.md.old",
	}
	results := quick_open_filter(paths[:], "readme.md", context.temp_allocator)
	defer delete(results)
	testing.expect(t, len(results) == 3,
		"all matching paths should be retained in the filtered result set")
	testing.expect(t, results[0].path == "README.md",
		"an exact basename match should rank ahead of weaker path matches")
}

@(test)
test_quick_open_result_cache_reuses_and_tracks_query_and_index_generation :: proc(t: ^testing.T) {
	paths := [?]string{"README.md", "src/main.odin", "docs/guide.md"}
	app: App
	app.quick_open.paths = paths[:]
	app.quick_open.index_generation = 4
	scratchpad_text_set(&app.quick_open.query, "readme")
	defer quick_open_results_cache_clear(&app)

	first, first_ok := quick_open_results_get(&app)
	second, second_ok := quick_open_results_get(&app)
	testing.expect(t, first_ok && second_ok && len(first) == 1 && first[0].path == "README.md",
		"the first Quick Open projection should contain the matching workspace path")
	testing.expect(t, raw_data(first) == raw_data(second),
		"repeated reads for an unchanged query and index generation should reuse the retained result allocation")

	scratchpad_text_set(&app.quick_open.query, "guide")
	query_results, query_ok := quick_open_results_get(&app)
	testing.expect(t, query_ok && len(query_results) == 1 && query_results[0].path == "docs/guide.md" &&
		app.quick_open.results_query == "guide" && app.quick_open.results_valid,
		"a query change should replace the projection with results for the new query")

	new_paths := [?]string{"notes/guide.md", "src/main.odin"}
	app.quick_open.paths = new_paths[:]
	app.quick_open.index_generation += 1
	index_results, index_ok := quick_open_results_get(&app)
	testing.expect(t, index_ok && len(index_results) == 1 && index_results[0].path == "notes/guide.md" &&
		app.quick_open.results_generation == app.quick_open.index_generation,
		"a new workspace-index generation should not reuse results borrowing paths from the old index")
}

@(test)
test_quick_open_is_a_file_menu_command_with_primary_p_shortcut :: proc(t: ^testing.T) {
	app: App
	init_menus(&app)
	found := false
	for item in app.file_items {
		if item.kind == .Command && item.command == action_id_for(ACTION_FILE_QUICK_OPEN) && item.label == "Quick Open…" &&
		   item.shortcut.key == 'P' && item.shortcut.modifiers == {.Primary} {
			found = true
			break
		}
	}
	testing.expect(t, found,
		"Quick Open should be discoverable from the File menu with its registered action identity")
}

@(test)
test_native_menu_descriptors_remain_available_for_keyboard_accelerators :: proc(t: ^testing.T) {
	app: App
	init_menus(&app)
	native_menus := app.menus[:]
	testing.expect(t, len(native_menus) == len(app.menus),
		"semantic menu descriptors must remain available to non-native menu hosts")

	save := false
	save_as := false
	open := false
	command_palette := false
	for item in app.file_items {
		if item.kind != .Command { continue }
		if item.command == action_id_for(ACTION_FILE_SAVE) && item.shortcut.key == 'S' && item.shortcut.modifiers == {.Primary} { save = true }
		if item.command == action_id_for(ACTION_FILE_SAVE_AS) && item.shortcut.key == 'S' && item.shortcut.modifiers == {.Primary, .Shift} { save_as = true }
		if item.command == action_id_for(ACTION_FILE_OPEN) && item.shortcut.key == 'O' && item.shortcut.modifiers == {.Primary} { open = true }
	}
	for item in app.view_items {
		if item.kind == .Command && item.command == action_id_for(ACTION_VIEW_COMMAND_PALETTE) &&
		   item.shortcut.key == 'P' && item.shortcut.modifiers == {.Primary, .Shift} {
			command_palette = true
		}
	}
	testing.expect(t, save && save_as && open && command_palette,
		"Linux keyboard accelerators must retain Save, Save As, Open, and Command Palette metadata")
}

quick_open_test_render :: proc(t: ^testing.T, app: ^App, rt: ^alicorn.Runtime) -> bool {
	ui, should_build := alicorn.begin_frame(rt)
	if !should_build {
		testing.expect(t, false, "Quick Open fixture should build its invalidated description")
		return false
	}
	alicorn.container_begin(&ui, .Root, key=alicorn.key_string("quick-open-content-root"), style=alicorn.layout_style(.Column, grow=1))
	alicorn.container_end(&ui)
	quick_open_build(app, &ui)
	alicorn.end_frame(&ui)
	return true
}

quick_open_test_replace_index :: proc(app: ^App, paths: []string) {
	if app == nil { return }
	// Production index completion retires the old cache before replacing its
	// borrowed path strings, then publishes a new request generation.
	quick_open_results_cache_clear(app)
	app.quick_open.index_generation += 1
	app.quick_open.paths = paths
}

@(test)
test_quick_open_blur_keeps_a_stable_viewport_and_preserves_focus :: proc(t: ^testing.T) {
	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 1000, 700})
	defer alicorn.destroy_runtime(&rt)
	app: App
	defer quick_open_results_cache_clear(&app)
	app.quick_open.open = true
	app.quick_open.ready = true
	if !quick_open_test_render(t, &app, &rt) { return }
	empty_panel, empty_panel_ok := alicorn.node_info(&rt, app.quick_open.panel_node)
	testing.expect(t, empty_panel_ok && empty_panel.bounds.h == quick_open_panel_height(&rt),
		"Quick Open should keep a fixed panel size so query/results changes do not invalidate its backdrop region")
	testing.expect(t, alicorn.focused_node(&rt) == app.quick_open.query_node,
		"the query field should receive focus when Quick Open opens")
	blur_style, blur_style_ok := rt.semantic_surfaces[app.quick_open.panel_node]
	overlay, overlay_ok := rt.nodes[app.quick_open.overlay_node]
	testing.expect(t, overlay_ok && overlay != nil, "the modal overlay should be retained")
	testing.expect(t, blur_style_ok && blur_style.backdrop_effect.kind == .Blur && blur_style.backdrop_effect.sigma == 6,
		"Quick Open should request the supported six-pixel Gaussian backdrop blur")
	testing.expect(t, blur_style_ok && blur_style.fill_override_set && blur_style.fill_override.a == SCRATCHPAD_MODAL_PANEL_OPACITY,
		"Quick Open should keep a panel tint that reads over any workspace")
	if overlay != nil {
		testing.expect(t, overlay.color.a == SCRATCHPAD_MODAL_SCRIM_OPACITY,
			"Quick Open should use the shared workspace dim")
	}

	short_paths := [?]string{"README.md", "src/main.odin", "docs/guide.md"}
	quick_open_test_replace_index(&app, short_paths[:])
	alicorn.invalidate_root(&rt, "Quick Open short result fixture")
	if !quick_open_test_render(t, &app, &rt) { return }
	short_panel, short_panel_ok := alicorn.node_info(&rt, app.quick_open.panel_node)
	short_list, short_list_ok := alicorn.node_info(&rt, quick_open_test_results_node(&rt))
	testing.expect(t, short_panel_ok && short_panel.bounds.h == empty_panel.bounds.h,
		"a short result set should not change the panel or retained backdrop bounds")
	testing.expect(t, short_list_ok && short_list.scroll_content_height == f32(len(short_paths))*QUICK_OPEN_ROW_HEIGHT &&
		short_list.scroll_viewport_height == QUICK_OPEN_RESULTS_HEIGHT,
		"a short result set should retain the same bounded results viewport")

	full_paths := [?]string{
		"README.md", "src/main.odin", "docs/guide.md", "themes/paper.json", "themes/workbench.json",
		"tools/run.ps1", "application/app.go", "document/model.go", "editor/buffer.go", "workspace/tree.go",
		"tests/one.odin", "tests/two.odin",
	}
	quick_open_test_replace_index(&app, full_paths[:])
	alicorn.invalidate_root(&rt, "Quick Open capped result fixture")
	if !quick_open_test_render(t, &app, &rt) { return }
	full_panel, full_panel_ok := alicorn.node_info(&rt, app.quick_open.panel_node)
	full_list, full_list_ok := alicorn.node_info(&rt, quick_open_test_results_node(&rt))
	testing.expect(t, full_panel_ok && full_panel.bounds.h == short_panel.bounds.h,
		"a full result set should leave the stable panel bounds unchanged")
	testing.expect(t, full_list_ok && full_list.scroll_content_height == f32(len(full_paths))*QUICK_OPEN_ROW_HEIGHT &&
		full_list.scroll_viewport_height == QUICK_OPEN_RESULTS_HEIGHT,
		"the virtual list should retain all results in a fixed ten-row viewport")

	scratchpad_text_set(&app.quick_open.query, "src")
	alicorn.invalidate_root(&rt, "Quick Open query-only fixture")
	if !quick_open_test_render(t, &app, &rt) { return }
	query_panel, query_panel_ok := alicorn.node_info(&rt, app.quick_open.panel_node)
	testing.expect(t, query_panel_ok && query_panel.bounds == full_panel.bounds,
		"query changes should not change the palette backdrop's resolved rectangle")
	scratchpad_text_set(&app.quick_open.query, "")

	quick_open_test_replace_index(&app, full_paths[:QUICK_OPEN_MAX_VISIBLE_ROWS])
	alicorn.invalidate_root(&rt, "Quick Open exact cap fixture")
	if !quick_open_test_render(t, &app, &rt) { return }
	cap_panel, cap_panel_ok := alicorn.node_info(&rt, app.quick_open.panel_node)
	testing.expect(t, cap_panel_ok && cap_panel.bounds.h == full_panel.bounds.h,
		"result counts within the ten-row cap should preserve the same backdrop region")

	quick_open_test_replace_index(&app, full_paths[:])
	alicorn.invalidate_root(&rt, "Quick Open restore full result set")
	if !quick_open_test_render(t, &app, &rt) { return }
	app.quick_open.selected = 0
	for _ in 0..<10 {
		if !quick_open_move_selection(&app, &rt, 1) {
			testing.expect(t, false, "Quick Open should move selection to a later result")
			return
		}
	}
	_ = quick_open_test_render(t, &app, &rt)
	list_state := alicorn.scroll_region_state(&rt, quick_open_test_results_node(&rt))
	testing.expect(t, list_state.offset_y > 0 && app.quick_open.selected == 10,
		"keyboard selection should scroll later results into the bounded viewport")
	testing.expect(t, alicorn.focused_node(&rt) == app.quick_open.query_node,
		"navigating and scrolling results should preserve query-field focus")
}

@(test)
test_quick_open_fixed_panel_fits_narrow_windows :: proc(t: ^testing.T) {
	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 360, 600})
	defer alicorn.destroy_runtime(&rt)
	app: App
	defer quick_open_results_cache_clear(&app)
	app.quick_open.open = true
	app.quick_open.ready = true
	paths := [?]string{"README.md", "src/a-very-long-file-name.odin", "docs/guide.md"}
	app.quick_open.paths = paths[:]
	if !quick_open_test_render(t, &app, &rt) { return }
	panel, panel_ok := alicorn.node_info(&rt, app.quick_open.panel_node)
	query, query_ok := alicorn.node_info(&rt, app.quick_open.query_node)
	testing.expect(t, panel_ok && panel.bounds.x >= 0 && panel.bounds.x+panel.bounds.w <= 360,
		"the fixed Quick Open comparison panel should remain inside a narrow viewport")
	testing.expect(t, query_ok && panel_ok && query.bounds.x >= panel.bounds.x &&
		query.bounds.x+query.bounds.w <= panel.bounds.x+panel.bounds.w,
		"the query control should remain bounded by the panel in a narrow window")
	testing.expect(t, alicorn.focused_node(&rt) == app.quick_open.query_node,
		"the query field should remain focusable at narrow window widths")
}

@(test)
test_quick_open_scoped_input_owns_navigation_and_query_changes :: proc(t: ^testing.T) {
	rt := alicorn.new_runtime(alicorn.Rect{0, 0, 900, 640})
	defer alicorn.destroy_runtime(&rt)
	app: App
	defer quick_open_results_cache_clear(&app)
	defer scratchpad_text_set(&app.quick_open.query, "")
	app.quick_open.open = true
	app.quick_open.ready = true
	paths := [?]string{"README.md", "src/main.odin", "docs/guide.md"}
	app.quick_open.paths = paths[:]
	app.quick_open.index_generation = 1
	if !quick_open_test_render(t, &app, &rt) { return }
	testing.expect(t, app.quick_open.results_valid && app.quick_open.selected == 0,
		"the initial Quick Open description should prepare results and select the first match")

	consumed := alicorn.application_dispatch_key(&rt, rawptr(&app), application_key_dispatch, .Down, text_input_focused=true)
	testing.expect(t, consumed && app.quick_open.selected == 0,
		"the modal scope should queue Down instead of mutating selection during host event dispatch")
	if !quick_open_test_render(t, &app, &rt) { return }
	testing.expect(t, app.quick_open.selected == 1 && alicorn.focused_node(&rt) == app.quick_open.query_node,
		"the next description should apply scoped navigation while preserving query focus")

	text_consumed := alicorn.interaction_scope_dispatch_text_change(&rt, alicorn.Text_Change{
		node=app.quick_open.query_node,
		text="guide",
		changed=true,
	})
	testing.expect(t, text_consumed && app.quick_open.query.text == "guide" && app.quick_open.selected == 0 &&
		!app.quick_open.results_valid,
		"a scoped query edit should update application-owned query state, reset selection, and invalidate the old projection")
	guide_results, guide_ok := quick_open_results_get(&app)
	testing.expect(t, guide_ok && len(guide_results) == 1 && guide_results[0].path == "docs/guide.md",
		"the next projection read should reflect the scoped query change")

	_ = alicorn.application_dispatch_key(&rt, rawptr(&app), application_key_dispatch, .Escape, text_input_focused=true)
	testing.expect(t, app.quick_open.open,
		"the scoped Escape event should remain deferred until the next description")
	if !quick_open_test_render(t, &app, &rt) { return }
	testing.expect(t, !app.quick_open.open,
		"the modal scope should close Quick Open when its queued Escape event is described")
}

@(test)
test_quick_open_cached_projection_avoids_repeated_full_index_scans :: proc(t: ^testing.T) {
	QUICK_OPEN_BENCH_PATHS :: 5000
	QUICK_OPEN_BENCH_BATCHES :: 5
	QUICK_OPEN_BENCH_OPERATIONS :: 3
	QUICK_OPEN_BENCH_CYCLES :: 30

	paths := make([dynamic]string, 0, QUICK_OPEN_BENCH_PATHS, allocator=context.temp_allocator)
	defer delete(paths)
	for index in 0..<QUICK_OPEN_BENCH_PATHS {
		append(&paths, fmt.tprintf("src/module_%02d/document_%04d.odin", index%80, index))
	}
	query := "document 042"
	baseline := quick_open_filter(paths[:], query, context.temp_allocator)
	defer delete(baseline)
	testing.expect(t, len(baseline) > 0,
		"the benchmark query should exercise a non-empty projection over the bounded path index")

	old_samples: [QUICK_OPEN_BENCH_BATCHES]i64
	checksum_sink := 0
	for batch in 0..<QUICK_OPEN_BENCH_BATCHES {
		checksum := 0
		started := time.tick_now()
		for cycle in 0..<QUICK_OPEN_BENCH_CYCLES {
			for operation in 0..<QUICK_OPEN_BENCH_OPERATIONS {
				filtered := quick_open_filter(paths[:], query, context.temp_allocator)
				checksum += len(filtered)
				delete(filtered)
			}
		}
		old_samples[batch] = time.duration_nanoseconds(time.tick_since(started))
		checksum_sink += checksum
	}

	app: App
	defer quick_open_results_cache_clear(&app)
	app.quick_open.paths = paths[:]
	scratchpad_text_set(&app.quick_open.query, query)
	app.quick_open.index_generation = 1
	cold_started := time.tick_now()
	warm, warm_ok := quick_open_results_get(&app)
	cold_projection_ns := time.duration_nanoseconds(time.tick_since(cold_started))
	testing.expect(t, warm_ok && len(warm) == len(baseline),
		"the retained projection should match the uncached filter result before timing cache hits")

	cached_samples: [QUICK_OPEN_BENCH_BATCHES]i64
	for batch in 0..<QUICK_OPEN_BENCH_BATCHES {
		checksum := 0
		started := time.tick_now()
		for cycle in 0..<QUICK_OPEN_BENCH_CYCLES {
			for operation in 0..<QUICK_OPEN_BENCH_OPERATIONS {
				cached, cached_ok := quick_open_results_get(&app)
				if cached_ok { checksum += len(cached) }
			}
		}
		cached_samples[batch] = time.duration_nanoseconds(time.tick_since(started))
		checksum_sink += checksum
	}
	slice.sort(old_samples[:])
	slice.sort(cached_samples[:])
	old_median := old_samples[len(old_samples)/2]
	cached_median := cached_samples[len(cached_samples)/2]
	fmt.println("QUICK_OPEN_CACHE paths=", QUICK_OPEN_BENCH_PATHS,
		" matches=", len(baseline),
		" cold_projection_ns=", cold_projection_ns,
		" operations_per_batch=", QUICK_OPEN_BENCH_CYCLES*QUICK_OPEN_BENCH_OPERATIONS,
		" legacy_recompute_median_ns=", old_median,
		" cached_lookup_median_ns=", cached_median)
	testing.expect(t, len(warm) == len(baseline) && warm[0].path == baseline[0].path,
		"cached and uncached projections should preserve identical result ordering")
	testing.expect(t, checksum_sink > 0,
		"the benchmark must consume results so both measured paths perform their work")
}

@(test)
test_scratchpad_modal_effects_follow_system_accessibility_preferences :: proc(t: ^testing.T) {
	for index in 0..<2 {
		rt := alicorn.new_runtime(alicorn.Rect{0, 0, 800, 600})
		ui := gui.UI{runtime=&rt}
		app: App
		observation := alicorn.Accessibility_Appearance_Observation{}
		if index == 0 {
			observation.preferences.increased_contrast = true
			observation.known = {.Increased_Contrast}
		} else {
			observation.preferences.reduce_transparency = true
			observation.known = {.Reduce_Transparency}
		}
		testing.expect(t, alicorn.style_root_accessibility_observation_set(&rt, observation),
			"the fixture should register a system accessibility preference")
		testing.expect(t, scratchpad_modal_requires_opaque_surfaces(&app, &rt) &&
			scratchpad_modal_backdrop_effect(&app, &ui).kind == .None,
			"system contrast and transparency preferences must disable modal blur")
		testing.expect(t, scratchpad_modal_overlay_color(&app, &ui).a == 1 &&
			scratchpad_modal_panel_fill(&app, &ui).a == 1,
			"system accessibility preferences must make both modal layers opaque")

		app.accessibility_appearance_override_enabled = true
		app.accessibility_appearance = {}
		testing.expect(t, !scratchpad_modal_requires_opaque_surfaces(&app, &rt) &&
			scratchpad_modal_backdrop_effect(&app, &ui).kind == .Blur &&
			scratchpad_modal_overlay_color(&app, &ui).a == SCRATCHPAD_MODAL_SCRIM_OPACITY &&
			scratchpad_modal_panel_fill(&app, &ui).a == SCRATCHPAD_MODAL_PANEL_OPACITY,
			"an explicit Scratchpad override should take precedence over the host snapshot")
		alicorn.destroy_runtime(&rt)
	}
}

@(private="file")
quick_open_test_results_node :: proc(rt: ^alicorn.Runtime) -> alicorn.Node_ID {
	id, _ := alicorn.node_by_key(rt, gui.key_string("scratchpad-quick-open-results"), .Scroll_Region)
	return id
}
