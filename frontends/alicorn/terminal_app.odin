package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"
import terminal_view "alikit:terminal_view"

// macOS developer builds link Ghostty and stage the PTY worker by default.
// Other platforms retain the terminal-disabled build until their adapters land.
SCRATCHPAD_TERMINAL_ENABLED :: #config(SCRATCHPAD_TERMINAL_ENABLED, false)

TERMINAL_MAX_FRAME_BYTES :: 64 * 1024
TERMINAL_MAX_SNAPSHOT_BYTES :: 1 * 1024 * 1024
TERMINAL_INITIAL_COLS :: u16(80)
TERMINAL_INITIAL_ROWS :: u16(24)
TERMINAL_FONT_SIZE :: f32(13)
TERMINAL_INSET :: f32(14)

TERMINAL_FRAME_OUTPUT :: u8(1)
TERMINAL_FRAME_EXIT :: u8(2)
TERMINAL_FRAME_ERROR :: u8(3)
TERMINAL_FRAME_RESIZE :: u8(4)
TERMINAL_FRAME_INPUT :: u8(0x11)
TERMINAL_FRAME_RESIZE_REQUEST :: u8(0x12)
TERMINAL_FRAME_CANCEL :: u8(0x13)

terminal_get_u16le :: proc(data: []u8) -> u16 {
	return u16(data[0]) | u16(data[1])<<8
}

terminal_get_u32le :: proc(data: []u8) -> u32 {
	return u32(data[0]) | u32(data[1])<<8 | u32(data[2])<<16 | u32(data[3])<<24
}

terminal_put_u16le :: proc(data: []u8, value: u16) {
	data[0] = u8(value)
	data[1] = u8(value >> 8)
}

terminal_put_u32le :: proc(data: []u8, value: u32) {
	data[0] = u8(value)
	data[1] = u8(value >> 8)
	data[2] = u8(value >> 16)
	data[3] = u8(value >> 24)
}

when SCRATCHPAD_TERMINAL_ENABLED {
	foreign import terminalvtadapter "system:terminalvtadapter"

	@(default_calling_convention = "c")
	foreign terminalvtadapter {
		tv_terminal_new :: proc "c" (out: ^rawptr, cols: u16, rows: u16) -> i32 ---
		tv_terminal_free :: proc "c" (terminal: rawptr) ---
		tv_terminal_write :: proc "c" (terminal: rawptr, bytes: ^u8, len: uintptr) -> i32 ---
		tv_terminal_resize_cells :: proc "c" (terminal: rawptr, cols: u16, rows: u16, cell_width_px: u16, cell_height_px: u16) -> i32 ---
		tv_terminal_set_colors :: proc "c" (terminal: rawptr, foreground, background, cursor, ansi: ^u8) -> i32 ---
		tv_terminal_snapshot_styled :: proc "c" (terminal: rawptr, out: ^u8, cap: uintptr, len: ^uintptr) -> i32 ---
	}
}

// Terminal_Colors is what a program gets when it does not choose its own.
Terminal_Colors :: struct {
	foreground, background, cursor: [3]u8,
	ansi: [16][3]u8,
}

Scratchpad_Terminal :: struct {
	viewer: terminal_view.State,
	waker: gui.Application_Waker,
	mutex: sync.Mutex,
	control_mutex: sync.Mutex,
	process: os.Process,
	control: ^os.File,
	output: ^os.File,
	reader: ^thread.Thread,
	shared_bytes: []u8,
	thread_bytes: []u8,
	presented_bytes: []u8,
	shared_length: int,
	presented_length: int,
	shared_revision: u64,
	presented_revision: u64,
	requested_cols, requested_rows: u16,
	requested_cell_width_px, requested_cell_height_px: u16,
	cell_width, cell_height: f32,
	metric_font_generation: u64,
	metric_font_size: f32,
	// colors is guarded by mutex. The reader thread applies it, and
	// requested_colors is what it was last asked to apply.
	colors, requested_colors: Terminal_Colors,
	session_id: u64, // what views refer to; it outlives them
	number: int, // the name people see
	workspace: string, // where the shell started
	hidden: bool, // no view shows it, and its shell runs on
	started: bool,
	finished: bool,
	start_requested: bool,
	stop_requested: bool,
	notify_ui: bool,
	wake_pending: bool,
	exit_code: i32,
	error_length: int,
	error_text: [512]u8,
}

terminal_record_error :: proc(state: ^Scratchpad_Terminal, message: string) {
	if state == nil { return }
	should_wake := false
	sync.mutex_lock(&state.mutex)
	count := min(len(message), len(state.error_text))
	if count > 0 { mem.copy(rawptr(&state.error_text[0]), rawptr(raw_data(message)), count) }
	state.error_length = count
	if state.notify_ui && !state.wake_pending {
		state.wake_pending = true
		should_wake = true
	}
	waker := state.waker
	sync.mutex_unlock(&state.mutex)
	if should_wake { gui.wake(waker) }
}


