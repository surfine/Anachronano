// SPDX-License-Identifier: MIT
/*
 * nano6_audio.c -- Lock-free macOS CoreAudio (AudioQueue) consumer for QEMU's
 * Nano7AudioRing shared ring file (NANO6_AUDIO_OUT=file:<path>).
 *
 * Mirrors ios/audio.m's acquire/release ring discipline, latency clamping,
 * crossfade, and idle auto-stop, adapted for macOS desktop playback so short
 * system tones keep their opening attack and idle playback releases audio
 * hardware cleanly.
 */
#include "nano6_audio.h"

#include <AudioToolbox/AudioToolbox.h>
#include <CoreFoundation/CoreFoundation.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define NANO7_RING_MAGIC  0x4e374152u   /* "RA7N" */
#define NANO7_RING_BYTES  (256u * 1024u)

typedef struct Nano7AudioRing {
    uint32_t magic;
    uint32_t rate;
    uint32_t size;
    uint32_t gen;
    uint32_t wr;
    uint32_t want;
    uint32_t asks;
    uint8_t pad[36];
    uint8_t data[];
} Nano7AudioRing;

#define NBUF        4
#define BUF_FRAMES  512         /* 11.6 ms at 44.1 kHz */
#define LAT_MAX_MS  240
#define LAT_KEEP_MS 80
#define PRIME_MS    60
#define FADE_FRAMES 220         /* ~5 ms ramp/crossfade */
#define IDLE_SECS   3.5

struct Nano6Audio {
    char *path;
    const Nano7AudioRing *ring;
    size_t map_len;

    AudioQueueRef q;
    AudioQueueBufferRef bufs[NBUF];
    uint32_t qrate;

    /* Owned by AudioQueue thread while q != NULL; initialized on main thread
     * before AudioQueueStart. */
    uint32_t rd;
    uint32_t gen;
    int primed;
    int fade_in;
    int was_muted;

    /* Owned by main thread (nano6_audio_poll). */
    uint32_t last_wr;
    bool have_last_wr;
    double last_sound_time;
    bool active_sound;

    /* Cross-thread atomic flags and telemetry. */
    _Atomic int muted;
    _Atomic int rate_mismatch;
    _Atomic uint64_t callbacks;
    _Atomic uint64_t frames_played;
    _Atomic uint64_t nonzero_frames;
    _Atomic int32_t peak;
    _Atomic uint32_t underruns;
    _Atomic uint32_t skips;
};

static uint32_t ms_bytes(uint32_t rate, uint32_t ms)
{
    return (uint32_t)(((uint64_t)rate * 4u * ms) / 1000u) & ~3u;
}

static inline int16_t ring_word(const Nano7AudioRing *r, uint32_t pos)
{
    int16_t v;
    memcpy(&v, r->data + (pos & (NANO7_RING_BYTES - 1u)), sizeof(v));
    return v;
}

static void map_ring(Nano6Audio *a)
{
    struct stat st;
    size_t need = sizeof(Nano7AudioRing) + NANO7_RING_BYTES;
    int fd;
    void *p;

    if (a->ring || !a->path || !a->path[0]) {
        return;
    }
    fd = open(a->path, O_RDONLY);
    if (fd < 0) {
        return;
    }
    if (fstat(fd, &st) != 0 || (size_t)st.st_size < need) {
        close(fd);
        return;
    }
    p = mmap(NULL, need, PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) {
        return;
    }
    a->ring = (const Nano7AudioRing *)p;
    a->map_len = need;
}

