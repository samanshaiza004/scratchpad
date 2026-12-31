package main

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:testing"
import alicorn "alicorn:runtime"

scratchpad_theme_test_json_string_value :: proc(value: json.Value) -> (result: string, ok: bool) {
	#partial switch member in value {
	case json.String:
		return string(member), true
	}
	return "", false
}

@(test)
test_theme_customize_preserves_and_compiles_bundled_and_sparse_sources :: proc(t: ^testing.T) {
	sparse_source := `{
  "schema": 1,
  "contract": "0.2",
  "tokens": {
    "fixture.original": {"$type":"color","$value":{"colorSpace":"srgb","components":[0.2,0.3,0.4],"alpha":1}},
    "fixture.unknown": {"$type":"color","$value":{"colorSpace":"srgb","components":[0.4,0.3,0.2],"alpha":1}}
  }
}

`
	collision_source := `{
  "schema": 1,
  "contract": "0.2",
  "tokens": {
    "scratchpad.custom.paper": {"$type":"color","$value":{"colorSpace":"srgb","components":[0.1,0.2,0.3],"alpha":1}},
    "fixture.original": {"$type":"color","$value":{"colorSpace":"srgb","components":[0.2,0.3,0.4],"alpha":1}}
  }
}`
	fixtures := [?]string{
		SCRATCHPAD_DEFAULT_WORKBENCH_THEME_JSON,
		SCRATCHPAD_COOL_LIGHT_THEME_JSON,
		SCRATCHPAD_CHARCOAL_INK_THEME_JSON,
		SCRATCHPAD_CATPPUCCIN_MOCHA_THEME_JSON,
		sparse_source,
		collision_source,
	}
	for fixture_source in fixtures {
		original_source, original_error := make([]u8, len(fixture_source), context.temp_allocator)
		if original_error != nil {
			testing.expect(t, false, "theme fixture source should allocate")
			continue
		}
		copy(original_source, fixture_source)
		original_value, original_parse_error := json.parse_bytes(original_source, .JSON, parse_integers=true, allocator=context.temp_allocator)
		if original_parse_error != .None {
			testing.expect(t, false, "the source fixture should be valid JSON")
			delete(original_source, context.temp_allocator)
			continue
		}
		original_root, original_root_ok := scratchpad_theme_json_object(original_value)
		original_tokens_value, original_tokens_found := original_root["tokens"]
		original_tokens, original_tokens_ok := scratchpad_theme_json_object(original_tokens_value)
		testing.expect(t, original_root_ok && original_tokens_found && original_tokens_ok,
			"each fixture should expose its original theme tokens")

		role_keys := SCRATCHPAD_THEME_CUSTOMIZE_ROLE_KEYS
		for role in Scratchpad_Theme_Customize_Role {
			updated, result := scratchpad_theme_color_override_source(original_source, role, "#D08772", context.temp_allocator)
			testing.expect(t, result == .None,
				fmt.tprintf("Duplicate & Customize should produce JSON for every theme color (result=%v)", result))
			if result != .None { continue }

			updated_value, updated_parse_error := json.parse_bytes(updated, .JSON, parse_integers=true, allocator=context.temp_allocator)
			testing.expect(t, updated_parse_error == .None, "customized source should remain valid JSON")
			if updated_parse_error == .None {
				updated_root, updated_root_ok := scratchpad_theme_json_object(updated_value)
				updated_tokens_value, updated_tokens_found := updated_root["tokens"]
				updated_tokens, updated_tokens_ok := scratchpad_theme_json_object(updated_tokens_value)
				testing.expect(t, updated_root_ok && updated_tokens_found && updated_tokens_ok,
					"customization should retain the theme token object")
				testing.expect(t, len(updated_tokens) == len(original_tokens)+1,
					"customization should add one token without dropping source declarations")
				for original_key, _ in original_tokens {
					_, retained := updated_tokens[original_key]
					testing.expect(t, retained, "all original token declarations should be preserved")
				}
				if _, has_recipes := original_root["recipes"]; has_recipes {
					_, retained_recipes := updated_root["recipes"]
					testing.expect(t, !retained_recipes, "installable color copies should leave component recipes to Scratchpad defaults")
				}

				roles_value, roles_found := updated_root["roles"]
				roles, roles_ok := scratchpad_theme_json_object(roles_value)
				category := "extensions"
				if role == .Accent || role == .Surface { category = "core" }
				category_value, category_found := roles[category]
				category_object, category_ok := scratchpad_theme_json_object(category_value)
				role_name := "app.scratchpad.editor.paper_surface" if role == .Paper else fmt.tprintf("app.scratchpad.syntax.%s", role_keys[int(role)])
				if role == .Accent { role_name = "accent" }
				if role == .Surface { role_name = "surface" }
				role_value, role_found := category_object[role_name]
				role_alias := ""
				role_alias_ok := false
				if role == .Accent || role == .Surface {
					role_alias, role_alias_ok = scratchpad_theme_test_json_string_value(role_value)
				} else {
					role_object, role_object_ok := scratchpad_theme_json_object(role_value)
					color_value, color_found := role_object["$value"]
					role_alias, role_alias_ok = scratchpad_theme_test_json_string_value(color_value)
					role_alias_ok = role_object_ok && color_found && role_alias_ok
				}
				custom_reference_ok := len(role_alias) > 2 && role_alias[0] == '{' && role_alias[len(role_alias)-1] == '}'
				if custom_reference_ok {
					reference_key := role_alias[1:len(role_alias)-1]
					_, generated_token_found := updated_tokens[reference_key]
					_, reference_was_original := original_tokens[reference_key]
					custom_reference_ok = generated_token_found && !reference_was_original
				}
				testing.expect(t, roles_found && roles_ok && category_found && category_ok && role_found && role_alias_ok,
					fmt.tprintf("the selected Scratchpad role should resolve to the customized token (role=%s, value=%v)", role_name, role_value))
				testing.expect(t, custom_reference_ok, "the selected role should reference a newly added token without overwriting existing declarations")

				candidate := scratchpad_theme_compile_source("test:customized", "Customized test theme", updated, context.temp_allocator)
				testing.expect(t, candidate.valid,
					fmt.tprintf("Alicorn should compile the customized theme using Scratchpad defaults (%s)", candidate.diagnostic))
				scratchpad_theme_candidate_destroy(&candidate, context.temp_allocator)
				json.destroy_value(updated_value, context.temp_allocator)
			}
			delete(updated, context.temp_allocator)
		}
		json.destroy_value(original_value, context.temp_allocator)
		delete(original_source, context.temp_allocator)
	}
}

