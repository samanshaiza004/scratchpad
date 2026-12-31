package main

import "core:fmt"
import "core:strings"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

// The sidebar: repository status, changed files and the commit form. It reads
// top down like the screen. Go runs Git; this side shows what it reported and
// sends commands back.

git_sidebar_build :: proc(app: ^App, ui: ^gui.UI) {
	if app == nil || ui == nil { return }
	state := &app.backend.state.git
	if !app.backend.state.has_workspace {
		git_sidebar_note(ui, "Open a folder to use Git.")
		return
	}
	if !state.available {
		if state.loading { git_sidebar_note(ui, "Reading repository status…") }
		if state.error != "" { git_sidebar_note(ui, state.error) }
		else if !state.loading { git_sidebar_note(ui, "This folder is not a Git repository.") }
		return
	}
	git_sidebar_header(app, ui)
	git_sidebar_changes(app, ui)
}

git_sidebar_note :: proc(ui: ^gui.UI, message: string, loc := #caller_location) {
	gui.text(ui, message, text_style=alicorn.Text_Style{font_size=12, overflow=.Wrap}, color=gui.style_color(ui, .Muted_Text), loc=loc)
}

// git_sidebar_header names the branch and offers what can be done to the whole
// repository.
git_sidebar_header :: proc(app: ^App, ui: ^gui.UI) {
	rt := gui.runtime_of(ui)
	state := &app.backend.state.git
	if gui.row(ui, label="git-sidebar-actions", height=scaled(ui, 30), gap=2, align=.Center) {
		if gui.column(ui, width=4, height=1, label="git-sidebar-space") {}
		glyph(ui, .Branch, gui.style_color(ui, .Muted_Text))
		if gui.column(ui, width=4, height=1, label="git-sidebar-space") {}
		branch := state.branch if state.branch != "" else "Detached HEAD"
		gui.text(ui, branch, key="git-branch", style=gui.layout_style(.Row, grow=1, height=FIT), text_style=TEXT_STRONG)
		if state.ahead != 0 || state.behind != 0 {
			gui.text(ui, fmt.tprintf("↑%d ↓%d", state.ahead, state.behind), style=gui.layout_style(.Row, width=FIT, height=FIT), text_style=TEXT_CAPTION, color=gui.style_color(ui, .Muted_Text))
		}
		if glyph_button(ui, "Refresh Git status", .Refresh, "git-refresh") { git_defer_refresh(app) }
		if glyph_button(ui, "Show repository history", .History, "git-open-history") { git_workbench_select(app, rt, .Git_History) }
		if glyph_button(ui, "Open history beside this pane", .Split, "git-open-history-beside") { git_defer_workbench_open_beside(app, .Git_History) }
	}
	if state.error != "" { git_sidebar_note(ui, state.error) }
}

GIT_SIDEBAR_ACTION_CONTENT :: alicorn.Button_Content_Style{horizontal=.Center, vertical=.Center, padding_x=2, padding_y=4}

git_sidebar_changes :: proc(app: ^App, ui: ^gui.UI) {
	state := &app.backend.state.git
	staged_count, unstaged_count := 0, 0
	for file in state.files {
		if file.staged { staged_count += 1 }
		if file.unstaged { unstaged_count += 1 }
	}
	// The list scrolls; the commit form stays below it.
	git_changes_list(app, ui, staged_count, unstaged_count)
	git_commit_form(app, ui, staged_count)
}

git_changes_list :: proc(app: ^App, ui: ^gui.UI, staged_count, unstaged_count: int) {
	scroll, _ := gui.scroll_region_begin(ui,
		key=gui.key_string("scratchpad-git-sidebar-scroll"),
		content_height_auto=true, line_height=scaled(ui, 28),
		style=gui.layout_style(.Column, grow=1, clip=true),
		label="git-sidebar-scroll", axes=.Vertical, scrollbars=.Auto, focusable=true)
	defer gui.scroll_region_end(ui, scroll)
	// A plain column, which the region scrolls. Alicorn cannot measure a
	// scroll_content node, so an auto-height region would give it no height.
	if gui.column(ui, key=gui.key_string("scratchpad-git-sidebar-content"), label="git-sidebar-content", gap=1) {
		if staged_count > 0 { git_change_group(app, ui, "Staged", staged_count, staged=true) }
		if unstaged_count > 0 { git_change_group(app, ui, "Changes", unstaged_count, staged=false) }
		if staged_count == 0 && unstaged_count == 0 {
			if gui.row(ui, label="git-clean", height=scaled(ui, 32), padding=6, align=.Center) {
				gui.text(ui, "Nothing has changed.", text_style=TEXT_SMALL, color=gui.style_color(ui, .Muted_Text))
			}
		}
	}
}

git_change_group :: proc(app: ^App, ui: ^gui.UI, title: string, count: int, staged: bool) {
	if gui.row(ui, key=title, label="git-change-group", height=scaled(ui, 28), padding=6, gap=6, align=.Center) {
		gui.text(ui, title, style=gui.layout_style(.Row, width=FIT, height=FIT), text_style=TEXT_GROUP, color=gui.style_color(ui, .Text))
		gui.text(ui, fmt.tprintf("%d", count), style=gui.layout_style(.Row, width=FIT, height=FIT), text_style=TEXT_SMALL, color=gui.style_color(ui, .Muted_Text))
	}
	for file in app.backend.state.git.files {
		if (staged && file.staged) || (!staged && file.unstaged) { git_file_row_build(app, ui, file, staged) }
	}
}

