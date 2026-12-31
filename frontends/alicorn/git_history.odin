package main

import "core:fmt"
import "core:strings"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

// Commit history, its graph and the selected commit.

git_select_commit :: proc(app: ^App, hash: string) {
	if app == nil || hash == "" { return }
	found := false
	for commit in app.backend.state.git.commits {
		if commit.hash == hash { found = true; break }
	}
	if app.git.history.selected_commit == hash {
		if !found {
			response := bridge.backend_command(&app.backend, "git_history_request", git_revision=hash)
			if !response.ok { set_error(app, response.message) }
			bridge.backend_command_result_destroy(&response, context.allocator)
		}
		return
	}
	if len(app.git.history.selected_commit) > 0 { delete(app.git.history.selected_commit, context.allocator) }
	app.git.history.selected_commit, _ = strings.clone(hash, context.allocator)
	if !found {
		response := bridge.backend_command(&app.backend, "git_history_request", git_revision=hash)
		if !response.ok { set_error(app, response.message) }
		bridge.backend_command_result_destroy(&response, context.allocator)
	}
	response := bridge.backend_command(&app.backend, "git_detail_request", git_revision=hash)
	if !response.ok { set_error(app, response.message) }
	bridge.backend_command_result_destroy(&response, context.allocator)
}

git_history_handle_key :: proc(app: ^App, rt: ^alicorn.Runtime, key: alicorn.Application_Key) -> bool {
	if app == nil || rt == nil { return false }
	#partial switch key {
	case .Up, .Down, .Page_Up, .Page_Down:
	case:
		return false
	}
	focused := alicorn.focused_node(rt)
	if focused == 0 || focused == app.git.history.filter_node || app.git.history.list_node == 0 {
		return false
	}
	list := alicorn.scroll_region_state(rt, app.git.history.list_node)
	if list.id == 0 { return false }
	visible := make([dynamic]int, 0, len(app.backend.state.git.commits), allocator=context.temp_allocator)
	query, _ := strings.to_lower(app.git.history.filter.text, allocator=context.temp_allocator)
	focused_position := -1
	selected_position := -1
	for commit, index in app.backend.state.git.commits {
		if !git_history_commit_matches(commit, query) { continue }
		if commit.hash == app.git.history.selected_commit { selected_position = len(visible) }
		if focused != app.git.history.list_node {
			row_id, found := alicorn.node_by_key(rt, gui.key_string(fmt.tprintf("git-commit-%s", commit.hash)), .Button)
			if found && row_id == focused { focused_position = len(visible) }
		}
		append(&visible, index)
	}
	if focused != app.git.history.list_node && focused_position < 0 { return false }
	if len(visible) == 0 { return false }
	position := selected_position
	if focused_position >= 0 { position = focused_position }
	delta := 0
	#partial switch key {
	case .Up: delta = -1
	case .Down: delta = 1
	case .Page_Up: delta = -max(1, int(list.viewport_height/scaled(rt, GIT_COMMIT_ROW_HEIGHT))-1)
	case .Page_Down: delta = max(1, int(list.viewport_height/scaled(rt, GIT_COMMIT_ROW_HEIGHT))-1)
	}
	if position < 0 {
		position = 0
		if delta < 0 { position = len(visible)-1 }
	} else {
		position = clamp(position+delta, 0, len(visible)-1)
	}
	commit := app.backend.state.git.commits[visible[position]]
	git_select_commit(app, commit.hash)
	_ = alicorn.virtual_list_ensure_visible(rt, list.id, position, "keyboard-selected Git commit")
	_ = alicorn.focus(rt, list.id)
	return true
}

GIT_COMMIT_ROW_HEIGHT :: f32(46)

git_history_toolbar :: proc(app: ^App, ui: ^gui.UI) {
	branch := app.backend.state.git.branch
	if gui.row(ui, label="git-history-toolbar", height=scaled(ui, 30), gap=4, align=.Center) {
		gui.text(ui, branch if branch != "" else "Repository history", style=gui.layout_style(.Row, grow=1, height=FIT), text_style=TEXT_TITLE, color=gui.style_color(ui, .Text))
		if glyph_button(ui, "Refresh history", .Refresh, "git-history-refresh", 28) { git_defer_refresh(app) }
		if glyph_button(ui, "Open history in another pane", .Split, "git-history-open-beside", 28) {
			git_defer_workbench_open_beside(app, .Git_History)
		}
	}
}

