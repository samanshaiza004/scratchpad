package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

foreign import terminalvtadapter "system:terminalvtadapter"

@(default_calling_convention = "c")
foreign terminalvtadapter {
	tv_terminal_new :: proc "c" (out: ^rawptr, cols: u16, rows: u16) -> i32 ---
	tv_terminal_free :: proc "c" (terminal: rawptr) ---
	tv_terminal_write :: proc "c" (terminal: rawptr, bytes: ^u8, len: uintptr) -> i32 ---
	tv_terminal_resize :: proc "c" (terminal: rawptr, cols: u16, rows: u16) -> i32 ---
	tv_terminal_snapshot :: proc "c" (terminal: rawptr, out: ^u8, cap: uintptr, len: ^uintptr) -> i32 ---
	tv_caliber_new_bounded :: proc "c" (out: ^rawptr, max_publication_bytes: uintptr) -> i32 ---
	tv_caliber_free :: proc "c" (caliber: rawptr) ---
	tv_caliber_publish_state :: proc "c" (
		caliber: rawptr,
		schema: u32,
		input: ^u8,
		input_len: uintptr,
		revision: ^u64,
	) -> i32 ---
	tv_caliber_read_latest_state :: proc "c" (
		caliber: rawptr,
		schema: u32,
		output: ^u8,
		output_cap: uintptr,
		output_len: ^uintptr,
		revision: ^u64,
	) -> i32 ---
}

TV_OK :: i32(0)
TV_BUFFER_TOO_SMALL :: i32(2)
TV_NOT_FOUND :: i32(4)

TVS1_HEADER_BYTES :: 24
MAX_FRAME_BYTES :: 64 * 1024
MAX_SNAPSHOT_BYTES :: 1 * 1024 * 1024
FRAME_OUTPUT :: u8(1)
FRAME_EXIT :: u8(2)
FRAME_ERROR :: u8(3)
FRAME_RESIZE :: u8(4)
FRAME_INPUT :: u8(0x11)
FRAME_RESIZE_REQUEST :: u8(0x12)
FRAME_CANCEL :: u8(0x13)

Pipeline_State :: struct {
	output:          ^os.File,
	control:         ^os.File,
	caliber:         rawptr,
	cols:            u16,
	rows:            u16,
	mutex:           sync.Mutex,
	cond:            sync.Cond,
	control_mutex:   sync.Mutex,
	done:            bool,
	exit_code:       i32,
	publication_count: u64,
	frame_count:     u64,
	error_count:     u32,
	error_len:       int,
	error_text:      [512]u8,
}

Session :: struct {
	control:  ^os.File,
	output:   ^os.File,
	process:  os.Process,
	reader:   ^thread.Thread,
	pipeline: ^Pipeline_State,
	caliber:  rawptr,
}

main :: proc() {
	if len(os.args) >= 4 && os.args[3] == "--hold-for-teardown-test" {
		time.sleep(30*time.Second)
		return
	}
	if len(os.args) != 2 {
		fmt.eprintln("usage: terminal-live-probe TERMINAL_PTY_WORKER")
		os.exit(2)
	}
	worker_path := os.args[1]
	if !run_caliber_bounds() { os.exit(1) }
	if !run_live_input_resize_burst(worker_path) { os.exit(1) }
	if !run_hidden_coalescing(worker_path) { os.exit(1) }
	if !run_cancel(worker_path) { os.exit(1) }
	if !run_bounded_teardown(os.args[0]) { os.exit(1) }
	if !run_start_error(worker_path) { os.exit(1) }
	fmt.println("terminal live probe: output/input/resize/cancel/error and burst coalescing passed")
}