// git_file_mark is the letter Git uses for a change and the colour that goes
// with it.
git_file_mark :: proc(file: bridge.Git_File, staged: bool) -> (mark: string, role: alicorn.Style_Color_Role) {
	if file.conflict { return "!", .Danger }
	if file.untracked { return "U", .Success }
	index := 0 if staged else 1
	letter := byte('M')
	if len(file.status) > index && file.status[index] != ' ' && file.status[index] != '.' { letter = file.status[index] }
	switch letter {
	case 'A': return "A", .Success
	case 'D': return "D", .Danger
	case 'R': return "R", .Accent
	case 'C': return "C", .Accent
	}
	return "M", .Accent
}

// A row opens the file's changes. The button at its end stages or unstages it.
git_file_row_build :: proc(app: ^App, ui: ^gui.UI, file: bridge.Git_File, staged: bool) {
	key := fmt.tprintf("git-file-%s-%s", "staged" if staged else "working", file.path)
	busy := app.backend.state.git.loading
	height := scaled(ui, 28)
	if gui.row(ui, key=key, label=key, height=height, gap=0, align=.Center) {
		row, open := gui.button_begin(ui, fmt.tprintf("Show changes in %s", file.path), key=gui.key_string(fmt.tprintf("%s-diff", key)),
			style=gui.layout_style(.Row, grow=1, height=height, padding=6, gap=6, align=.Center, clip=true), presentation=.Surface, look=look_row())
		if open {
			name, folder := path_split(file.path)
			if file.original_path != "" { folder = fmt.tprintf("← %s", file.original_path) }
			path_line(ui, name, folder)
			mark, role := git_file_mark(file, staged)
			gui.text(ui, mark, style=gui.layout_style(.Row, width=FIT, height=FIT), text_style=TEXT_GROUP, color=gui.style_color(ui, role))
			gui.button_end(ui, row)
		}
		_ = gui.tooltip(ui, file.path)
		if row.activated {
			git_defer_open_diff(app, "staged" if staged else "working", file.path, "", untracked=!staged && file.untracked)
		}
		if staged {
			if glyph_button(ui, fmt.tprintf("Unstage %s", file.path), .Minus, gui.key_string(fmt.tprintf("%s-unstage", key)), disabled=busy, tooltip="Unstage") {
				git_defer_path_mutation(app, "git_unstage", file.path, file.original_path)
			}
		} else if glyph_button(ui, fmt.tprintf("Stage %s", file.path), .Plus, gui.key_string(fmt.tprintf("%s-stage", key)), disabled=busy, tooltip="Stage") {
			git_defer_path_mutation(app, "git_stage", file.path, file.original_path)
		}
	}
}

git_commit_form :: proc(app: ^App, ui: ^gui.UI, staged_count: int) {
	app.git.commit.message_node = scratchpad_text_field(ui, "Commit message", &app.git.commit.message,
		gui.key_string("scratchpad-git-commit-message"),
		gui.layout_style(.Row, height=scaled(ui, 34)), TEXT_BODY, "Commit message").node
	if gui.button(ui, "Commit Staged", key="git-commit-staged",
		style=gui.layout_style(.Row, height=FIT, min_height=scaled(ui, 34)),
		state=alicorn.Button_State{disabled=staged_count == 0 || app.backend.state.git.loading}, variant=.Primary,
		text_style=alicorn.Text_Style{font_size=13, font_weight=alicorn.FONT_WEIGHT_MEDIUM, overflow=.Wrap}, content_style=GIT_SIDEBAR_ACTION_CONTENT) {
		if !frame_deferred_action_schedule(app, .Git_Commit, value=app.git.commit.message.text) {
			set_error(app, "Could not queue the Git commit until the current view finishes rendering.")
		}
	}
}

// git_commit_sync empties the message once Git has accepted the commit, unless
// the person has typed something else since. It runs before a description.
git_commit_sync :: proc(app: ^App) {
	commit := &app.git.commit
	state := &app.backend.state.git
	if !commit.clear_pending || state.loading { return }
	if state.error == "" && commit.message.text == commit.submitted {
		scratchpad_text_set(&commit.message, "")
	}
	commit.clear_pending = false
	if len(commit.submitted) > 0 { delete(commit.submitted, context.allocator) }
	commit.submitted = ""
}

git_defer_path_mutation :: proc(app: ^App, command, path, original_path: string) {
	git_generation := u64(0)
	if command == "git_stage" { git_generation = app.backend.state.git.generation }
	if !frame_deferred_action_schedule(app, .Git_Path_Mutation, path=path,
		git_command=command, git_original_path=original_path, git_generation=git_generation) {
		set_error(app, "Could not queue the Git path update until the current view finishes rendering.")
	}
}

git_path_mutation :: proc(app: ^App, command, path, original_path: string, git_generation: u64 = 0) {
	if app == nil { return }
	if command == "git_stage" && git_stage_waits_for_editor(app) {
		set_error(app, "Finish or cancel pending editor changes or text composition before staging, then review Git status again.")
		return
	}
	response := bridge.backend_command(&app.backend, command, path=path,
		git_original_path=original_path, git_generation=git_generation)
	if !response.ok { set_error(app, response.message) }
	bridge.backend_command_result_destroy(&response, context.allocator)
}

git_stage_waits_for_editor :: proc(app: ^App) -> bool {
	if app == nil { return false }
	if len(app.editor_edits) > 0 { return true }
	for view in app.editor_views {
		if view.preedit_active || view.preedit_recoverable { return true }
	}
	return false
}

git_commit :: proc(app: ^App, message: string) {
	if app == nil { return }
	response := bridge.backend_command(&app.backend, "git_commit", git_message=message)
	if !response.ok { set_error(app, response.message) }
	else {
		if len(app.git.commit.submitted) > 0 { delete(app.git.commit.submitted, context.allocator) }
		app.git.commit.submitted, _ = strings.clone(message, context.allocator)
		app.git.commit.clear_pending = true
	}
	bridge.backend_command_result_destroy(&response, context.allocator)
}