when SCRATCHPAD_TERMINAL_ENABLED {
terminal_publish_snapshot :: proc(state: ^Scratchpad_Terminal, terminal: rawptr, scratch: []u8) -> bool {
	length: uintptr
	sync.mutex_lock(&state.mutex)
	colors := state.colors
	sync.mutex_unlock(&state.mutex)
	if terminal != nil && colors != {} &&
	   tv_terminal_set_colors(terminal, &colors.foreground[0], &colors.background[0], &colors.cursor[0], &colors.ansi[0][0]) != 0 {
		return false
	}
	if terminal == nil || len(scratch) < terminal_view.TVS2_HEADER_SIZE ||
	   tv_terminal_snapshot_styled(terminal, &scratch[0], uintptr(len(scratch)), &length) != 0 ||
	   length < uintptr(terminal_view.TVS2_HEADER_SIZE) || length > uintptr(len(scratch)) {
		return false
	}
	bytes := scratch[:int(length)]
	if bytes[0] != 'T' || bytes[1] != 'V' || bytes[2] != 'S' || bytes[3] != '2' {
		return false
	}
	cell_count := u64(terminal_get_u32le(bytes[20:24]))
	glyph_len := u64(terminal_get_u32le(bytes[24:28]))
	expected_len := u64(terminal_view.TVS2_HEADER_SIZE) + cell_count*u64(terminal_view.TVS2_CELL_RECORD_SIZE) + glyph_len
	if expected_len != u64(len(bytes)) {
		return false
	}

	should_wake := false
	sync.mutex_lock(&state.mutex)
	if len(state.shared_bytes) < len(bytes) {
		sync.mutex_unlock(&state.mutex)
		return false
	}
	mem.copy(rawptr(&state.shared_bytes[0]), rawptr(&bytes[0]), len(bytes))
	state.shared_length = len(bytes)
	state.shared_revision += 1
	if state.shared_revision == 0 { state.shared_revision = 1 }
	if state.notify_ui && !state.wake_pending {
		state.wake_pending = true
		should_wake = true
	}
	sync.mutex_unlock(&state.mutex)
	if should_wake { gui.wake(state.waker) }
	return true
}

terminal_read_exact :: proc(file: ^os.File, destination: []u8) -> bool {
	if file == nil { return false }
	read_count := 0
	for read_count < len(destination) {
		count, err := os.read(file, destination[read_count:])
		read_count += count
		if err != nil || count == 0 { return false }
	}
	return true
}

terminal_thread_finish :: proc(state: ^Scratchpad_Terminal, exit_code: i32) {
	sync.mutex_lock(&state.mutex)
	state.finished = true
	state.exit_code = exit_code
	should_wake := state.notify_ui && !state.wake_pending
	if should_wake { state.wake_pending = true }
	waker := state.waker
	sync.mutex_unlock(&state.mutex)
	if should_wake { gui.wake(waker) }
}

terminal_reader_thread :: proc(t: ^thread.Thread) {
	state := cast(^Scratchpad_Terminal)t.data
	terminal: rawptr
	if tv_terminal_new(&terminal, TERMINAL_INITIAL_COLS, TERMINAL_INITIAL_ROWS) != 0 {
		terminal_record_error(state, "libghostty-vt could not create the terminal")
		terminal_thread_finish(state, -1)
		return
	}
	defer tv_terminal_free(terminal)
	if !terminal_publish_snapshot(state, terminal, state.thread_bytes) {
		terminal_record_error(state, "Could not publish the initial terminal snapshot")
		terminal_thread_finish(state, -1)
		return
	}
	frame_buffer: [TERMINAL_MAX_FRAME_BYTES]u8
	for {
		header: [5]u8
		if !terminal_read_exact(state.output, header[:]) {
			terminal_thread_finish(state, -1)
			return
		}
		payload_len := int(terminal_get_u32le(header[1:5]))
		if payload_len > TERMINAL_MAX_FRAME_BYTES {
			terminal_record_error(state, "The PTY worker sent a frame larger than 64 KiB")
			terminal_thread_finish(state, -1)
			return
		}
		payload := frame_buffer[:payload_len]
		if !terminal_read_exact(state.output, payload) {
			terminal_record_error(state, "The PTY worker closed during a frame")
			terminal_thread_finish(state, -1)
			return
		}
		switch header[0] {
		case TERMINAL_FRAME_OUTPUT:
			if payload_len > 0 && tv_terminal_write(terminal, &payload[0], uintptr(payload_len)) != 0 {
				terminal_record_error(state, "libghostty-vt rejected PTY output")
				terminal_thread_finish(state, -1)
				return
			}
			if !terminal_publish_snapshot(state, terminal, state.thread_bytes) {
				terminal_record_error(state, "Could not publish a terminal output snapshot")
				terminal_thread_finish(state, -1)
				return
			}
		case TERMINAL_FRAME_RESIZE:
			if payload_len != 8 {
				terminal_record_error(state, "The PTY worker sent an invalid resize acknowledgement")
				terminal_thread_finish(state, -1)
				return
			}
			cols := terminal_get_u16le(payload[0:2])
			rows := terminal_get_u16le(payload[2:4])
			cell_width_px := terminal_get_u16le(payload[4:6])
			cell_height_px := terminal_get_u16le(payload[6:8])
			if cols == 0 || rows == 0 || cell_width_px == 0 || cell_height_px == 0 ||
			   tv_terminal_resize_cells(terminal, cols, rows, cell_width_px, cell_height_px) != 0 ||
			   !terminal_publish_snapshot(state, terminal, state.thread_bytes) {
				terminal_record_error(state, "Could not resize the Ghostty terminal viewport")
				terminal_thread_finish(state, -1)
				return
			}
		case TERMINAL_FRAME_ERROR:
			terminal_record_error(state, string(payload))
		case TERMINAL_FRAME_EXIT:
			if payload_len == 4 {
				terminal_thread_finish(state, i32(terminal_get_u32le(payload)))
			} else {
				terminal_record_error(state, "The PTY worker sent an invalid exit status")
				terminal_thread_finish(state, -1)
			}
			return
		case:
			terminal_record_error(state, fmt.tprintf("The PTY worker sent unknown frame type %d", header[0]))
			terminal_thread_finish(state, -1)
			return
		}
	}
}

	terminal_start_worker :: proc(app: ^App, state: ^Scratchpad_Terminal) -> bool {
		if app == nil || state == nil { return false }
		if state.started || state.reader != nil { return false }
		worker := os.get_env("SCRATCHPAD_TERMINAL_WORKER_PATH", context.temp_allocator)
		if worker == "" {
			executable_directory, directory_error := os.get_executable_directory(context.temp_allocator)
			if directory_error == nil {
				worker, _ = terminal_worker_path_for_directory(executable_directory, context.temp_allocator)
				delete(executable_directory, context.temp_allocator)
			}
		}
		if worker == "" {
			terminal_record_error(state, "Could not locate terminal/terminal-pty-worker beside the Scratchpad executable")
			terminal_state_finished_set(state, true)
			return false
		}
		if !terminal_allocate_buffers(state) {
			terminal_record_error(state, "Could not allocate the bounded terminal snapshot buffers")
			terminal_state_finished_set(state, true)
			return false
		}
		workspace := terminal_workspace(app)
		if owned, clone_error := strings.clone(workspace, context.allocator); clone_error == nil {
			delete(state.workspace, context.allocator)
			state.workspace = owned
		}
		control_read, control_write, control_error := os.pipe()
		if control_error != nil {
			terminal_record_error(state, "Could not create the terminal control pipe")
			terminal_state_finished_set(state, true)
			return false
		}
		output_read, output_write, output_error := os.pipe()
		if output_error != nil {
			_ = os.close(control_read)
			_ = os.close(control_write)
			terminal_record_error(state, "Could not create the terminal output pipe")
			terminal_state_finished_set(state, true)
			return false
		}
		arguments := [5]string{worker, fmt.tprintf("%d", TERMINAL_INITIAL_COLS), fmt.tprintf("%d", TERMINAL_INITIAL_ROWS), "/bin/zsh", "-i"}
		env, env_error := os.environ(context.temp_allocator)
		if env_error != nil {
			_ = os.close(control_read)
			_ = os.close(control_write)
			_ = os.close(output_read)
			_ = os.close(output_write)
			terminal_record_error(state, "Could not read the application environment for the PTY worker")
			terminal_state_finished_set(state, true)
			return false
		}
		process, process_error := os.process_start(os.Process_Desc{
			working_dir=workspace,
			command=arguments[:],
			env=env,
			stdin=control_read,
			stdout=output_write,
			stderr=nil,
		})
		_ = os.close(control_read)
		_ = os.close(output_write)
		if process_error != nil {
			_ = os.close(control_write)
			_ = os.close(output_read)
			terminal_record_error(state, fmt.tprintf("Could not start terminal PTY worker: %v", process_error))
			terminal_state_finished_set(state, true)
			return false
		}
		state.process = process
		state.control = control_write
		state.output = output_read
		state.started = true
		state.requested_cols = TERMINAL_INITIAL_COLS
		state.requested_rows = TERMINAL_INITIAL_ROWS
		sync.mutex_lock(&state.mutex)
		state.finished = false
		state.error_length = 0
		sync.mutex_unlock(&state.mutex)
		state.reader = thread.create(terminal_reader_thread, name="Scratchpad Ghostty terminal")
		if state.reader == nil {
			_ = os.process_kill(state.process)
			_, _ = os.process_wait(state.process)
			_ = os.close(state.control)
			_ = os.close(state.output)
			state.control, state.output = nil, nil
			state.process = os.Process{}
			state.started = false
			terminal_record_error(state, "Could not start the Ghostty terminal reader thread")
			terminal_state_finished_set(state, true)
			return false
		}
		state.reader.data = rawptr(state)
		thread.start(state.reader)
		return true
	}
}

