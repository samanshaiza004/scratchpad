package main

import "core:fmt"
import "core:mem"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import alikit "alikit:command_palette"

COMMAND_PALETTE_MAX_VISIBLE_ROWS :: 8
COMMAND_PALETTE_ROW_HEIGHT :: f32(38)
COMMAND_PALETTE_MAX_LIST_HEIGHT :: f32(COMMAND_PALETTE_MAX_VISIBLE_ROWS)*COMMAND_PALETTE_ROW_HEIGHT

Command_Palette_Result :: struct {
	action_id:   string,
	title:       string,
	category:    string,
	shortcut:   string,
	enabled:     bool,
	score:       int,
	recent_rank: int,
	order:       int,
}

command_palette_ascii_lower :: proc(value: u8) -> u8 {
	if value >= 'A' && value <= 'Z' { return value + ('a'-'A') }
	return value
}

command_palette_ascii_upper :: proc(value: u8) -> u8 {
	if value >= 'a' && value <= 'z' { return value - ('a'-'A') }
	return value
}

command_palette_word_boundary :: proc(previous, current: u8) -> bool {
	previous_alphanumeric :=
		(previous >= 'a' && previous <= 'z') ||
		(previous >= 'A' && previous <= 'Z') ||
		(previous >= '0' && previous <= '9')
	current_alphanumeric :=
		(current >= 'a' && current <= 'z') ||
		(current >= 'A' && current <= 'Z') ||
		(current >= '0' && current <= '9')
	if !previous_alphanumeric { return true }
	if current >= 'A' && current <= 'Z' && previous >= 'a' && previous <= 'z' { return true }
	return !current_alphanumeric
}

// A field score favors complete/prefix/contiguous matches, then falls back to
// a word-boundary-aware subsequence. The command set is small, so this stays
// deterministic and allocation-free while handling typos-in-spacing well.
command_palette_field_score :: proc(query, field: string) -> int {
	if len(query) == 0 || len(field) == 0 { return -1 }
	if len(query) == len(field) {
		equal := true
		for index in 0..<len(query) {
			if command_palette_ascii_lower(query[index]) != command_palette_ascii_lower(field[index]) {
				equal = false
				break
			}
		}
		if equal { return 1200 + len(query)*8 }
	}

	best_contiguous := -1
	for start in 0..<len(field) {
		if command_palette_ascii_lower(field[start]) != command_palette_ascii_lower(query[0]) { continue }
		matched := 0
		for matched < len(query) && start+matched < len(field) &&
		    command_palette_ascii_lower(field[start+matched]) == command_palette_ascii_lower(query[matched]) {
			matched += 1
		}
		if matched != len(query) { continue }
		score := 760 + min(len(query), 24)*8 - start*4
		if start == 0 { score += 120
		} else if command_palette_word_boundary(field[start-1], field[start]) { score += 80 }
		if start+len(query) == len(field) { score += 24 }
		best_contiguous = max(best_contiguous, score)
	}
	if best_contiguous >= 0 { return best_contiguous }

	query_index := 0
	last_match := -2
	score := 180 + min(len(query), 24)*5
	for index in 0..<len(field) {
		if command_palette_ascii_lower(field[index]) != command_palette_ascii_lower(query[query_index]) { continue }
		if index == 0 || command_palette_word_boundary(field[index-1], field[index]) { score += 28 }
		if index == last_match+1 { score += 16
		} else if last_match >= 0 { score -= min(index-last_match-1, 24)*5 }
		score -= index
		last_match = index
		query_index += 1
		if query_index == len(query) { return score }
	}
	return -1
}