git_history_note :: proc(ui: ^gui.UI, message: string) {
	gui.text(ui, message, style=gui.layout_style(.Column, height=FIT), text_style=TEXT_NOTE, color=gui.style_color(ui, .Muted_Text))
}

// git_history_ref_row is one branch or tag. label is its spoken name.
git_history_ref_row :: proc(ui: ^gui.UI, ref: bridge.Git_Ref, label: string, selected: bool) -> bool {
	row, open := gui.button_begin(ui, label, key=gui.key_string(fmt.tprintf("git-ref-%s", ref.full_name)),
		style=gui.layout_style(.Row, height=scaled(ui, 28), padding=6, gap=8, align=.Center, clip=true),
		state={selected=selected, disabled=ref.target == ""}, presentation=.Surface, look=look_row())
	if !open { return false }
	muted := gui.style_color(ui, .Muted_Text)
	// With large text the name takes all of a narrow column.
	roomy := text_scale(ui) <= 1.25
	if ref.kind == "branch" && roomy { glyph(ui, .Branch, muted, 14) }
	gui.text(ui, ref.name, style=gui.layout_style(.Row, grow=1, height=FIT), text_style=TEXT_STRONG if ref.head else TEXT_BODY, color=gui.style_color(ui, .Text))
	note := "HEAD" if ref.head else (ref.kind if ref.kind != "branch" else "")
	if note != "" && roomy { gui.text(ui, note, style=gui.layout_style(.Row, width=FIT, height=FIT), text_style=TEXT_CAPTION, color=muted) }
	gui.button_end(ui, row)
	return row.activated && ref.target != ""
}