terminal_worker_path_for_directory :: proc(executable_directory: string, allocator := context.temp_allocator) -> (path: string, ok: bool) {
	if executable_directory == "" { return "", false }
	joined_path, path_error := os.join_path({executable_directory, "terminal", "terminal-pty-worker"}, allocator)
	return joined_path, path_error == nil
}

terminal_state_finished_set :: proc(state: ^Scratchpad_Terminal, finished: bool) {
	if state == nil { return }
	sync.mutex_lock(&state.mutex)
	state.finished = finished
	sync.mutex_unlock(&state.mutex)
}

terminal_write_exact :: proc(file: ^os.File, source: []u8) -> bool {
	if file == nil { return false }
	written := 0
	for written < len(source) {
		count, err := os.write(file, source[written:])
		written += count
		if err != nil || count == 0 { return false }
	}
	return true
}

terminal_send_control :: proc(state: ^Scratchpad_Terminal, kind: u8, payload: []u8 = {}) -> bool {
	if state == nil || state.control == nil || len(payload) > TERMINAL_MAX_FRAME_BYTES { return false }
	sync.mutex_lock(&state.control_mutex)
	defer sync.mutex_unlock(&state.control_mutex)
	header: [5]u8
	header[0] = kind
	terminal_put_u32le(header[1:5], u32(len(payload)))
	return terminal_write_exact(state.control, header[:]) && terminal_write_exact(state.control, payload)
}

