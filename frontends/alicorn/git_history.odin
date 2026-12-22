package main

import "core:fmt"
import "core:strings"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

// Commit history, its graph and the selected commit.

git_select_commit :: proc(app: ^App, rt: ^alicorn.Runtime, hash: string) {
	if app == nil || rt == nil || hash == "" { return }
	found := false
	for commit in app.backend.state.git.commits {
		if commit.hash == hash { found = true; break }
	}
	if app.git_selected_commit == hash {
		if !found {
			response := bridge.backend_command(&app.backend, "git_history_request", git_revision=hash)
			if !response.ok { set_error(app, response.message) }
			bridge.backend_command_result_destroy(&response, context.allocator)
		}
		return
	}
	if len(app.git_selected_commit) > 0 { delete(app.git_selected_commit, context.allocator) }
	app.git_selected_commit, _ = strings.clone(hash, context.allocator)
	if !found {
		response := bridge.backend_command(&app.backend, "git_history_request", git_revision=hash)
		if !response.ok { set_error(app, response.message) }
		bridge.backend_command_result_destroy(&response, context.allocator)
	}
	response := bridge.backend_command(&app.backend, "git_detail_request", git_revision=hash)
	if !response.ok { set_error(app, response.message) }
	bridge.backend_command_result_destroy(&response, context.allocator)
	alicorn.invalidate_root(rt, "Scratchpad Git commit selected")
}

git_history_handle_key :: proc(app: ^App, rt: ^alicorn.Runtime, key: alicorn.Application_Key) -> bool {
	if app == nil || rt == nil { return false }
	#partial switch key {
	case .Up, .Down, .Page_Up, .Page_Down:
	case:
		return false
	}
	focused := alicorn.focused_node(rt)
	if focused == 0 || focused == app.git_history_filter_node || app.git_history_list_node == 0 {
		return false
	}
	list := alicorn.scroll_region_state(rt, app.git_history_list_node)
	if list.id == 0 { return false }
	visible := make([dynamic]int, 0, len(app.backend.state.git.commits), allocator=context.temp_allocator)
	query, _ := strings.to_lower(app.git_history_filter.text, allocator=context.temp_allocator)
	focused_position := -1
	selected_position := -1
	for commit, index in app.backend.state.git.commits {
		if !git_history_commit_matches(commit, query) { continue }
		if commit.hash == app.git_selected_commit { selected_position = len(visible) }
		if focused != app.git_history_list_node {
			row_id, found := alicorn.node_by_key(rt, gui.key_string(fmt.tprintf("git-commit-%s", commit.hash)), .Button)
			if found && row_id == focused { focused_position = len(visible) }
		}
		append(&visible, index)
	}
	if focused != app.git_history_list_node && focused_position < 0 { return false }
	if len(visible) == 0 { return false }
	position := selected_position
	if focused_position >= 0 { position = focused_position }
	delta := 0
	#partial switch key {
	case .Up: delta = -1
	case .Down: delta = 1
	case .Page_Up: delta = -max(1, int(list.viewport_height/52)-1)
	case .Page_Down: delta = max(1, int(list.viewport_height/52)-1)
	}
	if position < 0 {
		position = 0
		if delta < 0 { position = len(visible)-1 }
	} else {
		position = clamp(position+delta, 0, len(visible)-1)
	}
	commit := app.backend.state.git.commits[visible[position]]
	git_select_commit(app, rt, commit.hash)
	_ = alicorn.virtual_list_ensure_visible(rt, list.id, position, "keyboard-selected Git commit")
	_ = alicorn.focus(rt, list.id)
	return true
}

