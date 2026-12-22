package main

import "core:fmt"
import "core:strings"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

// Reading, indexing and showing a diff.

Git_Diff_Line_Kind :: enum {
	Meta,
	Hunk,
	Context,
	Addition,
	Deletion,
}

Git_Diff_Line :: struct {
	start, end: int,
	old_line, new_line: int,
	kind: Git_Diff_Line_Kind,
}

git_diff_clear :: proc(app: ^App) {
	if app == nil { return }
	if len(app.git.diff.text) > 0 { delete(app.git.diff.text, context.allocator) }
	app.git.diff.text = ""
	app.git.diff.loaded_generation = 0
	app.git.diff.untracked = false
	app.git.diff.content_width = 0
	app.git.diff.selected_hunk = 0
	app.git.diff.scroll_node = 0
	app.git.diff.scroll_x = 0
	app.git.diff.scroll_y = 0
	app.git.diff.scroll_restore = false
	clear(&app.git.diff.lines)
	clear(&app.git.diff.hunks)
}

git_diff_sync :: proc(app: ^App) {
	if app == nil || !app.backend.state.git.diff_ready ||
	   app.backend.state.git.diff_generation == 0 ||
	   app.backend.state.git.diff_generation == app.git.diff.loaded_generation { return }
	response := bridge.backend_command(&app.backend, "git_read_diff",
		git_diff_generation=app.backend.state.git.diff_generation,
		read_latest_after=false, allocator=context.allocator)
	if response.ok {
		if len(app.git.diff.text) > 0 { delete(app.git.diff.text, context.allocator) }
		app.git.diff.text = ""
		if len(response.git_diff.text) > 0 {
			app.git.diff.text, _ = strings.clone(response.git_diff.text, context.allocator)
		}
		git_diff_reindex(app)
		app.git.diff.loaded_generation = app.backend.state.git.diff_generation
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
	clear(&app.git.diff.lines)
	clear(&app.git.diff.hunks)
	if app.git.diff.lines == nil { app.git.diff.lines = make([dynamic]Git_Diff_Line, 0, 256, allocator=context.allocator) }
	if app.git.diff.hunks == nil { app.git.diff.hunks = make([dynamic]int, 0, 16, allocator=context.allocator) }
	old_line, new_line := 0, 0
	position := 0
	max_line_bytes := 0
	for position < len(app.git.diff.text) {
		start := position
		for position < len(app.git.diff.text) && app.git.diff.text[position] != '\n' { position += 1 }
		end := position
		line := app.git.diff.text[start:end]
		max_line_bytes = max(max_line_bytes, len(line))
		kind := Git_Diff_Line_Kind.Meta
		line_old, line_new := 0, 0
		if strings.has_prefix(line, "@@") {
			kind = .Hunk
			old_line, _ = git_diff_parse_hunk_start(line, '-')
			new_line, _ = git_diff_parse_hunk_start(line, '+')
			append(&app.git.diff.hunks, len(app.git.diff.lines))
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
		append(&app.git.diff.lines, Git_Diff_Line{start=start, end=end,
			old_line=line_old, new_line=line_new, kind=kind})
		if position < len(app.git.diff.text) { position += 1 }
	}
	app.git.diff.content_width = min(max(720, f32(max_line_bytes)*8+152), 8192)
	app.git.diff.selected_hunk = min(app.git.diff.selected_hunk, max(len(app.git.diff.hunks)-1, 0))
}

git_diff_navigate_hunk :: proc(app: ^App, rt: ^alicorn.Runtime, delta: int) {
	if app == nil || rt == nil || len(app.git.diff.hunks) == 0 { return }
	app.git.diff.selected_hunk = clamp(app.git.diff.selected_hunk+delta, 0, len(app.git.diff.hunks)-1)
	if app.git.diff.scroll_node != 0 {
		_ = alicorn.virtual_list_ensure_visible(rt, app.git.diff.scroll_node,
			app.git.diff.hunks[app.git.diff.selected_hunk], "navigate Git diff hunk")
	}
	alicorn.invalidate_root(rt, "Scratchpad navigated to a Git diff hunk")
}

// The title shares a row with the hunk controls until the text is too large for
// git_diff_line_name is a changed or unchanged line as it is read aloud.
git_diff_line_name :: proc(line: Git_Diff_Line, content: string) -> string {
	#partial switch line.kind {
	case .Addition: return fmt.tprintf("Added line %d: %s", line.new_line, content)
	case .Deletion: return fmt.tprintf("Removed line %d: %s", line.old_line, content)
	}
	return fmt.tprintf("Line %d: %s", line.new_line, content)
}

// both, and then takes a row of its own.
git_diff_toolbar :: proc(app: ^App, ui: ^gui.UI, rt: ^alicorn.Runtime) {
	state := &app.backend.state.git
	label := "Working Tree Diff"
	if state.diff_kind == "staged" { label = "Staged Diff" }
	if state.diff_kind == "commit" {
		revision := state.diff_revision
		if len(revision) > 10 { revision = revision[:10] }
		label = fmt.tprintf("Commit · %s", revision)
	}
	if state.diff_path != "" { label = fmt.tprintf("%s · %s", label, state.diff_path) }

	if text_scale(rt) <= 1.25 {
		if gui.row(ui, label="git-diff-toolbar", height=scaled(rt, 42), gap=10, align=.Center) {
			gui.text(ui, label, style=gui.layout_style(.Row, grow=1), text_style=TEXT_HEADING)
			git_diff_toolbar_controls(app, ui, rt)
		}
		return
	}
	if gui.column(ui, label="git-diff-toolbar", height=FIT, gap=6) {
		gui.text(ui, label, text_style=TEXT_HEADING)
		if gui.row(ui, label="git-diff-toolbar-controls", height=scaled(rt, 34), gap=10, align=.Center) {
			git_diff_toolbar_controls(app, ui, rt)
		}
	}
}

git_diff_toolbar_controls :: proc(app: ^App, ui: ^gui.UI, rt: ^alicorn.Runtime) {
	state := &app.backend.state.git
	if button_named(ui, gui.button(ui, "‹", key="git-diff-previous-hunk", width=scaled(rt, 30), height=scaled(rt, 30),
		state=alicorn.Button_State{disabled=len(app.git.diff.hunks) == 0 || app.git.diff.selected_hunk == 0}, variant=.Toolbar), "Previous change", alicorn.Button_State{disabled=len(app.git.diff.hunks) == 0 || app.git.diff.selected_hunk == 0}) {
		git_diff_navigate_hunk(app, rt, -1)
	}
	hunk_label := "No hunks"
	if len(app.git.diff.hunks) > 0 { hunk_label = fmt.tprintf("%d / %d", app.git.diff.selected_hunk+1, len(app.git.diff.hunks)) }
	gui.text(ui, hunk_label, style=gui.layout_style(.Row, width=scaled(rt, 68), align=.Center), text_style=alicorn.Text_Style{font_size=11})
	if button_named(ui, gui.button(ui, "›", key="git-diff-next-hunk", width=scaled(rt, 30), height=scaled(rt, 30),
		state=alicorn.Button_State{disabled=len(app.git.diff.hunks) == 0 || app.git.diff.selected_hunk >= len(app.git.diff.hunks)-1}, variant=.Toolbar), "Next change", alicorn.Button_State{disabled=len(app.git.diff.hunks) == 0 || app.git.diff.selected_hunk >= len(app.git.diff.hunks)-1}) {
		git_diff_navigate_hunk(app, rt, 1)
	}
	if button_named(ui, gui.button(ui, "Open Beside", key="git-diff-open-beside", width=scaled(rt, 116), height=scaled(rt, 30), variant=.Toolbar), "Open diff in another pane") {
		git_defer_open_diff(app, rt, state.diff_kind, state.diff_path, state.diff_revision,
			untracked=app.git.diff.untracked, beside=true)
	}
}

git_diff_build :: proc(app: ^App, ui: ^gui.UI, rt: ^alicorn.Runtime) {
	state := &app.backend.state.git
	git_diff_toolbar(app, ui, rt)
	if !state.available {
		if state.loading { gui.text(ui, "Opening repository…") }
		else if state.error != "" { gui.text(ui, state.error) }
		else { gui.text(ui, "No Git repository is open.") }
		return
	}
	if state.diff_loading { gui.text(ui, "Preparing read-only diff…"); return }
	if state.diff_error != "" { gui.text(ui, state.diff_error); return }
	if app.git.diff.text == "" { gui.text(ui, "No differences for this selection."); return }
	row_height := scaled(rt, 21)
	content_width := app.git.diff.content_width*text_scale(rt)
	lines, _ := gui.virtual_list_begin(ui, len(app.git.diff.lines), row_height,
		key=gui.key_string("git-diff-content"),
		style=gui.layout_style(grow=1, padding=8, clip=true),
		content_width=content_width, line_width=32,
		label="Read-only Git diff", axes=.Both, axis_behavior=.Auto_Lock)
	app.git.diff.scroll_node = lines.scroll.id
	for index := lines.first; index < lines.last; index += 1 {
		if index < 0 || index >= len(app.git.diff.lines) { continue }
		line := app.git.diff.lines[index]
		text := app.git.diff.text[line.start:line.end]
		if line.kind == .Meta || line.kind == .Hunk {
			color := gui.style_color(ui, .Muted_Text)
			if line.kind == .Hunk {
				color = readable_ink(gui.style_color(ui, .Accent), gui.style_color(ui, .Text), gui.style_color(ui, .Editor_Background))
			}
			gui.text(ui, text, key=fmt.tprintf("git-diff-line-%d", index),
				style=gui.layout_style(.Row, width=content_width, height=row_height, padding=3),
				color=color, font=.Monospace,
				text_style=alicorn.Text_Style{font_size=12, overflow=.Ellipsis})
			continue
		}
		background := alicorn.NO_BACKGROUND_COLOR
		text_color := gui.style_color(ui, .Text)
		marker := " "
		number_color := gui.style_color(ui, .Muted_Text)
		if line.kind == .Addition {
			colors := diff_colors(app, ui, rt, .Added)
			background, text_color = colors.fill, colors.ink
			marker = "+"
		} else if line.kind == .Deletion {
			colors := diff_colors(app, ui, rt, .Removed)
			background, text_color = colors.fill, colors.ink
			marker = "−"
		}
		if line.kind == .Addition || line.kind == .Deletion {
			// Line numbers sit on the tint too.
			backdrop := color_composite(background, gui.style_color(ui, .Editor_Background))
			number_color = readable_ink(number_color, gui.style_color(ui, .Text), backdrop)
		}
		if gui.layout(ui, gui.layout_style(.Row, width=content_width, height=row_height, align=.Center, clip=true), key=gui.key_u64(u64(index+1)), label="git-diff-readable-line", color=background) {
			old_text, new_text := "", ""
			if line.old_line > 0 { old_text = fmt.tprintf("%d", line.old_line) }
			if line.new_line > 0 { new_text = fmt.tprintf("%d", line.new_line) }
			gui.text(ui, old_text, style=gui.layout_style(.Row, width=scaled(rt, 58), height=row_height, padding=3, align=.End),
				font=.Monospace, text_style=alicorn.Text_Style{font_size=11, overflow=.Ellipsis}, color=number_color)
			gui.text(ui, new_text, style=gui.layout_style(.Row, width=scaled(rt, 58), height=row_height, padding=3, align=.End),
				font=.Monospace, text_style=alicorn.Text_Style{font_size=11, overflow=.Ellipsis}, color=number_color)
			gui.text(ui, marker, style=gui.layout_style(.Row, width=scaled(rt, 24), height=row_height, align=.Center),
				font=.Monospace, text_style=alicorn.Text_Style{font_size=11}, color=text_color)
			gui.text(ui, text[1:], style=gui.layout_style(.Row, width=max(content_width-scaled(rt, 140), 120), height=row_height),
				key=fmt.tprintf("git-diff-line-text-%d", index), font=.Monospace,
				text_style=alicorn.Text_Style{font_size=12, overflow=.Ellipsis}, color=text_color)
			// Colour and a marker show the change; say it as well.
			spoken := git_diff_line_name(line, text[1:])
			_ = gui.semantic_describe(ui, .Static_Text, spoken, value=spoken)
		}
	}
	gui.virtual_list_end(ui, lines)
}