run_caliber_bounds :: proc() -> bool {
	caliber: rawptr
	if tv_caliber_new_bounded(&caliber, 64) != TV_OK {
		fmt.eprintln("bounded Caliber context creation failed")
		return false
	}
	defer tv_caliber_free(caliber)
	valid: [TVS1_HEADER_BYTES]u8
	valid[0], valid[1], valid[2], valid[3] = 0x54, 0x56, 0x53, 0x31
	put_u16_le(valid[4:6], 80)
	put_u16_le(valid[6:8], 24)
	valid[12] = 2
	first_revision: u64
	if tv_caliber_publish_state(caliber, 1, &valid[0], uintptr(len(valid)), &first_revision) != TV_OK {
		fmt.eprintln("bounded Caliber valid snapshot publication failed")
		return false
	}
	oversized: [65]u8
	overflow_revision: u64
	if tv_caliber_publish_state(caliber, 1, &oversized[0], uintptr(len(oversized)), &overflow_revision) != TV_BUFFER_TOO_SMALL {
		fmt.eprintln("Caliber did not reject an oversized snapshot")
		return false
	}
	readback: [64]u8
	readback_len: uintptr
	readback_revision: u64
	if tv_caliber_read_latest_state(caliber, 1, &readback[0], uintptr(len(readback)), &readback_len, &readback_revision) != TV_OK ||
		readback_len != uintptr(len(valid)) || readback_revision != first_revision || !valid_snapshot(readback[:int(readback_len)]) {
		fmt.eprintln("Caliber exposed an invalid or replaced snapshot after size rejection")
		return false
	}
	fmt.println("Caliber: 64-byte publication cap and copied read lease verified")
	return true
}

run_live_input_resize_burst :: proc(worker_path: string) -> bool {
	script := `printf 'LIVE-READY\n'; IFS= read -r response; printf 'LIVE-INPUT:%s\n' "$response"; stty size | sed 's/^/LIVE-SIZE:/'; IFS= read -r run_burst; i=0; while [ "$i" -lt 2400 ]; do printf 'BURST-%04d bounded-pipe-payload\n' "$i"; i=$((i+1)); done; printf 'BURST-END\n'`
	command := [3]string{"/bin/sh", "-c", script}
	session, err := launch_session(worker_path, command[:], 80, 24)
	if err != nil {
		fmt.eprintln("live launch failed:", err)
		return false
	}
	defer close_session(&session)

	snapshot, alloc_err := make([]u8, MAX_SNAPSHOT_BYTES, context.allocator)
	if alloc_err != nil { fmt.eprintln("live snapshot buffer allocation failed"); return false }
	defer delete(snapshot)
	revision: u64
	adoptions: u64
	text, found := wait_for_marker(&session, snapshot, &revision, &adoptions, "LIVE-READY", 3*time.Second)
	if !found {
		fmt.eprintln("live child did not publish READY; latest text: ", text)
		return false
	}
	if !send_resize(&session, 91, 33) || !send_input(&session, "probe-input\n") {
		fmt.eprintln("live resize/input controls failed")
		return false
	}
	text, found = wait_for_marker(&session, snapshot, &revision, &adoptions, "LIVE-SIZE:33 91", 3*time.Second)
	if !found || !strings.contains(text, "LIVE-INPUT:probe-input") {
		fmt.eprintln("live input/resize response missing: ", text)
		return false
	}
	if !send_input(&session, "burst-go\n") {
		fmt.eprintln("live burst release input failed")
		return false
	}
	text, found = wait_for_marker(&session, snapshot, &revision, &adoptions, "BURST-END", 5*time.Second)
	if !found || !strings.contains(text, "BURST-2399") {
		fmt.eprintln("live output burst was incomplete: ", text)
		return false
	}
	if !wait_done(session.pipeline, 3*time.Second) {
		fmt.eprintln("live Go PTY worker did not finish after BURST-END")
		return false
	}
	publications, _, _, _ := pipeline_counts(session.pipeline)
	if publications < 3 {
		fmt.eprintln("live PTY burst produced too few snapshot publications: ", publications)
		return false
	}
	fmt.println("live session: input, PTY/Ghostty resize, ", publications, " snapshots, ", adoptions, " adopted")
	return true
}

