package main

import "core:crypto/sha2"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

foreign import terminalvtadapter "system:terminalvtadapter"

@(default_calling_convention = "c")
foreign terminalvtadapter {
	tv_terminal_new :: proc "c" (out: ^rawptr, cols: u16, rows: u16) -> i32 ---
	tv_terminal_free :: proc "c" (terminal: rawptr) ---
	tv_terminal_write :: proc "c" (terminal: rawptr, bytes: ^u8, len: uintptr) -> i32 ---
	tv_terminal_resize :: proc "c" (terminal: rawptr, cols: u16, rows: u16) -> i32 ---
	tv_terminal_snapshot :: proc "c" (terminal: rawptr, out: ^u8, cap: uintptr, len: ^uintptr) -> i32 ---
	tv_terminal_memory_bytes :: proc "c" (terminal: rawptr, out: ^u64) -> i32 ---
	tv_caliber_new :: proc "c" (out: ^rawptr) -> i32 ---
	tv_caliber_free :: proc "c" (caliber: rawptr) ---
	tv_caliber_round_trip :: proc "c" (
		caliber: rawptr,
		input: ^u8,
		input_len: uintptr,
		output: ^u8,
		output_cap: uintptr,
		output_len: ^uintptr,
		revision: ^u64,
		copied_bytes: ^uintptr,
	) -> i32 ---
	tv_caliber_idle_wakes :: proc "c" (caliber: rawptr, milliseconds: u32, delta: ^u64) -> i32 ---
	tv_process_stats :: proc "c" (user_ns, system_ns, peak_rss_bytes: ^u64) -> i32 ---
}

TV_OK :: i32(0)
TV_BUFFER_SIZE :: 1 << 20

Run_Result :: struct {
	input_bytes:                u64,
	write_calls:                u64,
	snapshot_calls:             u64,
	snapshot_bytes_total:       u64,
	snapshot_bytes_last:        u64,
	caliber_copied_bytes:       u64,
	engine_boundary_copied:     u64,
	output_to_snapshot:         [dynamic]u64,
	output_to_adoption:         [dynamic]u64,
	caliber_adoption:           [dynamic]u64,
	cols:                       u16,
	rows:                       u16,
	cursor_x:                   u16,
	cursor_y:                   u16,
	flags:                      u8,
	scrollback_rows:            u32,
	snapshot_hash:              string,
	fixture_hash:               string,
	idle_wake_delta:            u64,
	cpu_user_ns:                u64,
	cpu_system_ns:              u64,
	peak_rss_bytes:             u64,
	engine_resident_bytes:      u64,
}

