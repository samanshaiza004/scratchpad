package main

import "core:strings"
import alicorn "alicorn:runtime"
import bridge "./bridge"

// Listing a workspace can take long enough to drop frames, so a lane does it on
// its own thread and wakes the application when the paths are ready.

QUICK_OPEN_RESULTS_ERROR :: "Could not retain the Quick Open query results."

quick_open_results_cache_clear :: proc(app: ^App) {
	if app == nil { return }
	delete(app.quick_open.results)
	app.quick_open.results = {}
	if len(app.quick_open.results_query) > 0 { delete(app.quick_open.results_query, context.allocator) }
	app.quick_open.results_query = ""
	app.quick_open.results_generation = 0
	app.quick_open.results_valid = false
}

quick_open_cache_clear :: proc(app: ^App) {
	if app == nil { return }
	// Result paths borrow from the index, so retire the ranked results before
	// freeing the path strings they reference.
	quick_open_results_cache_clear(app)
	for &path in app.quick_open.paths { delete(path, context.allocator) }
	delete(app.quick_open.paths)
	app.quick_open.paths = {}
	if len(app.quick_open.index_root) > 0 { delete(app.quick_open.index_root, context.allocator) }
	app.quick_open.index_root = ""
	app.quick_open.truncated = false
	app.quick_open.ready = false
	app.quick_open.loading = false
	app.quick_open.index_generation = 0
}

quick_open_request_index :: proc(app: ^App) {
	if app == nil || !app.backend.started || !app.backend.state.has_workspace { return }
	root := app.backend.state.workspace_root
	if app.quick_open.ready && app.quick_open.index_root == root { return }
	if app.quick_open.loading && app.quick_open.index_root == root { return }
	if app.quick_open.index_root != root { quick_open_cache_clear(app) }
	root_copy, clone_error := strings.clone(root, context.allocator)
	if clone_error != nil {
		find_set_message(&app.quick_open.error, "Could not retain the workspace identity for Quick Open.")
		return
	}
	generation, accepted := bridge.workspace_files_lane_request(&app.quick_open.lane, root)
	if !accepted {
		delete(root_copy, context.allocator)
		find_set_message(&app.quick_open.error, "The Quick Open path index is still being prepared.")
		return
	}
	if len(app.quick_open.index_root) > 0 { delete(app.quick_open.index_root, context.allocator) }
	app.quick_open.index_root = root_copy
	app.quick_open.index_generation = generation
	app.quick_open.loading = true
	find_set_message(&app.quick_open.error, "")
}

quick_open_invalidate_index :: proc(app: ^App) {
	if app == nil { return }
	quick_open_cache_clear(app)
	if app.quick_open.open { quick_open_request_index(app) }
}

// quick_open_take_completion runs on a wake. A result for a workspace or request
// that is no longer current is dropped.
quick_open_take_completion :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil { return }
	result, found := bridge.workspace_files_lane_take(&app.quick_open.lane)
	if !found { return }
	defer bridge.workspace_files_lane_result_destroy(&result, context.allocator)
	if result.generation != app.quick_open.index_generation || result.workspace_root != app.backend.state.workspace_root {
		if app.quick_open.index_root != app.backend.state.workspace_root { quick_open_cache_clear(app) }
		if app.quick_open.open { quick_open_request_index(app) }
		return
	}
	app.quick_open.loading = false
	if result.error != "" {
		find_set_message(&app.quick_open.error, result.error)
	} else if result.files_owned {
		root_copy, clone_error := strings.clone(result.workspace_root, context.allocator)
		if clone_error != nil {
			quick_open_cache_clear(app)
			find_set_message(&app.quick_open.error, "Could not retain the workspace identity for Quick Open results.")
			if rt != nil { alicorn.invalidate_root(rt, "Scratchpad Quick Open result identity allocation failed") }
			return
		}
		quick_open_cache_clear(app)
		app.quick_open.index_generation = result.generation
		app.quick_open.index_root = root_copy
		app.quick_open.paths = result.files.paths
		app.quick_open.truncated = result.files.truncated
		app.quick_open.ready = true
		result.files.paths = {}
		result.files_owned = false
		app.quick_open.selected = 0
		find_set_message(&app.quick_open.error, "")
	} else {
		find_set_message(&app.quick_open.error, "Scratchpad returned an invalid Quick Open path index.")
	}
	if rt != nil { alicorn.invalidate_root(rt, "Scratchpad Quick Open path index completed") }
}

// quick_open_results_get keeps the ranked results until the query or the index
// changes, so the view, navigation and activation share one scan.
quick_open_results_get :: proc(app: ^App) -> (results: []Quick_Open_Result, ok: bool) {
	if app == nil { return }
	state := &app.quick_open
	if state.results_valid &&
	   state.results_generation == state.index_generation &&
	   state.results_query == state.query.text {
		return state.results[:], true
	}
	quick_open_results_cache_clear(app)
	filtered := quick_open_filter(state.paths, state.query.text, context.allocator)
	query_copy, clone_error := strings.clone(state.query.text, context.allocator)
	if clone_error != nil {
		delete(filtered)
		find_set_message(&state.error, QUICK_OPEN_RESULTS_ERROR)
		return
	}
	state.results = filtered
	state.results_query = query_copy
	state.results_generation = state.index_generation
	state.results_valid = true
	if state.error == QUICK_OPEN_RESULTS_ERROR { find_set_message(&state.error, "") }
	return state.results[:], true
}

// quick_open_sync brings an open surface up to date before it is described, so
// that the view only reads: the workspace may have changed since the last frame,
// and the results may have become shorter than the selection.
quick_open_sync :: proc(app: ^App) {
	if app == nil || !app.quick_open.open { return }
	quick_open_request_index(app)
	results, ok := quick_open_results_get(app)
	if !ok || len(results) == 0 {
		app.quick_open.selected = 0
		return
	}
	app.quick_open.selected = alicorn.roving_clamp(alicorn.Roving_View{count=len(results)}, app.quick_open.selected)
}