run_hidden_coalescing :: proc(worker_path: string) -> bool {
	script := `i=0; while [ "$i" -lt 1800 ]; do printf 'HIDDEN-%04d bounded-burst-payload\n' "$i"; i=$((i+1)); done; printf 'HIDDEN-END\n'`
	command := [3]string{"/bin/sh", "-c", script}
	session, err := launch_session(worker_path, command[:], 80, 24)
	if err != nil { fmt.eprintln("hidden launch failed:", err); return false }
	defer close_session(&session)
	if !wait_done(session.pipeline, 20*time.Second) {
		publications, frames, errors, message := pipeline_counts(session.pipeline)
		fmt.eprintln("hidden burst worker did not finish: frames=", frames, " publications=", publications,
			" errors=", errors, " message=", message)
		return false
	}
	snapshot, alloc_err := make([]u8, MAX_SNAPSHOT_BYTES, context.allocator)
	if alloc_err != nil { fmt.eprintln("hidden snapshot buffer allocation failed"); return false }
	defer delete(snapshot)
	length: uintptr
	revision: u64
	if tv_caliber_read_latest_state(session.caliber, 1, &snapshot[0], uintptr(len(snapshot)), &length, &revision) != TV_OK {
		fmt.eprintln("hidden final Caliber snapshot was not available")
		return false
	}
	if !valid_snapshot(snapshot[:int(length)]) || !strings.contains(string(snapshot[TVS1_HEADER_BYTES:int(length)]), "HIDDEN-END") {
		fmt.eprintln("hidden final TVS1 snapshot was invalid or incomplete")
		return false
	}
	publications, frames, _, _ := pipeline_counts(session.pipeline)
	if publications < 2 || frames <= publications || revision == 0 {
		fmt.eprintln("hidden burst coalescing mismatch: frames=", frames, " publications=", publications,
			" revision=", revision)
		return false
	}
	fmt.println("hidden burst: ", publications, " publications coalesced into one adopted latest snapshot")
	return true
}

run_cancel :: proc(worker_path: string) -> bool {
	command := [3]string{"/bin/sh", "-c", `printf 'CANCEL-READY\n'; sleep 30`}
	session, err := launch_session(worker_path, command[:], 80, 24)
	if err != nil { fmt.eprintln("cancel launch failed:", err); return false }
	defer close_session(&session)
	snapshot, alloc_err := make([]u8, MAX_SNAPSHOT_BYTES, context.allocator)
	if alloc_err != nil { fmt.eprintln("cancel snapshot buffer allocation failed"); return false }
	defer delete(snapshot)
	revision: u64
	adoptions: u64
	_, found := wait_for_marker(&session, snapshot, &revision, &adoptions, "CANCEL-READY", 3*time.Second)
	if !found || !send_control(&session, FRAME_CANCEL, nil) || !wait_done(session.pipeline, 3*time.Second) {
		fmt.eprintln("Go PTY cancellation did not complete")
		return false
	}
	fmt.println("cancel: Go-owned PTY child exited and the Ghostty reader joined")
	return true
}

run_bounded_teardown :: proc(self_path: string) -> bool {
	command := [1]string{"--hold-for-teardown-test"}
	session, err := launch_session(self_path, command[:], 80, 24)
	if err != nil { fmt.eprintln("teardown launch failed:", err); return false }
	started := time.now()
	close_session(&session)
	elapsed := time.since(started)
	if elapsed > 3*time.Second {
		fmt.eprintln("blocked PTY reader outlived worker teardown: ", elapsed)
		return false
	}
	fmt.println("teardown: worker kill and output close bounded the Ghostty reader join")
	return true
}

run_start_error :: proc(worker_path: string) -> bool {
	command := [1]string{"/path/that/does/not/exist/terminal-child"}
	session, err := launch_session(worker_path, command[:], 80, 24)
	if err != nil { fmt.eprintln("error launch failed:", err); return false }
	defer close_session(&session)
	if !wait_done(session.pipeline, 3*time.Second) {
		fmt.eprintln("Go PTY start error did not reach the Odin worker")
		return false
	}
	_, _, _, message := pipeline_counts(session.pipeline)
	if !strings.contains(message, "start PTY child") {
		fmt.eprintln("PTY start error was not preserved: ", message)
		return false
	}
	fmt.println("error: PTY child launch failure crossed the bounded worker protocol")
	return true
}