main :: proc() {
	args := os.args
	if len(args) != 4 {
		fmt.eprintln("usage: ghostty-probe WORKLOAD FIXTURE_DIR SNAPSHOT_PATH")
		os.exit(2)
	}
	name := args[1]
	fixture_path := fmt.tprintf("%s/%s.vt", args[2], name)
	fixture_source, fixture_err := os.read_entire_file(fixture_path, context.allocator)
	if fixture_err != nil {
		fmt.eprintln("fixture read failed:", fixture_err)
		os.exit(2)
	}
	fixture := decode_fixture(fixture_source)

	cols, rows := u16(80), u16(24)
	chunk_size := 4096
	snapshot_each := true
	resize_churn := false
	switch name {
	case "interactive":
		chunk_size = 1
	case "compiler":
		cols, rows = 100, 32
	case "resize":
		resize_churn = true
	case "tui", "unicode":
		cols, rows = 100, 32
		chunk_size = len(fixture)
	case "scrollback":
		chunk_size = 4096
	case "hidden":
		cols, rows = 100, 32
		snapshot_each = false
	case:
		fmt.eprintln("unknown workload:", name)
		os.exit(2)
	}

	terminal: rawptr
	if tv_terminal_new(&terminal, cols, rows) != TV_OK {
		fmt.eprintln("libghostty-vt terminal creation failed")
		os.exit(1)
	}
	defer tv_terminal_free(terminal)
	caliber: rawptr
	if tv_caliber_new(&caliber) != TV_OK {
		fmt.eprintln("Caliber context creation failed")
		os.exit(1)
	}
	defer tv_caliber_free(caliber)

	snapshot_buffer, snapshot_alloc_err := make([]u8, TV_BUFFER_SIZE, context.allocator)
	if snapshot_alloc_err != nil {
		fmt.eprintln("snapshot allocation failed")
		os.exit(1)
	}
	result := Run_Result{
		output_to_snapshot = make([dynamic]u64, 0, allocator=context.allocator),
		output_to_adoption = make([dynamic]u64, 0, allocator=context.allocator),
		caliber_adoption = make([dynamic]u64, 0, allocator=context.allocator),
		fixture_hash = sha256_hex(fixture),
	}
	last_write_end := time.now()

	if resize_churn {
		for i in 0..<600 {
			new_cols := u16(60 + i%61)
			new_rows := u16(18 + i%31)
			event_start := time.now()
			if tv_terminal_resize(terminal, new_cols, new_rows) != TV_OK {
				fmt.eprintln("libghostty-vt resize failed")
				os.exit(1)
			}
			last_write_end = time.now()
			if !snapshot_event(terminal, caliber, snapshot_buffer, event_start, last_write_end, &result) {
				os.exit(1)
			}
		}
	} else if len(fixture) > 0 {
		if chunk_size <= 0 { chunk_size = len(fixture) }
		for offset := 0; offset < len(fixture); offset += chunk_size {
			end := min(offset+chunk_size, len(fixture))
			chunk := fixture[offset:end]
			event_start := time.now()
			if tv_terminal_write(terminal, &chunk[0], uintptr(len(chunk))) != TV_OK {
				fmt.eprintln("libghostty-vt write failed")
				os.exit(1)
			}
			last_write_end = time.now()
			result.input_bytes += u64(len(chunk))
			result.write_calls += 1
			if snapshot_each && !snapshot_event(terminal, caliber, snapshot_buffer, event_start, last_write_end, &result) {
				os.exit(1)
			}
		}
		if !snapshot_each && !snapshot_event(terminal, caliber, snapshot_buffer, last_write_end, last_write_end, &result) {
			os.exit(1)
		}
	} else if !snapshot_event(terminal, caliber, snapshot_buffer, last_write_end, last_write_end, &result) {
		os.exit(1)
	}

	if len(result.output_to_snapshot) == 0 || !check_correctness(name, snapshot_buffer[:int(result.snapshot_bytes_last)], &result) {
		fmt.eprintln("final snapshot correctness check failed for", name)
		os.exit(1)
	}
	if name == "resize" && (result.cols != 110 || result.rows != 28) {
		fmt.eprintln("resize final dimensions mismatch")
		os.exit(1)
	}
	if os.write_entire_file(args[3], snapshot_buffer[:int(result.snapshot_bytes_last)]) != nil {
		fmt.eprintln("snapshot write failed:", args[3])
		os.exit(1)
	}
	if tv_caliber_idle_wakes(caliber, 100, &result.idle_wake_delta) != TV_OK {
		fmt.eprintln("Caliber idle wake measurement failed")
		os.exit(1)
	}
	if tv_process_stats(&result.cpu_user_ns, &result.cpu_system_ns, &result.peak_rss_bytes) != TV_OK {
		fmt.eprintln("process stats failed")
		os.exit(1)
	}
	_ = tv_terminal_memory_bytes(terminal, &result.engine_resident_bytes)
	print_result(name, result)
}