terminal_send_input :: proc(state: ^Scratchpad_Terminal, bytes: []u8) -> bool {
	if state == nil || !state.started || terminal_state_finished(state) { return false }
	position := 0
	for position < len(bytes) {
		last := min(position+16*1024, len(bytes))
		if !terminal_send_control(state, TERMINAL_FRAME_INPUT, bytes[position:last]) { return false }
		position = last
	}
	return true
}

terminal_send_text :: proc(state: ^Scratchpad_Terminal, text: string) -> bool {
	return terminal_send_input(state, transmute([]u8)text)
}

terminal_allocate_buffers :: proc(state: ^Scratchpad_Terminal) -> bool {
	if state == nil { return false }
	if len(state.shared_bytes) == 0 {
		bytes, allocation_error := make([]u8, TERMINAL_MAX_SNAPSHOT_BYTES, allocator=context.allocator)
		if allocation_error != nil { return false }
		state.shared_bytes = bytes
	}
	if len(state.presented_bytes) == 0 {
		bytes, allocation_error := make([]u8, TERMINAL_MAX_SNAPSHOT_BYTES, allocator=context.allocator)
		if allocation_error != nil { return false }
		state.presented_bytes = bytes
	}
	if len(state.thread_bytes) == 0 {
		bytes, allocation_error := make([]u8, TERMINAL_MAX_SNAPSHOT_BYTES, allocator=context.allocator)
		if allocation_error != nil { return false }
		state.thread_bytes = bytes
	}
	return true
}

terminal_stop :: proc(state: ^Scratchpad_Terminal) {
	if state == nil { return }
	if state.control != nil {
		_ = terminal_send_control(state, TERMINAL_FRAME_CANCEL)
		_ = os.close(state.control)
		state.control = nil
	}
	if state.process.handle != 0 {
		_, wait_error := os.process_wait(state.process, 100*time.Millisecond)
		if wait_error != nil {
			_ = os.process_kill(state.process)
			_, _ = os.process_wait(state.process)
		}
		state.process = os.Process{}
	}
	if state.output != nil { _ = os.close(state.output); state.output=nil }
	if state.reader != nil {
		thread.join(state.reader)
		thread.destroy(state.reader)
		state.reader=nil
	}
	state.started = false
	state.finished = true
	state.wake_pending = false
	if len(state.shared_bytes) > 0 { delete(state.shared_bytes, context.allocator); state.shared_bytes = {} }
	if len(state.thread_bytes) > 0 { delete(state.thread_bytes, context.allocator); state.thread_bytes = {} }
	if len(state.presented_bytes) > 0 { delete(state.presented_bytes, context.allocator); state.presented_bytes = {} }
	state.shared_length=0
	state.presented_length=0
	state.shared_revision=0
	state.presented_revision=0
}

// terminal_frame_adopt runs before each description. The reader thread wakes the
// window for output only while a terminal is shown, so one that has just come
// into view first takes what it missed. Everything later arrives through a wake.
terminal_frame_adopt :: proc(app: ^App) {
	for state in app.terminals {
		shown := scratchpad_terminal_shown(app, state.session_id)
		if !shown { state.viewer.scroll_node = 0 }
		sync.mutex_lock(&state.mutex)
		appeared := shown && !state.notify_ui
		state.notify_ui = shown
		sync.mutex_unlock(&state.mutex)
		if appeared { _ = terminal_snapshot_adopt(state) }
	}
}

// terminal_snapshot_adopt takes the newest snapshot, and reports whether there
// was one.
terminal_snapshot_adopt :: proc(state: ^Scratchpad_Terminal) -> (adopted: bool) {
	if len(state.presented_bytes) == 0 || len(state.shared_bytes) == 0 { return }
	sync.mutex_lock(&state.mutex)
	if state.shared_revision > state.presented_revision && state.shared_length > 0 && state.shared_length <= len(state.presented_bytes) {
		mem.copy(rawptr(&state.presented_bytes[0]), rawptr(&state.shared_bytes[0]), state.shared_length)
		state.presented_length = state.shared_length
		state.presented_revision = state.shared_revision
		adopted = true
	}
	state.wake_pending = false
	sync.mutex_unlock(&state.mutex)
	return
}

terminal_snapshot_current :: proc(state: ^Scratchpad_Terminal) -> (terminal_view.Snapshot, terminal_view.Decode_Error) {
	if state == nil || state.presented_length == 0 { return {}, .Header_Too_Short }
	bytes := state.presented_bytes[:state.presented_length]
	if len(bytes) >= 4 && bytes[0] == 'T' && bytes[1] == 'V' && bytes[2] == 'S' && bytes[3] == '2' {
		return terminal_view.decode_tvs2(bytes)
	}
	return terminal_view.decode_tvs1(bytes)
}

terminal_metrics_update :: proc(state: ^Scratchpad_Terminal, rt: ^alicorn.Runtime, font_size: f32) {
	if state == nil || rt == nil { return }
	run, ok := alicorn.runtime_text_run_build(rt, "MMMMMMMM", size=font_size,
		font=.Monospace, overflow=.Clip, allocator=context.temp_allocator, scratch_allocator=context.temp_allocator)
	if !ok { return }
	defer alicorn.text_run_destroy(&run)
	if len(run.lines) == 0 || run.width <= 0 || run.lines[0].height <= 0 { return }
	if state.metric_font_generation == run.font_generation && state.metric_font_size == font_size && state.cell_width > 0 && state.cell_height > 0 { return }
	state.cell_width = run.width/8
	state.cell_height = run.lines[0].height
	state.metric_font_generation = run.font_generation
	state.metric_font_size = font_size
}