git_history_build :: proc(app: ^App, ui: ^gui.UI, dpi_scale, available_width: f32) {
	rt := gui.runtime_of(ui)
	state := &app.backend.state.git
	git_history_toolbar(app, ui)
	app.git.history.filter_node = scratchpad_text_field(ui, "Filter commits", &app.git.history.filter,
		gui.key_string("git-history-filter"), gui.layout_style(.Row, height=scaled(ui, 32)), TEXT_BODY, "Filter by subject, author, hash or ref").node
	if state.loading && !state.available { git_history_note(ui, "Reading recent history…"); return }
	if !state.available {
		message := state.error
		if message == "" { message = "No Git repository is open." }
		git_history_note(ui, message)
		return
	}
	if state.loading { git_history_note(ui, "Refreshing history…") }
	if state.history_loading { git_history_note(ui, "Loading history at selected ref…") }
	if state.history_error != "" { git_history_note(ui, state.history_error) }
	if len(state.commits) == 0 { git_history_note(ui, "This repository has no commits yet."); return }
	visible := make([dynamic]int, 0, len(state.commits), allocator=context.temp_allocator)
	query, _ := strings.to_lower(app.git.history.filter.text, allocator=context.temp_allocator)
	for commit, index in state.commits {
		if git_history_commit_matches(commit, query) { append(&visible, index) }
	}
	content_row, content_open := gui.row_begin(ui, label="git-history-content", height=-1, grow=1, gap=6, align=.Stretch)
	if !content_open { return }
	defer gui.row_end(ui, content_row)
	refs_initial := app.git.history.refs_split
	if refs_initial < 112 || refs_initial > available_width-432 { refs_initial = min(scaled(ui, 176), max(112, available_width*0.22*text_scale(ui))) }
	refs_split, _ := gui.split_begin(ui,
		key=gui.key_string("scratchpad-git-history-refs-split"), axis=.Horizontal,
		initial=refs_initial, min_first=104, min_second=420,
		style=gui.layout_style(.Row, grow=1, gap=2, clip=true), label="Git history refs and commit workspace")
	app.git.history.refs_split = refs_split.position
	if gui.split_first(ui, refs_split) {
		if gui.layout(ui, gui.layout_style(.Column, grow=1, gap=4, clip=true), label="git-history-refs-panel") {
			if gui.row(ui, label="git-history-refs-heading", height=scaled(ui, 26), align=.Center) {
				gui.text(ui, fmt.tprintf("Refs  %d", len(state.refs)), text_style=TEXT_GROUP, color=gui.style_color(ui, .Muted_Text))
			}
			refs, _ := gui.virtual_list_begin(ui, len(state.refs), scaled(ui, 30),
				key=gui.key_string("git-history-refs"),
				style=gui.layout_style(grow=1, clip=true), label="Repository branches, remotes, and tags")
			for index := refs.first; index < refs.last; index += 1 {
				ref := state.refs[index]
				prefix := "tag"
				if ref.kind == "branch" { prefix = "branch" }
				if ref.kind == "remote" { prefix = "remote" }
				label := fmt.tprintf("%s  %s", prefix, ref.name)
				if ref.head { label = fmt.tprintf("%s  · HEAD", label) }
				if git_history_ref_row(ui, ref, label, ref.target != "" && app.git.history.selected_commit == ref.target) {
					if app.git.history.filter.text != "" { scratchpad_text_set(&app.git.history.filter, "") }
					git_defer_select_commit(app, ref.target)
				}
			}
			gui.virtual_list_end(ui, refs)
		}
	}
	gui.split_divider(ui, refs_split)
	if gui.split_second(ui, refs_split) {
		detail_initial := app.git.history.detail_split
		if detail_initial < 220 || detail_initial > available_width-refs_split.position-220 {
			detail_initial = max(240, (available_width-refs_split.position)*0.48)
		}
		detail_split, _ := gui.split_begin(ui,
			key=gui.key_string("scratchpad-git-history-detail-split"), axis=.Horizontal,
			initial=detail_initial, min_first=200, min_second=220,
			style=gui.layout_style(.Row, grow=1, gap=2, clip=true), label="Git history commits and selected commit detail")
		app.git.history.detail_split = detail_split.position
		if gui.split_first(ui, detail_split) {
			if gui.layout(ui, gui.layout_style(.Column, grow=1, gap=4, clip=true), label="git-history-commit-panel") {
				if gui.row(ui, label="git-history-commit-heading", height=scaled(ui, 26), align=.Center) {
					if gui.column(ui, width=8, height=1, label="git-history-commit-heading-space") {}
					count := fmt.tprintf("Commits  %d", len(state.commits))
					if len(visible) != len(state.commits) { count = fmt.tprintf("Commits  %d of %d", len(visible), len(state.commits)) }
					gui.text(ui, count, style=gui.layout_style(.Row, grow=1), text_style=TEXT_GROUP, color=gui.style_color(ui, .Muted_Text))
				}
				commits, _ := gui.virtual_list_begin(ui, len(visible), scaled(ui, GIT_COMMIT_ROW_HEIGHT),
					key=gui.key_string("git-history-list"),
					style=gui.layout_style(grow=1, clip=true),
					label="Repository commits", focusable=true)
				app.git.history.list_node = commits.scroll.id
				selected_commit_id: alicorn.Semantic_ID
				if app.git.history.selected_commit != "" {
					selected_commit_id = list_semantic_id(GIT_HISTORY_SEMANTIC_NAMESPACE, app.git.history.selected_commit)
				}
				commit_collection := alicorn.semantic_collection_begin(ui, commits.scroll.id,
					list_semantic_id(GIT_HISTORY_SEMANTIC_NAMESPACE), .List_Box, "Repository commits", u64(len(visible)),
					selected_id=selected_commit_id, current_id=selected_commit_id,
					realized_first=u64(commits.first), realized_last=u64(commits.last))
				app.git.history.graph.first = commits.first
				app.git.history.graph.last = commits.last
				if len(visible) > 0 {
					viewport_height := commits.scroll.viewport_height
					if gui.layout(ui, gui.layout_style(.Row, height=viewport_height, clip=true), label="git-history-graph-and-rows") {
						app.git.history.graph.node = gui.gpu_surface(ui,
							"scratchpad-git-history-dag",
							gui.layout_style(.Row, width=72, height=viewport_height, clip=true),
							dpi_scale)
						if gui.layout(ui, gui.layout_style(.Column, grow=1, height=viewport_height, clip=true), label="git-history-commit-rows") {
							for position := commits.first; position < commits.last; position += 1 {
								index := visible[position]
								commit := state.commits[index]
								detail := fmt.tprintf("%s  ·  %s", commit.hash[:min(7, len(commit.hash))], commit.author)
								if commit.refs != "" { detail = fmt.tprintf("%s  ·  %s", detail, commit.refs) }
								// The graph marker is a picture; the name says what it shows.
								kind := "Commit"
								if len(commit.parents) == 0 { kind = "First commit" }
								if len(commit.parents) > 1 { kind = "Merge commit" }
								accessible := fmt.tprintf("%s %s by %s: %s", kind, commit.hash[:min(7, len(commit.hash))], commit.author, commit.subject)
								if commit.refs != "" { accessible = fmt.tprintf("%s. Refs: %s", accessible, commit.refs) }
								selected := app.git.history.selected_commit == commit.hash
								row, row_open := gui.button_begin(ui, accessible, key=gui.key_string(fmt.tprintf("git-commit-%s", commit.hash)),
									style=gui.layout_style(.Column, height=scaled(ui, GIT_COMMIT_ROW_HEIGHT), padding=6, gap=2, justify=.Center, clip=true),
									state={selected=selected}, presentation=.Surface, look=look_row())
								if !row_open { continue }
								list_option(ui, commit_collection, position, list_semantic_id(GIT_HISTORY_SEMANTIC_NAMESPACE, commit.hash),
									accessible, selected)
								gui.text(ui, commit.subject, style=gui.layout_style(.Row, height=FIT), text_style=TEXT_BODY, color=gui.style_color(ui, .Text))
								gui.text(ui, detail, style=gui.layout_style(.Row, height=FIT), text_style=TEXT_CAPTION, color=gui.style_color(ui, .Muted_Text))
								gui.button_end(ui, row)
								if row.activated {
									git_defer_select_commit(app, commit.hash)
									_ = alicorn.virtual_list_ensure_visible(rt, commits.scroll.id, position, "selected Git commit")
								}
							}
						}
					}
				}
				if len(visible) == 0 { git_history_note(ui, "No commits match this filter.") }
				gui.virtual_list_end(ui, commits)
			}
		}
		gui.split_divider(ui, detail_split)
		if gui.split_second(ui, detail_split) {
			if gui.layout(ui, gui.layout_style(.Column, grow=1, min_width=220, padding=10, gap=6, clip=true), label="git-history-detail-panel") {
				if app.git.history.selected_commit == "" {
					git_history_note(ui, "Select a commit to see what changed.")
				} else if state.detail_loading {
					git_history_note(ui, "Loading commit details…")
				} else if state.detail_error != "" {
					git_history_note(ui, state.detail_error)
				} else if state.detail_ready && state.detail.hash == app.git.history.selected_commit {
					detail := state.detail
					gui.text(ui, detail.subject, style=gui.layout_style(.Column, height=FIT), text_style=alicorn.Text_Style{font_size=17, font_weight=alicorn.FONT_WEIGHT_SEMIBOLD, overflow=.Wrap}, color=gui.style_color(ui, .Text))
					gui.text(ui, fmt.tprintf("%s\n%s <%s>\n%s\nParents: %d", detail.hash, detail.author, detail.email, detail.date, len(detail.parents)),
						style=gui.layout_style(.Column, height=FIT), text_style=alicorn.Text_Style{font_size=12, overflow=.Wrap}, color=gui.style_color(ui, .Muted_Text))
					if detail.body != "" { gui.text(ui, detail.body, style=gui.layout_style(.Column, height=scaled(ui, 64), clip=true), text_style=alicorn.Text_Style{font_size=12, overflow=.Wrap}) }
					if gui.button(ui, "Open Full Diff Beside", key="git-commit-full-diff", width=FIT, height=scaled(ui, 30), text_style=TEXT_BODY, variant=.Toolbar) {
						git_defer_open_diff(app, "commit", "", detail.hash, beside=true)
					}
					gui.text(ui, fmt.tprintf("Changed files  %d", len(detail.files)), text_style=TEXT_GROUP, color=gui.style_color(ui, .Muted_Text))
					if len(detail.files) > 0 {
						files, _ := gui.virtual_list_begin(ui, len(detail.files), scaled(ui, 34),
							key=gui.key_string("git-commit-changed-files"),
							style=gui.layout_style(grow=1, clip=true), label="Commit changed files")
						for index := files.first; index < files.last; index += 1 {
							file := detail.files[index]
							stats := "binary"
							if file.additions >= 0 && file.deletions >= 0 { stats = fmt.tprintf("+%d −%d", file.additions, file.deletions) }
							if gui.button(ui, fmt.tprintf("%s  %s  %s", file.status, stats, file.path), key=fmt.tprintf("git-commit-file-%d-%s", index, file.path),
								width=-1, height=scaled(ui, 32), content_style=gui.button_content_style(.Start, padding_x=6), variant=.Quiet,
								text_style=alicorn.Text_Style{font_size=12, overflow=.Ellipsis}) {
								git_defer_open_diff(app, "commit", file.path, detail.hash, beside=true)
							}
						}
						gui.virtual_list_end(ui, files)
					}
				} else {
					git_history_note(ui, "Loading commit details…")
				}
			}
		}
		gui.split_end(ui, detail_split)
	}
	gui.split_end(ui, refs_split)
}