@(test)
test_theme_customize_role_names_keep_correct_ownership_through_json_insertion :: proc(t: ^testing.T) {
	backing_allocator := context.allocator
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, backing_allocator)
	tracking.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	allocator := mem.tracking_allocator(&tracking)
	defer mem.tracking_allocator_destroy(&tracking)
	defer context.allocator = backing_allocator

	source := [?]u8{'{', '"', 't', 'o', 'k', 'e', 'n', 's', '"', ':', '{', '}', '}', '\n'}
	roles := [?]Scratchpad_Theme_Customize_Role{.Paper, .Syntax_Comment}
	role_names := [?]string{"app.scratchpad.editor.paper_surface", "app.scratchpad.syntax.comment"}
	for i in 0..<len(roles) {
		updated, result := scratchpad_theme_color_override_source(source[:], roles[i], "#D08772", allocator)
		testing.expect(t, result == .None, "Paper and syntax role customization should succeed with a tracking heap allocator")
		if result == .None {
			updated_value, parse_error := json.parse_bytes(updated, .JSON, parse_integers=true, allocator=allocator)
			testing.expect(t, parse_error == .None, "the returned customized JSON should remain readable after role-name cleanup")
			if parse_error == .None {
				updated_root, root_ok := scratchpad_theme_json_object(updated_value)
				roles_value, roles_found := updated_root["roles"]
				role_map, roles_ok := scratchpad_theme_json_object(roles_value)
				extensions_value, extensions_found := role_map["extensions"]
				extensions, extensions_ok := scratchpad_theme_json_object(extensions_value)
				_, role_found := extensions[role_names[i]]
				testing.expect(t, root_ok && roles_found && roles_ok && extensions_found && extensions_ok && role_found,
					"the role key should survive through insertion and serialization")
				json.destroy_value(updated_value, allocator)
			}
			delete(updated, allocator)
		}
	}
	testing.expectf(t, len(tracking.bad_free_array) == 0,
		"customization should never free a static role literal (bad frees=%d)", len(tracking.bad_free_array))
	testing.expectf(t, len(tracking.allocation_map) == 0 && tracking.current_memory_allocated == 0,
		"customization should release its temporary allocations (live allocations=%d, live bytes=%d)",
		len(tracking.allocation_map), tracking.current_memory_allocated)
}

