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
	git_sidebar_header(app, ui)
	if !app.backend.state.has_workspace {
		gui.text(ui, "Open a workspace to use Git.")
		return
	}
	if !state.available {
		if state.loading { gui.text(ui, "Reading repository status…") }
		if state.error != "" { gui.text(ui, state.error) }
		else if !state.loading { gui.text(ui, "No Git repository detected in this workspace.") }
		return
	}
	git_sidebar_branch(ui, state)
	git_sidebar_changes(app, ui)
}

// The title and the actions sit on separate rows, so the title never competes
// with them for width. The actions share a row while the sidebar is wide enough
// for all three words at the reader's text size, and stack when it is not.
GIT_SIDEBAR_ACTION_TEXT :: alicorn.Text_Style{font_size=12, overflow=.Ellipsis}
GIT_SIDEBAR_ACTION_CONTENT :: alicorn.Button_Content_Style{horizontal=.Center, vertical=.Center, padding_x=2, padding_y=4}
// Sidebar widths are compared at the default text size.
GIT_SIDEBAR_INLINE_WIDTH :: f32(176)

// git_sidebar_is_compact reports whether controls that normally share a row need
// their own.
git_sidebar_is_compact :: proc(app: ^App, ui: ^gui.UI, needed: f32) -> bool {
	width := app.workspace_sidebar_width
	if width <= 0 { width = 250 }
	return width/text_scale(ui) < needed
}

git_sidebar_header :: proc(app: ^App, ui: ^gui.UI) {
	rt := gui.runtime_of(ui)
	gui.text(ui, "Source Control", text_style=TEXT_TITLE)
	stacked := git_sidebar_is_compact(app, ui, GIT_SIDEBAR_INLINE_WIDTH)
	direction := alicorn.Layout_Direction.Column if stacked else .Row
	if gui.layout(ui, gui.layout_style(direction, height=FIT, gap=6), label="git-sidebar-actions") {
		if git_sidebar_action(ui, "Refresh", "Refresh Git status", key="git-refresh", stacked=stacked) {
			git_defer_refresh(app)
		}
		if git_sidebar_action(ui, "History", "Show repository history", key="git-open-history", stacked=stacked) {
			git_workbench_select(app, rt, .Git_History)
		}
		if git_sidebar_action(ui, "Beside", "Open history beside this pane", key="git-open-history-beside", stacked=stacked) {
			git_defer_workbench_open_beside(app, .Git_History)
		}
		_ = gui.tooltip(ui, "Open history beside the current pane")
	}
}

git_sidebar_action :: proc(ui: ^gui.UI, label, name: string, key: gui.UI_Key, stacked: bool) -> bool {
	return button_named(ui, gui.button(ui, label, key=key, grow=0 if stacked else 1, variant=.Toolbar,
		text_style=GIT_SIDEBAR_ACTION_TEXT, content_style=GIT_SIDEBAR_ACTION_CONTENT), name)
}

git_sidebar_branch :: proc(ui: ^gui.UI, state: ^bridge.Git_State) {
	if state.loading { gui.text(ui, "Refreshing repository status…", text_style=TEXT_CAPTION) }
	branch := state.branch
	if branch == "" { branch = "Detached HEAD" }
	if state.ahead != 0 || state.behind != 0 {
		branch = fmt.tprintf("%s · ↑%d ↓%d", branch, state.ahead, state.behind)
	}
	gui.text(ui, branch, text_style=TEXT_STRONG)
	if state.upstream != "" { gui.text(ui, state.upstream, text_style=TEXT_CAPTION) }
	if state.error != "" { gui.text(ui, state.error, text_style=alicorn.Text_Style{font_size=12, overflow=.Wrap}) }
}

git_sidebar_changes :: proc(app: ^App, ui: ^gui.UI) {
	state := &app.backend.state.git
	staged_count, unstaged_count := 0, 0
	for file in state.files {
		if file.staged { staged_count += 1 }
		if file.unstaged { unstaged_count += 1 }
	}
	scroll, _ := gui.scroll_region_begin(ui,
		key=gui.key_string("scratchpad-git-sidebar-scroll"),
		content_height_auto=true, line_height=scaled(ui, 42),
		style=gui.layout_style(.Column, grow=1, clip=true),
		label="git-sidebar-scroll", axes=.Vertical, scrollbars=.Auto, focusable=true)
	defer gui.scroll_region_end(ui, scroll)
	// A plain column, which the region scrolls. Alicorn cannot measure a
	// scroll_content node, so an auto-height region would give it no height.
	if gui.column(ui, key=gui.key_string("scratchpad-git-sidebar-content"), label="git-sidebar-content", padding=5, gap=4) {
		git_change_group(app, ui, fmt.tprintf("Staged · %d", staged_count), staged=true)
		git_change_group(app, ui, fmt.tprintf("Changes · %d", unstaged_count), staged=false)
		if staged_count == 0 && unstaged_count == 0 { gui.text(ui, "Working tree clean.") }
		git_commit_form(app, ui, staged_count)
	}
}