launch_session :: proc(worker_path: string, child_command: []string, cols, rows: u16) -> (Session, os.Error) {
	result := Session{}
	if tv_caliber_new_bounded(&result.caliber, MAX_SNAPSHOT_BYTES) != TV_OK {
		return result, os.General_Error.Invalid_Command
	}
	control_read, control_write, pipe_err := os.pipe()
	if pipe_err != nil {
		tv_caliber_free(result.caliber)
		result.caliber = nil
		return result, pipe_err
	}
	output_read, output_write, output_err := os.pipe()
	if output_err != nil {
		_ = os.close(control_read)
		_ = os.close(control_write)
		tv_caliber_free(result.caliber)
		result.caliber = nil
		return result, output_err
	}
	pipeline, pipeline_alloc_err := new(Pipeline_State, context.allocator)
	if pipeline_alloc_err != nil {
		_ = os.close(control_read)
		_ = os.close(control_write)
		_ = os.close(output_read)
		_ = os.close(output_write)
		tv_caliber_free(result.caliber)
		result.caliber = nil
		return result, pipeline_alloc_err
	}
	arguments := make([dynamic]string, 0, len(child_command)+3, context.allocator)
	append(&arguments, worker_path, fmt.tprintf("%d", cols), fmt.tprintf("%d", rows))
	append(&arguments, ..child_command)
	process, process_err := os.process_start(os.Process_Desc{
		command = arguments[:],
		stdin = control_read,
		stdout = output_write,
		stderr = nil,
	})
	delete(arguments)
	_ = os.close(control_read)
	_ = os.close(output_write)
	if process_err != nil {
		_ = os.close(control_write)
		_ = os.close(output_read)
		_ = mem.free(pipeline, context.allocator)
		tv_caliber_free(result.caliber)
		result.caliber = nil
		return result, process_err
	}
	pipeline^ = Pipeline_State{
		output = output_read,
		control = control_write,
		caliber = result.caliber,
		cols = cols,
		rows = rows,
	}
	reader := thread.create(pipeline_thread_proc, name="terminal Ghostty VT")
	reader.data = pipeline
	thread.start(reader)
	result.control = control_write
	result.output = output_read
	result.process = process
	result.reader = reader
	result.pipeline = pipeline
	return result, nil
}

close_session :: proc(session: ^Session) {
	if session == nil { return }
	if session.pipeline != nil && !pipeline_is_done(session.pipeline) {
		_ = send_control(session, FRAME_CANCEL, nil)
	}
	if session.control != nil { _ = os.close(session.control); session.control = nil }
	if session.process.handle != 0 {
		_, wait_err := os.process_wait(session.process, 100*time.Millisecond)
		if wait_err != nil {
			_ = os.process_kill(session.process)
			_, _ = os.process_wait(session.process)
		}
		session.process = os.Process{}
	}
	// Reap or kill the writer before closing the pipe. Closing output wakes a
	// reader blocked in read_exact, so joining cannot wait on a live worker.
	if session.output != nil { _ = os.close(session.output); session.output = nil }
	if session.reader != nil {
		thread.join(session.reader)
		thread.destroy(session.reader)
		session.reader = nil
	}
	if session.caliber != nil { tv_caliber_free(session.caliber); session.caliber = nil }
	if session.pipeline != nil { _ = mem.free(session.pipeline, context.allocator); session.pipeline = nil }
}

pipeline_thread_proc :: proc(t: ^thread.Thread) {
	state := cast(^Pipeline_State)t.data
	terminal: rawptr
	if tv_terminal_new(&terminal, state.cols, state.rows) != TV_OK {
		pipeline_abort(state, "libghostty-vt terminal creation failed")
		return
	}
	defer tv_terminal_free(terminal)
	snapshot, alloc_err := make([]u8, MAX_SNAPSHOT_BYTES, context.allocator)
	if alloc_err != nil {
		pipeline_abort(state, "terminal snapshot allocation failed")
		return
	}
	defer delete(snapshot)
	frame_buffer: [MAX_FRAME_BYTES]u8
	for {
		header: [5]u8
		if !read_exact(state.output, header[:]) {
			pipeline_abort(state, "Go PTY worker closed before its exit frame", cancel_worker=false)
			return
		}
		payload_len := int(read_u32_le(header[1:5]))
		if payload_len > MAX_FRAME_BYTES {
			pipeline_abort(state, "Go PTY worker frame exceeded 64 KiB")
			return
		}
		payload := frame_buffer[:payload_len]
		if !read_exact(state.output, payload) {
			pipeline_abort(state, "truncated Go PTY worker frame")
			return
		}
		sync.mutex_lock(&state.mutex)
		state.frame_count += 1
		sync.mutex_unlock(&state.mutex)
		switch header[0] {
		case FRAME_OUTPUT:
			if payload_len != 0 && tv_terminal_write(terminal, &payload[0], uintptr(payload_len)) != TV_OK {
				pipeline_abort(state, "libghostty-vt write failed")
				return
			}
			if !publish_snapshot(state, terminal, snapshot) {
				pipeline_abort(state, "TVS1 publication failed after PTY output")
				return
			}
		case FRAME_RESIZE:
			if payload_len != 4 {
				pipeline_abort(state, "invalid PTY resize acknowledgement")
				return
			}
			new_cols := read_u16_le(payload[0:2])
			new_rows := read_u16_le(payload[2:4])
			if new_cols == 0 || new_rows == 0 || tv_terminal_resize(terminal, new_cols, new_rows) != TV_OK {
				pipeline_abort(state, "libghostty-vt resize failed")
				return
			}
			if !publish_snapshot(state, terminal, snapshot) {
				pipeline_abort(state, "TVS1 publication failed after PTY resize")
				return
			}
		case FRAME_ERROR:
			pipeline_record_error(state, string(payload))
		case FRAME_EXIT:
			if payload_len != 4 {
				pipeline_record_error(state, "invalid Go PTY worker exit frame")
				pipeline_finish(state, -1)
				return
			}
			pipeline_finish(state, i32(read_u32_le(payload)))
			return
		case:
			pipeline_abort(state, fmt.tprintf("unknown Go PTY worker frame type %d", header[0]))
			return
		}
	}
}

