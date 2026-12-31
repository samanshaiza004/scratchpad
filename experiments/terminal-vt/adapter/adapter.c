#include "adapter.h"

#include <ghostty/vt.h>
#include <ghostty/vt/selection.h>

#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

struct TVTerminal {
    GhosttyTerminal terminal;
    GhosttyFormatter formatter;
    GhosttyRenderState render_state;
    GhosttyRenderStateRowIterator row_iterator;
    GhosttyRenderStateRowCells row_cells;
};

static void put_u16(uint8_t *p, uint16_t value) {
    p[0] = (uint8_t)value;
    p[1] = (uint8_t)(value >> 8);
}

static void put_u32(uint8_t *p, uint32_t value) {
    p[0] = (uint8_t)value;
    p[1] = (uint8_t)(value >> 8);
    p[2] = (uint8_t)(value >> 16);
    p[3] = (uint8_t)(value >> 24);
}

static uint32_t pack_rgba(GhosttyColorRgb color) {
    return (uint32_t)color.r | ((uint32_t)color.g << 8) |
           ((uint32_t)color.b << 16) | (UINT32_C(255) << 24);
}

int tv_terminal_new(TVTerminal **out, uint16_t cols, uint16_t rows) {
    if (out == NULL || cols == 0 || rows == 0) return TV_INVALID;
    *out = NULL;
    TVTerminal *result = calloc(1, sizeof(*result));
    if (result == NULL) return TV_ENGINE_ERROR;
    if (ghostty_terminal_new(NULL, &result->terminal, cols, rows) != GHOSTTY_SUCCESS) {
        free(result);
        return TV_ENGINE_ERROR;
    }
    if (ghostty_formatter_terminal_new(NULL, &result->formatter, result->terminal) != GHOSTTY_SUCCESS) {
        ghostty_terminal_free(result->terminal);
        free(result);
        return TV_ENGINE_ERROR;
    }
    if (ghostty_render_state_new(NULL, &result->render_state) != GHOSTTY_SUCCESS ||
        ghostty_render_state_row_iterator_new(NULL, &result->row_iterator) != GHOSTTY_SUCCESS ||
        ghostty_render_state_row_cells_new(NULL, &result->row_cells) != GHOSTTY_SUCCESS) {
        ghostty_render_state_row_cells_free(result->row_cells);
        ghostty_render_state_row_iterator_free(result->row_iterator);
        ghostty_render_state_free(result->render_state);
        ghostty_formatter_free(result->formatter);
        ghostty_terminal_free(result->terminal);
        free(result);
        return TV_ENGINE_ERROR;
    }
    size_t max_scrollback_bytes = SIZE_MAX;
    size_t max_scrollback_lines = 2000;
    if (ghostty_terminal_set(result->terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES,
                             &max_scrollback_bytes) != GHOSTTY_SUCCESS ||
        ghostty_terminal_set(result->terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES,
                             &max_scrollback_lines) != GHOSTTY_SUCCESS) {
        ghostty_render_state_row_cells_free(result->row_cells);
        ghostty_render_state_row_iterator_free(result->row_iterator);
        ghostty_render_state_free(result->render_state);
        ghostty_formatter_free(result->formatter);
        ghostty_terminal_free(result->terminal);
        free(result);
        return TV_ENGINE_ERROR;
    }
    *out = result;
    return TV_OK;
}

void tv_terminal_free(TVTerminal *terminal) {
    if (terminal == NULL) return;
    ghostty_render_state_row_cells_free(terminal->row_cells);
    ghostty_render_state_row_iterator_free(terminal->row_iterator);
    ghostty_render_state_free(terminal->render_state);
    ghostty_formatter_free(terminal->formatter);
    ghostty_terminal_free(terminal->terminal);
    free(terminal);
}

int tv_terminal_write(TVTerminal *terminal, const uint8_t *bytes, size_t len) {
    if (terminal == NULL || (len != 0 && bytes == NULL)) return TV_INVALID;
    ghostty_terminal_vt_write(terminal->terminal, bytes, len);
    return TV_OK;
}