git_change_group :: proc(app: ^App, ui: ^gui.UI, title: string, staged: bool) {
	gui.text(ui, title, key=title, text_style=TEXT_GROUP)
	for file in app.backend.state.git.files {
		if (staged && file.staged) || (!staged && file.unstaged) { git_file_row_build(app, ui, file, staged) }
	}
}

// git_file_label puts the file name first, so that cutting a long path short
// loses the directories and keeps the name.
git_file_label :: proc(path: string) -> string {
	slash := strings.last_index_byte(path, '/')
	if slash < 0 { return path }
	return fmt.tprintf("%s  %s", path[slash+1:], path[:slash])
}

git_file_row_build :: proc(app: ^App, ui: ^gui.UI, file: bridge.Git_File, staged: bool) {
	key := fmt.tprintf("git-file-%s-%s", "staged" if staged else "working", file.path)
	display_path := git_file_label(file.path)
	if file.original_path != "" { display_path = fmt.tprintf("%s ← %s", display_path, file.original_path) }
	busy := alicorn.Button_State{disabled=app.backend.state.git.loading}
	// The name has a line to itself: beside three word buttons a narrow
	// sidebar would leave it a few characters.
	if gui.column(ui, key=key, label=key, height=FIT, gap=2) {
		gui.text(ui, display_path, key=fmt.tprintf("%s-path", key), text_style=TEXT_SMALL)
		git_file_actions(app, ui, file, staged, key, busy)
	}
}

// Buttons in a content-width row are as wide as their labels at any text size.
git_file_actions :: proc(app: ^App, ui: ^gui.UI, file: bridge.Git_File, staged: bool, key: string, busy: alicorn.Button_State) {
	stacked := git_sidebar_is_compact(app, ui, 140)
	direction := alicorn.Layout_Direction.Column if stacked else .Row
	if gui.layout(ui, gui.layout_style(direction, width=FIT, height=FIT, gap=6), label="git-file-actions") {
		if button_named(ui, gui.button(ui, "Diff", key=fmt.tprintf("%s-diff", key), variant=.Toolbar), fmt.tprintf("Show changes in %s", file.path)) {
			kind := "staged" if staged else "working"
			git_defer_open_diff(app, kind, file.path, "", untracked=!staged && file.untracked)
		}
		// Words, not + and −: a button's label is also its accessible name.
		if staged {
			if button_named(ui, gui.button(ui, "Unstage", key=fmt.tprintf("%s-unstage", key), state=busy, variant=.Toolbar), fmt.tprintf("Unstage %s", file.path), busy) {
				git_defer_path_mutation(app, "git_unstage", file.path, file.original_path)
			}
		} else if button_named(ui, gui.button(ui, "Stage", key=fmt.tprintf("%s-stage", key), state=busy, variant=.Toolbar), fmt.tprintf("Stage %s", file.path), busy) {
			git_defer_path_mutation(app, "git_stage", file.path, file.original_path)
		}
	}
}

git_commit_form :: proc(app: ^App, ui: ^gui.UI, staged_count: int) {
	gui.text(ui, "Commit message", text_style=TEXT_LABEL)
	app.git.commit.message_node = scratchpad_text_field(ui, "Commit message", &app.git.commit.message,
		gui.key_string("scratchpad-git-commit-message"),
		gui.layout_style(.Row, height=scaled(ui, 34))).node
	if gui.button(ui, "Commit Staged", key="git-commit-staged",
		style=gui.layout_style(.Row, height=FIT, min_height=scaled(ui, 34)),
		state=alicorn.Button_State{disabled=staged_count == 0 || app.backend.state.git.loading}, variant=.Primary,
		text_style=alicorn.Text_Style{overflow=.Wrap}, content_style=GIT_SIDEBAR_ACTION_CONTENT) {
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
