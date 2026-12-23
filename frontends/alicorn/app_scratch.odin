package main

import "core:mem"
import alicorn "alicorn:runtime"

// scratchpad_runtime_scratch_allocator resolves the allocator Scratchpad uses
// for one application callback's frame-local formatting and temporary lists.
// Callers assign it to context.temp_allocator at the top of their own procedure
// body and restore the previous value on return, because an Odin context
// assignment inside a helper does not escape that helper's frame. The
// host-owned thread temporary arena is neither reset nor reclaimed here.
scratchpad_runtime_scratch_allocator :: proc(rt: ^alicorn.Runtime) -> mem.Allocator {
	if rt != nil {
		scratch := alicorn.runtime_scratch_allocator(rt)
		if scratch.procedure != nil {
			return scratch
		}
	}
	return context.temp_allocator
}
