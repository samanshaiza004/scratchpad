package main

import odin_runtime "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import alicorn "alicorn:runtime"
import "alicorn:testui"

Bench_Counter :: struct { backing: mem.Allocator, count: u64 }
@(private="file") bench_counter: Bench_Counter

@(private="file")
bench_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	c := cast(^Bench_Counter)data
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed { sync.atomic_add(&c.count, 1) }
	return c.backing.procedure(c.backing.data, mode, size, alignment, old, old_size, loc)
}

Bench :: struct { name: string, ns: [dynamic]f64, work: testui.Turn_Work, descriptions, turns, allocs, wakes: u64 }

@(private="file")
bench_turn :: proc(b: ^Bench, h: ^App_Harness, input: testui.Input) {
	before := bench_counter.count
	start := time.tick_now()
	status := testui.step(&h.ui, input)
	append(&b.ns, f64(time.duration_nanoseconds(time.tick_since(start))))
	if status != .Ok { testing.expectf(h.t, false, "%s: %v %s", b.name, status, testui.last_turn_diagnostic(&h.ui)) }
	b.allocs += bench_counter.count-before
	r := testui.last_turn(&h.ui)
	b.turns += 1
	b.descriptions += u64(r.descriptions)
	b.work.layout_nodes_visited += r.work.layout_nodes_visited
	b.work.paint_nodes_visited += r.work.paint_nodes_visited
	b.work.presentation_requests += r.work.presentation_requests
	b.work.presentations_skipped += r.work.presentations_skipped
	b.work.text_shape_requests += r.work.text_shape_requests
	w := h.wakes
	_ = app_harness_deliver_wakes(h)
	b.wakes += u64(h.wakes-w)
}

@(private="file")
bench_report :: proc(b: ^Bench) {
	slice.sort(b.ns[:])
	at :: proc(v: []f64, q: f64) -> f64 { return v[min(len(v)-1, int(f64(len(v))*q))]/1000 }
	n := f64(b.turns)
	fmt.printf("BENCH {{\"name\":\"%s\",\"turns\":%d,\"p50\":%.1f,\"p95\":%.1f,\"p99\":%.1f,\"desc\":%.3f,\"layout\":%.2f,\"paint\":%.2f,\"present\":%.3f,\"skipped\":%.3f,\"shape\":%.2f,\"allocs\":%.1f,\"wakes\":%d}}\n",
		b.name, b.turns, at(b.ns[:], 0.5), at(b.ns[:], 0.95), at(b.ns[:], 0.99), f64(b.descriptions)/n,
		f64(b.work.layout_nodes_visited)/n, f64(b.work.paint_nodes_visited)/n, f64(b.work.presentation_requests)/n,
		f64(b.work.presentations_skipped)/n, f64(b.work.text_shape_requests)/n, f64(b.allocs)/n, b.wakes)
	delete(b.ns)
}

@(private="file")
bench_focus_editor :: proc(h: ^App_Harness) {
	testing.expect(h.t, alicorn.focus(h.ui.runtime, h.app.editor_scroll_owner), "the editor takes focus")
	_ = app_harness_describe(h)
}

@(private="file")
bench_type :: proc(h: ^App_Harness, name, file: string, turns: int) {
	if !app_harness_open_file(h, file) { return }
	bench_focus_editor(h)
	b := Bench{name=name}
	for _ in 0..<turns { bench_turn(&b, h, {kind=.Text_Commit, text="a"}) }
	bench_report(&b)
	_ = app_harness_settle(h, name)
}

@(test)
bench_program_api :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	bench_counter.backing = odin_runtime.heap_allocator()
	context.allocator = {procedure=bench_alloc, data=&bench_counter}
	big := strings.builder_make()
	for i in 0..<20_000 { fmt.sbprintf(&big, "\tvalue_%d := compute(%d, \"some text\") // line %d\n", i, i, i) }
	long := strings.concatenate({strings.repeat("lorem ipsum dolor ", 150), "\nend\n"})
	files := [?]App_Harness_File{
		{"small.go", "package main\n\nfunc main() {\n\tprintln(1)\n}\n"}, {"big.go", strings.to_string(big)}, {"long.txt", long},
	}
	h: App_Harness
	defer app_harness_close(&h)
	when #config(BENCH_OLD, false) {
		if !app_harness_open(&h, t, files[:], SCRATCHPAD_INTERACTION_UPDATE_POLICY, SCRATCHPAD_WAKE_UPDATE_POLICY) { return }
	} else {
		if !app_harness_open(&h, t, files[:], check_stale=false) { return }
	}
	if _, only := os.lookup_env("BENCH_LARGE", context.temp_allocator); only {
		bench_type(&h, "type-large-file", "big.go", 1200)
		return
	}
	bench_type(&h, "type-small", "small.go", 400)
	bench_type(&h, "type-large-file", "big.go", 300)
	bench_type(&h, "type-long-line", "long.txt", 200)
	if !app_harness_open_file(&h, "big.go") { return }
	info, _ := alicorn.node_info(h.ui.runtime, h.app.editor_scroll_owner)
	scroll := Bench{name="scroll-large-file"}
	for i in 0..<400 {
		bench_turn(&scroll, &h, {kind=.Scroll, scroll={x=info.bounds.x+80, y=info.bounds.y+80, delta_y=-3 if i%200 < 100 else 3}})
	}
	bench_report(&scroll)
	_ = app_harness_settle(&h, "scroll")
	surfaces := [3]string{"open-settings", "open-quick-open", "open-palette"}
	for name, index in surfaces {
		b := Bench{name=name}
		for _ in 0..<60 {
			switch index {
			case 0: h.app.settings_surface_open = true
			case 1: quick_open_open_surface(h.app, h.ui.runtime)
			case 2: command_palette_open_surface(h.app, h.ui.runtime)
			}
			alicorn.invalidate_root(h.ui.runtime, name)
			bench_turn(&b, &h, {kind=.Time_Advance, delta_ns=1})
			_ = testui.step(&h.ui, {kind=.Key, key=.Escape})
			_ = app_harness_deliver_wakes(&h)
		}
		bench_report(&b)
	}
}