terminal_state_finished :: proc(state: ^Scratchpad_Terminal) -> bool {
	if state == nil { return true }
	sync.mutex_lock(&state.mutex)
	defer sync.mutex_unlock(&state.mutex)
	return state.finished
}

terminal_state_exit_code :: proc(state: ^Scratchpad_Terminal) -> i32 {
	if state == nil { return -1 }
	sync.mutex_lock(&state.mutex)
	defer sync.mutex_unlock(&state.mutex)
	return state.exit_code
}

terminal_status_copy :: proc(state: ^Scratchpad_Terminal, allocator := context.temp_allocator) -> string {
	if state == nil { return "" }
	message_storage: [512]u8
	sync.mutex_lock(&state.mutex)
	count := min(max(state.error_length, 0), len(message_storage))
	if count > 0 {
		mem.copy(rawptr(&message_storage[0]), rawptr(&state.error_text[0]), count)
	}
	sync.mutex_unlock(&state.mutex)
	message := string(message_storage[:count])
	if message == "" { return "" }
	owned, clone_error := strings.clone(message, allocator)
	if clone_error != nil { return "Terminal worker error" }
	return owned
}

// terminal_font_size follows the editor's text size, one step smaller.
terminal_font_size :: proc(app: ^App) -> f32 {
	return TERMINAL_FONT_SIZE*editor_text_scale_effective(app)
}

// terminal_session_bar_build says which shell this is and where it runs, with
// what can be done to it on the right.
terminal_session_bar_build :: proc(app: ^App, ui: ^gui.UI, state: ^Scratchpad_Terminal, running: bool) {
	muted := gui.style_color(ui, .Muted_Text)
	if gui.row(ui, label="terminal-workbench-toolbar", width=-1, height=scaled(ui, 38), padding=6, gap=8, align=.Center) {
		if gui.column(ui, label="terminal-toolbar-space", width=2, height=1) {}
		_ = gui.icon(ui, .Terminal, size=16)
		gui.text(ui, "zsh", style=gui.layout_style(.Row, width=FIT, height=FIT), text_style=TEXT_STRONG, color=gui.style_color(ui, .Text))
		gui.text(ui, path_home_relative(state.workspace if state.workspace != "" else terminal_workspace(app)), style=gui.layout_style(.Row, grow=1, height=FIT), text_style=TEXT_SMALL, color=muted)
		if running {
			if glyph_button(ui, "Restart Shell", .Refresh, gui.key_string("terminal-restart")) {
				state.start_requested = true
			}
			if glyph_button(ui, "End Shell", .Trash, gui.key_string("terminal-stop")) {
				state.start_requested = false
				state.stop_requested = true
			}
		} else if !state.start_requested {
			gui.text(ui, "Ended", style=gui.layout_style(.Row, width=FIT, height=FIT), text_style=TEXT_SMALL, color=muted)
			if gui.button(ui, "Start Shell", key="terminal-start", height=scaled(ui, 26), variant=.Toolbar, text_style=TEXT_STRONG) {
				state.start_requested = true
			}
		}
	}
}

terminal_workspace :: proc(app: ^App) -> string {
	if app.backend.state.workspace_root != "" { return app.backend.state.workspace_root }
	return app.workspace_path if app.workspace_path != "" else "."
}

terminal_workbench_build :: proc(app: ^App, ui: ^gui.UI, view: Workbench_View, width, height: f32) {
	if app == nil || ui == nil { return }
	rt := gui.runtime_of(ui)
	when !SCRATCHPAD_TERMINAL_ENABLED {
		if gui.column(ui, label="terminal-experimental-disabled", height=-1, grow=1, align=.Center, justify=.Center, gap=12) {
			centered_text(ui, "Terminal · Experimental", TEXT_TITLE)
			centered_text(ui, "This development build does not include the Ghostty adapter or PTY worker.", muted=true)
			centered_text(ui, "Build the macOS executable with the terminal worker beside it.", muted=true)
		}
		return
	} else {
		state := scratchpad_terminal_find(app, view.resource.instance_id)
		if state == nil { gui.text(ui, "This terminal is gone."); return }
		running := state.started && !terminal_state_finished(state)
		if gui.column(ui, label="terminal-workbench", width=-1, height=-1, grow=1, gap=0) {
			terminal_session_bar_build(app, ui, state, running)
			if message := terminal_status_copy(state); message != "" {
				defer delete(message, context.temp_allocator)
				if gui.row(ui, label="terminal-workbench-error-row", height=FIT, padding=TERMINAL_INSET) {
					gui.text(ui, message, key="terminal-workbench-error", style=gui.layout_style(.Row, grow=1, height=FIT), text_style=TEXT_SMALL, color=gui.style_color(ui, .Danger))
				}
			}
			if snapshot, decode_error := terminal_snapshot_current(state); decode_error == .None {
				terminal_metrics_update(state, rt, terminal_font_size(app))
				if gui.column(ui, label="terminal-screen-inset", width=-1, height=-1, grow=1, padding=TERMINAL_INSET) {
					_ = terminal_view.build(ui, &state.viewer, snapshot, gui.key_string(fmt.tprintf("scratchpad-live-terminal-%d", state.session_id)),
						terminal_view.Options{
							accessible_label="Scratchpad terminal",
							row_height=state.cell_height,
							font_size=terminal_font_size(app),
							cell_width=state.cell_width,
							cell_height=state.cell_height,
							interactive_input=true,
							unfocused=!running || state.viewer.scroll_node == 0 || alicorn.focused_node(rt) != state.viewer.scroll_node,
						})
					terminal_reference_take(app, state, snapshot)
				}
			} else if state.presented_length > 0 {
				gui.text(ui, fmt.tprintf("Cannot display terminal snapshot %d (%v)", state.presented_revision, decode_error), color=gui.style_color(ui, .Danger))
			} else if gui.column(ui, label="terminal-waiting", height=-1, grow=1, padding=TERMINAL_INSET) {
				gui.text(ui, "Starting the shell…" if running || state.start_requested else "The shell has ended.", text_style=TEXT_SMALL, color=gui.style_color(ui, .Muted_Text))
			}
		}
	}
	_ = rt
	_ = width
	_ = height
}

