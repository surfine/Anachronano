// SPDX-License-Identifier: MIT
#ifndef NANO6_AUDIO_H
#define NANO6_AUDIO_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct Nano6Audio Nano6Audio;

typedef struct Nano6AudioStats {
    bool ring_mapped;
    bool queue_running;
    uint32_t rate;
    uint32_t ring_wr;
    uint64_t callbacks;
    uint64_t frames_played;
    uint64_t nonzero_frames;
    int32_t peak;
    uint32_t underruns;
    uint32_t skips;
} Nano6AudioStats;

Nano6Audio *nano6_audio_create(const char *ring_path);
void nano6_audio_destroy(Nano6Audio *a);
void nano6_audio_poll(Nano6Audio *a);
void nano6_audio_set_muted(Nano6Audio *a, bool muted);
bool nano6_audio_is_muted(const Nano6Audio *a);
bool nano6_audio_is_playing(const Nano6Audio *a);
void nano6_audio_get_stats(const Nano6Audio *a, Nano6AudioStats *out);

/* Zero-copy shared framebuffer + live HUD telemetry reader (fb.shm). */
typedef struct Nano6FbReader Nano6FbReader;

typedef struct Nano6FbMeta {
    bool mapped;
    uint32_t seq;
    uint32_t flags;       /* bit0 backlight, bit1 paused, bit2 muted */
    uint32_t speed;       /* 0 paused, 1/2/4 */
    int32_t profile;      /* -1 GUEST, 0 STOCK, 1 SAFE, 2 MAX */
    float fps;
    float cpu_pct;
    float gpu_pct;
    float cpu_mhz;
    float gpu_mhz;
    float temp_c;
    uint32_t lcd_presents;
    uint32_t state_seq;
} Nano6FbMeta;

Nano6FbReader *nano6_fb_create(const char *shm_path);
void nano6_fb_destroy(Nano6FbReader *r);
/* Copies 240*240*4 BGRA bytes into dst_bgra when seq advances; always fills meta_out.
 * Returns true if new pixel data was copied into dst_bgra. */
bool nano6_fb_poll(Nano6FbReader *r, uint8_t *dst_bgra, Nano6FbMeta *meta_out);

#ifdef __cplusplus
}
#endif

#endif