command_palette_aliases :: proc(action_id: string) -> string {
	switch action_id {
	case "markdown.toggle-strong": return "bold"
	case "markdown.toggle-emphasis": return "italic italics"
	case "markdown.toggle-inline-code": return "code monospace"
	case "markdown.insert-task": return "checkbox checklist todo"
	case "markdown.toggle-bulleted-list": return "unordered list bullets"
	case "markdown.toggle-numbered-list": return "ordered list numbering"
	case "markdown.toggle-quote": return "blockquote"
	case "workspace.trash": return "delete remove"
	case "workspace.focus-files": return "explorer sidebar tree"
	case "document.toggle-wrap": return "word wrap soft wrap"
	case "document.go-to-line": return "goto jump line number"
	case "edit.undo": return "back"
	case "edit.redo": return "forward"
	case "file.open": return "open file browse"
	case "file.quick-open": return "quick file path picker"
	case "workspace.open": return "open folder project"
	case ACTION_VIEW_THEME_WARM: return "appearance theme warm dark"
	case ACTION_VIEW_THEME_COOL_LIGHT: return "appearance theme cool light"
	case ACTION_VIEW_THEME_FLAT: return "appearance theme flat"
	case ACTION_VIEW_THEME_RELIEF: return "appearance theme relief depth experimental"
	case ACTION_VIEW_THEME_CHARCOAL_INK: return "appearance theme dark charcoal ink"
	case ACTION_PANE_SPLIT_RIGHT, ACTION_PANE_SPLIT_DOWN: return "divide side by side vertical horizontal tmux"
	case ACTION_PANE_ZOOM: return "maximize fullscreen"
	case "file.save": return "write"
	case "edit.select_all": return "select everything"
	case:
		return ""
	}
}

// Queries are split into whitespace-delimited terms; every term must match at
// least one field. This lets "markdown bold", "workspace trash", and shortcut
// queries work without requiring the words to be adjacent in the title.
command_palette_weighted_field_score :: proc(query, field: string, weight: int) -> int {
	score := command_palette_field_score(query, field)
	if score < 0 { return -1 }
	return score + weight
}

command_palette_match_score :: proc(query: string, result: Command_Palette_Result) -> int {
	total := 0
	position := 0
	for position < len(query) {
		for position < len(query) && (query[position] == ' ' || query[position] == '\t' || query[position] == '\n') {
			position += 1
		}
		if position >= len(query) { break }
		start := position
		for position < len(query) && query[position] != ' ' && query[position] != '\t' && query[position] != '\n' {
			position += 1
		}
		term := query[start:position]
		best := -1
		best = max(best, command_palette_weighted_field_score(term, result.title, 360))
		best = max(best, command_palette_weighted_field_score(term, result.action_id, 190))
		best = max(best, command_palette_weighted_field_score(term, result.category, 150))
		best = max(best, command_palette_weighted_field_score(term, result.shortcut, 125))
		binding_label := command_palette_binding_label(result.shortcut)
		best = max(best, command_palette_weighted_field_score(term, binding_label, 140))
		best = max(best, command_palette_weighted_field_score(term, command_palette_aliases(result.action_id), 110))
		if best < 0 { return -1 }
		total += best
	}
	return total
}

command_palette_binding_label :: proc(binding: string) -> string {
	if len(binding) == 0 { return "" }
	label := ""
	start := 0
	for index in 0..=len(binding) {
		if index != len(binding) && binding[index] != '+' { continue }
		token := binding[start:index]
		start = index+1
		if len(token) == 0 { continue }
		mapped := token
		switch token {
		case "primary": mapped = "Ctrl/Cmd"
		case "shift": mapped = "Shift"
		case "alt": mapped = "Alt/Option"
		case "super": mapped = "Super"
		case "arrowup": mapped = "↑"
		case "arrowdown": mapped = "↓"
		case "arrowleft": mapped = "←"
		case "arrowright": mapped = "→"
		case:
			if len(token) == 1 { mapped = fmt.tprintf("%c", command_palette_ascii_upper(token[0]))
			} else { mapped = fmt.tprintf("%c%s", command_palette_ascii_upper(token[0]), token[1:]) }
		}
		if len(label) == 0 { label = mapped
		} else { label = fmt.tprintf("%s+%s", label, mapped) }
	}
	return label
}

command_palette_result_precedes :: proc(left, right: Command_Palette_Result) -> bool {
	if left.enabled != right.enabled { return left.enabled }
	if left.score != right.score { return left.score > right.score }
	if (left.recent_rank >= 0) != (right.recent_rank >= 0) { return left.recent_rank >= 0 }
	if left.recent_rank >= 0 && left.recent_rank != right.recent_rank { return left.recent_rank < right.recent_rank }
	return left.order < right.order
}