scratchpad_terminal_after_frame :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app == nil || rt == nil { return }
	if app.capture_chrome { terminal_symbol_font_load(app, rt) }
	for state in app.terminals { terminal_session_after_frame(app, rt, state) }
	// A shell that no view shows is kept only while it runs.
	for index := len(app.terminals)-1; index >= 0; index -= 1 {
		state := app.terminals[index]
		if !state.hidden || state.start_requested || (state.started && !terminal_state_finished(state)) { continue }
		scratchpad_terminal_destroy(app, index)
		alicorn.invalidate_root(rt, "Scratchpad hidden terminal ended")
	}
}

terminal_session_after_frame :: proc(app: ^App, rt: ^alicorn.Runtime, state: ^Scratchpad_Terminal) {
	if state.stop_requested {
		state.stop_requested = false
		terminal_stop(state)
		alicorn.invalidate_root(rt, "Scratchpad terminal stopped")
	}
	if state.start_requested {
		state.start_requested = false
		if state.started { terminal_stop(state) }
		when SCRATCHPAD_TERMINAL_ENABLED {
			if terminal_start_worker(app, state) { alicorn.invalidate_root(rt, "Scratchpad terminal started") }
			else { alicorn.invalidate_root(rt, "Scratchpad terminal could not start") }
		} else {
			terminal_record_error(state, "The terminal was not included in this Scratchpad build.")
			terminal_state_finished_set(state, true)
			alicorn.invalidate_root(rt, "Scratchpad terminal is disabled")
		}
	}
	if !state.started { return }
	terminal_symbol_font_load(app, rt)

	colors := terminal_colors(app, rt)
	sync.mutex_lock(&state.mutex)
	state.colors = colors
	sync.mutex_unlock(&state.mutex)
	if terminal_state_finished(state) || state.viewer.scroll_node == 0 { return }
	info, found := alicorn.node_info(rt, state.viewer.scroll_node)
	if !found || info.bounds.w <= 0 || info.bounds.h <= 0 || state.cell_width <= 0 || state.cell_height <= 0 { return }
	cols := u16(max(1, int(info.bounds.w/state.cell_width)))
	rows := u16(max(1, int(info.bounds.h/state.cell_height)))
	cols = min(cols, 300)
	rows = min(rows, 120)
	dpi_scale := max(alicorn.display_scale(rt), 1)
	cell_width_px := u16(clamp(int(state.cell_width*dpi_scale+0.5), 1, 65535))
	cell_height_px := u16(clamp(int(state.cell_height*dpi_scale+0.5), 1, 65535))
	if cols == state.requested_cols && rows == state.requested_rows &&
		cell_width_px == state.requested_cell_width_px && cell_height_px == state.requested_cell_height_px &&
		colors == state.requested_colors { return }
	// The worker answers every request, also one for the same size, and the answer
	// makes the reader thread redraw in the current colours.
	payload: [8]u8
	terminal_put_u16le(payload[0:2], cols)
	terminal_put_u16le(payload[2:4], rows)
	terminal_put_u16le(payload[4:6], cell_width_px)
	terminal_put_u16le(payload[6:8], cell_height_px)
	if terminal_send_control(state, TERMINAL_FRAME_RESIZE_REQUEST, payload[:]) {
		state.requested_cols = cols
		state.requested_rows = rows
		state.requested_cell_width_px = cell_width_px
		state.requested_cell_height_px = cell_height_px
		state.requested_colors = colors
	}
}

