#include "adapter.h"

#include <caliber.h>

#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>

struct TVCaliber {
    const CaliberApiV1 *api;
    CaliberContext *context;
};

int tv_caliber_new(TVCaliber **out) {
	return tv_caliber_new_bounded(out, 16u * 1024u * 1024u);
}

int tv_caliber_new_bounded(TVCaliber **out, size_t max_publication_bytes) {
    if (out == NULL) return TV_INVALID;
    if (max_publication_bytes == 0) return TV_INVALID;
    *out = NULL;
    const CaliberApiV1 *api = caliber_get_api(CALIBER_ABI_VERSION_1);
    if (api == NULL || api->abi_version != CALIBER_ABI_VERSION_1 ||
        api->struct_size < sizeof(CaliberApiV1) || api->context_create == NULL ||
        api->context_destroy == NULL || api->context_publish_state == NULL ||
        api->context_read_latest_state == NULL || api->state_publication_release == NULL ||
        api->context_wake_sequence == NULL) {
        return TV_ENGINE_ERROR;
    }
    TVCaliber *result = calloc(1, sizeof(*result));
    if (result == NULL) return TV_ENGINE_ERROR;
    CaliberContextConfig config = {0};
    config.struct_size = (uint32_t)sizeof(config);
    config.max_publication_bytes = max_publication_bytes;
    config.max_resources = 8;
    if (api->context_create(&config, &result->context) != CALIBER_STATUS_OK) {
        free(result);
        return TV_ENGINE_ERROR;
    }
    result->api = api;
    *out = result;
    return TV_OK;
}

void tv_caliber_free(TVCaliber *caliber) {
    if (caliber == NULL) return;
    caliber->api->context_destroy(caliber->context);
    free(caliber);
}

int tv_caliber_publish_state(TVCaliber *caliber,
                             uint32_t schema,
                             const uint8_t *input,
                             size_t input_len,
                             uint64_t *revision) {
    if (caliber == NULL || revision == NULL || (input_len != 0 && input == NULL)) return TV_INVALID;
    *revision = 0;
    uint64_t next_revision = 0;
    CaliberStatus status = caliber->api->context_publish_state(
        caliber->context, schema, input, input_len, &next_revision);
    if (status == CALIBER_STATUS_LIMIT_EXCEEDED) return TV_BUFFER_TOO_SMALL;
    if (status != CALIBER_STATUS_OK) return TV_ENGINE_ERROR;
    *revision = next_revision;
    return TV_OK;
}

int tv_caliber_read_latest_state(TVCaliber *caliber,
                                 uint32_t schema,
                                 uint8_t *output,
                                 size_t output_cap,
                                 size_t *output_len,
                                 uint64_t *revision) {
    if (caliber == NULL || output_len == NULL || revision == NULL ||
        (output_cap != 0 && output == NULL)) return TV_INVALID;
    *output_len = 0;
    *revision = 0;
    CaliberStatePublication publication = {0};
    CaliberStatus status = caliber->api->context_read_latest_state(caliber->context, &publication);
    if (status == CALIBER_STATUS_NOT_FOUND) return TV_NOT_FOUND;
    if (status != CALIBER_STATUS_OK) return TV_ENGINE_ERROR;
    if (publication.schema != schema) {
        caliber->api->state_publication_release(&publication);
        return TV_ENGINE_ERROR;
    }
    *output_len = publication.len;
    if (output_cap < publication.len) {
        caliber->api->state_publication_release(&publication);
        return TV_BUFFER_TOO_SMALL;
    }
    if (publication.len != 0) memcpy(output, publication.data, publication.len);
    *revision = publication.revision;
    caliber->api->state_publication_release(&publication);
    return TV_OK;
}

int tv_caliber_round_trip(TVCaliber *caliber,
                          const uint8_t *input,
                          size_t input_len,
                          uint8_t *output,
                          size_t output_cap,
                          size_t *output_len,
                          uint64_t *revision,
                          size_t *copied_bytes) {
    if (caliber == NULL || output_len == NULL || revision == NULL || copied_bytes == NULL ||
        (input_len != 0 && input == NULL) || (output_cap != 0 && output == NULL)) return TV_INVALID;
    *output_len = 0;
    *copied_bytes = 0;
    uint64_t next_revision = 0;
    CaliberStatus status = caliber->api->context_publish_state(
        caliber->context, 1, input, input_len, &next_revision);
    if (status != CALIBER_STATUS_OK) return TV_ENGINE_ERROR;

    CaliberStatePublication publication = {0};
    status = caliber->api->context_read_latest_state(caliber->context, &publication);
    if (status != CALIBER_STATUS_OK) return TV_ENGINE_ERROR;
    if (publication.schema != 1 || publication.revision != next_revision || publication.len != input_len) {
        caliber->api->state_publication_release(&publication);
        return TV_ENGINE_ERROR;
    }
    *output_len = publication.len;
    if (output_cap < publication.len) {
        caliber->api->state_publication_release(&publication);
        return TV_BUFFER_TOO_SMALL;
    }
    if (publication.len != 0) memcpy(output, publication.data, publication.len);
    *copied_bytes = input_len + publication.len;
    *revision = publication.revision;
    caliber->api->state_publication_release(&publication);
    return TV_OK;
}

int tv_caliber_wake_sequence(TVCaliber *caliber, uint64_t *out) {
    if (caliber == NULL || out == NULL) return TV_INVALID;
    return caliber->api->context_wake_sequence(caliber->context, out) == CALIBER_STATUS_OK
        ? TV_OK : TV_ENGINE_ERROR;
}

int tv_caliber_idle_wakes(TVCaliber *caliber, uint32_t milliseconds, uint64_t *delta) {
    if (caliber == NULL || delta == NULL) return TV_INVALID;
    uint64_t before = 0, after = 0;
    if (tv_caliber_wake_sequence(caliber, &before) != TV_OK) return TV_ENGINE_ERROR;
    struct timespec delay = {
        .tv_sec = milliseconds / 1000,
        .tv_nsec = (long)(milliseconds % 1000) * 1000000L,
    };
    while (nanosleep(&delay, &delay) != 0 && errno == EINTR) {}
    if (tv_caliber_wake_sequence(caliber, &after) != TV_OK) return TV_ENGINE_ERROR;
    *delta = after - before;
    return TV_OK;
}

int tv_process_stats(uint64_t *user_ns, uint64_t *system_ns, uint64_t *peak_rss_bytes) {
    if (user_ns == NULL || system_ns == NULL || peak_rss_bytes == NULL) return TV_INVALID;
    struct rusage usage = {0};
    if (getrusage(RUSAGE_SELF, &usage) != 0) return TV_ENGINE_ERROR;
    *user_ns = (uint64_t)usage.ru_utime.tv_sec * 1000000000ull +
               (uint64_t)usage.ru_utime.tv_usec * 1000ull;
    *system_ns = (uint64_t)usage.ru_stime.tv_sec * 1000000000ull +
                 (uint64_t)usage.ru_stime.tv_usec * 1000ull;
#ifdef __APPLE__
    *peak_rss_bytes = (uint64_t)usage.ru_maxrss;
#else
    *peak_rss_bytes = (uint64_t)usage.ru_maxrss * 1024ull;
#endif
    return TV_OK;
}