command_palette_sort :: proc(results: []Command_Palette_Result) {
	for index in 1..<len(results) {
		item := results[index]
		position := index
		for position > 0 && command_palette_result_precedes(item, results[position-1]) {
			results[position] = results[position-1]
			position -= 1
		}
		results[position] = item
	}
}

command_palette_recent_rank :: proc(action_id: alicorn.Action_ID, recent: []alicorn.Action_ID) -> int {
	for id, index in recent {
		if id == action_id { return index }
	}
	return -1
}

command_palette_menu_binding :: proc(shortcut: alicorn.Menu_Shortcut) -> string {
	if shortcut.key == 0 { return "" }
	binding := ""
	if alicorn.Menu_Modifier.Primary in shortcut.modifiers { binding = "primary" }
	if alicorn.Menu_Modifier.Shift in shortcut.modifiers { binding = command_palette_binding_append(binding, "shift") }
	if alicorn.Menu_Modifier.Alt in shortcut.modifiers { binding = command_palette_binding_append(binding, "alt") }
	if alicorn.Menu_Modifier.Super in shortcut.modifiers { binding = command_palette_binding_append(binding, "super") }
	switch shortcut.key {
	case PANE_KEY_LEFT:  return command_palette_binding_append(binding, "left")
	case PANE_KEY_RIGHT: return command_palette_binding_append(binding, "right")
	case PANE_KEY_UP:    return command_palette_binding_append(binding, "up")
	case PANE_KEY_DOWN:  return command_palette_binding_append(binding, "down")
	}
	if len(binding) > 0 { return fmt.tprintf("%s+%c", binding, command_palette_ascii_lower(u8(shortcut.key))) }
	return fmt.tprintf("%c", command_palette_ascii_lower(u8(shortcut.key)))
}

command_palette_binding_append :: proc(binding, modifier: string) -> string {
	if len(binding) == 0 { return modifier }
	return fmt.tprintf("%s+%s", binding, modifier)
}

command_palette_add_or_enrich :: proc(
	results: ^[dynamic]Command_Palette_Result,
	action_id, title, category, shortcut: string,
	enabled: bool,
) {
	if results == nil || action_id == "" || action_id == ACTION_VIEW_COMMAND_PALETTE { return }
	for &result in results^ {
		if result.action_id != action_id { continue }
		result.enabled = enabled
		if result.title == "" { result.title = title }
		if result.category == "" { result.category = category }
		if result.shortcut == "" { result.shortcut = shortcut }
		return
	}
	append(results, Command_Palette_Result{
		action_id=action_id,
		title=title,
		category=category,
		shortcut=shortcut,
		enabled=enabled,
		order=len(results^),
	})
}

