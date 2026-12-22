package main

import "core:fmt"
import "core:strings"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import bridge "./bridge"

// The sidebar: repository status, changed files and the commit form.

git_sidebar_build :: proc(app: ^App, ui: ^gui.UI, rt: ^alicorn.Runtime) {
	if app == nil || ui == nil || rt == nil { return }
	state := &app.backend.state.git
	if gui.row(ui, label="git-sidebar-heading", height=34, gap=8, align=.Center) {
		gui.text(ui, "Source Control", style=gui.layout_style(.Row, grow=1),
			text_style=alicorn.Text_Style{font_size=17, font_weight=alicorn.FONT_WEIGHT_SEMIBOLD})
		if gui.button(ui, "↻", key="git-refresh", width=32, height=28, variant=.Toolbar) {
			git_defer_refresh(app, rt)
		}
		if gui.button(ui, "History", key="git-open-history", width=66, height=28, variant=.Toolbar) {
			git_workbench_select(app, rt, .Git_History)
		}
		if gui.button(ui, "↗", key="git-open-history-beside", width=30, height=28, variant=.Toolbar) {
			git_defer_workbench_open_beside(app, rt, .Git_History)
		}
	}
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
	if state.loading { gui.text(ui, "Refreshing repository status…", text_style=alicorn.Text_Style{font_size=11}) }
	branch := state.branch
	if branch == "" { branch = "Detached HEAD" }
	if state.ahead != 0 || state.behind != 0 {
		branch = fmt.tprintf("%s · ↑%d ↓%d", branch, state.ahead, state.behind)
	}
	gui.text(ui, branch, text_style=alicorn.Text_Style{font_size=13, font_weight=alicorn.FONT_WEIGHT_MEDIUM, overflow=.Ellipsis})
	if state.upstream != "" { gui.text(ui, state.upstream, text_style=alicorn.Text_Style{font_size=11, overflow=.Ellipsis}) }
	if state.error != "" { gui.text(ui, state.error, text_style=alicorn.Text_Style{font_size=12, overflow=.Wrap}) }
	staged_count, unstaged_count := 0, 0
	for file in state.files {
		if file.staged { staged_count += 1 }
		if file.unstaged { unstaged_count += 1 }
	}
	if app.git_commit_clear_pending && !state.loading {
		if state.error == "" && app.git_commit_message.text == app.git_commit_submitted_message {
			scratchpad_text_set(&app.git_commit_message, "")
			app.git_commit_message_node = 0
		}
		app.git_commit_clear_pending = false
		if len(app.git_commit_submitted_message) > 0 { delete(app.git_commit_submitted_message, context.allocator) }
		app.git_commit_submitted_message = ""
	}
	content_height := f32(180 + (staged_count+unstaged_count)*42)
	scroll, _ := gui.scroll_region_begin(ui,
		key=gui.key_string("scratchpad-git-sidebar-scroll"),
		content_height=content_height, line_height=42,
		style=gui.layout_style(.Column, grow=1, clip=true),
		label="git-sidebar-scroll", axes=.Vertical, scrollbars=.Auto, focusable=true)
	if gui.scroll_content(ui, gui.layout_style(.Column, grow=1, padding=5, gap=4, clip=true), key=gui.key_string("scratchpad-git-sidebar-content"), label="git-sidebar-content", offset_y=scroll.offset_y) {
		gui.text(ui, fmt.tprintf("Staged · %d", staged_count), text_style=alicorn.Text_Style{font_size=12, font_weight=alicorn.FONT_WEIGHT_SEMIBOLD})
		for file in state.files {
			if !file.staged { continue }
			git_file_row_build(app, ui, rt, file, staged=true)
		}
		gui.text(ui, fmt.tprintf("Changes · %d", unstaged_count), text_style=alicorn.Text_Style{font_size=12, font_weight=alicorn.FONT_WEIGHT_SEMIBOLD})
		for file in state.files {
			if !file.unstaged { continue }
			git_file_row_build(app, ui, rt, file, staged=false)
		}
		if staged_count == 0 && unstaged_count == 0 { gui.text(ui, "Working tree clean.") }
		gui.text(ui, "Commit message", text_style=alicorn.Text_Style{font_size=11, font_weight=alicorn.FONT_WEIGHT_MEDIUM})
		app.git_commit_message_node = scratchpad_text_field(ui, rt, "Commit message", &app.git_commit_message,
			gui.key_string("scratchpad-git-commit-message"),
			gui.layout_style(.Row, grow=1, height=34)).node
		if gui.button(ui, "Commit Staged Changes", key="git-commit-staged",
			width=-1, height=34, state=alicorn.Button_State{disabled=staged_count == 0 || state.loading}, variant=.Primary) {
			if !frame_deferred_action_schedule(app, .Git_Commit, value=app.git_commit_message.text) {
				set_error(app, "Could not queue the Git commit until the current view finishes rendering.")
				alicorn.invalidate_root(rt, "Scratchpad could not queue a Git commit")
			}
		}
	}
	gui.scroll_region_end(ui, scroll)
}

