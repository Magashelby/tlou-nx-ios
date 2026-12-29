#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

int tlou_main(int count, char **arguments);

const char *host_image_file(void);
const char *host_edits_file(void);

void *ios_metal_layer(void);
void ios_set_metal_layer(void *layer);
void ios_metal_layer_size(uint32_t *width, uint32_t *height);

void ios_vsync_signal(void);
void ios_set_focused(bool focused);
void ios_audio_set_active(bool active);

void ios_touch_set_buttons(uint32_t mask);
void ios_touch_set_sticks(uint8_t lx, uint8_t ly, uint8_t rx, uint8_t ry);
void ios_touch_set_triggers(uint8_t l2, uint8_t r2);
void ios_controller_connected_callback(bool connected);

void ios_report_status(const char *message);

typedef struct {
    uint64_t flips;
    uint64_t gpu_busy_ns;
    uint64_t ram_mb;
    uint64_t ram_limit_mb;
    uint64_t draws;
} IOSPerfStats;

void ios_get_perf_stats(IOSPerfStats *out);

#ifdef __cplusplus
}
#endif
