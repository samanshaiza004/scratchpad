package main

// Opt-in frontend heap accounting for Scratchpad issue #292.
//
// SCRATCHPAD_FRONTEND_MEM_TRACK=<path> replaces the main thread's default
// allocator with Odin's core:mem.Tracking_Allocator and appends one
// space-separated line every SCRATCHPAD_FRONTEND_MEM_TRACK_MS milliseconds:
//
//   odin <unix_nano> <live_bytes> <total_alloc_bytes> <alloc_count>
//        <freed_bytes> <free_count> <peak_bytes> <live_blocks>
//        <runtime_persistent_live> <runtime_persistent_peak>
//        <runtime_persistent_alloc_calls> <runtime_persistent_free_calls>
//        <runtime_scratch_alloc_calls> <runtime_scratch_peak>
//
// The tracking allocator wraps the ordinary heap allocator, so the numbers
// are live/requested and cumulative bytes for allocations that go through
// context.allocator (the app and Alicorn's runtime). They are not OS committed
// memory and exclude direct libc/SDL/wgpu/C tree-sitter allocations. The
// feature is inert unless the environment variable is set.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:sync"
import "core:thread"
import "core:time"
import alicorn "alicorn:runtime"

mem_track_state: mem.Tracking_Allocator
mem_track_base: mem.Allocator
mem_track_file: ^os.File
mem_track_thread: ^thread.Thread
mem_track_interval: time.Duration = 200 * time.Millisecond
mem_track_sites_every := 0
mem_track_active := false
mem_track_runtime: ^alicorn.Runtime

Mem_Track_Site :: struct {
	size:      i64,
	count:     int,
	file:      string,
	line:      i32,
	procedure: string,
}

// mem_track_dump_sites writes the largest live allocation call sites so a
// growing Odin live heap can be attributed to procedures without a debugger.
mem_track_dump_sites :: proc(file: ^os.File) {
	if file == nil { return }
	state := &mem_track_state
	groups: [24]Mem_Track_Site
	group_count := 0
	sync.mutex_lock(&state.mutex)
	for _, entry in state.allocation_map {
		matched := -1
		for index in 0..<group_count {
			if groups[index].file == entry.location.file_path && groups[index].line == entry.location.line &&
			   groups[index].procedure == entry.location.procedure {
				matched = index
				break
			}
		}
		if matched >= 0 {
			groups[matched].size += i64(entry.size)
			groups[matched].count += 1
			continue
		}
		if group_count < len(groups) {
			groups[group_count] = Mem_Track_Site{
				size=i64(entry.size), count=1,
				file=entry.location.file_path, line=entry.location.line,
				procedure=entry.location.procedure,
			}
			group_count += 1
			continue
		}
		smallest := 0
		for index in 1..<group_count {
			if groups[index].size < groups[smallest].size { smallest = index }
		}
		if i64(entry.size) > groups[smallest].size {
			groups[smallest] = Mem_Track_Site{
				size=i64(entry.size), count=1,
				file=entry.location.file_path, line=entry.location.line,
				procedure=entry.location.procedure,
			}
		}
	}
	sync.mutex_unlock(&state.mutex)
	// Descending by bytes for a readable top list.
	for i in 1..<group_count {
		entry := groups[i]
		j := i-1
		for j >= 0 && groups[j].size < entry.size {
			groups[j+1] = groups[j]
			j -= 1
		}
		groups[j+1] = entry
	}
	now := time.to_unix_nanoseconds(time.now())
	for index in 0..<group_count {
		group := groups[index]
		fmt.fprintln(file, "site", now, group.size, group.count, group.line, group.file, group.procedure)
	}
}

mem_track_bind_runtime :: proc(rt: ^alicorn.Runtime) {
	if mem_track_active && mem_track_runtime == nil { mem_track_runtime = rt }
}