snapshot_event :: proc(
	terminal, caliber: rawptr,
	snapshot_buffer: []u8,
	event_start, write_end: time.Time,
	result: ^Run_Result,
) -> bool {
	snapshot_len: uintptr
	snapshot_begin := time.now()
	status := tv_terminal_snapshot(terminal, &snapshot_buffer[0], uintptr(len(snapshot_buffer)), &snapshot_len)
	if status != TV_OK || snapshot_len < 24 {
		fmt.eprintln("libghostty-vt snapshot failed or exceeded buffer")
		return false
	}
	snapshot_end := time.now()
	adopted_len, copied_bytes: uintptr
	revision: u64
	// The adapter receives the Odin-owned input slice by pointer. Caliber clones
	// the publication in Rust; the explicit copy below brings that lease back to
	// Odin. This reports only those copies, not bytes merely handed to a call.
	readback, readback_err := make([]u8, int(snapshot_len), context.allocator)
	if readback_err != nil { return false }
	status = tv_caliber_round_trip(
		caliber,
		&snapshot_buffer[0], snapshot_len,
		&readback[0], uintptr(len(readback)),
		&adopted_len, &revision, &copied_bytes,
	)
	adopted_at := time.now()
	if status != TV_OK || adopted_len != snapshot_len || !bytes_equal(snapshot_buffer[:int(snapshot_len)], readback[:int(adopted_len)]) {
		fmt.eprintln("Caliber snapshot round-trip mismatch, status/revision:", status, revision)
		return false
	}
	append(&result.output_to_snapshot, u64(time.duration_nanoseconds(time.since(write_end))))
	append(&result.output_to_adoption, u64(time.duration_nanoseconds(time.since(event_start))))
	append(&result.caliber_adoption, u64(time.duration_nanoseconds(time.diff(snapshot_end, adopted_at))))
	result.snapshot_calls += 1
	result.snapshot_bytes_total += u64(snapshot_len)
	result.snapshot_bytes_last = u64(snapshot_len)
	result.engine_boundary_copied += u64(snapshot_len)
	result.caliber_copied_bytes += u64(copied_bytes)
	result.cols = read_u16(snapshot_buffer[4:6])
	result.rows = read_u16(snapshot_buffer[6:8])
	result.cursor_x = read_u16(snapshot_buffer[8:10])
	result.cursor_y = read_u16(snapshot_buffer[10:12])
	result.flags = snapshot_buffer[12]
	result.scrollback_rows = read_u32(snapshot_buffer[16:20])
	result.snapshot_hash = sha256_hex(snapshot_buffer[:int(snapshot_len)])
	return true
}

check_correctness :: proc(name: string, snapshot: []u8, result: ^Run_Result) -> bool {
	text := string(snapshot[24:])
	switch name {
	case "interactive":
		return strings.contains(text, "hello") && result.flags & 1 == 0
	case "compiler":
		return strings.contains(text, "BUILD-SUCCESS 0042") && result.flags & 1 == 0
	case "resize":
		return result.flags & 1 == 0
	case "tui":
		return result.flags & 1 != 0 && result.flags & 2 == 0 && strings.contains(text, "FULL SCREEN READY")
	case "unicode":
		return strings.contains(text, "端末") && strings.contains(text, "é") &&
		       strings.contains(text, "👩🏽‍💻") && strings.contains(text, "👨‍👩‍👧‍👦")
	case "scrollback":
		return result.scrollback_rows > 0 && strings.contains(text, "SCROLLBACK-END-1599")
	case "hidden":
		return result.scrollback_rows > 0 && strings.contains(text, "HIDDEN-OUTPUT-END")
	case:
		return false
	}
}

decode_fixture :: proc(source: []u8) -> []u8 {
	result, err := make([dynamic]u8, 0, len(source), context.allocator)
	if err != nil { return nil }
	i := 0
	for i < len(source) {
		rest := string(source[i:])
		if strings.has_prefix(rest, "<ESC>") {
			append(&result, 0x1b)
			i += 5
		} else if strings.has_prefix(rest, "<CR>") {
			append(&result, '\r')
			i += 4
		} else if strings.has_prefix(rest, "<LF>") {
			append(&result, '\n')
			i += 4
		} else if strings.has_prefix(rest, "<BS>") {
			append(&result, '\b')
			i += 4
		} else if strings.has_prefix(rest, "<TAB>") {
			append(&result, '\t')
			i += 5
		} else {
			append(&result, source[i])
			i += 1
		}
	}
	return result[:]
}

bytes_equal :: proc(a, b: []u8) -> bool {
	if len(a) != len(b) { return false }
	for i in 0..<len(a) {
		if a[i] != b[i] { return false }
	}
	return true
}

read_u16 :: proc(data: []u8) -> u16 {
	return u16(data[0]) | u16(data[1]) << 8
}