command_palette_menu_action_name :: proc(app: ^App, id: alicorn.Action_ID) -> string {
	if app != nil {
		for action in app.backend.state.actions {
			if action_id_for(action.id) == id { return action.id }
		}
	}
	for command in PANE_COMMANDS { if command.id != "" && action_id_for(command.id) == id { return command.id } }
	switch id {
	case action_id_for(ACTION_SEMANTIC_MORE): return ACTION_SEMANTIC_MORE
	case action_id_for(ACTION_SEMANTIC_LESS): return ACTION_SEMANTIC_LESS
	case action_id_for(ACTION_SEMANTIC_FULL): return ACTION_SEMANTIC_FULL
	case action_id_for(ACTION_EDITOR_TOGGLE_FOLD): return ACTION_EDITOR_TOGGLE_FOLD
	case action_id_for(ACTION_EDITOR_FOLD_ALL): return ACTION_EDITOR_FOLD_ALL
	case action_id_for(ACTION_EDITOR_UNFOLD_ALL): return ACTION_EDITOR_UNFOLD_ALL
	case action_id_for(ACTION_DOCUMENT_GO_TO_LINE): return ACTION_DOCUMENT_GO_TO_LINE
	case action_id_for(ACTION_DOCUMENT_TOGGLE_WRAP): return ACTION_DOCUMENT_TOGGLE_WRAP
	case action_id_for(ACTION_PIN_SELECTION): return ACTION_PIN_SELECTION
	case action_id_for(ACTION_PINNED_FOCUS): return ACTION_PINNED_FOCUS
	case action_id_for(ACTION_PINNED_TOGGLE): return ACTION_PINNED_TOGGLE
	case action_id_for(ACTION_VIEW_THEME_WARM): return ACTION_VIEW_THEME_WARM
	case action_id_for(ACTION_VIEW_THEME_COOL_LIGHT): return ACTION_VIEW_THEME_COOL_LIGHT
	case action_id_for(ACTION_VIEW_THEME_FLAT): return ACTION_VIEW_THEME_FLAT
	case action_id_for(ACTION_VIEW_THEME_RELIEF): return ACTION_VIEW_THEME_RELIEF
	case action_id_for(ACTION_VIEW_THEME_CHARCOAL_INK): return ACTION_VIEW_THEME_CHARCOAL_INK
	case action_id_for(ACTION_VIEW_OPEN_TERMINAL): return ACTION_VIEW_OPEN_TERMINAL
	case action_id_for(ACTION_WORKSPACE_GO_TO_SYMBOL): return ACTION_WORKSPACE_GO_TO_SYMBOL
	case action_id_for(ACTION_WORKSPACE_SEARCH_OPEN): return ACTION_WORKSPACE_SEARCH_OPEN
	case action_id_for(ACTION_DOCUMENT_SHOW_TASKS): return ACTION_DOCUMENT_SHOW_TASKS
	case action_id_for(ACTION_DOCUMENT_SHOW_LINKS): return ACTION_DOCUMENT_SHOW_LINKS
	case action_id_for(ACTION_WORKSPACE_SETTINGS): return ACTION_WORKSPACE_SETTINGS
	case action_id_for(ACTION_EDIT_CUT): return ACTION_EDIT_CUT
	case action_id_for(ACTION_EDIT_COPY): return ACTION_EDIT_COPY
	case action_id_for(ACTION_EDIT_PASTE): return ACTION_EDIT_PASTE
	case action_id_for(ACTION_EDIT_SELECT_ALL): return ACTION_EDIT_SELECT_ALL
	case:
		return ""
	}
}

command_palette_collect_results :: proc(app: ^App, allocator: mem.Allocator) -> [dynamic]Command_Palette_Result {
	results := make([dynamic]Command_Palette_Result, 0, allocator=allocator)
	if app == nil { return results }
	for action in app.backend.state.actions {
		if !action.visible { continue }
		shortcut := ""
		if len(action.bindings) > 0 { shortcut = action.bindings[0] }
		global_shortcut := scratchpad_global_shortcut_for_action(action.id)
		if global_shortcut.key != 0 {
			shortcut = command_palette_menu_binding(global_shortcut)
		}
		command_palette_add_or_enrich(&results, action.id, action.title, action.category, shortcut, action.enabled)
	}
	for menu in app.menus {
		for item in menu.items {
			if item.kind != .Command { continue }
			action_id := command_palette_menu_action_name(app, item.command)
			if action_id == "" { continue }
			binding := command_palette_menu_binding(item.shortcut)
			command_palette_add_or_enrich(&results, action_id, item.label, menu.label, binding, item.state.enabled)
		}
	}
	// Keep the terminal command in the palette even if the native menu adapter
	// omits late menu rows; unsupported platform builds show it as unavailable.
	command_palette_add_or_enrich(
		&results,
		ACTION_VIEW_OPEN_TERMINAL,
		"Open Terminal",
		"View",
		"",
		SCRATCHPAD_TERMINAL_ENABLED,
	)
	if document, found := find_document(&app.backend.state, app.backend.state.active); found &&
	   document.language == "markdown" {
		command_palette_add_or_enrich(&results, ACTION_DOCUMENT_SHOW_TASKS, "Show Tasks in File", "Markdown", "", app.backend.started)
		command_palette_add_or_enrich(&results, ACTION_DOCUMENT_SHOW_LINKS, "Show Links in File", "Markdown", "", app.backend.started)
	}
	return results
}

