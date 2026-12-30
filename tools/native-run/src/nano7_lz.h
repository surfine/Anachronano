/*
 * nano7_lz.h -- RAM images of the save states, packed fast.
 *
 * gzip -1 took 5.9 s to pack the 64 MB of guest DRAM on the touch 4 and
 * 1.3 s to unpack it; two thirds of the pages are zero.  This file format
 * leaves zero pages out (not written, and not touched on load, so they take
 * no memory in a fresh process) and packs the rest in 64 KB blocks in the
 * LZ4 block format (github.com/lz4/lz4/blob/dev/doc/lz4_Block_format.md).
 *
 *   "N7LZ0001", u32 length of the image
 *   per 64 KB: u32 zero pages (bit n = page n) | N7LZ_STORED,
 *              u32 bytes that follow, the other pages packed (or stored)
 *   u32, u32: sums of every word before them (a short last word: 0-padded)
 *
 * Little-endian; test: tools/native-run/lztest.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_LZ_H
#define NANO7_LZ_H
#include <stdint.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
#include <arm_neon.h>
#endif

#define N7LZ_MAGIC      "N7LZ0001"
#define N7LZ_BLK        65536u
#define N7LZ_PAGE       4096u
#define N7LZ_STORED     (1u << 31)
#define N7LZ_MAX        (N7LZ_BLK + N7LZ_BLK / 255 + 16)
#define N7LZ_HASH       12

static inline uint32_t n7lz_r32(const uint8_t *p)
{
    uint32_t v;

    memcpy(&v, p, 4);
    return v;
}

static inline uint32_t n7lz_h(uint32_t v)
{
    return (v * 2654435761u) >> (32 - N7LZ_HASH);
}

static inline uint8_t *n7lz_len(uint8_t *o, uint32_t n)
{
    for (; n >= 255; n -= 255) {
        *o++ = 255;
    }
    *o++ = n;
    return o;
}

/* n (at most N7LZ_BLK) bytes of in to out (N7LZ_MAX bytes); packed size */
static uint32_t n7lz_pack(const uint8_t *in, uint32_t n, uint8_t *out)
{
    static uint16_t ht[1 << N7LZ_HASH];
    const uint8_t *ip = in, *anchor = in, *end = in + n;
    uint8_t *o = out;
    uint32_t lit;

    if (n >= 13) {
        const uint8_t *mlim = end - 12;     /* no match starts after this */

        memset(ht, 0, sizeof(ht));
        ip++;
        while (ip < mlim) {
            uint32_t v, ml, skip = 1u << 6;
            const uint8_t *m, *p, *q;
            uint8_t *tok;

            for (;;) {
                uint32_t h;

                v = n7lz_r32(ip);
                h = n7lz_h(v);
                m = in + ht[h];
                ht[h] = ip - in;
                if (n7lz_r32(m) == v && m < ip) {
                    break;
                }
                ip += skip++ >> 6;      /* faster through data that won't */
                if (ip >= mlim) {
                    goto tail;
                }
            }
            while (ip > anchor && m > in && ip[-1] == m[-1]) {
                ip--;
                m--;
            }
            p = ip + 4;
            q = m + 4;
            while (p < end - 5) {
                uint32_t x;

                if (p + 4 > end - 5) {
                    if (*p != *q) {
                        break;
                    }
                    p++;
                    q++;
                    continue;
                }
                x = n7lz_r32(p) ^ n7lz_r32(q);
                if (x) {
                    p += __builtin_ctz(x) >> 3;
                    break;
                }
                p += 4;
                q += 4;
            }
            lit = ip - anchor;
            ml = p - ip - 4;
            tok = o++;
            *tok = (lit < 15 ? lit : 15) << 4 | (ml < 15 ? ml : 15);
            if (lit >= 15) {
                o = n7lz_len(o, lit - 15);
            }
            memcpy(o, anchor, lit);
            o += lit;
            *o++ = (ip - m) & 0xff;
            *o++ = (ip - m) >> 8;
            if (ml >= 15) {
                o = n7lz_len(o, ml - 15);
            }
            ip = anchor = p;
            if (ip < mlim) {
                ht[n7lz_h(n7lz_r32(ip - 2))] = ip - 2 - in;
            }
        }
    }
tail:
    lit = end - anchor;
    *o++ = (lit < 15 ? lit : 15) << 4;
    if (lit >= 15) {
        o = n7lz_len(o, lit - 15);
    }
    memcpy(o, anchor, lit);
    return o + lit - out;
}