static void fill_callback(void *ud, AudioQueueRef q, AudioQueueBufferRef b)
{
    Nano6Audio *a = (Nano6Audio *)ud;
    const Nano7AudioRing *r = a->ring;
    uint8_t *out = (uint8_t *)b->mAudioData;
    uint32_t need = b->mAudioDataBytesCapacity & ~3u;
    uint32_t n = 0;
    int muted = atomic_load_explicit(&a->muted, memory_order_relaxed);

    atomic_fetch_add_explicit(&a->callbacks, 1, memory_order_relaxed);

    if (r && __atomic_load_n(&r->magic, __ATOMIC_ACQUIRE) == NANO7_RING_MAGIC) {
        uint32_t rate = __atomic_load_n(&r->rate, __ATOMIC_RELAXED);
        uint32_t gen = __atomic_load_n(&r->gen, __ATOMIC_ACQUIRE);
        uint32_t wr = __atomic_load_n(&r->wr, __ATOMIC_ACQUIRE);

        if (rate && rate != a->qrate) {
            atomic_store_explicit(&a->rate_mismatch, 1, memory_order_relaxed);
        } else {
            uint32_t avail;

            if (gen != a->gen) {
                a->gen = gen;
                a->rd = wr & ~3u;
                a->primed = 0;
                a->fade_in = 1;
            }
            avail = (wr - a->rd) & ~3u;
            if (avail > ms_bytes(a->qrate, LAT_MAX_MS)) {
                uint32_t new_rd = (wr - ms_bytes(a->qrate, LAT_KEEP_MS)) & ~3u;
                atomic_fetch_add_explicit(&a->skips, 1, memory_order_relaxed);

                if (a->primed && !muted) {
                    uint32_t ff = FADE_FRAMES;
                    uint32_t gap = (new_rd - a->rd) / 4u;
                    if (ff > gap) {
                        ff = gap;
                    }
                    if (ff > need / 4u) {
                        ff = need / 4u;
                    }
                    for (uint32_t i = 0; i < ff; i++) {
                        int32_t ko = (int32_t)(ff - 1u - i);
                        int32_t kn = (int32_t)(i + 1u);
                        uint32_t op = a->rd + i * 4u;
                        uint32_t np = new_rd + i * 4u;
                        int16_t *o = (int16_t *)(out + i * 4u);
                        o[0] = (int16_t)((ring_word(r, op) * ko +
                                          ring_word(r, np) * kn) / (int32_t)ff);
                        o[1] = (int16_t)((ring_word(r, op + 2u) * ko +
                                          ring_word(r, np + 2u) * kn) / (int32_t)ff);
                    }
                    n = ff * 4u;
                    a->fade_in = 0;
                }
                a->rd = (new_rd + n) & ~3u;
                avail = (wr - a->rd) & ~3u;
            }

            if (!a->primed && avail >= ms_bytes(a->qrate, PRIME_MS)) {
                a->primed = 1;
                a->fade_in = 1;
            }

            if (a->primed) {
                uint32_t take = avail < (need - n) ? avail : (need - n);
                if (take) {
                    if (!muted) {
                        uint32_t off = a->rd & (NANO7_RING_BYTES - 1u);
                        uint32_t first = NANO7_RING_BYTES - off;
                        if (first > take) {
                            first = take;
                        }
                        memcpy(out + n, r->data + off, first);
                        if (take > first) {
                            memcpy(out + n + first, r->data, take - first);
                        }
                    }
                    a->rd += take;
                    n += take;
                }
                if (n < need) {
                    a->primed = 0;
                    atomic_fetch_add_explicit(&a->underruns, 1,
                                              memory_order_relaxed);
                }
            }
        }
    }

    if (muted) {
        memset(out, 0, need);
        a->was_muted = 1;
        a->fade_in = 1;
    } else {
        if (n < need) {
            memset(out + n, 0, need - n);
        }
        if ((a->fade_in || a->was_muted) && n > 0) {
            uint32_t frames = n / 4u;
            uint32_t ff = FADE_FRAMES < frames ? FADE_FRAMES : frames;
            int16_t *o = (int16_t *)out;
            for (uint32_t j = 0; j < ff; j++) {
                int32_t k = (int32_t)(j + 1u) * 256 / (int32_t)ff;
                o[2u * j] = (int16_t)(((int32_t)o[2u * j] * k) >> 8);
                o[2u * j + 1u] = (int16_t)(((int32_t)o[2u * j + 1u] * k) >> 8);
            }
            a->fade_in = 0;
            a->was_muted = 0;
        }
        if (n < need) {
            if (n > 0) {
                uint32_t frames = n / 4u;
                uint32_t ff = FADE_FRAMES < frames ? FADE_FRAMES : frames;
                int16_t *o = (int16_t *)out;
                for (uint32_t j = 0; j < ff; j++) {
                    int32_t k = (int32_t)(ff - 1u - j) * 256 / (int32_t)ff;
                    uint32_t pos = (frames - ff + j) * 2u;
                    o[pos] = (int16_t)(((int32_t)o[pos] * k) >> 8);
                    o[pos + 1u] = (int16_t)(((int32_t)o[pos + 1u] * k) >> 8);
                }
            }
            a->fade_in = 1;
        }

        /* Update playback telemetry. */
        uint32_t frames = need / 4u;
        const int16_t *o = (const int16_t *)out;
        uint64_t nz = 0;
        int32_t local_peak = atomic_load_explicit(&a->peak, memory_order_relaxed);
        for (uint32_t i = 0; i < frames; i++) {
            int32_t l = o[2u * i];
            int32_t rr = o[2u * i + 1u];
            if (l || rr) {
                nz++;
                int32_t al = l < 0 ? -l : l;
                int32_t ar = rr < 0 ? -rr : rr;
                if (al > local_peak) local_peak = al;
                if (ar > local_peak) local_peak = ar;
            }
        }
        atomic_fetch_add_explicit(&a->frames_played, frames, memory_order_relaxed);
        if (nz) {
            atomic_fetch_add_explicit(&a->nonzero_frames, nz, memory_order_relaxed);
            atomic_store_explicit(&a->peak, local_peak, memory_order_relaxed);
        }
    }

    b->mAudioDataByteSize = need;
    AudioQueueEnqueueBuffer(q, b, 0, NULL);
}