command_palette_filter_results :: proc(
	candidates: []Command_Palette_Result,
	query: string,
	recent: []alicorn.Action_ID,
	allocator: mem.Allocator,
) -> [dynamic]Command_Palette_Result {
	results := make([dynamic]Command_Palette_Result, 0, allocator=allocator)
	for index in 0..<len(candidates) {
		candidate := candidates[index]
		candidate.score = command_palette_match_score(query, candidate)
		if candidate.score < 0 { continue }
		candidate.order = index
		candidate.recent_rank = command_palette_recent_rank(action_id_for(candidate.action_id), recent)
		append(&results, candidate)
	}
	command_palette_sort(results[:])
	return results
}

command_palette_alikit_items :: proc(results: []Command_Palette_Result, allocator: mem.Allocator) -> [dynamic]alikit.Item {
	items := make([dynamic]alikit.Item, 0, allocator=allocator)
	for result in results {
		description := result.category
		if result.shortcut != "" {
			shortcut := command_palette_binding_label(result.shortcut)
			if description == "" { description = shortcut
			} else { description = fmt.tprintf("%s  ·  %s", description, shortcut) }
		}
		if !result.enabled {
			if description == "" { description = "Unavailable here"
			} else { description = fmt.tprintf("%s  ·  Unavailable here", description) }
		}
		append(&items, alikit.Item{
			id=alikit.Item_ID(u64(action_id_for(result.action_id))),
			title=result.title,
			description=description,
			disabled=!result.enabled,
		})
	}
	return items
}

command_palette_prepare_items :: proc(
	app: ^App,
	allocator: mem.Allocator,
) -> (results: [dynamic]Command_Palette_Result, filtered: [dynamic]Command_Palette_Result, items: [dynamic]alikit.Item) {
	if app == nil { return }
	results = command_palette_collect_results(app, allocator)
	filtered = command_palette_filter_results(
		results[:],
		alikit.query_text(&app.command_palette_component),
		app.command_palette_recent[:app.command_palette_recent_count],
		allocator,
	)
	items = command_palette_alikit_items(filtered[:], allocator)
	return
}

command_palette_find_result :: proc(results: []Command_Palette_Result, id: alikit.Item_ID) -> (result: Command_Palette_Result, found: bool) {
	for candidate in results {
		if u64(action_id_for(candidate.action_id)) == u64(id) { return candidate, true }
	}
	return
}

command_palette_open_surface :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || rt == nil || app.shutdown_intent != .None || app.close_document_id != "" ||
	   app.workspace_mutation_kind != .None || app.settings_surface_open || app.go_to_line_open {
		return
	}
	if app.command_palette_open {
		command_palette_close_surface(app, rt, true)
		return
	}
	if !app.command_palette_component.initialized && !alikit.init(&app.command_palette_component, context.allocator) {
		set_error(app, "The command palette could not allocate its search state.")
		return
	}
	if !alikit.open_palette(&app.command_palette_component, rt, .Caller_Filtered) {
		set_error(app, "The command palette could not be opened.")
		return
	}
	app.command_palette_open = true
	app.command_palette_previous_focus = app.command_palette_component.previous_focus
	app.command_palette_node = 0
	app.command_palette_results_scroll_node = 0
}

command_palette_close_surface :: proc(app: ^App, rt: ^alicorn.Runtime, restore_focus: bool) {
	if app == nil { return }
	if app.command_palette_component.initialized {
		alikit.close_palette(&app.command_palette_component, rt, restore_focus)
		app.command_palette_previous_focus = app.command_palette_component.previous_focus
	}
	app.command_palette_open = false
	app.command_palette_node = 0
	app.command_palette_results_scroll_node = 0
}

