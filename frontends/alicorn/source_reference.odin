package main

import bridge "./bridge"

// File_Location is a trusted, workspace-relative source location. Line and
// column are one-based; columns count editor grapheme clusters.
File_Location :: struct {
	path: string,
	line: u64,
	column: u64,
	document_id: string,
	document_instance_id: u64,
	editor_revision: u64,
}

File_Location_Error :: enum {
	None,
	Invalid_Path,
	Missing_Document,
	Ambiguous_Document,
	Stale_Document,
	Invalid_Line,
	Invalid_Column,
	Unavailable_Source,
}

File_Location_Resolution :: struct {
	error: File_Location_Error,
	document_id: string,
	document_instance_id: u64,
	editor_revision: u64,
	logical_line: u64,
	source_byte: u64,
}

// source_reference_resolve validates the path against the current workspace,
// resolves its unique open document, and converts the requested grapheme
// coordinate into the same source-byte reveal used by Go to Line. It has no
// side effects and borrows strings from its arguments.
source_reference_resolve :: proc(
	location: File_Location,
	workspace_root: string,
	documents: []bridge.State_Document,
	window: ^Editor_Window,
) -> File_Location_Resolution {
	result := File_Location_Resolution{}
	if !source_reference_path_valid(location.path) {
		result.error = .Invalid_Path
		return result
	}
	if location.line == 0 {
		result.error = .Invalid_Line
		return result
	}
	if location.column == 0 {
		result.error = .Invalid_Column
		return result
	}

	document: bridge.State_Document
	found := false
	for candidate in documents {
		if tree_path_is_workspace_entry(workspace_root, location.path, candidate.path) {
			if found {
				result.error = .Ambiguous_Document
				return result
			}
			document, found = candidate, true
		}
	}
	if !found {
		result.error = .Missing_Document
		return result
	}
	if (location.document_id != "" && location.document_id != document.id) ||
	   (location.document_instance_id != 0 && location.document_instance_id != document.instance_id) ||
	   (location.editor_revision != 0 && location.editor_revision != document.editor_revision) {
		result.error = .Stale_Document
		return result
	}
	if location.line > document.line_count {
		result.error = .Invalid_Line
		return result
	}
	if window == nil || window.document_id != document.id ||
	   window.document_instance_id != document.instance_id ||
	   window.editor_revision != document.editor_revision {
		result.error = .Unavailable_Source
		return result
	}

	logical_line := location.line-1
	line, line_found := editor_window_line(window, logical_line)
	if !line_found {
		result.error = .Unavailable_Source
		return result
	}
	position := editor_normalize_source_position(line, line.source_start)
	for _ in 1..<location.column {
		next, _, moved := editor_move_horizontal(line, position, .Leading, 1)
		if !moved {
			result.error = .Invalid_Column
			return result
		}
		position = next
	}

	result = File_Location_Resolution{
		document_id=document.id,
		document_instance_id=document.instance_id,
		editor_revision=document.editor_revision,
		logical_line=logical_line,
		source_byte=position,
	}
	return result
}

// source_reference_queue_reveal installs a successful pure resolution using
// the editor's owning setter, preserving the request's document-ID lifetime.
source_reference_queue_reveal :: proc(
	view: ^Editor_View_State,
	resolution: File_Location_Resolution,
	allocator := context.allocator,
) -> bool {
	if resolution.error != .None { return false }
	return editor_reveal_request_set(
		view,
		resolution.document_id,
		resolution.editor_revision,
		resolution.source_byte,
		resolution.source_byte,
		resolution.logical_line,
		.Center_When_Needed,
		allocator,
	)
}

source_reference_path_valid :: proc(path: string) -> bool {
	if len(path) == 0 || path[0] == '/' || path[0] == '\\' { return false }
	if len(path) >= 2 && ((path[0] >= 'A' && path[0] <= 'Z') || (path[0] >= 'a' && path[0] <= 'z')) && path[1] == ':' {
		return false
	}
	segment_start := 0
	for index in 0..=len(path) {
		if index < len(path) && path[index] != '/' && path[index] != '\\' { continue }
		segment := path[segment_start:index]
		if len(segment) == 0 || segment == "." || segment == ".." { return false }
		segment_start = index+1
	}
	return true
}