static void stop_queue(Nano6Audio *a)
{
    if (!a->q) {
        return;
    }
    AudioQueueStop(a->q, true);
    for (int i = 0; i < NBUF; i++) {
        if (a->bufs[i]) {
            AudioQueueFreeBuffer(a->q, a->bufs[i]);
            a->bufs[i] = NULL;
        }
    }
    AudioQueueDispose(a->q, true);
    a->q = NULL;
    a->qrate = 0;
}

static bool start_queue(Nano6Audio *a, uint32_t rate, uint32_t gen,
                        uint32_t start_rd, uint32_t avail)
{
    AudioStreamBasicDescription fmt;
    memset(&fmt, 0, sizeof(fmt));
    fmt.mSampleRate = (Float64)rate;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger |
                       kLinearPCMFormatFlagIsPacked;
    fmt.mChannelsPerFrame = 2;
    fmt.mBitsPerChannel = 16;
    fmt.mBytesPerFrame = 4;
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerPacket = 4;

    if (AudioQueueNewOutput(&fmt, fill_callback, a, NULL, NULL, 0, &a->q) != noErr) {
        a->q = NULL;
        return false;
    }
    a->qrate = rate;
    a->gen = gen;
    a->rd = start_rd & ~3u;
    a->primed = avail >= ms_bytes(rate, PRIME_MS) ? 1 : 0;
    a->fade_in = 1;
    a->was_muted = 0;
    atomic_store_explicit(&a->rate_mismatch, 0, memory_order_relaxed);

    for (int i = 0; i < NBUF; i++) {
        if (AudioQueueAllocateBuffer(a->q, BUF_FRAMES * 4u, &a->bufs[i]) != noErr) {
            stop_queue(a);
            return false;
        }
        a->bufs[i]->mAudioDataByteSize = BUF_FRAMES * 4u;
        memset(a->bufs[i]->mAudioData, 0, BUF_FRAMES * 4u);
        AudioQueueEnqueueBuffer(a->q, a->bufs[i], 0, NULL);
    }
    if (AudioQueueStart(a->q, NULL) != noErr) {
        stop_queue(a);
        return false;
    }
    return true;
}

static bool scan_nonzero(const Nano7AudioRing *r, uint32_t from, uint32_t to,
                         uint32_t *first_nz_out)
{
    uint32_t span = to - from;
    if (span == 0) {
        return false;
    }
    if (span > NANO7_RING_BYTES) {
        from = to - NANO7_RING_BYTES;
    }
    uint32_t pos = from & ~3u;
    uint32_t end = to & ~3u;
    while (pos != end) {
        uint32_t w;
        memcpy(&w, r->data + (pos & (NANO7_RING_BYTES - 1u)), sizeof(w));
        if (w != 0) {
            if (first_nz_out) {
                *first_nz_out = pos;
            }
            return true;
        }
        pos += 4u;
    }
    return false;
}

Nano6Audio *nano6_audio_create(const char *ring_path)
{
    Nano6Audio *a = (Nano6Audio *)calloc(1, sizeof(Nano6Audio));
    if (!a) {
        return NULL;
    }
    if (ring_path && ring_path[0]) {
        a->path = strdup(ring_path);
    }
    return a;
}

void nano6_audio_destroy(Nano6Audio *a)
{
    if (!a) {
        return;
    }
    stop_queue(a);
    if (a->ring) {
        munmap((void *)a->ring, a->map_len);
        a->ring = NULL;
    }
    free(a->path);
    free(a);
}