static inline void n7lz_cp16(uint8_t *d, const uint8_t *s)
{
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
    vst1q_u8(d, vld1q_u8(s));
#else
    memcpy(d, s, 16);
#endif
}

/* exactly n bytes to out from the len bytes at in; false: damaged */
static bool n7lz_unpack(const uint8_t *in, uint32_t len, uint8_t *out,
                        uint32_t n)
{
    const uint8_t *ip = in, *iend = in + len, *m;
    uint8_t *o = out, *oend = out + n;

    for (;;) {
        uint32_t t, lit, ml, off, b;

        if (ip >= iend) {
            return false;
        }
        t = *ip++;
        lit = t >> 4;
        if (lit == 15) {
            do {
                if (ip >= iend) {
                    return false;
                }
                b = *ip++;
                lit += b;
            } while (b == 255);
        }
        if (lit > (uint32_t)(iend - ip) || lit > (uint32_t)(oend - o)) {
            return false;
        }
        if ((uint32_t)(iend - ip) >= lit + 16 &&
            (uint32_t)(oend - o) >= lit + 16) {
            uint32_t k = 0;

            do {
                n7lz_cp16(o + k, ip + k);
                k += 16;
            } while (k < lit);
        } else {
            memcpy(o, ip, lit);
        }
        ip += lit;
        o += lit;
        if (ip == iend) {
            return o == oend;
        }
        if (iend - ip < 2) {
            return false;
        }
        off = ip[0] | ip[1] << 8;
        ip += 2;
        ml = t & 15;
        if (ml == 15) {
            do {
                if (ip >= iend) {
                    return false;
                }
                b = *ip++;
                ml += b;
            } while (b == 255);
        }
        ml += 4;
        if (!off || off > (uint32_t)(o - out) || ml > (uint32_t)(oend - o)) {
            return false;
        }
        m = o - off;
        if (off >= 16 && (uint32_t)(oend - o) >= ml + 16) {
            uint32_t k = 0;

            do {
                n7lz_cp16(o + k, m + k);
                k += 16;
            } while (k < ml);
            o += ml;
        } else if (off == 1) {
            memset(o, *m, ml);
            o += ml;
        } else {
            for (; ml >= 4 && off >= 4; ml -= 4, o += 4, m += 4) {
                memcpy(o, m, 4);
            }
            while (ml--) {
                *o++ = *m++;
            }
        }
    }
}

static bool n7lz_zero(const uint8_t *p, uint32_t n)
{
    const uint32_t *w = (const uint32_t *)p;
    uint32_t i;

    for (i = 0; i + 32 <= n; i += 32, w += 8) {
        if (w[0] | w[1] | w[2] | w[3] | w[4] | w[5] | w[6] | w[7]) {
            return false;
        }
    }
    for (; i < n; i++) {
        if (p[i]) {
            return false;
        }
    }
    return true;
}

/* one char per host page of p: 0 = never touched, so zero.  NULL: unknown */
static char *n7lz_touched(const void *p, size_t len, uint32_t *shift)
{
    size_t hp = getpagesize();
    char *v;

    if ((uintptr_t)p & (hp - 1)) {
        return NULL;
    }
    v = malloc(len / hp + 1);
    if (v && mincore((void *)p, len, (void *)v) != 0) {
        free(v);
        v = NULL;
    }
    *shift = __builtin_ctz((unsigned)hp);
    return v;
}