git_history_build :: proc(app: ^App, ui: ^gui.UI, rt: ^alicorn.Runtime, dpi_scale, available_width: f32) {
	state := &app.backend.state.git
	if gui.row(ui, label="git-history-toolbar", height=42, gap=10, align=.Center) {
		label := "Repository History"
		if state.branch != "" { label = fmt.tprintf("%s · History", state.branch) }
		gui.text(ui, label, style=gui.layout_style(.Row, grow=1), text_style=alicorn.Text_Style{font_size=20, font_weight=alicorn.FONT_WEIGHT_SEMIBOLD, overflow=.Ellipsis})
		if gui.button(ui, "Refresh", key="git-history-refresh", width=76, height=30, variant=.Toolbar) {
			git_defer_refresh(app, rt)
		}
		if gui.button(ui, "Open Beside", key="git-history-open-beside", width=100, height=30, variant=.Toolbar) {
			git_defer_workbench_open_beside(app, rt, .Git_History)
		}
	}
	gui.text(ui, "Filter commits by subject, author, hash, or ref", text_style=alicorn.Text_Style{font_size=11})
	app.git_history_filter_node = scratchpad_text_field(ui, rt, "Filter commits", &app.git_history_filter,
		gui.key_string("git-history-filter"), gui.layout_style(.Row, height=32)).node
	if state.loading && !state.available { gui.text(ui, "Reading recent history…"); return }
	if !state.available {
		message := state.error
		if message == "" { message = "No Git repository is open." }
		gui.text(ui, message)
		return
	}
	if state.loading { gui.text(ui, "Refreshing history…", text_style=alicorn.Text_Style{font_size=11}) }
	if state.history_loading { gui.text(ui, "Loading history at selected ref…", text_style=alicorn.Text_Style{font_size=11}) }
	if state.history_error != "" { gui.text(ui, state.history_error, text_style=alicorn.Text_Style{font_size=11, overflow=.Wrap}) }
	if len(state.commits) == 0 { gui.text(ui, "This repository has no commits yet."); return }
	visible := make([dynamic]int, 0, len(state.commits), allocator=context.temp_allocator)
	query, _ := strings.to_lower(app.git_history_filter.text, allocator=context.temp_allocator)
	for commit, index in state.commits {
		if git_history_commit_matches(commit, query) { append(&visible, index) }
	}
	content_row, content_open := gui.row_begin(ui, label="git-history-content", height=-1, grow=1, gap=6, align=.Stretch)
	if !content_open { return }
	defer gui.row_end(ui, content_row)
	refs_initial := app.git_history_refs_split_position
	if refs_initial < 112 || refs_initial > available_width-432 { refs_initial = min(176, max(112, available_width*0.22)) }
	refs_split, _ := gui.split_begin(ui,
		key=gui.key_string("scratchpad-git-history-refs-split"), axis=.Horizontal,
		initial=refs_initial, min_first=104, min_second=420,
		style=gui.layout_style(.Row, grow=1, gap=2, clip=true), label="Git history refs and commit workspace")
	app.git_history_refs_split_position = refs_split.position
	if gui.split_first(ui, refs_split) {
		if gui.layout(ui, gui.layout_style(.Column, grow=1, padding=5, gap=4, clip=true), label="git-history-refs-panel") {
			gui.text(ui, fmt.tprintf("Refs · %d", len(state.refs)), style=gui.layout_style(.Row, height=26), text_style=alicorn.Text_Style{font_weight=alicorn.FONT_WEIGHT_SEMIBOLD})
			refs, _ := gui.virtual_list_begin(ui, len(state.refs), 30,
				key=gui.key_string("git-history-refs"),
				style=gui.layout_style(grow=1, clip=true), label="Repository branches, remotes, and tags")
			for index := refs.first; index < refs.last; index += 1 {
				ref := state.refs[index]
				prefix := "tag"
				if ref.kind == "branch" { prefix = "branch" }
				if ref.kind == "remote" { prefix = "remote" }
				label := fmt.tprintf("%s  %s", prefix, ref.name)
				if ref.head { label = fmt.tprintf("%s  · HEAD", label) }
				if gui.button(ui, label, key=fmt.tprintf("git-ref-%s", ref.full_name), width=-1, height=28,
					state=alicorn.Button_State{selected=ref.target != "" && app.git_selected_commit == ref.target,
						disabled=ref.target == ""},
					content_style=gui.button_content_style(.Start, padding_x=5), variant=.Quiet,
					text_style=alicorn.Text_Style{font_size=11, overflow=.Ellipsis}) {
					if app.git_history_filter.text != "" { scratchpad_text_set(&app.git_history_filter, "") }
					git_defer_select_commit(app, rt, ref.target)
				}
			}
			gui.virtual_list_end(ui, refs)
		}
	}
	gui.split_divider(ui, refs_split)
	if gui.split_second(ui, refs_split) {
		detail_initial := app.git_history_detail_split_position
		if detail_initial < 220 || detail_initial > available_width-refs_split.position-220 {
			detail_initial = max(240, (available_width-refs_split.position)*0.48)
		}
		detail_split, _ := gui.split_begin(ui,
			key=gui.key_string("scratchpad-git-history-detail-split"), axis=.Horizontal,
			initial=detail_initial, min_first=200, min_second=220,
			style=gui.layout_style(.Row, grow=1, gap=2, clip=true), label="Git history commits and selected commit detail")
		app.git_history_detail_split_position = detail_split.position
		if gui.split_first(ui, detail_split) {
			if gui.layout(ui, gui.layout_style(.Column, grow=1, padding=5, gap=4, clip=true), label="git-history-commit-panel") {
				if gui.row(ui, label="git-history-commit-heading", height=26, align=.Center) {
					gui.text(ui, fmt.tprintf("Commits · %d of %d", len(visible), len(state.commits)), style=gui.layout_style(.Row, grow=1), text_style=alicorn.Text_Style{font_weight=alicorn.FONT_WEIGHT_SEMIBOLD})
					gui.text(ui, "DAG", style=gui.layout_style(.Row, width=72, align=.Center), text_style=alicorn.Text_Style{font_size=10, font_weight=alicorn.FONT_WEIGHT_MEDIUM})
				}
				commits, _ := gui.virtual_list_begin(ui, len(visible), 52,
					key=gui.key_string("git-history-list"),
					style=gui.layout_style(grow=1, padding=4, gap=2, clip=true),
					label="Repository commits", focusable=true)
				app.git_history_list_node = commits.scroll.id
				app.git_history_graph_first = commits.first
				app.git_history_graph_last = commits.last
				if len(visible) > 0 {
					viewport_height := commits.scroll.viewport_height
					if gui.layout(ui, gui.layout_style(.Row, height=viewport_height, clip=true), label="git-history-graph-and-rows") {
						app.git_history_graph_node = gui.gpu_surface(ui,
							"scratchpad-git-history-dag",
							gui.layout_style(.Row, width=72, height=viewport_height, clip=true),
							dpi_scale)
						if gui.layout(ui, gui.layout_style(.Column, grow=1, height=viewport_height, clip=true), label="git-history-commit-rows") {
							for position := commits.first; position < commits.last; position += 1 {
								index := visible[position]
								commit := state.commits[index]
								marker := "●"
								if len(commit.parents) == 0 { marker = "○" }
								if len(commit.parents) > 1 { marker = "⑂" }
								label := fmt.tprintf("%s  %s  %s", marker, commit.hash[:min(7, len(commit.hash))], commit.subject)
								if commit.refs != "" { label = fmt.tprintf("%s  ·  %s", label, commit.refs) }
								if gui.button(ui, label, key=fmt.tprintf("git-commit-%s", commit.hash), width=-1, height=48,
									state=alicorn.Button_State{selected=app.git_selected_commit == commit.hash},
									content_style=gui.button_content_style(.Start, padding_x=8), variant=.Quiet,
									text_style=alicorn.Text_Style{font_size=12, overflow=.Ellipsis}) {
									git_defer_select_commit(app, rt, commit.hash)
									_ = alicorn.virtual_list_ensure_visible(rt, commits.scroll.id, position, "selected Git commit")
								}
							}
						}
					}
				}
				if len(visible) == 0 { gui.text(ui, "No commits match this filter.") }
				gui.virtual_list_end(ui, commits)
			}
		}
		gui.split_divider(ui, detail_split)
		if gui.split_second(ui, detail_split) {
			if gui.layout(ui, gui.layout_style(.Column, grow=1, min_width=220, padding=10, gap=6, clip=true), label="git-history-detail-panel") {
				if app.git_selected_commit == "" {
					gui.text(ui, "Select a commit to inspect its metadata and changed files.")
				} else if state.detail_loading {
					gui.text(ui, "Loading commit details…")
				} else if state.detail_error != "" {
					gui.text(ui, state.detail_error)
				} else if state.detail_ready && state.detail.hash == app.git_selected_commit {
					detail := state.detail
					gui.text(ui, detail.subject, style=gui.layout_style(.Row, height=32), text_style=alicorn.Text_Style{font_size=18, font_weight=alicorn.FONT_WEIGHT_SEMIBOLD, overflow=.Ellipsis})
					gui.text(ui, fmt.tprintf("%s\n%s <%s>\n%s\nParents: %d", detail.hash, detail.author, detail.email, detail.date, len(detail.parents)),
						style=gui.layout_style(.Column, height=72, clip=true), text_style=alicorn.Text_Style{font_size=12, overflow=.Wrap})
					if detail.body != "" { gui.text(ui, detail.body, style=gui.layout_style(.Column, height=64, clip=true), text_style=alicorn.Text_Style{font_size=12, overflow=.Wrap}) }
					if gui.button(ui, "Open Full Diff Beside", key="git-commit-full-diff", height=32, variant=.Toolbar) {
						git_defer_open_diff(app, rt, "commit", "", detail.hash, beside=true)
					}
					gui.text(ui, fmt.tprintf("Changed Files · %d", len(detail.files)), style=gui.layout_style(.Row, height=24), text_style=alicorn.Text_Style{font_weight=alicorn.FONT_WEIGHT_SEMIBOLD})
					if len(detail.files) > 0 {
						files, _ := gui.virtual_list_begin(ui, len(detail.files), 34,
							key=gui.key_string("git-commit-changed-files"),
							style=gui.layout_style(grow=1, clip=true), label="Commit changed files")
						for index := files.first; index < files.last; index += 1 {
							file := detail.files[index]
							stats := "binary"
							if file.additions >= 0 && file.deletions >= 0 { stats = fmt.tprintf("+%d −%d", file.additions, file.deletions) }
							if gui.button(ui, fmt.tprintf("%s  %s  %s", file.status, stats, file.path), key=fmt.tprintf("git-commit-file-%d-%s", index, file.path),
								width=-1, height=32, content_style=gui.button_content_style(.Start, padding_x=6), variant=.Quiet,
								text_style=alicorn.Text_Style{font_size=12, overflow=.Ellipsis}) {
								git_defer_open_diff(app, rt, "commit", file.path, detail.hash, beside=true)
							}
						}
						gui.virtual_list_end(ui, files)
					}
				} else {
					gui.text(ui, "Loading commit details…")
				}
			}
		}
		gui.split_end(ui, detail_split)
	}
	gui.split_end(ui, refs_split)
}