void nano6_audio_set_muted(Nano6Audio *a, bool muted)
{
    if (!a) {
        return;
    }
    atomic_store_explicit(&a->muted, muted ? 1 : 0, memory_order_relaxed);
    if (muted) {
        stop_queue(a);
        a->active_sound = false;
    }
}

bool nano6_audio_is_muted(const Nano6Audio *a)
{
    if (!a) {
        return false;
    }
    return atomic_load_explicit(&a->muted, memory_order_relaxed) != 0;
}

bool nano6_audio_is_playing(const Nano6Audio *a)
{
    return a && a->q != NULL && a->active_sound;
}

void nano6_audio_poll(Nano6Audio *a)
{
    if (!a) {
        return;
    }
    map_ring(a);
    const Nano7AudioRing *r = a->ring;
    if (!r) {
        return;
    }
    if (__atomic_load_n(&r->magic, __ATOMIC_ACQUIRE) != NANO7_RING_MAGIC) {
        return;
    }

    uint32_t wr = __atomic_load_n(&r->wr, __ATOMIC_ACQUIRE);
    uint32_t rate = __atomic_load_n(&r->rate, __ATOMIC_RELAXED);
    uint32_t gen = __atomic_load_n(&r->gen, __ATOMIC_ACQUIRE);
    if (!rate) {
        rate = 44100;
    }

    double now = CFAbsoluteTimeGetCurrent();
    if (!a->have_last_wr || (wr - a->last_wr) > NANO7_RING_BYTES) {
        a->last_wr = wr - (wr < ms_bytes(rate, LAT_KEEP_MS) ? wr : ms_bytes(rate, LAT_KEEP_MS));
        a->have_last_wr = true;
    }

    uint32_t first_nz = wr;
    bool has_sound = scan_nonzero(r, a->last_wr, wr, &first_nz);
    a->last_wr = wr;

    if (atomic_load_explicit(&a->muted, memory_order_relaxed)) {
        a->active_sound = false;
        stop_queue(a);
        return;
    }

    if (has_sound) {
        a->last_sound_time = now;
        a->active_sound = true;
        if (a->q && (a->qrate != rate ||
                     atomic_load_explicit(&a->rate_mismatch, memory_order_relaxed))) {
            stop_queue(a);
        }
        if (!a->q) {
            uint32_t max_back = ms_bytes(rate, LAT_KEEP_MS);
            uint32_t dist = wr - first_nz;
            uint32_t start_rd = dist > max_back ? (wr - max_back) : first_nz;
            start_rd &= ~3u;
            start_queue(a, rate, gen, start_rd, (wr - start_rd) & ~3u);
        }
    } else if (a->q) {
        if (now - a->last_sound_time > 0.6) {
            a->active_sound = false;
        }
        if (now - a->last_sound_time > IDLE_SECS) {
            stop_queue(a);
        }
    }
}

void nano6_audio_get_stats(const Nano6Audio *a, Nano6AudioStats *out)
{
    if (!out) {
        return;
    }
    memset(out, 0, sizeof(*out));
    if (!a) {
        return;
    }
    out->ring_mapped = a->ring != NULL;
    out->queue_running = a->q != NULL;
    if (a->ring) {
        out->rate = __atomic_load_n(&a->ring->rate, __ATOMIC_RELAXED);
        out->ring_wr = __atomic_load_n(&a->ring->wr, __ATOMIC_ACQUIRE);
    }
    out->callbacks = atomic_load_explicit(&a->callbacks, memory_order_relaxed);
    out->frames_played = atomic_load_explicit(&a->frames_played, memory_order_relaxed);
    out->nonzero_frames = atomic_load_explicit(&a->nonzero_frames, memory_order_relaxed);
    out->peak = atomic_load_explicit(&a->peak, memory_order_relaxed);
    out->underruns = atomic_load_explicit(&a->underruns, memory_order_relaxed);
    out->skips = atomic_load_explicit(&a->skips, memory_order_relaxed);
}

/* ---------------- Lock-free shared framebuffer reader (fb.shm) ---------------- */

#define NANO6_FBSHM_MAGIC 0x4E364642u
#define NANO6_FB_W        240u
#define NANO6_FB_H        240u
#define NANO6_FB_BYTES    (NANO6_FB_W * NANO6_FB_H * 4u)