// terminal_colors derives a terminal's sixteen colours from the editor theme, so
// a prompt looks like the code beside it. Each keeps its usual meaning and is
// moved towards the text colour only as far as reading it on the paper needs.
terminal_colors :: proc(app: ^App, rt: ^alicorn.Runtime) -> (colors: Terminal_Colors) {
	theme := app.editor_theme
	role :: proc(rt: ^alicorn.Runtime, theme: alicorn.Style_Theme_ID, id: alicorn.Style_Color_Role) -> alicorn.Color {
		return alicorn.style_theme_color(rt, theme, id)
	}
	syntax :: proc(rt: ^alicorn.Runtime, theme: alicorn.Style_Theme_ID, kind: u32) -> alicorn.Color {
		id, fallback, _ := editor_presentation_code_style(kind)
		if color, found := alicorn.style_extension_color(rt, theme, id); found { return color }
		return alicorn.style_theme_color(rt, theme, fallback)
	}
	bytes :: proc(color: alicorn.Color) -> [3]u8 {
		return {u8(clamp(color.r, 0, 1)*255+0.5), u8(clamp(color.g, 0, 1)*255+0.5), u8(clamp(color.b, 0, 1)*255+0.5)}
	}
	paper := role(rt, theme, .Editor_Background)
	if value, found := alicorn.style_extension_color(rt, theme, scratchpad_editor_paper_surface_role()); found { paper = value }
	text, muted := role(rt, theme, .Text), role(rt, theme, .Muted_Text)
	minimum := text_contrast_minimum(app, rt)
	hues := [6]alicorn.Color{
		role(rt, theme, .Danger), role(rt, theme, .Success), syntax(rt, theme, EDITOR_PRESENTATION_CODE_CONSTANT),
		syntax(rt, theme, EDITOR_PRESENTATION_CODE_FUNCTION), syntax(rt, theme, EDITOR_PRESENTATION_CODE_KEYWORD),
		syntax(rt, theme, EDITOR_PRESENTATION_CODE_TYPE),
	}
	for hue, index in hues {
		ink := readable_ink(hue, text, paper, minimum)
		colors.ansi[index+1] = bytes(ink)
		colors.ansi[index+9] = bytes(readable_ink(gui.color_mix(ink, text, 0.18), text, paper, minimum))
	}
	quiet := bytes(readable_ink(muted, text, paper, minimum))
	// On a dark paper black is a background and white is ink. On a light one they
	// change places.
	dark := alicorn.color_contrast_ratio(paper, {1, 1, 1, 1}) > alicorn.color_contrast_ratio(paper, {0, 0, 0, 1})
	colors.ansi[0] = bytes(role(rt, theme, .Border) if dark else text)
	colors.ansi[7] = bytes(text) if dark else quiet
	colors.ansi[8] = quiet
	colors.ansi[15] = bytes(text)
	colors.foreground, colors.background = bytes(text), bytes(paper)
	colors.cursor = bytes(role(rt, theme, .Accent))
	return
}

TERMINAL_SYMBOL_FONT_PATH :: "/System/Library/Fonts/Menlo.ttc"

// terminal_symbol_font_load adds Menlo behind the monospace font. Shell prompts
// use arrows and marks, such as ➜ and ❯, that neither the bundled font nor SF
// Mono has.
terminal_symbol_font_load :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app.terminal_symbol_font_loaded { return }
	app.terminal_symbol_font_loaded = true
	when ODIN_OS == .Darwin {
		data, read_error := os.read_entire_file(TERMINAL_SYMBOL_FONT_PATH, context.temp_allocator)
		if read_error != nil { return }
		defer delete(data, context.temp_allocator)
		file := alicorn.font_file_load_bytes(rt, data)
		if file == 0 { return }
		face := alicorn.font_face_load(rt, file, 0)
		if face == 0 { return }
		if !alicorn.font_face_has_fallback(rt, .Monospace, face) { _ = alicorn.font_face_add_fallback(rt, .Monospace, face) }
		// A capture has no system fonts, so the key hints borrow it too.
		if app.capture_chrome && !alicorn.font_face_has_fallback(rt, .UI, face) { _ = alicorn.font_face_add_fallback(rt, .UI, face) }
	}
}

terminal_copy_selection :: proc(rt: ^alicorn.Runtime, state: ^Scratchpad_Terminal, snapshot: terminal_view.Snapshot) -> bool {
	if rt == nil || state == nil || !state.viewer.selection_valid { return false }
	selection := state.viewer.selection
	first, last := selection.anchor, selection.focus
	if first.row > last.row || (first.row == last.row && first.byte > last.byte) { first, last = last, first }
	if first.row == last.row && first.byte == last.byte { return false }
	if first.row < 0 || last.row >= int(snapshot.rows) { return false }
	length := 0
	for row in first.row..=last.row {
		line, ok := terminal_view.row_text(snapshot, row)
		if !ok { return false }
		start := 0
		end := len(line)
		if row == first.row { start = min(max(first.byte, 0), len(line)) }
		if row == last.row { end = min(max(last.byte, 0), len(line)) }
		length += max(0, end-start)
		if row < last.row { length += 1 }
	}
	bytes, allocation_error := make([]u8, length, allocator=context.temp_allocator)
	if allocation_error != nil { return false }
	defer delete(bytes, context.temp_allocator)
	position := 0
	for row in first.row..=last.row {
		line, _ := terminal_view.row_text(snapshot, row)
		start := 0
		end := len(line)
		if row == first.row { start = min(max(first.byte, 0), len(line)) }
		if row == last.row { end = min(max(last.byte, 0), len(line)) }
		if end > start {
			mem.copy(rawptr(&bytes[position]), rawptr(raw_data(line[start:end])), end-start)
			position += end-start
		}
		if row < last.row { bytes[position] = '\n'; position += 1 }
	}
	return gui.clipboard_set(gui.Application_Context(rt), string(bytes))
}

