# Runtime API use

Scratchpad composes its ordinary interface with `alicorn:ui`. This page lists every
function it still calls from `alicorn:runtime`, and why. `go run ./tools/check-alicorn-boundary`
fails when the code and this list disagree, so add a row, with its reason, when you
reach for the runtime, and delete it when the last call goes.

| Level | Use it for |
|---|---|
| `ui.row`, `ui.column`, `ui.panel`, `ui.button` | ordinary composition |
| `ui.layout`, `ui.surface`, procedure-owned scopes | specialized layout and appearance |
| `alicorn:runtime` | the categories below |

- **Advanced**: a capability an ordinary view does not need. It stays.
- **Performance**: a hot path needs control over memory or reuse.
- **Missing API**: an ordinary need that `alicorn:ui` does not cover yet. A candidate for Alicorn.
- **Diagnostic**: tracing and capture tools.

Calls with an `alicorn:ui` form are historical and are replaced, not listed: host services
(`ui.schedule_after`, `ui.close_window`, ...), `ui.style_theme_register`, and the
semantic set helpers, which are plain `bit_set` literals.

## Missing API

| Functions | Why |
|---|---|
| `visual_part_attach`, `visual_part_core`, `visual_part_extension_id`, `position_child`, `positioned` | `alicorn:ui` cannot author the parts of a custom control or place a child at a point. |
| `application_services` | `alicorn:ui` performs host requests but cannot say beforehand whether the window supports one, which Paste, Copy and a native file drag need to know. |
| `surface_shape_rounded_corners` | `alicorn:ui` has no way to build a surface shape. |
| `surface_begin`, `container_scope_record` | A `ui.surface` cannot cast a shadow, so `sheet_begin` opens one here. |
| `semantic_collection_begin`, `semantic_collection_item` | `alicorn:ui` cannot publish a virtualized list as a collection. |

## Advanced

| Functions | Why |
|---|---|
| `invalidate_root` | Only for what the update policies do not cover (see [GUIDE.md](GUIDE.md)). That code holds the Runtime, not a description context. `ui.invalidate` needs a `^ui.UI` or the application context. |
| `focus`, `focused_node`, `captured_node`, `node_info`, `node_by_key`, `node_is_within`, `viewport_bounds`, `layout_is_pending` | Questions about the retained tree, asked while handling input. |
| `description_is_open` | A command that replaces backend state queues itself while a description still borrows it (`frame_defer_if_describing`), so keys, controls and menus call it the same way. |
| `description_requested` | After-frame work that judges the finished layout waits when another description is already due. |
| `scroll_region_state`, `scroll_region_set_offset`, `scroll_region_set_offset_x`, `virtual_list_ensure_visible`, `virtual_list_variable_ensure_visible`, `virtual_list_variable_metrics`, `split_state` | Scroll and split position owned by Alicorn, read or moved by navigation and session restore. |
| `restore_token_next`, `restore_state_query`, `restore_cancel` | Restoring a saved session into retained state exactly once. |
| `roving_clamp`, `roving_propose`, `roving_first_enabled`, `tab_bar_navigate` | Keyboard movement through a composite list whose selection the application owns. |
| `context_menu_open`, `context_menu_close`, `context_menu_is_open` | Opening a menu from a key or pointer handler. `ui.context_menu_*` describes it. |
| `application_mutation_begin`, `application_mutation_end`, `action_update`, `drag_cancel` | Grouping the invalidations of one application change, and cancelling a drag. |
| `semantic_focus_set`, `semantic_focus_clear`, `semantic_focus_state`, `semantic_focus_restore_request`, `semantic_node_lookup`, `semantic_node_remove` | Moving assistive-technology focus between logical items, including ones a virtual list has not realized. |
| `semantic_request_pop`, `semantic_request_event_destroy`, `semantic_text_area_remove`, `semantic_text_area_selection_set`, `semantic_text_character_lengths`, `semantic_text_run_set` | The editor publishes its own text to assistive technology and answers their requests. |
| `text_node_caret_geometry`, `text_node_hit_test`, `text_node_line_count`, `text_node_line_geometry`, `text_move_logical`, `text_move_word`, `set_text_caret`, `set_text_selection`, `text_interaction` | The editor draws its own rows and needs glyph geometry, carets and selection. |
| `text_input_target`, `text_input_target_area_set`, `text_input_target_set_suspended`, `process_text_input`, `process_text_command`, `text_field_interaction`, `text_field_value`, `text_field_buffer_init`, `text_field_buffer_set`, `text_field_buffer_destroy`, `text_change_destroy` | Routing the input method to the editor and to fields, and reading field edits between descriptions. |
| `style_theme_color`, `style_extension_color`, `style_extension_color_role_id`, `style_environment_color`, `color_contrast_ratio`, `style_theme_motion_policy`, `style_material_register`, `style_root_accessibility_observation_get` | Reading a named theme (the workbench and the editor can differ) rather than the one in scope, checking a derived colour can be read, reading the text size and contrast preference, and registering materials. |
| `style_theme_replace_prepare`, `style_theme_replace_commit`, `style_theme_replace_abort` | Replacing several themes as one transaction. |
| `gpu_surface_context`, `gpu_surface_update_geometry` | The commit graph is drawn on a GPU surface. |
| `font_file_load_bytes`, `font_face_load`, `font_face_add_fallback`, `font_face_has_fallback` | The terminal borrows Menlo for prompt symbols the editor font lacks. |
| `font_load_bytes`, `font_load_italic_bytes`, `image_load_bytes`, `image_decode_bytes`, `image_adopt_decoded`, `image_decoded_destroy`, `image_release`, `image_resolve` | Loading fonts and images, including decoding on a worker. |
| `display_scale` | The terminal tells its shell the cell size in pixels after layout, without a description. |
| `notice_post`, `notice_dismiss` | Posting a notice from a handler. |
| `new_runtime`, `destroy_runtime` | Floating editor windows own a second Runtime. |

## Performance

| Functions | Why |
|---|---|
| `runtime_scratch_allocator`, `text_run_destroy`, `text_run_hit_test`, `text_run_caret_geometry`, `runtime_text_run_build`, `scroll_bar_geometry` | Per-description memory and reused text shaping on editor hot paths. |
| `virtual_list_height_index_init`, `virtual_list_height_index_destroy`, `virtual_list_height_index_set_count`, `virtual_list_height_index_set_height`, `virtual_list_height_index_apply_edit`, `virtual_list_height_index_rebuild_prefix`, `virtual_list_height_index_item_at`, `virtual_list_height_index_item_height`, `virtual_list_height_index_item_top` | Wrapped lines have different heights, so scrolling a long document needs a prefix index. |

## Diagnostic

| Functions | Why |
|---|---|
| `request_presentation`, `style_root_accessibility_observation_set` | The scene fixture asks for a frame to capture, and sets an enlarged text size for one scene. |
| `trace_action`, `cause_begin`, `cause_end` | Naming the cause of work in Alicorn's trace. |
| `node_presentation`, `retained_node_order`, `paint_display_list` | The opt-in editor row trace reads what was painted. |