command_palette_restore_focus_after_frame :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || rt == nil || !app.command_palette_component.initialized { return }
	alikit.after_frame(&app.command_palette_component, rt)
	app.command_palette_open = app.command_palette_component.open
	app.command_palette_node = app.command_palette_component.query_node
	app.command_palette_overlay_node = app.command_palette_component.overlay_node
	app.command_palette_panel_node = app.command_palette_component.panel_node
	app.command_palette_results_scroll_node = app.command_palette_component.results_node
	app.command_palette_previous_focus = app.command_palette_component.previous_focus
}

command_palette_recent_add :: proc(app: ^App, id: alicorn.Action_ID) {
	if app == nil || id == 0 { return }
	new_recent: [8]alicorn.Action_ID
	new_recent[0] = id
	count := 1
	for old in app.command_palette_recent[:app.command_palette_recent_count] {
		if old == id { continue }
		if count >= len(new_recent) { break }
		new_recent[count] = old
		count += 1
	}
	app.command_palette_recent = new_recent
	app.command_palette_recent_count = count
}

command_palette_execute :: proc(app: ^App, rt: ^alicorn.Runtime, result: Command_Palette_Result) -> bool {
	if app == nil || rt == nil || !result.enabled { return false }
	id := action_id_for(result.action_id)
	command_palette_recent_add(app, id)
	command_palette_close_surface(app, rt, true)
	application_menu_command(app, gui.Application_Context(rt), id)
	return true
}

command_palette_handle_key :: proc(app: ^App, rt: ^alicorn.Runtime, key: alicorn.Application_Key) -> bool {
	if app == nil || rt == nil || !app.command_palette_open || !app.command_palette_component.initialized { return false }
	picker_focus_query(rt, key, app.command_palette_component.query_node)
	results, filtered, items := command_palette_prepare_items(app, context.temp_allocator)
	defer delete(results)
	defer delete(filtered)
	defer delete(items)
	handled, event := alikit.handle_key(&app.command_palette_component, rt, items[:], key)
	app.command_palette_open = app.command_palette_component.open
	app.command_palette_previous_focus = app.command_palette_component.previous_focus
	if event.kind == .Activated {
		if result, found := command_palette_find_result(filtered[:], event.item_id); found {
			_ = command_palette_execute(app, rt, result)
		}
	}
	return handled
}

command_palette_scope_text_change :: proc(state: rawptr, rt: ^alicorn.Runtime, change: alicorn.Text_Change) -> bool {
	app := cast(^App)state
	if app == nil || rt == nil || !app.command_palette_open || !app.command_palette_component.initialized { return false }
	handled := alikit.text_change(&app.command_palette_component, rt, change)
	app.command_palette_open = app.command_palette_component.open
	if !handled { return false }
	return true
}

// A shortcut can open the palette before its query field has been described
// and focused. Text input delivered to the previously focused editor during
// that frame belongs to the palette, not to the source document.
command_palette_capture_initial_text :: proc(app: ^App, rt: ^alicorn.Runtime, text: string) -> bool {
	if app == nil || rt == nil || !app.command_palette_open || !app.command_palette_component.initialized { return false }
	if len(text) == 0 { return true }
	query := alikit.query_text(&app.command_palette_component)
	updated := fmt.tprintf("%s%s", query, text)
	if !alikit.set_query(&app.command_palette_component, rt, updated) {
		set_error(app, "The command palette could not retain the text you entered.")
	}
	return true
}

command_palette_query_draw :: proc(_: rawptr, ui: ^gui.UI, buffer: ^gui.Text_Buffer, key: gui.UI_Key, label: string, height: f32) -> alicorn.Node_ID {
	return picker_query(ui, label, buffer, key, height)
}

// What the palette's callbacks draw from.
Command_Palette_Drawing :: struct {
	app: ^App,
	results: []Command_Palette_Result,
}

command_palette_row_draw :: proc(data: rawptr, ui: ^gui.UI, item: alikit.Item) {
	drawing := cast(^Command_Palette_Drawing)data
	result, found := command_palette_find_result(drawing.results, item.id)
	if !found { return }
	category := result.category
	if category != "" && category[0] >= 'a' && category[0] <= 'z' {
		category = fmt.tprintf("%c%s", rune(category[0]-'a'+'A'), category[1:])
	}
	picker_row_content(ui, .None, result.title, category, trailing="" if result.enabled else "Unavailable here",
		shortcut=shortcut_label(command_palette_binding_label(result.shortcut)), disabled=!result.enabled,
		selected=item.id == drawing.app.command_palette_component.selection.id)
}

