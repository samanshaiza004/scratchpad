package main

// Ranking is plain data in, plain data out: no application state and no UI.

Quick_Open_Result :: struct {
	path: string,
	score: int,
	order: int,
}

quick_open_path_basename :: proc(path: string) -> string {
	start := 0
	for value, index in path {
		if value == '/' || value == '\\' { start = index+1 }
	}
	return path[start:]
}

// quick_open_match_score requires every whitespace separated term to match, and
// prefers a match in the file name. A negative score means no match.
quick_open_match_score :: proc(query, path: string) -> int {
	if len(query) == 0 { return 0 }
	total := 0
	position := 0
	for position < len(query) {
		for position < len(query) && (query[position] == ' ' || query[position] == '\t' || query[position] == '\n') { position += 1 }
		if position >= len(query) { break }
		start := position
		for position < len(query) && query[position] != ' ' && query[position] != '\t' && query[position] != '\n' { position += 1 }
		term := query[start:position]
		basename_score := command_palette_field_score(term, quick_open_path_basename(path))
		path_score := command_palette_field_score(term, path)
		best := max(basename_score+180, path_score+80)
		if basename_score < 0 && path_score < 0 { return -1 }
		total += best
	}
	return total
}

quick_open_result_precedes :: proc(left, right: Quick_Open_Result) -> bool {
	if left.score != right.score { return left.score > right.score }
	return left.order < right.order
}

quick_open_sort :: proc(results: []Quick_Open_Result) {
	// Shell sort keeps filtering the bounded 5,000-path index comfortably
	// subquadratic without relying on allocator-heavy general-purpose sorting.
	gap := len(results)/2
	for gap > 0 {
		for index := gap; index < len(results); index += 1 {
			value := results[index]
			position := index
			for position >= gap && quick_open_result_precedes(value, results[position-gap]) {
				results[position] = results[position-gap]
				position -= gap
			}
			results[position] = value
		}
		gap /= 2
	}
}

quick_open_filter :: proc(paths: []string, query: string, allocator := context.temp_allocator) -> [dynamic]Quick_Open_Result {
	results := make([dynamic]Quick_Open_Result, 0, min(len(paths), 512), allocator=allocator)
	for path, index in paths {
		score := quick_open_match_score(query, path)
		if score >= 0 { append(&results, Quick_Open_Result{path=path, score=score, order=index}) }
	}
	if len(query) > 0 { quick_open_sort(results[:]) }
	return results
}