mem_track_write_sample :: proc(file: ^os.File) {
	state := &mem_track_state
	sync.mutex_lock(&state.mutex)
	live := state.current_memory_allocated
	total_alloc := state.total_memory_allocated
	alloc_count := state.total_allocation_count
	freed := state.total_memory_freed
	free_count := state.total_free_count
	peak := state.peak_memory_allocated
	insertions := len(state.allocation_map)
	sync.mutex_unlock(&state.mutex)
	rt_live, rt_peak, rt_alloc_calls, rt_free_calls, rt_scratch_calls, rt_scratch_peak: i64
	if rt := mem_track_runtime; rt != nil && rt.allocation_stats != nil {
		stats := rt.allocation_stats
		rt_live = stats.persistent_requested_bytes_live
		rt_peak = stats.persistent_requested_bytes_peak
		rt_alloc_calls = i64(stats.persistent_alloc_calls)
		rt_free_calls = i64(stats.persistent_free_calls)
		rt_scratch_calls = i64(stats.scratch_alloc_calls)
		rt_scratch_peak = i64(stats.scratch_requested_bytes_peak)
	}
	fmt.fprintln(file, "odin", time.to_unix_nanoseconds(time.now()), live, total_alloc, alloc_count, freed, free_count, peak, insertions, rt_live, rt_peak, rt_alloc_calls, rt_free_calls, rt_scratch_calls, rt_scratch_peak)
}

mem_track_thread_entry :: proc(t: ^thread.Thread) {
	// This thread's bookkeeping must not feed the tracked allocator.
	context.allocator = mem_track_base
	file := mem_track_file
	if file == nil { return }
	sample := 0
	for {
		time.sleep(mem_track_interval)
		mem_track_write_sample(file)
		sample += 1
		if mem_track_sites_every > 0 && sample % mem_track_sites_every == 0 {
			mem_track_dump_sites(file)
		}
	}
}

// Odin context assignments inside a nested block do not escape that block;
// call this unconditionally at the top level of main.
mem_track_startup_allocator :: proc(fallback: mem.Allocator) -> mem.Allocator {
	if mem_track_active {
		return mem.tracking_allocator(&mem_track_state)
	}
	return fallback
}

mem_track_install :: proc() -> bool {
	path, found := os.lookup_env("SCRATCHPAD_FRONTEND_MEM_TRACK", context.allocator)
	if !found || len(path) == 0 { return false }
	if interval_text, has_interval := os.lookup_env("SCRATCHPAD_FRONTEND_MEM_TRACK_MS", context.allocator); has_interval {
		if ms, ok := strconv.parse_i64(interval_text); ok && ms >= 20 {
			mem_track_interval = time.Duration(ms) * time.Millisecond
		}
		delete(interval_text, context.allocator)
	}
	if sites_text, has_sites := os.lookup_env("SCRATCHPAD_FRONTEND_MEM_TRACK_SITES_MS", context.allocator); has_sites {
		if ms, ok := strconv.parse_i64(sites_text); ok && ms >= 100 {
			interval_ms := i64(mem_track_interval / time.Millisecond)
			if interval_ms < 1 { interval_ms = 1 }
			mem_track_sites_every = max(1, int((ms + interval_ms-1) / interval_ms))
		}
		delete(sites_text, context.allocator)
	}
	_ = os.remove(path)
	file, open_error := os.open(path, {.Write, .Create, .Excl}, {.Read_User, .Write_User})
	delete(path, context.allocator)
	if open_error != nil { return false }
	mem_track_file = file
	mem_track_base = context.allocator
	mem.tracking_allocator_init(&mem_track_state, mem_track_base, mem_track_base)
	mem_track_active = true
	mem_track_thread = thread.create(mem_track_thread_entry, name="Scratchpad memory trace")
	if mem_track_thread != nil {
		thread.start(mem_track_thread)
	}
	return true
}

mem_track_finish :: proc() {
	if !mem_track_active { return }
	// The sampler sleeps on a timer; leave it as a process-lifetime diagnostic
	// helper and record one final sample before the host exits.
	if mem_track_file != nil {
		mem_track_write_sample(mem_track_file)
		_ = os.sync(mem_track_file)
	}
}
