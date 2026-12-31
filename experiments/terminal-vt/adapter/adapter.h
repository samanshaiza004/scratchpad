#ifndef SCRATCHPAD_TERMINAL_VT_ADAPTER_H
#define SCRATCHPAD_TERMINAL_VT_ADAPTER_H

#include <stddef.h>
#include <stdint.h>

typedef struct TVTerminal TVTerminal;
typedef struct TVCaliber TVCaliber;

enum {
    TV_OK = 0,
    TV_INVALID = 1,
    TV_BUFFER_TOO_SMALL = 2,
    TV_ENGINE_ERROR = 3,
    TV_NOT_FOUND = 4,
};

int tv_terminal_new(TVTerminal **out, uint16_t cols, uint16_t rows);
void tv_terminal_free(TVTerminal *terminal);
int tv_terminal_write(TVTerminal *terminal, const uint8_t *bytes, size_t len);
int tv_terminal_resize(TVTerminal *terminal, uint16_t cols, uint16_t rows);
int tv_terminal_resize_cells(TVTerminal *terminal, uint16_t cols, uint16_t rows,
                             uint16_t cell_width_px, uint16_t cell_height_px);
/* Sets the colours a program gets when it does not choose its own. foreground,
 * background and cursor are three sRGB bytes each; ansi is the sixteen named
 * colours, 48 bytes. Indexes 16 to 255 keep their standard values. */
int tv_terminal_set_colors(TVTerminal *terminal, const uint8_t *foreground,
                           const uint8_t *background, const uint8_t *cursor,
                           const uint8_t *ansi);
int tv_terminal_snapshot(TVTerminal *terminal, uint8_t *out, size_t cap, size_t *len);
int tv_terminal_snapshot_styled(TVTerminal *terminal, uint8_t *out, size_t cap, size_t *len);
int tv_terminal_memory_bytes(TVTerminal *terminal, uint64_t *out);

int tv_caliber_new(TVCaliber **out);
int tv_caliber_new_bounded(TVCaliber **out, size_t max_publication_bytes);
void tv_caliber_free(TVCaliber *caliber);
int tv_caliber_publish_state(TVCaliber *caliber,
                             uint32_t schema,
                             const uint8_t *input,
                             size_t input_len,
                             uint64_t *revision);
int tv_caliber_read_latest_state(TVCaliber *caliber,
                                 uint32_t schema,
                                 uint8_t *output,
                                 size_t output_cap,
                                 size_t *output_len,
                                 uint64_t *revision);
int tv_caliber_round_trip(TVCaliber *caliber,
                          const uint8_t *input,
                          size_t input_len,
                          uint8_t *output,
                          size_t output_cap,
                          size_t *output_len,
                          uint64_t *revision,
                          size_t *copied_bytes);
int tv_caliber_wake_sequence(TVCaliber *caliber, uint64_t *out);
int tv_caliber_idle_wakes(TVCaliber *caliber, uint32_t milliseconds, uint64_t *delta);
int tv_process_stats(uint64_t *user_ns, uint64_t *system_ns, uint64_t *peak_rss_bytes);

#endif
