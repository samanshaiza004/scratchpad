package main

import "core:testing"

// The plain definition of the two mappings, which look at every boundary.
@(private="file")
scan_source_to_display :: proc(line: ^Editor_Display_Line, source_byte: u64) -> int {
	distance_to :: proc(boundary, source_byte: u64) -> u64 {
		return boundary-source_byte if boundary >= source_byte else source_byte-boundary
	}
	best := 0
	for boundary, index in line.display_bytes {
		if distance_to(boundary, source_byte) < distance_to(line.display_bytes[best], source_byte) { best = index }
	}
	return best
}

@(private="file")
scan_source_range_to_display :: proc(line: ^Editor_Display_Line, start_byte, end_byte: u64) -> (start, end: int, ok: bool) {
	first, last := len(line.display), 0
	for index in 0..<len(line.display_bytes)-1 {
		left, right := line.display_bytes[index], line.display_bytes[index+1]
		covered := left < end_byte && right > start_byte
		if left == right { covered = left >= start_byte && left < end_byte }
		if covered { first, last = min(first, index), max(last, index+1) }
	}
	if first >= last || end_byte <= start_byte { return }
	return first, last, true
}

@(test)
test_display_positions_match_a_full_scan :: proc(t: ^testing.T) {
	sources := []string{
		"", "a", "plain text", "\t", "a\tb\t\tc", "\xEF\xBB\xBFbom\tx", "\xEF\xBB\xBF",
		"é漢字🙂 end", "bad \xFF\xFE\x01 bytes\x7F", "\t\x00漢\t\xC3",
	}
	for source in sources {
		for base in ([]u64{0, 100}) {
			line, ok := editor_project_line(transmute([]u8)source, base, 0, context.temp_allocator)
			if !testing.expect(t, ok) { return }
			first := base-3 if base > 0 else 0
			last := base+u64(len(source))+3
			for start in first..=last {
				testing.expectf(t, editor_source_to_display(&line, start) == scan_source_to_display(&line, start),
					"%q at %d: source byte %d maps to %d", source, base, start, editor_source_to_display(&line, start))
				for end in first..=last {
					a, b, mapped := editor_source_range_to_display(&line, start, end)
					x, y, expected := scan_source_range_to_display(&line, start, end)
					testing.expectf(t, a == x && b == y && mapped == expected,
						"%q at %d: source bytes %d..%d map to %d..%d %v, want %d..%d %v", source, base, start, end, a, b, mapped, x, y, expected)
				}
			}
		}
	}
}
