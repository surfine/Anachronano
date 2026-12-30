// SPDX-License-Identifier: MIT
/* Minimal spec-compliant 44.1 kHz stereo silent AAC-LC M4A writer.
 * Used for Apple Music DRM/iCloud proxy tracks: Pixo OS decodes silence at
 * exact 1.0x duration while iOS systemMusicPlayer plays the real audio. */
#ifndef NANO_SILENT_M4A_H
#define NANO_SILENT_M4A_H

#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static inline void sm4a_put16(uint8_t *p, uint16_t v)
{
    p[0] = (uint8_t)(v >> 8);
    p[1] = (uint8_t)v;
}

static inline void sm4a_put32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}

typedef struct {
    uint8_t buf[1024];
    size_t len;
} Sm4aBuf;

static inline size_t sm4a_begin(Sm4aBuf *b, const char tag[4])
{
    size_t pos = b->len;
    sm4a_put32(b->buf + pos, 0);
    memcpy(b->buf + pos + 4, tag, 4);
    b->len += 8;
    return pos;
}

static inline size_t sm4a_begin_full(Sm4aBuf *b, const char tag[4], uint8_t ver, uint32_t flags)
{
    size_t pos = sm4a_begin(b, tag);
    sm4a_put32(b->buf + b->len, ((uint32_t)ver << 24) | (flags & 0xffffffu));
    b->len += 4;
    return pos;
}

static inline void sm4a_end(Sm4aBuf *b, size_t pos)
{
    sm4a_put32(b->buf + pos, (uint32_t)(b->len - pos));
}

static inline void sm4a_u32(Sm4aBuf *b, uint32_t v)
{
    sm4a_put32(b->buf + b->len, v);
    b->len += 4;
}

static inline void sm4a_u16(Sm4aBuf *b, uint16_t v)
{
    sm4a_put16(b->buf + b->len, v);
    b->len += 2;
}

static inline void sm4a_zeros(Sm4aBuf *b, size_t n)
{
    memset(b->buf + b->len, 0, n);
    b->len += n;
}

static inline void sm4a_bytes(Sm4aBuf *b, const void *src, size_t n)
{
    memcpy(b->buf + b->len, src, n);
    b->len += n;
}