git_history_finalize_geometry :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || rt == nil { return }
	if app.git.history.graph.node == 0 {
		app.git.history.graph.payload_node = 0
		app.git.history.graph.generation = 0
		app.git.history.graph.first = 0
		app.git.history.graph.last = 0
		app.git.history.graph.payload_first = 0
		app.git.history.graph.payload_last = 0
		app.git.history.graph.visible_count = 0
		return
	}
	ctx, ok := alicorn.gpu_surface_context(rt, app.git.history.graph.node)
	if !ok {
		app.git.history.graph.payload_node = 0
		return
	}
	state := &app.backend.state.git
	query, _ := strings.to_lower(app.git.history.filter.text, allocator=context.temp_allocator)
	visible := make([dynamic]int, 0, len(state.commits), allocator=context.temp_allocator)
	selected_index := -1
	for commit, index in state.commits {
		if commit.hash == app.git.history.selected_commit { selected_index = index }
		if git_history_commit_matches(commit, query) { append(&visible, index) }
	}
	width_milli := int(ctx.logical_bounds.w*1000)
	height_milli := int(ctx.logical_bounds.h*1000)
	filter_changed := app.git.history.graph.filter != app.git.history.filter.text
	if app.git.history.graph.payload_node == app.git.history.graph.node &&
	   app.git.history.graph.generation == state.generation &&
	   app.git.history.graph.payload_first == app.git.history.graph.first &&
	   app.git.history.graph.payload_last == app.git.history.graph.last &&
	   app.git.history.graph.visible_count == len(visible) &&
	   app.git.history.graph.width_milli == width_milli &&
	   app.git.history.graph.height_milli == height_milli &&
	   app.git.history.graph.selected_index == selected_index &&
	   !filter_changed {
		return
	}
	layout := git_dag_layout(state.commits[:])
	defer git_dag_destroy(&layout)
	segments := make([dynamic]alicorn.GPU_Surface_Line_Segment, 0, 128, allocator=context.temp_allocator)
	circles := make([dynamic]alicorn.GPU_Surface_Filled_Circle, 0, 64, allocator=context.temp_allocator)
	git_dag_build_geometry(layout, state.commits[:], visible[:], app.git.history.graph.first,
		app.git.history.graph.last, scaled(rt, GIT_COMMIT_ROW_HEIGHT), ctx.logical_bounds.w, selected_index, query != "", &segments, &circles)
	if alicorn.gpu_surface_update_geometry(rt, app.git.history.graph.node, segments[:], circles[:]) {
		app.git.history.graph.payload_node = app.git.history.graph.node
		app.git.history.graph.generation = state.generation
		app.git.history.graph.payload_first = app.git.history.graph.first
		app.git.history.graph.payload_last = app.git.history.graph.last
		app.git.history.graph.visible_count = len(visible)
		app.git.history.graph.width_milli = width_milli
		app.git.history.graph.height_milli = height_milli
		app.git.history.graph.selected_index = selected_index
		if filter_changed {
			if len(app.git.history.graph.filter) > 0 { delete(app.git.history.graph.filter, context.allocator) }
			app.git.history.graph.filter, _ = strings.clone(app.git.history.filter.text, context.allocator)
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