int tv_terminal_resize_cells(TVTerminal *terminal, uint16_t cols, uint16_t rows,
                             uint16_t cell_width_px, uint16_t cell_height_px) {
    if (terminal == NULL || cols == 0 || rows == 0) return TV_INVALID;
    if (cell_width_px == 0 || cell_height_px == 0) return TV_INVALID;
    return ghostty_terminal_resize(terminal->terminal, cols, rows,
                                   cell_width_px, cell_height_px) == GHOSTTY_SUCCESS
        ? TV_OK : TV_ENGINE_ERROR;
}

int tv_terminal_resize(TVTerminal *terminal, uint16_t cols, uint16_t rows) {
    return tv_terminal_resize_cells(terminal, cols, rows, 8, 16);
}

static GhosttyColorRgb rgb_from(const uint8_t *bytes) {
    GhosttyColorRgb color = {0};
    color.r = bytes[0];
    color.g = bytes[1];
    color.b = bytes[2];
    return color;
}

int tv_terminal_set_colors(TVTerminal *terminal, const uint8_t *foreground,
                           const uint8_t *background, const uint8_t *cursor,
                           const uint8_t *ansi) {
    if (terminal == NULL || foreground == NULL || background == NULL ||
        cursor == NULL || ansi == NULL) return TV_INVALID;
    GhosttyColorRgb palette[256];
    for (int i = 0; i < 16; ++i) palette[i] = rgb_from(ansi + i * 3);
    /* The xterm 6x6x6 cube, then its 24 greys. */
    for (int i = 0; i < 216; ++i) {
        int steps[3] = { i / 36, (i / 6) % 6, i % 6 };
        uint8_t channel[3];
        for (int c = 0; c < 3; ++c) channel[c] = (uint8_t)(steps[c] == 0 ? 0 : 55 + steps[c] * 40);
        palette[16 + i] = rgb_from(channel);
    }
    for (int i = 0; i < 24; ++i) {
        uint8_t level = (uint8_t)(8 + i * 10);
        uint8_t channel[3] = { level, level, level };
        palette[232 + i] = rgb_from(channel);
    }
    GhosttyColorRgb fg = rgb_from(foreground), bg = rgb_from(background), cur = rgb_from(cursor);
    if (ghostty_terminal_set(terminal->terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &fg) != GHOSTTY_SUCCESS ||
        ghostty_terminal_set(terminal->terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &bg) != GHOSTTY_SUCCESS ||
        ghostty_terminal_set(terminal->terminal, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &cur) != GHOSTTY_SUCCESS ||
        ghostty_terminal_set(terminal->terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, palette) != GHOSTTY_SUCCESS) {
        return TV_ENGINE_ERROR;
    }
    return TV_OK;
}