static inline int nano_write_silent_m4a(const char *path, uint64_t duration_ms)
{
    static const uint8_t kSilentFrame[6] = { 0x21, 0x10, 0x04, 0x60, 0x8c, 0x1c };
    static const uint8_t kEsds[27] = {
        0x03, 0x19, 0x00, 0x01, 0x00,
        0x04, 0x11, 0x40, 0x15, 0x00, 0x00, 0x06,
        0x00, 0x00, 0x08, 0x20, 0x00, 0x00, 0x08, 0x20,
        0x05, 0x02, 0x12, 0x10,
        0x06, 0x01, 0x02
    };
    static const uint32_t kMatrix[9] = {
        0x00010000u, 0, 0, 0, 0x00010000u, 0, 0, 0, 0x40000000u
    };
    const uint32_t rate = 44100;
    if (!path || !*path) return -1;
    if (duration_ms < 1000) duration_ms = 1000;
    if (duration_ms > 12ULL * 3600ULL * 1000ULL) duration_ms = 12ULL * 3600ULL * 1000ULL;

    uint64_t total_samples = (duration_ms * rate + 500) / 1000;
    uint32_t nframes = (uint32_t)((total_samples + 1023) / 1024);
    if (!nframes) nframes = 1;
    uint32_t dur_samples = nframes * 1024;
    uint32_t mdat_bytes = nframes * (uint32_t)sizeof(kSilentFrame);

    Sm4aBuf h;
    h.len = 0;

    /* ftyp */
    size_t ftyp = sm4a_begin(&h, "ftyp");
    sm4a_bytes(&h, "M4A ", 4);
    sm4a_u32(&h, 0);
    sm4a_bytes(&h, "M4A mp42isom", 12);
    sm4a_end(&h, ftyp);

    /* moov */
    size_t moov = sm4a_begin(&h, "moov");
    size_t mvhd = sm4a_begin_full(&h, "mvhd", 0, 0);
    sm4a_u32(&h, 0); sm4a_u32(&h, 0);
    sm4a_u32(&h, rate); sm4a_u32(&h, dur_samples);
    sm4a_u32(&h, 0x00010000u); sm4a_u16(&h, 0x0100u);
    sm4a_zeros(&h, 10);
    for (int i = 0; i < 9; i++) sm4a_u32(&h, kMatrix[i]);
    sm4a_zeros(&h, 24);
    sm4a_u32(&h, 2);
    sm4a_end(&h, mvhd);

    size_t trak = sm4a_begin(&h, "trak");
    size_t tkhd = sm4a_begin_full(&h, "tkhd", 0, 3);
    sm4a_u32(&h, 0); sm4a_u32(&h, 0);
    sm4a_u32(&h, 1); sm4a_u32(&h, 0); sm4a_u32(&h, dur_samples);
    sm4a_zeros(&h, 8);
    sm4a_u16(&h, 0); sm4a_u16(&h, 0); sm4a_u16(&h, 0x0100u); sm4a_u16(&h, 0);
    for (int i = 0; i < 9; i++) sm4a_u32(&h, kMatrix[i]);
    sm4a_u32(&h, 0); sm4a_u32(&h, 0);
    sm4a_end(&h, tkhd);

    size_t mdia = sm4a_begin(&h, "mdia");
    size_t mdhd = sm4a_begin_full(&h, "mdhd", 0, 0);
    sm4a_u32(&h, 0); sm4a_u32(&h, 0);
    sm4a_u32(&h, rate); sm4a_u32(&h, dur_samples);
    sm4a_u16(&h, 0x55c4u); sm4a_u16(&h, 0);
    sm4a_end(&h, mdhd);

    size_t hdlr = sm4a_begin_full(&h, "hdlr", 0, 0);
    sm4a_u32(&h, 0);
    sm4a_bytes(&h, "soun", 4);
    sm4a_zeros(&h, 12);
    sm4a_bytes(&h, "SoundHandler\0", 13);
    sm4a_end(&h, hdlr);

    size_t minf = sm4a_begin(&h, "minf");
    size_t smhd = sm4a_begin_full(&h, "smhd", 0, 0);
    sm4a_zeros(&h, 4);
    sm4a_end(&h, smhd);

    size_t dinf = sm4a_begin(&h, "dinf");
    size_t dref = sm4a_begin_full(&h, "dref", 0, 0);
    sm4a_u32(&h, 1);
    size_t urlb = sm4a_begin_full(&h, "url ", 0, 1);
    sm4a_end(&h, urlb);
    sm4a_end(&h, dref);
    sm4a_end(&h, dinf);

    size_t stbl = sm4a_begin(&h, "stbl");
    size_t stsd = sm4a_begin_full(&h, "stsd", 0, 0);
    sm4a_u32(&h, 1);
    size_t mp4a = sm4a_begin(&h, "mp4a");
    sm4a_zeros(&h, 6);
    sm4a_u16(&h, 1);
    sm4a_zeros(&h, 8);
    sm4a_u16(&h, 2); sm4a_u16(&h, 16);
    sm4a_zeros(&h, 4);
    sm4a_u32(&h, rate << 16);
    size_t esds = sm4a_begin_full(&h, "esds", 0, 0);
    sm4a_bytes(&h, kEsds, sizeof(kEsds));
    sm4a_end(&h, esds);
    sm4a_end(&h, mp4a);
    sm4a_end(&h, stsd);

    size_t stts = sm4a_begin_full(&h, "stts", 0, 0);
    sm4a_u32(&h, 1); sm4a_u32(&h, nframes); sm4a_u32(&h, 1024);
    sm4a_end(&h, stts);

    size_t stsc = sm4a_begin_full(&h, "stsc", 0, 0);
    sm4a_u32(&h, 1); sm4a_u32(&h, 1); sm4a_u32(&h, nframes); sm4a_u32(&h, 1);
    sm4a_end(&h, stsc);

    size_t stsz = sm4a_begin_full(&h, "stsz", 0, 0);
    sm4a_u32(&h, (uint32_t)sizeof(kSilentFrame)); sm4a_u32(&h, nframes);
    sm4a_end(&h, stsz);

    size_t stco = sm4a_begin_full(&h, "stco", 0, 0);
    sm4a_u32(&h, 1);
    size_t stco_off_pos = h.len;
    sm4a_u32(&h, 0);
    sm4a_end(&h, stco);

    sm4a_end(&h, stbl);
    sm4a_end(&h, minf);
    sm4a_end(&h, mdia);
    sm4a_end(&h, trak);
    sm4a_end(&h, moov);

    /* Patch mdat payload offset (right after ftyp + moov + 8-byte mdat header). */
    sm4a_put32(h.buf + stco_off_pos, (uint32_t)(h.len + 8));

    /* mdat header */
    sm4a_u32(&h, 8u + mdat_bytes);
    sm4a_bytes(&h, "mdat", 4);

    FILE *fp = fopen(path, "wb");
    if (!fp) return -1;
    int bad = fwrite(h.buf, 1, h.len, fp) != h.len;

    uint8_t chunk[6 * 512];
    for (size_t i = 0; i < 512; i++) memcpy(chunk + i * 6, kSilentFrame, 6);
    uint32_t left = nframes;
    while (!bad && left > 0) {
        uint32_t batch = left > 512 ? 512 : left;
        if (fwrite(chunk, 6, batch, fp) != batch) bad = 1;
        left -= batch;
    }
    if (fclose(fp) || bad) {
        unlink(path);
        return -1;
    }
    return 0;
}
#endif