@(test)
test_theme_customize_reports_invalid_source_without_rewriting_it :: proc(t: ^testing.T) {
	invalid_source := [?]u8{'{', '"', 'b', 'a', 'd', '"', ':'}
	_, invalid_result := scratchpad_theme_color_override_source(invalid_source[:], .Paper, "#D08772", context.temp_allocator)
	testing.expect(t, invalid_result == .Invalid_JSON, "malformed JSON should report its actual failure stage")
	testing.expect(t, string(invalid_source[:]) == `{"bad":`, "failed customization must leave its selected source bytes unchanged")

	missing_tokens := [?]u8{'{', '"', 's', 'c', 'h', 'e', 'm', 'a', '"', ':', '1', '}', '\n'}
	_, missing_result := scratchpad_theme_color_override_source(missing_tokens[:], .Paper, "#D08772", context.temp_allocator)
	testing.expect(t, missing_result == .Missing_Tokens, "valid themes without tokens should report missing declarations")

	wrong_tokens := [?]u8{'{', '"', 't', 'o', 'k', 'e', 'n', 's', '"', ':', '[', ']', '}', '\n'}
	_, wrong_result := scratchpad_theme_color_override_source(wrong_tokens[:], .Paper, "#D08772", context.temp_allocator)
	testing.expect(t, wrong_result == .Invalid_Tokens, "non-object token declarations should report a structural error")
	testing.expect(t, string(wrong_tokens[:]) == "{\"tokens\":[]}\n", "structural errors must not rewrite the selected source")

	good_source := [?]u8{'{', '"', 't', 'o', 'k', 'e', 'n', 's', '"', ':', '{', '}', '}', '\n'}
	_, bad_color_result := scratchpad_theme_color_override_source(good_source[:], .Paper, "#D0877Z", context.temp_allocator)
	testing.expect(t, bad_color_result == .Invalid_Color, "invalid hex input should remain distinguishable from JSON errors")
	_, bad_role_result := scratchpad_theme_color_override_source(good_source[:], Scratchpad_Theme_Customize_Role(255), "#D08770", context.temp_allocator)
	testing.expect(t, bad_role_result == .Invalid_Role, "unknown role IDs should be rejected")
}

@(test)
test_theme_customize_invalid_input_keeps_active_theme_and_does_not_write_file :: proc(t: ^testing.T) {
	directory, directory_error := os.make_directory_temp("", "scratchpad-theme-invalid-customize-*", context.temp_allocator)
	if directory_error != nil {
		testing.expect(t, false, "theme customization should get an isolated directory")
		return
	}
	defer _ = os.remove_all(directory)
	app := App{theme_directory=directory, theme_customize_open=true}
	defer {
		alicorn.text_field_buffer_destroy(&app.theme_customize_name)
		alicorn.text_field_buffer_destroy(&app.theme_customize_hex)
		if len(app.error_message) > 0 { delete(app.error_message, context.allocator) }
		if len(app.theme_compile_error) > 0 { delete(app.theme_compile_error, context.allocator) }
		scratchpad_theme_selection_destroy(&app)
	}
	_ = scratchpad_theme_selection_set(&app, SCRATCHPAD_THEME_BUILTIN_COOL, "Cool Light")
	app.theme_customize_name, _ = alicorn.text_field_buffer_init("My Theme", context.allocator)
	app.theme_customize_hex, _ = alicorn.text_field_buffer_init("#12GG56", context.allocator)
	app.theme_customize_role = u64(Scratchpad_Theme_Customize_Role.Syntax_Comment)+1

	accepted := scratchpad_theme_customize_submit(&app)
	testing.expect(t, !accepted, "invalid color input must not submit")
	testing.expect(t, app.selected_theme_id == SCRATCHPAD_THEME_BUILTIN_COOL && app.selected_theme_name == "Cool Light",
		"invalid customization must leave the active theme selection unchanged")
	entries, read_error := os.read_all_directory_by_path(directory, context.temp_allocator)
	testing.expect(t, read_error == nil && len(entries) == 0,
		"invalid customization must not create a theme file")
}