int tv_terminal_snapshot_styled(TVTerminal *terminal, uint8_t *out, size_t cap, size_t *len) {
    if (terminal == NULL || len == NULL) return TV_INVALID;
    *len = 0;

    uint16_t cols = 0, rows = 0;
    if (ghostty_terminal_get(terminal->terminal, GHOSTTY_TERMINAL_DATA_COLS, &cols) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(terminal->terminal, GHOSTTY_TERMINAL_DATA_ROWS, &rows) != GHOSTTY_SUCCESS ||
        cols == 0 || rows == 0) {
        return TV_ENGINE_ERROR;
    }
    if (ghostty_render_state_update(terminal->render_state, terminal->terminal) != GHOSTTY_SUCCESS) {
        return TV_ENGINE_ERROR;
    }
    uint16_t render_cols = 0, render_rows = 0;
    if (ghostty_render_state_get(terminal->render_state, GHOSTTY_RENDER_STATE_DATA_COLS, &render_cols) != GHOSTTY_SUCCESS ||
        ghostty_render_state_get(terminal->render_state, GHOSTTY_RENDER_STATE_DATA_ROWS, &render_rows) != GHOSTTY_SUCCESS ||
        render_cols != cols || render_rows != rows) {
        return TV_ENGINE_ERROR;
    }
    size_t cell_count = (size_t)cols * (size_t)rows;
    if (cell_count > UINT32_MAX || cell_count > (SIZE_MAX - 40) / 16) return TV_ENGINE_ERROR;
    size_t records_size = cell_count * 16;
    size_t glyph_start = 40 + records_size;
    if (out == NULL || cap < glyph_start) {
        *len = glyph_start;
        return TV_BUFFER_TOO_SMALL;
    }

    GhosttyTerminalScreen screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY;
    size_t scrollback_rows = 0;
    if (ghostty_terminal_get(terminal->terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(terminal->terminal, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &scrollback_rows) != GHOSTTY_SUCCESS) {
        return TV_ENGINE_ERROR;
    }
    if (scrollback_rows > UINT32_MAX) return TV_ENGINE_ERROR;

    GhosttyRenderStateColors colors = GHOSTTY_INIT_SIZED(GhosttyRenderStateColors);
    GhosttyRenderStateCursor cursor = GHOSTTY_INIT_SIZED(GhosttyRenderStateCursor);
    if (ghostty_render_state_get(terminal->render_state, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors) != GHOSTTY_SUCCESS ||
        ghostty_render_state_get(terminal->render_state, GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursor) != GHOSTTY_SUCCESS ||
        ghostty_render_state_get(terminal->render_state, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &terminal->row_iterator) != GHOSTTY_SUCCESS) {
        return TV_ENGINE_ERROR;
    }

    uint16_t cursor_x = cursor.viewport_has_value ? cursor.viewport_x : 0;
    uint16_t cursor_y = cursor.viewport_has_value ? cursor.viewport_y : 0;
    uint8_t cursor_shape = 0;
    switch (cursor.visual_style) {
        case GHOSTTY_CURSOR_STYLE_UNDERLINE: cursor_shape = 1; break;
        case GHOSTTY_CURSOR_STYLE_BAR: cursor_shape = 2; break;
        default: cursor_shape = 0; break;
    }

    memcpy(out, "TVS2", 4);
    put_u16(out + 4, cols);
    put_u16(out + 6, rows);
    put_u16(out + 8, cursor_x);
    put_u16(out + 10, cursor_y);
    out[12] = (uint8_t)((screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE ? 1 : 0) |
                        (cursor.visible ? 2 : 0) |
                        (cursor.viewport_has_value ? 4 : 0));
    out[13] = cursor_shape;
    out[14] = out[15] = 0;
    put_u32(out + 16, (uint32_t)scrollback_rows);
    put_u32(out + 20, (uint32_t)cell_count);
    put_u32(out + 24, 0);
    put_u32(out + 28, pack_rgba(colors.cursor_has_value ? colors.cursor : colors.foreground));
    put_u32(out + 32, pack_rgba(colors.foreground));
    put_u32(out + 36, pack_rgba(colors.background));

    uint32_t glyph_used = 0;
    size_t record_index = 0;
    for (uint16_t row = 0; row < rows; ++row) {
        if (!ghostty_render_state_row_iterator_next(terminal->row_iterator) ||
            ghostty_render_state_row_get(terminal->row_iterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
                                         &terminal->row_cells) != GHOSTTY_SUCCESS) {
            return TV_ENGINE_ERROR;
        }
        for (uint16_t col = 0; col < cols; ++col) {
            if (!ghostty_render_state_row_cells_next(terminal->row_cells)) return TV_ENGINE_ERROR;
            GhosttyCell raw_cell = 0;
            GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
            GhosttyStyle style = {0};
            GhosttyColorRgb foreground = colors.foreground;
            GhosttyColorRgb background = colors.background;
            if (ghostty_render_state_row_cells_get(terminal->row_cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw_cell) != GHOSTTY_SUCCESS ||
                ghostty_cell_get(raw_cell, GHOSTTY_CELL_DATA_WIDE, &wide) != GHOSTTY_SUCCESS) {
                return TV_ENGINE_ERROR;
            }
            GhosttyResult style_result = ghostty_render_state_row_cells_get(terminal->row_cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style);
            if (style_result != GHOSTTY_SUCCESS && style_result != GHOSTTY_NO_VALUE) return TV_ENGINE_ERROR;
            GhosttyResult fg_result = ghostty_render_state_row_cells_get(terminal->row_cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &foreground);
            GhosttyResult bg_result = ghostty_render_state_row_cells_get(terminal->row_cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &background);
            if ((fg_result != GHOSTTY_SUCCESS && fg_result != GHOSTTY_NO_VALUE) ||
                (bg_result != GHOSTTY_SUCCESS && bg_result != GHOSTTY_NO_VALUE)) return TV_ENGINE_ERROR;

            uint8_t *record = out + 40 + record_index * 16;
            put_u32(record, glyph_used);
            put_u16(record + 4, 0);
            record[6] = wide == GHOSTTY_CELL_WIDE_WIDE ? 2 :
                        wide == GHOSTTY_CELL_WIDE_SPACER_TAIL ? 0 : 1;
            uint8_t attrs = 0;
            if (style.flags & GHOSTTY_STYLE_FLAG_BOLD) attrs |= 1 << 0;
            if (style.flags & GHOSTTY_STYLE_FLAG_ITALIC) attrs |= 1 << 1;
            if (GHOSTTY_STYLE_UNDERLINE(style) != 0) attrs |= 1 << 2;
            if (style.flags & GHOSTTY_STYLE_FLAG_STRIKETHROUGH) attrs |= 1 << 3;
            if (style.flags & GHOSTTY_STYLE_FLAG_INVERSE) attrs |= 1 << 4;
            if (style.flags & GHOSTTY_STYLE_FLAG_FAINT) attrs |= 1 << 5;
            if (style.flags & GHOSTTY_STYLE_FLAG_BLINK) attrs |= 1 << 6;
            if (style.flags & GHOSTTY_STYLE_FLAG_INVISIBLE) attrs |= 1 << 7;
            record[7] = attrs;
            put_u32(record + 8, pack_rgba(foreground));
            put_u32(record + 12, pack_rgba(background));

            if (wide == GHOSTTY_CELL_WIDE_SPACER_TAIL) {
                if (col == 0 || record_index == 0) return TV_ENGINE_ERROR;
                const uint8_t *previous = out + 40 + (record_index - 1) * 16;
                record[7] = previous[7];
                memcpy(record + 8, previous + 8, 8);
                record_index++;
                continue;
            }

            GhosttyBuffer glyph = { .ptr = NULL, .cap = 0, .len = 0 };
            GhosttyResult glyph_result = ghostty_render_state_row_cells_get(
                terminal->row_cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &glyph);
            if (glyph_result == GHOSTTY_OUT_OF_SPACE && glyph.len != 0) {
                if (glyph.len > UINT16_MAX || glyph_used > cap - glyph_start || glyph.len > cap - glyph_start - glyph_used) {
                    return TV_BUFFER_TOO_SMALL;
                }
                glyph.ptr = out + glyph_start + glyph_used;
                glyph.cap = glyph.len;
                size_t required = glyph.len;
                glyph.len = 0;
                if (ghostty_render_state_row_cells_get(
                        terminal->row_cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &glyph) != GHOSTTY_SUCCESS ||
                    glyph.len != required) return TV_ENGINE_ERROR;
                put_u16(record + 4, (uint16_t)glyph.len);
                glyph_used += (uint32_t)glyph.len;
            } else if (glyph_result == GHOSTTY_SUCCESS && glyph.len == 0 && record[6] == 1) {
                // TVS2 represents blank grid cells with a space. Only wide tails have no bytes.
                if (glyph_used >= cap - glyph_start) return TV_BUFFER_TOO_SMALL;
                out[glyph_start + glyph_used++] = 0x20;
                put_u16(record + 4, 1);
            } else {
                return TV_ENGINE_ERROR;
            }
            record_index++;
        }
    }
    if (record_index != cell_count) return TV_ENGINE_ERROR;
    put_u32(out + 24, glyph_used);
    *len = glyph_start + glyph_used;
    return TV_OK;
}

// Preserve the TVS1 formatter contract for the original standalone terminal
// experiments. Scratchpad's live workbench consumes TVS2 through the explicitly
// named styled snapshot entry point above.
int tv_terminal_snapshot(TVTerminal *terminal, uint8_t *out, size_t cap, size_t *len) {
    if (terminal == NULL || len == NULL) return TV_INVALID;
    *len = 0;

    uint16_t cols = 0, rows = 0;
    if (ghostty_terminal_get(terminal->terminal, GHOSTTY_TERMINAL_DATA_COLS, &cols) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(terminal->terminal, GHOSTTY_TERMINAL_DATA_ROWS, &rows) != GHOSTTY_SUCCESS ||
        cols == 0 || rows == 0) return TV_ENGINE_ERROR;
    GhosttyGridRef first = {0}, last = {0};
    GhosttyPoint first_point = {.tag=GHOSTTY_POINT_TAG_ACTIVE, .value={.coordinate={.x=0, .y=0}}};
    GhosttyPoint last_point = {.tag=GHOSTTY_POINT_TAG_ACTIVE,
        .value={.coordinate={.x=(uint16_t)(cols-1), .y=(uint32_t)(rows-1)}}};
    if (ghostty_terminal_grid_ref(terminal->terminal, first_point, &first) != GHOSTTY_SUCCESS ||
        ghostty_terminal_grid_ref(terminal->terminal, last_point, &last) != GHOSTTY_SUCCESS) return TV_ENGINE_ERROR;
    GhosttySelection visible = {.start=first, .end=last, .rectangle=false};
    if (ghostty_formatter_set(terminal->formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &visible) != GHOSTTY_SUCCESS) {
        return TV_ENGINE_ERROR;
    }

    uint8_t *text = NULL;
    size_t text_len = 0;
    if (ghostty_formatter_format_alloc(terminal->formatter, NULL, &text, &text_len) != GHOSTTY_SUCCESS) {
        return TV_ENGINE_ERROR;
    }
    if (text_len > UINT32_MAX || text_len > SIZE_MAX - 24) {
        ghostty_free(NULL, text, text_len);
        return TV_ENGINE_ERROR;
    }
    size_t needed = 24 + text_len;
    *len = needed;
    if (out == NULL || cap < needed) {
        ghostty_free(NULL, text, text_len);
        return TV_BUFFER_TOO_SMALL;
    }

    uint16_t cursor_x = 0, cursor_y = 0;
    GhosttyTerminalScreen screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY;
    bool cursor_visible = true;
    size_t scrollback_rows = 0;
    if (ghostty_terminal_get(terminal->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_X, &cursor_x) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(terminal->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &cursor_y) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(terminal->terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(terminal->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_VISIBLE, &cursor_visible) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(terminal->terminal, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &scrollback_rows) != GHOSTTY_SUCCESS) {
        ghostty_free(NULL, text, text_len);
        return TV_ENGINE_ERROR;
    }
    if (scrollback_rows > UINT32_MAX) {
        ghostty_free(NULL, text, text_len);
        return TV_ENGINE_ERROR;
    }

    memcpy(out, "TVS1", 4);
    put_u16(out + 4, cols);
    put_u16(out + 6, rows);
    put_u16(out + 8, cursor_x);
    put_u16(out + 10, cursor_y);
    out[12] = (uint8_t)((screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE ? 1 : 0) | (cursor_visible ? 2 : 0));
    out[13] = out[14] = out[15] = 0;
    put_u32(out + 16, (uint32_t)scrollback_rows);
    put_u32(out + 20, (uint32_t)text_len);
    if (text_len != 0) memcpy(out + 24, text, text_len);
    ghostty_free(NULL, text, text_len);
    return TV_OK;
}

int tv_terminal_memory_bytes(TVTerminal *terminal, uint64_t *out) {
    if (terminal == NULL || out == NULL) return TV_INVALID;
    GhosttyTerminalMemoryUsage usage = {0};
    usage.size = sizeof(usage);
    if (ghostty_terminal_get(terminal->terminal, GHOSTTY_TERMINAL_DATA_MEMORY_USAGE, &usage) != GHOSTTY_SUCCESS) {
        return TV_ENGINE_ERROR;
    }
    *out = usage.primary_resident_bytes + usage.alternate_resident_bytes;
    return TV_OK;
}
