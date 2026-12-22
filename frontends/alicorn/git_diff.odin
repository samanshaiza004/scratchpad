package main

import "core:fmt"
import "core:strings"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

// Reading, indexing and showing a diff.

git_diff_clear :: proc(app: ^App) {
	if app == nil { return }
	if len(app.git_diff_text) > 0 { delete(app.git_diff_text, context.allocator) }
	app.git_diff_text = ""
	app.git_diff_loaded_generation = 0
	app.git_diff_untracked = false
	app.git_diff_content_width = 0
	app.git_diff_selected_hunk = 0
	app.git_diff_scroll_owner = 0
	app.git_diff_scroll_x = 0
	app.git_diff_scroll_y = 0
	app.git_diff_scroll_restore = false
	clear(&app.git_diff_lines)
	clear(&app.git_diff_hunks)
}

git_diff_sync :: proc(app: ^App) {
	if app == nil || !app.backend.state.git.diff_ready ||
	   app.backend.state.git.diff_generation == 0 ||
	   app.backend.state.git.diff_generation == app.git_diff_loaded_generation { return }
	response := bridge.backend_command(&app.backend, "git_read_diff",
		git_diff_generation=app.backend.state.git.diff_generation,
		read_latest_after=false, allocator=context.allocator)
	if response.ok {
		if len(app.git_diff_text) > 0 { delete(app.git_diff_text, context.allocator) }
		app.git_diff_text = ""
		if len(response.git_diff.text) > 0 {
			app.git_diff_text, _ = strings.clone(response.git_diff.text, context.allocator)
		}
		git_diff_reindex(app)
		app.git_diff_loaded_generation = app.backend.state.git.diff_generation
	} else if response.code != "stale_git_diff" {
		set_error(app, response.message)
	}
	bridge.backend_command_result_destroy(&response, context.allocator)
}

git_diff_parse_hunk_start :: proc(line: string, marker: u8) -> (value: int, ok: bool) {
	for index := 0; index < len(line); index += 1 {
		if line[index] != marker { continue }
		index += 1
		if index >= len(line) || line[index] < '0' || line[index] > '9' { return 0, false }
		for index < len(line) && line[index] >= '0' && line[index] <= '9' {
			value = value*10 + int(line[index]-'0')
			index += 1
		}
		return value, true
	}
	return 0, false
}

git_diff_reindex :: proc(app: ^App) {
	if app == nil { return }
	clear(&app.git_diff_lines)
	clear(&app.git_diff_hunks)
	if app.git_diff_lines == nil { app.git_diff_lines = make([dynamic]Git_Diff_Line, 0, 256, allocator=context.allocator) }
	if app.git_diff_hunks == nil { app.git_diff_hunks = make([dynamic]int, 0, 16, allocator=context.allocator) }
	old_line, new_line := 0, 0
	position := 0
	max_line_bytes := 0
	for position < len(app.git_diff_text) {
		start := position
		for position < len(app.git_diff_text) && app.git_diff_text[position] != '\n' { position += 1 }
		end := position
		line := app.git_diff_text[start:end]
		max_line_bytes = max(max_line_bytes, len(line))
		kind := Git_Diff_Line_Kind.Meta
		line_old, line_new := 0, 0
		if strings.has_prefix(line, "@@") {
			kind = .Hunk
			old_line, _ = git_diff_parse_hunk_start(line, '-')
			new_line, _ = git_diff_parse_hunk_start(line, '+')
			append(&app.git_diff_hunks, len(app.git_diff_lines))
		} else if len(line) > 0 {
			switch line[0] {
			case '+':
				if !strings.has_prefix(line, "+++") {
					kind, line_new = .Addition, new_line
					new_line += 1
				}
			case '-':
				if !strings.has_prefix(line, "---") {
					kind, line_old = .Deletion, old_line
					old_line += 1
				}
			case ' ':
				kind, line_old, line_new = .Context, old_line, new_line
				old_line += 1
				new_line += 1
			}
		}
		append(&app.git_diff_lines, Git_Diff_Line{start=start, end=end,
			old_line=line_old, new_line=line_new, kind=kind})
		if position < len(app.git_diff_text) { position += 1 }
	}
	app.git_diff_content_width = min(max(720, f32(max_line_bytes)*8+152), 8192)
	app.git_diff_selected_hunk = min(app.git_diff_selected_hunk, max(len(app.git_diff_hunks)-1, 0))
}

git_diff_navigate_hunk :: proc(app: ^App, rt: ^alicorn.Runtime, delta: int) {
	if app == nil || rt == nil || len(app.git_diff_hunks) == 0 { return }
	app.git_diff_selected_hunk = clamp(app.git_diff_selected_hunk+delta, 0, len(app.git_diff_hunks)-1)
	if app.git_diff_scroll_owner != 0 {
		_ = alicorn.virtual_list_ensure_visible(rt, app.git_diff_scroll_owner,
			app.git_diff_hunks[app.git_diff_selected_hunk], "navigate Git diff hunk")
	}
	alicorn.invalidate_root(rt, "Scratchpad navigated to a Git diff hunk")
}