read_u32 :: proc(data: []u8) -> u32 {
	return u32(data[0]) | u32(data[1]) << 8 | u32(data[2]) << 16 | u32(data[3]) << 24
}

sha256_hex :: proc(data: []u8) -> string {
	context_sha: sha2.Context_256
	sha2.init_256(&context_sha)
	sha2.update(&context_sha, data)
	digest: [sha2.DIGEST_SIZE_256]u8
	sha2.final(&context_sha, digest[:])
	HEX :: "0123456789abcdef"
	hex_chars := HEX
	encoded: [sha2.DIGEST_SIZE_256 * 2]u8
	for byte, i in digest {
		encoded[i*2] = hex_chars[byte >> 4]
		encoded[i*2+1] = hex_chars[byte & 0x0f]
	}
	return fmt.aprintf("%s", string(encoded[:]), allocator=context.allocator)
}

sort_samples :: proc(samples: []u64) {
	for i in 1..<len(samples) {
		value := samples[i]
		j := i
		for j > 0 && samples[j-1] > value {
			samples[j] = samples[j-1]
			j -= 1
		}
		samples[j] = value
	}
}

percentile :: proc(samples: [dynamic]u64, pct: int) -> u64 {
	if len(samples) == 0 { return 0 }
	sort_samples(samples[:])
	return samples[(len(samples)-1)*pct/100]
}

maximum :: proc(samples: [dynamic]u64) -> u64 {
	max_value: u64
	for value in samples {
		if value > max_value { max_value = value }
	}
	return max_value
}

print_result :: proc(name: string, result: Run_Result) {
	alternate := "false"
	if result.flags & 1 != 0 { alternate = "true" }
	cursor_visible := "false"
	if result.flags & 2 != 0 { cursor_visible = "true" }
	fmt.printf(
		"{{\"engine\":\"libghostty-vt\",\"workload\":\"%s\",\"ok\":true,\"input_bytes\":%d,\"write_calls\":%d,\"snapshot_calls\":%d,\"snapshot_bytes_total\":%d,\"snapshot_bytes_last\":%d,\"caliber_copied_bytes\":%d,\"engine_boundary_copied_bytes\":%d,\"output_to_snapshot_p50_ns\":%d,\"output_to_snapshot_p95_ns\":%d,\"output_to_snapshot_max_ns\":%d,\"output_to_adoption_p50_ns\":%d,\"output_to_adoption_p95_ns\":%d,\"output_to_adoption_max_ns\":%d,\"caliber_adoption_p50_ns\":%d,\"caliber_adoption_p95_ns\":%d,\"caliber_adoption_max_ns\":%d,\"cpu_user_ns\":%d,\"cpu_system_ns\":%d,\"peak_rss_bytes\":%d,\"engine_resident_bytes\":%d,\"idle_wake_delta_100ms\":%d,\"cols\":%d,\"rows\":%d,\"cursor_x\":%d,\"cursor_y\":%d,\"alternate\":%s,\"cursor_visible\":%s,\"scrollback_rows\":%d,\"snapshot_sha256\":\"%s\",\"fixture_sha256\":\"%s\"}}\n",
		name,
		result.input_bytes, result.write_calls, result.snapshot_calls,
		result.snapshot_bytes_total, result.snapshot_bytes_last,
		result.caliber_copied_bytes, result.engine_boundary_copied,
		percentile(result.output_to_snapshot, 50), percentile(result.output_to_snapshot, 95), maximum(result.output_to_snapshot),
		percentile(result.output_to_adoption, 50), percentile(result.output_to_adoption, 95), maximum(result.output_to_adoption),
		percentile(result.caliber_adoption, 50), percentile(result.caliber_adoption, 95), maximum(result.caliber_adoption),
		result.cpu_user_ns, result.cpu_system_ns, result.peak_rss_bytes, result.engine_resident_bytes,
		result.idle_wake_delta, result.cols, result.rows, result.cursor_x, result.cursor_y,
		alternate, cursor_visible, result.scrollback_rows,
		result.snapshot_hash, result.fixture_hash,
	)
}