scratchpad_terminal_clipboard_command :: proc(app: ^App, rt: ^alicorn.Runtime, command: alicorn.Action_ID) -> bool {
	if app == nil || rt == nil { return false }
	state := scratchpad_terminal_for_node(app, alicorn.focused_node(rt))
	if state == nil { return false }
	if command == action_id_for(ACTION_EDIT_COPY) || command == action_id_for(ACTION_EDIT_CUT) {
		if snapshot, err := terminal_snapshot_current(state); err == .None {
			_ = terminal_copy_selection(rt, state, snapshot)
		}
		return true
	}
	if command == action_id_for(ACTION_EDIT_SELECT_ALL) {
		if snapshot, err := terminal_snapshot_current(state); err == .None {
			last_row := max(0, int(snapshot.rows)-1)
			last_text, _ := terminal_view.row_text(snapshot, last_row)
			state.viewer.selection = terminal_view.Selection{
				anchor=terminal_view.Point{row=0, byte=0},
				focus=terminal_view.Point{row=last_row, byte=len(last_text)},
			}
			state.viewer.selection_valid = true
			alicorn.invalidate_root(rt, "Scratchpad terminal selection changed")
		}
		return true
	}
	if command == action_id_for(ACTION_EDIT_PASTE) {
		if !state.started || terminal_state_finished(state) { return true }
		text, ok := gui.clipboard_get(gui.Application_Context(rt), context.temp_allocator)
		if !ok { return true }
		defer delete(text, context.temp_allocator)
		_ = terminal_send_text(state, text)
		return true
	}
	return false
}

scratchpad_terminal_text_key :: proc(app: ^App, host: gui.Application_Context, owner: alicorn.Node_ID, event: alicorn.Application_Text_Key_Event) -> bool {
	state := scratchpad_terminal_for_node(app, owner)
	if state == nil { return false }
	if !state.started || terminal_state_finished(state) { return true }
	rt := gui.runtime_of(host)
	if snapshot, err := terminal_snapshot_current(state); err == .None {
		#partial switch event.key {
		case .Copy:
			if event.control && !event.super && !state.viewer.selection_valid { return terminal_send_text(state, "\x03") }
			_ = terminal_copy_selection(rt, state, snapshot)
			return true
		case .Cut:
			_ = terminal_copy_selection(rt, state, snapshot)
			return true
		case .Select_All:
			_ = scratchpad_terminal_clipboard_command(app, rt, action_id_for(ACTION_EDIT_SELECT_ALL))
			return true
		case:
		}
	}
	sequence := ""
	#partial switch event.key {
	case .Left: sequence = "\x1b[D"
	case .Right: sequence = "\x1b[C"
	case .Up: sequence = "\x1b[A"
	case .Down: sequence = "\x1b[B"
	case .Page_Up: sequence = "\x1b[5~"
	case .Page_Down: sequence = "\x1b[6~"
	case .Home, .Line_Start, .Document_Start: sequence = "\x1b[H"
	case .End, .Line_End, .Document_End: sequence = "\x1b[F"
	case .Word_Left: sequence = "\x1b[1;5D"
	case .Word_Right: sequence = "\x1b[1;5C"
	case .Backspace: sequence = "\x7f"
	case .Delete: sequence = "\x1b[3~"
	case .Tab:
		sequence = "\t"
		if event.shift { sequence = "\x1b[Z" }
	case .Delete_Word_Backward: sequence = "\x17"
	case .Delete_Word_Forward: sequence = "\x1b[3;5~"
	case .Delete_Line_Backward: sequence = "\x15"
	case .Delete_Line_Forward: sequence = "\x0b"
	case .Paste:
		text, ok := gui.clipboard_get(host, context.allocator)
		if !ok { return true }
		defer delete(text, context.allocator)
		_ = terminal_send_text(state, text)
		return true
	case .Undo, .Redo:
		return true
	case:
		return false
	}
	if event.shift || event.control || event.alt || event.super {
		// xterm modifier parameters are Shift=2, Alt=3, Control=5, Super=9.
		modifier := 1
		if event.shift { modifier += 1 }
		if event.alt { modifier += 2 }
		if event.control { modifier += 4 }
		if event.super { modifier += 8 }
		#partial switch event.key {
		case .Left: sequence = fmt.tprintf("\x1b[1;%dD", modifier)
		case .Right: sequence = fmt.tprintf("\x1b[1;%dC", modifier)
		case .Up: sequence = fmt.tprintf("\x1b[1;%dA", modifier)
		case .Down: sequence = fmt.tprintf("\x1b[1;%dB", modifier)
		case:
		}
	}
	return terminal_send_text(state, sequence)
}

scratchpad_text_key :: proc(app: ^App, host: gui.Application_Context, owner: alicorn.Node_ID, event: alicorn.Application_Text_Key_Event) -> bool {
	if scratchpad_terminal_for_node(app, owner) != nil { return scratchpad_terminal_text_key(app, host, owner, event) }
	if app != nil && owner == app.editor_scroll_owner && !editor_owner_is_active(app, owner) { return true }
	return editor_text_key(app, host, owner, event)
}

scratchpad_text_input :: proc(app: ^App, host: gui.Application_Context, owner: alicorn.Node_ID, event: alicorn.Hosted_Text_Input_Event) {
	if state := scratchpad_terminal_for_node(app, owner); state != nil {
		if event.kind == .Commit { _ = terminal_send_text(state, event.text) }
		return
	}
	if app != nil && owner == app.editor_scroll_owner && !editor_owner_is_active(app, owner) { return }
	editor_text_input(app, host, owner, event)
}