command_palette_footer_draw :: proc(_: rawptr, ui: ^gui.UI, count: int) {
	picker_footer(ui, counted(count, "command", "commands"), "run")
}

command_palette_build :: proc(app: ^App, ui: ^gui.UI) {
	if app == nil || ui == nil || !app.command_palette_open || !app.command_palette_component.initialized { return }
	rt := gui.runtime_of(ui)
	allocator := alicorn.runtime_scratch_allocator(rt)
	results, filtered, items := command_palette_prepare_items(app, allocator)
	defer delete(results)
	defer delete(filtered)
	defer delete(items)
	drawing := Command_Palette_Drawing{app, filtered[:]}
	event := alikit.build(
		ui,
		&app.command_palette_component,
		items[:],
		gui.key_string("scratchpad-command-palette"),
		alikit.Options{
			hide_title=true,
			query_accessible_name="Search commands",
			query_height=40,
			callback_data=rawptr(&drawing),
			query_proc=command_palette_query_draw,
			row_proc=command_palette_row_draw,
			row_look=look_row(),
			footer_proc=command_palette_footer_draw,
			empty_message="No matching commands",
			panel_max_width=PICKER_WIDTH,
			list_max_height=scaled(ui, COMMAND_PALETTE_MAX_LIST_HEIGHT),
			row_height=scaled(ui, COMMAND_PALETTE_ROW_HEIGHT),
			appearance=alikit.Appearance{
				enabled=true,
				overlay_padding=picker_inset(rt),
				panel_padding=PICKER_PADDING,
				panel_gap=8,
				backdrop_color=scratchpad_modal_overlay_color(app, ui),
				panel_shape=scratchpad_surface_shape(app, PANEL_RADIUS),
				panel_stroke={color=alicorn.style_theme_color(rt, app.workbench_theme, .Border), width=1},
				panel_shadow=scratchpad_shadow(app, PANEL_SHADOW),
				panel_material=scratchpad_surface_material(app, app.floating_surface_material),
				physical_height=scratchpad_surface_height(app, 1),
				panel_fill=scratchpad_modal_panel_fill(app, ui),
				backdrop_effect=scratchpad_modal_backdrop_effect(app, ui),
			},
		},
	)
	app.command_palette_open = app.command_palette_component.open
	app.command_palette_node = app.command_palette_component.query_node
	app.command_palette_overlay_node = app.command_palette_component.overlay_node
	app.command_palette_panel_node = app.command_palette_component.panel_node
	app.command_palette_results_scroll_node = app.command_palette_component.results_node
	if app.command_palette_panel_node != 0 {
		_ = gui.interaction_scope(ui, app.command_palette_panel_node, rawptr(app), gui.Interaction_Scope_Options{
			keys={.Escape, .Return, .Up, .Down},
			modal=true,
			on_text_change=command_palette_scope_text_change,
		})
		for {
			scoped_event, found := gui.interaction_event_next(ui, app.command_palette_panel_node)
			if !found { break }
			if scoped_event.kind == .Key {
				_ = command_palette_handle_key(app, rt, scoped_event.key)
			}
		}
	}
	if event.kind == .Activated {
		if result, found := command_palette_find_result(filtered[:], event.item_id); found {
			_ = command_palette_execute(app, rt, result)
		}
	}
}

command_palette_pointer :: proc(app: ^App, rt: ^alicorn.Runtime, event: alicorn.Pointer_Event, target: alicorn.Node_ID) -> bool {
	if app == nil || rt == nil || !app.command_palette_open || !app.command_palette_component.initialized { return false }
	_ = alikit.pointer(&app.command_palette_component, rt, event, target)
	app.command_palette_open = app.command_palette_component.open
	app.command_palette_previous_focus = app.command_palette_component.previous_focus
	return true
}
