package main

import "core:testing"
import bridge "./bridge"

@(test)
test_source_reference_resolves_trusted_unicode_location_without_mutating_editor :: proc(t: ^testing.T) {
	document := bridge.State_Document{
		id="doc-a", instance_id=17, path="/workspace/src/main.odin",
		editor_revision=23, line_count=2,
	}
	line := Editor_Display_Line{
		logical_line=1,
		source_start=40,
		source_end=47,
		display="aé🙂",
		display_bytes=[]u64{40, 41, 42, 43, 44, 45, 46, 47},
	}
	window := Editor_Window{
		document_id="doc-a", document_instance_id=17, editor_revision=23,
		start_line=1, end_line=2,
		lines=make([dynamic]Editor_Display_Line, 0, allocator=context.temp_allocator),
	}
	append(&window.lines, line)
	location := File_Location{path="src/main.odin", line=2, column=3}
	resolved := source_reference_resolve(location, "/workspace", []bridge.State_Document{document}, &window)
	view := Editor_View_State{document_id="doc-a", caret_byte=8, selection_anchor=5, pending_goto_line=true}
	defer editor_reveal_request_clear(&view.reveal_request, context.temp_allocator)

	testing.expect(t, resolved.error == .None, "a valid workspace location should resolve")
	testing.expect(t, resolved.logical_line == 1 && resolved.source_byte == 43,
		"the one-based grapheme column should map to its UTF-8 source byte boundary")
	queued := source_reference_queue_reveal(&view, resolved, context.temp_allocator)
	testing.expect(t, queued && editor_reveal_request_matches(view.reveal_request, "doc-a", 23) &&
		view.reveal_request.source_start == 43 && view.reveal_request.source_end == 43 &&
		view.reveal_request.logical_line == 1,
		"the conversion should use the existing owned, revisioned reveal request")
	testing.expect(t, view.caret_byte == 8 && view.selection_anchor == 5 && view.pending_goto_line,
		"resolving a reference must not change editor selection, navigation, or edit state")
}

@(test)
test_source_reference_rejects_unsafe_paths_and_missing_documents :: proc(t: ^testing.T) {
	document := bridge.State_Document{id="doc", instance_id=1, path="/workspace/src/file.odin", editor_revision=1, line_count=1}
	paths := [7]string{"", "/workspace/src/file.odin", "../outside.odin", "src/../file.odin", "C:\\outside.odin", "src//file.odin", "src/"}
	for path in paths {
		resolved := source_reference_resolve(
			File_Location{path=path, line=1, column=1}, "/workspace",
			[]bridge.State_Document{document}, nil)
		testing.expect(t, resolved.error == .Invalid_Path, "absolute, traversal, and malformed paths must be rejected")
	}
	missing := source_reference_resolve(
		File_Location{path="src/missing.odin", line=1, column=1}, "/workspace",
		[]bridge.State_Document{document}, nil)
	testing.expect(t, missing.error == .Missing_Document, "a path with no open document must fail safely")
}

@(test)
test_source_reference_rejects_stale_identity_and_invalid_coordinates :: proc(t: ^testing.T) {
	document := bridge.State_Document{
		id="doc", instance_id=7, path="/workspace/src/file.odin",
		editor_revision=11, line_count=1,
	}
	line := Editor_Display_Line{
		logical_line=0, source_start=0, source_end=2,
		display="é", display_bytes=[]u64{0, 2},
	}
	window := Editor_Window{
		document_id="doc", document_instance_id=7, editor_revision=11,
		start_line=0, end_line=1,
		lines=make([dynamic]Editor_Display_Line, 0, allocator=context.temp_allocator),
	}
	append(&window.lines, line)
	locations := [3]File_Location{
		File_Location{path="src/file.odin", line=1, column=1, document_id="other"},
		File_Location{path="src/file.odin", line=1, column=1, document_instance_id=8},
		File_Location{path="src/file.odin", line=1, column=1, editor_revision=12},
	}
	for location in locations {
		resolved := source_reference_resolve(location, "/workspace", []bridge.State_Document{document}, &window)
		testing.expect(t, resolved.error == .Stale_Document, "stale document identity or revision must fail")
	}
	result := source_reference_resolve(File_Location{path="src/file.odin", line=0, column=1}, "/workspace", []bridge.State_Document{document}, &window)
	testing.expect(t, result.error == .Invalid_Line,
		"line zero is not a one-based source line")
	result = source_reference_resolve(File_Location{path="src/file.odin", line=2, column=1}, "/workspace", []bridge.State_Document{document}, &window)
	testing.expect(t, result.error == .Invalid_Line,
		"a line beyond the document must fail")
	result = source_reference_resolve(File_Location{path="src/file.odin", line=1, column=0}, "/workspace", []bridge.State_Document{document}, &window)
	testing.expect(t, result.error == .Invalid_Column,
		"column zero is not a one-based source column")
	result = source_reference_resolve(File_Location{path="src/file.odin", line=1, column=3}, "/workspace", []bridge.State_Document{document}, &window)
	testing.expect(t, result.error == .Invalid_Column,
		"columns beyond a complete multibyte grapheme must not become byte offsets")
}

@(test)
test_source_reference_rejects_stale_or_unavailable_windows_and_ambiguous_paths :: proc(t: ^testing.T) {
	document := bridge.State_Document{id="doc", instance_id=3, path="/workspace/file", editor_revision=5, line_count=1}
	stale_window := Editor_Window{document_id="doc", document_instance_id=3, editor_revision=4}
	result := source_reference_resolve(File_Location{path="file", line=1, column=1}, "/workspace", []bridge.State_Document{document}, &stale_window)
	testing.expect(t, result.error == .Unavailable_Source, "a stale projected window must not resolve")
	duplicate := document
	duplicate.id = "other"
	result = source_reference_resolve(File_Location{path="file", line=1, column=1}, "/workspace", []bridge.State_Document{document, duplicate}, &stale_window)
	testing.expect(t, result.error == .Ambiguous_Document, "duplicate workspace path identities must not be guessed")
}