pipeline_abort :: proc(state: ^Pipeline_State, message: string, cancel_worker := true) {
	pipeline_record_error(state, message)
	if cancel_worker { _ = pipeline_send_control(state, FRAME_CANCEL, nil) }
	pipeline_finish(state, -1)
}

publish_snapshot :: proc(state: ^Pipeline_State, terminal: rawptr, buffer: []u8) -> bool {
	length: uintptr
	if tv_terminal_snapshot(terminal, &buffer[0], uintptr(len(buffer)), &length) != TV_OK || length < TVS1_HEADER_BYTES {
		return false
	}
	if !valid_snapshot(buffer[:int(length)]) { return false }
	revision: u64
	if tv_caliber_publish_state(state.caliber, 1, &buffer[0], length, &revision) != TV_OK || revision == 0 {
		return false
	}
	sync.mutex_lock(&state.mutex)
	state.publication_count += 1
	sync.cond_broadcast(&state.cond)
	sync.mutex_unlock(&state.mutex)
	return true
}

valid_snapshot :: proc(data: []u8) -> bool {
	if len(data) < TVS1_HEADER_BYTES { return false }
	if data[0] != 'T' || data[1] != 'V' || data[2] != 'S' || data[3] != '1' { return false }
	cols := read_u16_le(data[4:6])
	rows := read_u16_le(data[6:8])
	if cols == 0 || rows == 0 { return false }
	if data[12] & 0xfc != 0 || data[13] != 0 || data[14] != 0 || data[15] != 0 { return false }
	text_bytes := read_u32_le(data[20:24])
	return text_bytes == u32(len(data)-TVS1_HEADER_BYTES)
}

wait_for_marker :: proc(
	session: ^Session,
	buffer: []u8,
	revision: ^u64,
	adoptions: ^u64,
	marker: string,
	timeout: time.Duration,
) -> (text: string, found: bool) {
	started := time.now()
	for {
		publications, _, _, _ := pipeline_counts(session.pipeline)
		got, ok := adopt_latest(session.caliber, buffer, revision, adoptions)
		if ok {
			text = got
			if strings.contains(text, marker) { return text, true }
		}
		if pipeline_is_done(session.pipeline) { return text, false }
		remaining := timeout-time.since(started)
		if remaining <= 0 || !pipeline_wait_for_change(session.pipeline, publications, remaining) {
			return text, false
		}
	}
}

adopt_latest :: proc(caliber: rawptr, buffer: []u8, revision: ^u64, adoptions: ^u64) -> (text: string, adopted: bool) {
	length: uintptr
	latest_revision: u64
	status := tv_caliber_read_latest_state(caliber, 1, &buffer[0], uintptr(len(buffer)), &length, &latest_revision)
	if status == TV_NOT_FOUND { return "", false }
	if status != TV_OK || latest_revision <= revision^ || length < TVS1_HEADER_BYTES || !valid_snapshot(buffer[:int(length)]) {
		return "", false
	}
	revision^ = latest_revision
	adoptions^ += 1
	return string(buffer[TVS1_HEADER_BYTES:int(length)]), true
}

send_resize :: proc(session: ^Session, cols, rows: u16) -> bool {
	payload: [4]u8
	put_u16_le(payload[0:2], cols)
	put_u16_le(payload[2:4], rows)
	return send_control(session, FRAME_RESIZE_REQUEST, payload[:])
}