typedef struct Nano6FbShmLayout {
    uint32_t magic;
    uint32_t version;
    uint32_t width;
    uint32_t height;
    uint32_t seq;
    uint32_t flags;
    uint32_t speed;
    int32_t  profile;
    float    fps;
    float    cpu_pct;
    float    gpu_pct;
    float    cpu_mhz;
    float    gpu_mhz;
    float    temp_c;
    uint32_t lcd_presents;
    uint32_t state_seq;
    uint32_t pixels[NANO6_FB_W * NANO6_FB_H];
} Nano6FbShmLayout;

_Static_assert(sizeof(Nano6FbShmLayout) == 64u + NANO6_FB_BYTES,
               "Nano6FbShmLayout ABI mismatch");

struct Nano6FbReader {
    char *path;
    const Nano6FbShmLayout *shm;
    size_t map_len;
    uint32_t last_seq;
    bool have_frame;
};

static void fb_try_map(Nano6FbReader *r)
{
    struct stat st;
    int fd;
    void *p;

    if (r->shm || !r->path || !r->path[0]) {
        return;
    }
    fd = open(r->path, O_RDONLY);
    if (fd < 0) {
        return;
    }
    if (fstat(fd, &st) != 0 || (size_t)st.st_size < sizeof(Nano6FbShmLayout)) {
        close(fd);
        return;
    }
    p = mmap(NULL, sizeof(Nano6FbShmLayout), PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) {
        return;
    }
    r->shm = (const Nano6FbShmLayout *)p;
    r->map_len = sizeof(Nano6FbShmLayout);
}

Nano6FbReader *nano6_fb_create(const char *shm_path)
{
    Nano6FbReader *r = (Nano6FbReader *)calloc(1, sizeof(Nano6FbReader));
    if (!r) {
        return NULL;
    }
    if (shm_path && shm_path[0]) {
        r->path = strdup(shm_path);
    }
    return r;
}

void nano6_fb_destroy(Nano6FbReader *r)
{
    if (!r) {
        return;
    }
    if (r->shm) {
        munmap((void *)r->shm, r->map_len);
        r->shm = NULL;
    }
    free(r->path);
    free(r);
}

bool nano6_fb_poll(Nano6FbReader *r, uint8_t *dst_bgra, Nano6FbMeta *meta_out)
{
    if (meta_out) {
        memset(meta_out, 0, sizeof(*meta_out));
        meta_out->profile = -1;
    }
    if (!r) {
        return false;
    }
    fb_try_map(r);
    const Nano6FbShmLayout *m = r->shm;
    if (!m || __atomic_load_n(&m->magic, __ATOMIC_ACQUIRE) != NANO6_FBSHM_MAGIC) {
        return false;
    }
    if (meta_out) {
        meta_out->mapped = true;
        meta_out->flags = __atomic_load_n(&m->flags, __ATOMIC_RELAXED);
        meta_out->speed = __atomic_load_n(&m->speed, __ATOMIC_RELAXED);
        meta_out->profile = __atomic_load_n(&m->profile, __ATOMIC_RELAXED);
        meta_out->fps = m->fps;
        meta_out->cpu_pct = m->cpu_pct;
        meta_out->gpu_pct = m->gpu_pct;
        meta_out->cpu_mhz = m->cpu_mhz;
        meta_out->gpu_mhz = m->gpu_mhz;
        meta_out->temp_c = m->temp_c;
        meta_out->lcd_presents = __atomic_load_n(&m->lcd_presents, __ATOMIC_RELAXED);
        meta_out->state_seq = __atomic_load_n(&m->state_seq, __ATOMIC_RELAXED);
    }

    uint32_t seq1 = __atomic_load_n(&m->seq, __ATOMIC_ACQUIRE);
    if (meta_out) {
        meta_out->seq = seq1;
    }
    if ((seq1 & 1u) != 0) {
        return false; /* writer in progress */
    }
    if (r->have_frame && seq1 == r->last_seq) {
        return false;
    }
    if (!dst_bgra) {
        return false;
    }
    for (int tries = 0; tries < 4; tries++) {
        seq1 = __atomic_load_n(&m->seq, __ATOMIC_ACQUIRE);
        if (seq1 & 1u) {
            continue;
        }
        memcpy(dst_bgra, m->pixels, NANO6_FB_BYTES);
        uint32_t seq2 = __atomic_load_n(&m->seq, __ATOMIC_ACQUIRE);
        if (seq1 == seq2) {
            r->last_seq = seq1;
            r->have_frame = true;
            if (meta_out) {
                meta_out->seq = seq1;
            }
            return true;
        }
    }
    return false;
}
