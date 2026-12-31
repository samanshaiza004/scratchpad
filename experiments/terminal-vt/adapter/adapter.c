#include "adapter.h"

#include <ghostty/vt.h>
#include <ghostty/vt/selection.h>

#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

struct TVTerminal {
    GhosttyTerminal terminal;
    GhosttyFormatter formatter;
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
    size_t max_scrollback_bytes = SIZE_MAX;
    size_t max_scrollback_lines = 2000;
    if (ghostty_terminal_set(result->terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES,
                             &max_scrollback_bytes) != GHOSTTY_SUCCESS ||
        ghostty_terminal_set(result->terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES,
                             &max_scrollback_lines) != GHOSTTY_SUCCESS) {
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
    ghostty_formatter_free(terminal->formatter);
    ghostty_terminal_free(terminal->terminal);
    free(terminal);
}

int tv_terminal_write(TVTerminal *terminal, const uint8_t *bytes, size_t len) {
    if (terminal == NULL || (len != 0 && bytes == NULL)) return TV_INVALID;
    ghostty_terminal_vt_write(terminal->terminal, bytes, len);
    return TV_OK;
}

int tv_terminal_resize(TVTerminal *terminal, uint16_t cols, uint16_t rows) {
    if (terminal == NULL || cols == 0 || rows == 0) return TV_INVALID;
    return ghostty_terminal_resize(terminal->terminal, cols, rows, 8, 16) == GHOSTTY_SUCCESS
        ? TV_OK : TV_ENGINE_ERROR;
}

int tv_terminal_snapshot(TVTerminal *terminal, uint8_t *out, size_t cap, size_t *len) {
    if (terminal == NULL || len == NULL) return TV_INVALID;
    *len = 0;

    uint16_t cols = 0, rows = 0;
    if (ghostty_terminal_get(terminal->terminal, GHOSTTY_TERMINAL_DATA_COLS, &cols) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(terminal->terminal, GHOSTTY_TERMINAL_DATA_ROWS, &rows) != GHOSTTY_SUCCESS ||
        cols == 0 || rows == 0) {
        return TV_ENGINE_ERROR;
    }
    GhosttyGridRef first = {0}, last = {0};
    GhosttyPoint first_point = {
        .tag = GHOSTTY_POINT_TAG_ACTIVE,
        .value = { .coordinate = { .x = 0, .y = 0 } },
    };
    GhosttyPoint last_point = {
        .tag = GHOSTTY_POINT_TAG_ACTIVE,
        .value = { .coordinate = { .x = (uint16_t)(cols - 1), .y = (uint32_t)(rows - 1) } },
    };
    if (ghostty_terminal_grid_ref(terminal->terminal, first_point, &first) != GHOSTTY_SUCCESS ||
        ghostty_terminal_grid_ref(terminal->terminal, last_point, &last) != GHOSTTY_SUCCESS) {
        return TV_ENGINE_ERROR;
    }
    GhosttySelection visible = { .start = first, .end = last, .rectangle = false };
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
    if (ghostty_terminal_get(terminal->terminal, GHOSTTY_TERMINAL_DATA_COLS, &cols) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(terminal->terminal, GHOSTTY_TERMINAL_DATA_ROWS, &rows) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(terminal->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_X, &cursor_x) != GHOSTTY_SUCCESS ||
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
    out[12] = (uint8_t)((screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE ? 1 : 0) |
                        (cursor_visible ? 2 : 0));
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