send_input :: proc(session: ^Session, input: string) -> bool {
	return send_control(session, FRAME_INPUT, transmute([]u8)input)
}

send_control :: proc(session: ^Session, kind: u8, payload: []u8) -> bool {
	if session == nil || session.pipeline == nil { return false }
	return pipeline_send_control(session.pipeline, kind, payload)
}

pipeline_send_control :: proc(state: ^Pipeline_State, kind: u8, payload: []u8) -> bool {
	if state == nil || state.control == nil || len(payload) > MAX_FRAME_BYTES { return false }
	sync.mutex_lock(&state.control_mutex)
	defer sync.mutex_unlock(&state.control_mutex)
	header: [5]u8
	header[0] = kind
	put_u32_le(header[1:5], u32(len(payload)))
	return write_exact(state.control, header[:]) && write_exact(state.control, payload)
}

read_exact :: proc(file: ^os.File, target: []u8) -> bool {
	read_bytes := 0
	for read_bytes < len(target) {
		n, err := os.read(file, target[read_bytes:])
		read_bytes += n
		if err != nil { return false }
		if n == 0 { return false }
	}
	return true
}

write_exact :: proc(file: ^os.File, data: []u8) -> bool {
	written := 0
	for written < len(data) {
		n, err := os.write(file, data[written:])
		written += n
		if err != nil || n == 0 { return false }
	}
	return true
}

wait_done :: proc(state: ^Pipeline_State, timeout: time.Duration) -> bool {
	started := time.now()
	for {
		if pipeline_is_done(state) { return true }
		publications, _, _, _ := pipeline_counts(state)
		remaining := timeout-time.since(started)
		if remaining <= 0 || !pipeline_wait_for_change(state, publications, remaining) {
			return pipeline_is_done(state)
		}
	}
}

pipeline_wait_for_change :: proc(state: ^Pipeline_State, publications: u64, timeout: time.Duration) -> bool {
	started := time.now()
	sync.mutex_lock(&state.mutex)
	for state.publication_count == publications && !state.done {
		remaining := timeout-time.since(started)
		if remaining <= 0 || !sync.cond_wait_with_timeout(&state.cond, &state.mutex, remaining) {
			sync.mutex_unlock(&state.mutex)
			return false
		}
	}
	sync.mutex_unlock(&state.mutex)
	return true
}

pipeline_is_done :: proc(state: ^Pipeline_State) -> bool {
	sync.mutex_lock(&state.mutex)
	done := state.done
	sync.mutex_unlock(&state.mutex)
	return done
}

pipeline_finish :: proc(state: ^Pipeline_State, exit_code: i32) {
	sync.mutex_lock(&state.mutex)
	state.exit_code = exit_code
	state.done = true
	sync.cond_broadcast(&state.cond)
	sync.mutex_unlock(&state.mutex)
}

pipeline_record_error :: proc(state: ^Pipeline_State, message: string) {
	sync.mutex_lock(&state.mutex)
	state.error_count += 1
	if state.error_len == 0 {
		count := min(len(message), len(state.error_text))
		copy(state.error_text[:count], transmute([]u8)message[:count])
		state.error_len = count
	}
	sync.cond_broadcast(&state.cond)
	sync.mutex_unlock(&state.mutex)
}

pipeline_counts :: proc(state: ^Pipeline_State) -> (publications: u64, frames: u64, errors: u32, message: string) {
	sync.mutex_lock(&state.mutex)
	publications = state.publication_count
	frames = state.frame_count
	errors = state.error_count
	message = string(state.error_text[:state.error_len])
	sync.mutex_unlock(&state.mutex)
	return publications, frames, errors, message
}

read_u16_le :: proc(data: []u8) -> u16 {
	return u16(data[0]) | u16(data[1]) << 8
}

read_u32_le :: proc(data: []u8) -> u32 {
	return u32(data[0]) | u32(data[1]) << 8 | u32(data[2]) << 16 | u32(data[3]) << 24
}

put_u16_le :: proc(data: []u8, value: u16) {
	data[0] = u8(value)
	data[1] = u8(value >> 8)
}

put_u32_le :: proc(data: []u8, value: u32) {
	data[0] = u8(value)
	data[1] = u8(value >> 8)
	data[2] = u8(value >> 16)
	data[3] = u8(value >> 24)
}