typedef struct N7LzIo {
    int fd;
    uint8_t *buf;
    size_t at, have;            /* read: next byte / bytes in buf */
    uint32_t a, b;
    bool ok;
} N7LzIo;

#define N7LZ_IO         (1u << 20)

static void n7lz_sum(N7LzIo *io, const uint8_t *p, uint32_t n)
{
    uint32_t a = io->a, b = io->b, v;

    for (; n >= 4; n -= 4, p += 4) {
        a += n7lz_r32(p);
        b += a;
    }
    if (n) {
        v = 0;
        memcpy(&v, p, n);
        a += v;
        b += a;
    }
    io->a = a;
    io->b = b;
}

static void n7lz_flush(N7LzIo *io)
{
    size_t at = 0;

    while (io->ok && at < io->at) {
        ssize_t k = write(io->fd, io->buf + at, io->at - at);

        if (k > 0) {
            at += k;
        } else if (k == 0 || errno != EINTR) {
            io->ok = false;
        }
    }
    io->at = 0;
}

static void n7lz_put(N7LzIo *io, const void *p, uint32_t n)
{
    n7lz_sum(io, p, n);
    memcpy(io->buf + io->at, p, n);
    io->at += n;
    if (io->at > N7LZ_IO) {
        n7lz_flush(io);
    }
}

/* the next n bytes (at most N7LZ_MAX), or NULL at the end of the file */
static const uint8_t *n7lz_get(N7LzIo *io, uint32_t n)
{
    const uint8_t *p;

    if (io->have - io->at < n) {
        memmove(io->buf, io->buf + io->at, io->have - io->at);
        io->have -= io->at;
        io->at = 0;
        while (io->have < n) {
            ssize_t k = read(io->fd, io->buf + io->have, N7LZ_IO);

            if (k > 0) {
                io->have += k;
            } else if (k == 0 || errno != EINTR) {
                return NULL;
            }
        }
    }
    p = io->buf + io->at;
    io->at += n;
    return p;
}

/* asked before each block of a save; true gives it up */
static bool (*n7lz_stop)(void);

static bool n7lz_save(const char *path, const void *mem, size_t len)
{
    const uint8_t *p = mem;
    N7LzIo io = { .fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644),
                  .ok = true };
    uint8_t *gather = malloc(N7LZ_BLK), *pack = malloc(N7LZ_MAX);
    uint32_t w, sh = 0;
    char *seen = n7lz_touched(mem, len, &sh);
    size_t at;

    io.buf = malloc(N7LZ_IO + 2 * N7LZ_MAX);
    if (io.fd < 0 || !gather || !pack || !io.buf || len > UINT32_MAX) {
        io.ok = false;
    } else {
        n7lz_put(&io, N7LZ_MAGIC, 8);
        w = len;
        n7lz_put(&io, &w, 4);
    }
    for (at = 0; io.ok && at < len; at += N7LZ_BLK) {
        uint32_t n = len - at < N7LZ_BLK ? len - at : N7LZ_BLK, i, k = 0;
        uint32_t h[2] = { 0, 0 };
        const uint8_t *src = p + at;

        if (n7lz_stop && n7lz_stop()) {
            io.ok = false;
            break;
        }
        for (i = 0; i < n; i += N7LZ_PAGE) {
            uint32_t m = n - i < N7LZ_PAGE ? n - i : N7LZ_PAGE;

            if ((seen && !seen[(at + i) >> sh]) || n7lz_zero(src + i, m)) {
                h[0] |= 1u << (i / N7LZ_PAGE);
            } else {
                k += m;
            }
        }
        if (h[0] && k) {
            for (i = k = 0; i < n; i += N7LZ_PAGE) {
                uint32_t m = n - i < N7LZ_PAGE ? n - i : N7LZ_PAGE;

                if (!(h[0] >> (i / N7LZ_PAGE) & 1)) {
                    memcpy(gather + k, src + i, m);
                    k += m;
                }
            }
            src = gather;
        }
        if (k) {
            h[1] = n7lz_pack(src, k, pack);
            if (h[1] >= k) {
                h[0] |= N7LZ_STORED;
                h[1] = k;
            }
        }
        n7lz_put(&io, h, 8);
        if (k) {
            n7lz_put(&io, h[0] & N7LZ_STORED ? src : pack, h[1]);
        }
    }
    if (io.ok) {
        uint32_t s[2] = { io.a, io.b };

        n7lz_put(&io, s, 8);
        n7lz_flush(&io);
    }
    if (io.fd >= 0 && close(io.fd) != 0) {
        io.ok = false;
    }
    free(io.buf);
    free(gather);
    free(pack);
    free(seen);
    return io.ok;
}