git_history_finalize_geometry :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || rt == nil { return }
	if app.git_history_graph_node == 0 {
		app.git_history_graph_payload_node = 0
		app.git_history_graph_generation = 0
		app.git_history_graph_first = 0
		app.git_history_graph_last = 0
		app.git_history_graph_payload_first = 0
		app.git_history_graph_payload_last = 0
		app.git_history_graph_visible_count = 0
		return
	}
	ctx, ok := alicorn.gpu_surface_context(rt, app.git_history_graph_node)
	if !ok {
		app.git_history_graph_payload_node = 0
		return
	}
	state := &app.backend.state.git
	query, _ := strings.to_lower(app.git_history_filter.text, allocator=context.temp_allocator)
	visible := make([dynamic]int, 0, len(state.commits), allocator=context.temp_allocator)
	selected_index := -1
	for commit, index in state.commits {
		if commit.hash == app.git_selected_commit { selected_index = index }
		if git_history_commit_matches(commit, query) { append(&visible, index) }
	}
	width_milli := int(ctx.logical_bounds.w*1000)
	height_milli := int(ctx.logical_bounds.h*1000)
	filter_changed := app.git_history_graph_filter != app.git_history_filter.text
	if app.git_history_graph_payload_node == app.git_history_graph_node &&
	   app.git_history_graph_generation == state.generation &&
	   app.git_history_graph_payload_first == app.git_history_graph_first &&
	   app.git_history_graph_payload_last == app.git_history_graph_last &&
	   app.git_history_graph_visible_count == len(visible) &&
	   app.git_history_graph_width_milli == width_milli &&
	   app.git_history_graph_height_milli == height_milli &&
	   app.git_history_graph_selected_index == selected_index &&
	   !filter_changed {
		return
	}
	layout := git_dag_layout(state.commits[:])
	defer git_dag_destroy(&layout)
	segments := make([dynamic]alicorn.GPU_Surface_Line_Segment, 0, 128, allocator=context.temp_allocator)
	circles := make([dynamic]alicorn.GPU_Surface_Filled_Circle, 0, 64, allocator=context.temp_allocator)
	git_dag_build_geometry(layout, state.commits[:], visible[:], app.git_history_graph_first,
		app.git_history_graph_last, 52, ctx.logical_bounds.w, selected_index, query != "", &segments, &circles)
	if alicorn.gpu_surface_update_geometry(rt, app.git_history_graph_node, segments[:], circles[:]) {
		app.git_history_graph_payload_node = app.git_history_graph_node
		app.git_history_graph_generation = state.generation
		app.git_history_graph_payload_first = app.git_history_graph_first
		app.git_history_graph_payload_last = app.git_history_graph_last
		app.git_history_graph_visible_count = len(visible)
		app.git_history_graph_width_milli = width_milli
		app.git_history_graph_height_milli = height_milli
		app.git_history_graph_selected_index = selected_index
		if filter_changed {
			if len(app.git_history_graph_filter) > 0 { delete(app.git_history_graph_filter, context.allocator) }
			app.git_history_graph_filter, _ = strings.clone(app.git_history_filter.text, context.allocator)
		}
	}
}

git_history_commit_matches :: proc(commit: bridge.Git_Commit, query: string) -> bool {
	if query == "" { return true }
	values := [4]string{commit.hash, commit.author, commit.subject, commit.refs}
	for value in values {
		lower, _ := strings.to_lower(value, allocator=context.temp_allocator)
		if strings.contains(lower, query) { return true }
	}
	return false
}