git_file_row_build :: proc(app: ^App, ui: ^gui.UI, rt: ^alicorn.Runtime, file: bridge.Git_File, staged: bool) {
	key := fmt.tprintf("git-file-%s-%s", "staged" if staged else "working", file.path)
	display_path := file.path
	if file.original_path != "" { display_path = fmt.tprintf("%s → %s", file.original_path, file.path) }
	if gui.row(ui, key=key, label=key, height=36, gap=3, align=.Center) {
		gui.text(ui, display_path, key=fmt.tprintf("%s-path", key), style=gui.layout_style(.Row, grow=1),
			text_style=alicorn.Text_Style{font_size=12, overflow=.Ellipsis})
		if gui.button(ui, "Diff", key=fmt.tprintf("%s-diff", key), width=42, height=28, variant=.Toolbar) {
			kind := "staged" if staged else "working"
			git_defer_open_diff(app, rt, kind, file.path, "", untracked=!staged && file.untracked)
		}
		if staged {
			if gui.button(ui, "−", key=fmt.tprintf("%s-unstage", key), width=28, height=28, state=alicorn.Button_State{disabled=app.backend.state.git.loading}, variant=.Toolbar) {
				git_defer_path_mutation(app, rt, "git_unstage", file.path, file.original_path)
			}
		} else if gui.button(ui, "+", key=fmt.tprintf("%s-stage", key), width=28, height=28, state=alicorn.Button_State{disabled=app.backend.state.git.loading}, variant=.Toolbar) {
				git_defer_path_mutation(app, rt, "git_stage", file.path, file.original_path)
		}
	}
}

git_defer_path_mutation :: proc(app: ^App, rt: ^alicorn.Runtime, command, path, original_path: string) {
	if !frame_deferred_action_schedule(app, .Git_Path_Mutation, path=path,
		git_command=command, git_original_path=original_path) {
		set_error(app, "Could not queue the Git path update until the current view finishes rendering.")
		alicorn.invalidate_root(rt, "Scratchpad could not queue a Git path update")
	}
}

git_path_mutation :: proc(app: ^App, rt: ^alicorn.Runtime, command, path, original_path: string) {
	if app == nil || rt == nil { return }
	response := bridge.backend_command(&app.backend, command, path=path, git_original_path=original_path)
	if !response.ok { set_error(app, response.message) }
	bridge.backend_command_result_destroy(&response, context.allocator)
	alicorn.invalidate_root(rt, "Scratchpad Git path updated")
}

git_commit :: proc(app: ^App, rt: ^alicorn.Runtime, message: string) {
	if app == nil || rt == nil { return }
	response := bridge.backend_command(&app.backend, "git_commit", git_message=message)
	if !response.ok { set_error(app, response.message) }
	else {
		if len(app.git_commit_submitted_message) > 0 { delete(app.git_commit_submitted_message, context.allocator) }
		app.git_commit_submitted_message, _ = strings.clone(message, context.allocator)
		app.git_commit_clear_pending = true
	}
	bridge.backend_command_result_destroy(&response, context.allocator)
	alicorn.invalidate_root(rt, "Scratchpad Git commit submitted")
}