/* 1: loaded, 0: a damaged file or one of another length, -1: not this
 * format (mem untouched) */
static int n7lz_load(const char *path, void *mem, size_t len)
{
    uint8_t *p = mem, *tmp = malloc(N7LZ_BLK);
    N7LzIo io = { .fd = open(path, O_RDONLY), .ok = true };
    uint32_t sh = 0, s[2];
    const uint8_t *q;
    char *seen = NULL;
    int ret = -1;
    size_t at;

    io.buf = malloc(N7LZ_IO + 2 * N7LZ_MAX);
    if (io.fd < 0 || !tmp || !io.buf || !(q = n7lz_get(&io, 12)) ||
        memcmp(q, N7LZ_MAGIC, 8)) {
        goto out;
    }
    ret = 0;
    if (n7lz_r32(q + 8) != len) {
        goto out;
    }
    n7lz_sum(&io, q, 8);
    n7lz_sum(&io, q + 8, 4);
    seen = n7lz_touched(mem, len, &sh);
    for (at = 0; at < len; at += N7LZ_BLK) {
        uint32_t n = len - at < N7LZ_BLK ? len - at : N7LZ_BLK, i, k = 0;
        uint32_t zero, size;
        uint8_t *to = p + at;

        q = n7lz_get(&io, 8);
        if (!q) {
            goto out;
        }
        n7lz_sum(&io, q, 8);
        zero = n7lz_r32(q);
        size = n7lz_r32(q + 4);
        for (i = 0; i < n; i += N7LZ_PAGE) {
            uint32_t m = n - i < N7LZ_PAGE ? n - i : N7LZ_PAGE;

            if (!(zero >> (i / N7LZ_PAGE) & 1)) {
                k += m;
            } else if ((!seen || seen[(at + i) >> sh]) &&
                       !n7lz_zero(to + i, m)) {
                memset(to + i, 0, m);
            }
        }
        if (size > N7LZ_MAX || !size != !k) {
            goto out;
        }
        if (!k) {
            continue;
        }
        q = n7lz_get(&io, size);
        if (!q) {
            goto out;
        }
        n7lz_sum(&io, q, size);
        if (k < n) {
            to = tmp;
        }
        if (zero & N7LZ_STORED) {
            if (size != k) {
                goto out;
            }
            memcpy(to, q, k);
        } else if (!n7lz_unpack(q, size, to, k)) {
            goto out;
        }
        for (i = k = 0; to == tmp && i < n; i += N7LZ_PAGE) {
            uint32_t m = n - i < N7LZ_PAGE ? n - i : N7LZ_PAGE;

            if (!(zero >> (i / N7LZ_PAGE) & 1)) {
                memcpy(p + at + i, tmp + k, m);
                k += m;
            }
        }
    }
    s[0] = io.a;
    s[1] = io.b;
    q = n7lz_get(&io, 8);
    ret = q && !memcmp(q, s, 8) && !n7lz_get(&io, 1);
out:
    if (io.fd >= 0) {
        close(io.fd);
    }
    free(io.buf);
    free(tmp);
    free(seen);
    return ret;
}
#endif