git_diff_build :: proc(app: ^App, ui: ^gui.UI, rt: ^alicorn.Runtime) {
	state := &app.backend.state.git
	if gui.row(ui, label="git-diff-toolbar", height=42, gap=10, align=.Center) {
		label := "Working Tree Diff"
		if state.diff_kind == "staged" { label = "Staged Diff" }
		if state.diff_kind == "commit" {
			revision := state.diff_revision
			if len(revision) > 10 { revision = revision[:10] }
			label = fmt.tprintf("Commit · %s", revision)
		}
		if state.diff_path != "" { label = fmt.tprintf("%s · %s", label, state.diff_path) }
		gui.text(ui, label, style=gui.layout_style(.Row, grow=1), text_style=alicorn.Text_Style{font_size=20, font_weight=alicorn.FONT_WEIGHT_SEMIBOLD, overflow=.Ellipsis})
		if gui.button(ui, "‹", key="git-diff-previous-hunk", width=30, height=30,
			state=alicorn.Button_State{disabled=len(app.git_diff_hunks) == 0 || app.git_diff_selected_hunk == 0}, variant=.Toolbar) {
			git_diff_navigate_hunk(app, rt, -1)
		}
		hunk_label := "No hunks"
		if len(app.git_diff_hunks) > 0 { hunk_label = fmt.tprintf("%d / %d", app.git_diff_selected_hunk+1, len(app.git_diff_hunks)) }
		gui.text(ui, hunk_label, style=gui.layout_style(.Row, width=68, align=.Center), text_style=alicorn.Text_Style{font_size=11})
		if gui.button(ui, "›", key="git-diff-next-hunk", width=30, height=30,
			state=alicorn.Button_State{disabled=len(app.git_diff_hunks) == 0 || app.git_diff_selected_hunk >= len(app.git_diff_hunks)-1}, variant=.Toolbar) {
			git_diff_navigate_hunk(app, rt, 1)
		}
		if gui.button(ui, "Open Beside", key="git-diff-open-beside", width=100, height=30, variant=.Toolbar) {
			git_defer_open_diff(app, rt, state.diff_kind, state.diff_path, state.diff_revision,
				untracked=app.git_diff_untracked, beside=true)
		}
	}
	if !state.available {
		if state.loading { gui.text(ui, "Opening repository…") }
		else if state.error != "" { gui.text(ui, state.error) }
		else { gui.text(ui, "No Git repository is open.") }
		return
	}
	if state.diff_loading { gui.text(ui, "Preparing read-only diff…"); return }
	if state.diff_error != "" { gui.text(ui, state.diff_error); return }
	if app.git_diff_text == "" { gui.text(ui, "No differences for this selection."); return }
	lines, _ := gui.virtual_list_begin(ui, len(app.git_diff_lines), 21,
		key=gui.key_string("git-diff-content"),
		style=gui.layout_style(grow=1, padding=8, clip=true),
		content_width=app.git_diff_content_width, line_width=32,
		label="Read-only Git diff", axes=.Both, axis_behavior=.Auto_Lock)
	app.git_diff_scroll_owner = lines.scroll.id
	for index := lines.first; index < lines.last; index += 1 {
		if index < 0 || index >= len(app.git_diff_lines) { continue }
		line := app.git_diff_lines[index]
		text := app.git_diff_text[line.start:line.end]
		if line.kind == .Meta || line.kind == .Hunk {
			color := gui.style_color(ui, .Muted_Text)
			if line.kind == .Hunk { color = gui.style_color(ui, .Accent) }
			gui.text(ui, text, key=fmt.tprintf("git-diff-line-%d", index),
				style=gui.layout_style(.Row, width=app.git_diff_content_width, height=21, padding=3),
				color=color, font=.Monospace,
				text_style=alicorn.Text_Style{font_size=12, overflow=.Ellipsis})
			continue
		}
		background := alicorn.NO_BACKGROUND_COLOR
		text_color := gui.style_color(ui, .Text)
		marker := " "
		if line.kind == .Addition {
			background = gui.style_color(ui, .Success)
			background.a = 0.10
			text_color = gui.style_color(ui, .Success)
			marker = "+"
		} else if line.kind == .Deletion {
			background = gui.style_color(ui, .Danger)
			background.a = 0.10
			text_color = gui.style_color(ui, .Danger)
			marker = "−"
		}
		if gui.layout(ui, gui.layout_style(.Row, width=app.git_diff_content_width, height=21, align=.Center, clip=true), key=gui.key_u64(u64(index+1)), label="git-diff-readable-line", color=background) {
			old_text, new_text := "", ""
			if line.old_line > 0 { old_text = fmt.tprintf("%d", line.old_line) }
			if line.new_line > 0 { new_text = fmt.tprintf("%d", line.new_line) }
			gui.text(ui, old_text, style=gui.layout_style(.Row, width=58, height=21, padding=3, align=.End),
				font=.Monospace, text_style=alicorn.Text_Style{font_size=11, overflow=.Ellipsis}, color=gui.style_color(ui, .Muted_Text))
			gui.text(ui, new_text, style=gui.layout_style(.Row, width=58, height=21, padding=3, align=.End),
				font=.Monospace, text_style=alicorn.Text_Style{font_size=11, overflow=.Ellipsis}, color=gui.style_color(ui, .Muted_Text))
			gui.text(ui, marker, style=gui.layout_style(.Row, width=24, height=21, align=.Center),
				font=.Monospace, text_style=alicorn.Text_Style{font_size=11}, color=text_color)
			gui.text(ui, text[1:], style=gui.layout_style(.Row, width=max(app.git_diff_content_width-140, 120), height=21),
				key=fmt.tprintf("git-diff-line-text-%d", index), font=.Monospace,
				text_style=alicorn.Text_Style{font_size=12, overflow=.Ellipsis}, color=text_color)
		}
	}
	gui.virtual_list_end(ui, lines)
}
