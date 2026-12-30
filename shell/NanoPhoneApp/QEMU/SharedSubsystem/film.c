/*
 * film.c -- can the nano play this video?
 *
 * It plays H.264 (Baseline, Main, High) up to 720 x 576 and level 3.1, and
 * iTunes gives it nothing else: with a picture of 1280 x 720 its OS finds no
 * room for it and restarts.  An iPod touch has films up to 1280 x 720.  Those
 * the nano takes for small ones.  Where the file says how large the picture is,
 * the nano is shown other numbers, in as many bytes: in the track's header
 * (tkhd), in the description of the samples (avc1, avcC) and in the sequence
 * parameter set there.  The decoder, which gets the right parameter set, makes
 * the pictures as small as the nano was told (videodec.c).
 *
 * DIR/films, read by nano7_vdec.c:
 *
 *   N7FILMS1
 *   film <file>\t<offset> <bytes> <offset> <bytes> ..     what the nano sees
 *   sets <the set it sees> <the right one> <width> <height>
 *   end
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include <fcntl.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "film.h"

#define WIDE    720
#define HIGH    576
#define BLOCKS  3600            /* of 16 x 16: 1280 x 720 */
#define SET     256             /* bytes, a parameter set */

/* ------------------------------------------------------- the parameter set */

typedef struct Bits {
    uint8_t b[SET + 8];
    unsigned n, at;             /* bits */
    bool bad;
} Bits;

static unsigned get(Bits *b, unsigned n)
{
    unsigned v = 0;

    for (; n--; b->at++) {
        if (b->at >= b->n) {
            b->bad = true;
            return 0;
        }
        v = v << 1 | (b->b[b->at / 8] >> (7 - b->at % 8) & 1);
    }
    return v;
}

static unsigned get_ue(Bits *b)
{
    unsigned z = 0;

    while (!get(b, 1)) {
        if (b->bad || ++z > 20) {
            b->bad = true;
            return 0;
        }
    }
    return (1u << z) - 1 + get(b, z);
}

static void put(Bits *b, unsigned v, unsigned n)
{
    for (; n--; b->n++) {
        if (b->n >= SET * 8) {
            b->bad = true;
            return;
        }
        b->b[b->n / 8] |= (v >> n & 1) << (7 - b->n % 8);
    }
}

static void put_ue(Bits *b, unsigned v)
{
    unsigned z = 0;

    while ((v + 1) >> (z + 1)) {
        z++;
    }
    put(b, v + 1, 2 * z + 1);
}

typedef struct Set {
    Bits in;                    /* without the 3 of 0 0 3 */
    unsigned size, high;        /* where the size begins and ends */
    unsigned time;              /* where it says how long a picture stays */
    unsigned wide, tall;        /* blocks of 16 */
    unsigned cut[4];            /* left, right, top, bottom: pairs of points */
    bool whole, direct;         /* pictures, not fields */
} Set;

static bool set_read(Set *s, const uint8_t *nal, unsigned len)
{
    Bits *b = &s->in;
    unsigned profile, n;

    memset(s, 0, sizeof(*s));
    if (len < 5 || len > SET || (nal[0] & 31) != 7) {
        return false;
    }
    for (unsigned i = 0, zeros = 0; i < len; i++) {
        if (zeros >= 2 && nal[i] == 3) {
            zeros = 0;
            continue;
        }
        zeros = nal[i] ? 0 : zeros + 1;
        b->b[b->n / 8] = nal[i];
        b->n += 8;
    }
    b->at = 8;
    profile = get(b, 8);
    get(b, 16);
    get_ue(b);
    if (profile == 100) {
        if (get_ue(b) != 1 || get_ue(b) || get_ue(b)) {
            return false;                       /* not 4:2:0, 8 bits */
        }
        get(b, 1);
        if (get(b, 1)) {                        /* scaling lists */
            for (unsigned i = 0; i < 8; i++) {
                int last = 8, next = 8;

                for (unsigned k = 0, on = get(b, 1); on && k < (i < 6 ? 16 : 64);
                     k++) {
                    if (next) {
                        n = get_ue(b);
                        next = (last + (n & 1 ? (int)(n + 1) / 2
                                              : -(int)(n / 2)) + 256) % 256;
                    }
                    last = next ? next : last;
                }
            }
        }
    } else if (profile != 66 && profile != 77) {
        return false;
    }
    get_ue(b);
    n = get_ue(b);                              /* the order of the pictures */
    if (n == 0) {
        get_ue(b);
    } else if (n == 1) {
        get(b, 1);
        get_ue(b);
        get_ue(b);
        for (n = get_ue(b); n && !b->bad; n--) {
            get_ue(b);
        }
    }
    get_ue(b);
    get(b, 1);
    s->size = b->at;
    s->wide = get_ue(b) + 1;
    s->tall = get_ue(b) + 1;
    s->whole = get(b, 1);
    if (!s->whole) {
        get(b, 1);
    }
    s->direct = get(b, 1);
    if (get(b, 1)) {
        for (int i = 0; i < 4; i++) {
            s->cut[i] = get_ue(b);
        }
    }
    s->high = b->at;
    if (get(b, 1)) {                            /* more about the film */
        if (get(b, 1) && get(b, 8) == 255) {
            get(b, 32);
        }
        if (get(b, 1)) {
            get(b, 1);
        }
        if (get(b, 1)) {
            get(b, 4);
            get(b, get(b, 1) ? 24 : 0);
        }
        if (get(b, 1)) {
            get_ue(b);
            get_ue(b);
        }
        s->time = b->at;
        if (!get(b, 1)) {
            s->time = 0;
        }
    }
    while (b->n > b->at && !(b->b[(b->n - 1) / 8] >> (7 - (b->n - 1) % 8) & 1)) {
        b->n--;
    }
    return !b->bad && b->n > b->at && s->wide <= 1024 && s->tall <= 1024;
}

/* The same with another size and level 3.0, in as many bytes; mark: 0..3, in
 * two bits that nobody looks at.  If it gets too long, because there are more
 * places for a 3 now: without the time, which the file has, too. */
static bool set_try(const Set *s, unsigned w, unsigned h, unsigned mark,
                    bool time, uint8_t *to, unsigned len)
{
    Bits in = s->in, out = { .n = 0 };
    unsigned n = 0, zeros = 0;

    in.at = 0;
    put(&out, get(&in, 16), 16);
    put(&out, get(&in, 8) | mark, 8);
    get(&in, 8);
    put(&out, 30, 8);
    while (in.at < s->size) {
        put(&out, get(&in, 1), 1);
    }
    put_ue(&out, w / 16 - 1);
    put_ue(&out, h / 16 - 1);
    put(&out, 1, 1);
    put(&out, s->direct, 1);
    put(&out, 0, 1);                            /* nothing cut off */
    in.at = s->high;
    while (in.at < in.n) {                      /* the last is the end's 1 */
        if (in.at == s->time && !time) {
            in.at += 1 + 32 + 32 + 1;
            put(&out, 0, 1);
        } else {
            put(&out, get(&in, 1), 1);
        }
    }
    if (in.bad || out.bad) {
        return false;
    }
    memset(to, 0, len);
    for (unsigned i = 0; i < (out.n + 7) / 8; i++) {
        if (zeros >= 2 && out.b[i] <= 3) {
            if (n == len) {
                return false;
            }
            to[n++] = 3;
            zeros = 0;
        }
        if (n == len) {
            return false;
        }
        zeros = out.b[i] ? 0 : zeros + 1;
        to[n++] = out.b[i];
    }
    return true;
}

static bool set_small(const Set *s, unsigned w, unsigned h, unsigned mark,
                      uint8_t *to, unsigned len)
{
    return set_try(s, w, h, mark, true, to, len) ||
           (s->time && set_try(s, w, h, mark, false, to, len));
}

/* A size in whole blocks and of the film's form, no smaller than the nano's
 * panel (432 x 240) needs, which an upright film cannot have. */
static void size_small(unsigned w, unsigned h, unsigned *sw, unsigned *sh)
{
    double best = 1e9;

    for (unsigned a = 16; a <= WIDE && a <= w; a += 16) {
        for (unsigned b = 16; b <= HIGH && b <= h; b += 16) {
            double off = fabs(log((double)a * h / ((double)b * w)));

            off = (off < .005 ? 0 : off) + 1e-9 * a * b;
            if ((a >= 512 || b >= (w < h ? 512 : 288)) && off < best) {
                best = off;
                *sw = a;
                *sh = b;
            }
        }
    }
}

/* ---------------------------------------------------------------- the file */

static uint32_t be32(const uint8_t *p)
{
    return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3];
}

typedef struct Part {
    int64_t at, end;
} Part;

/* what is in the n-th box of that type there */
static bool box(int fd, Part in, const char *type, int n, Part *out)
{
    while (in.at + 8 <= in.end) {
        uint8_t h[16];
        int64_t len, head = 8;

        if (pread(fd, h, 16, in.at) < 8) {
            return false;
        }
        len = be32(h);
        if (len == 1) {
            len = (int64_t)be32(h + 8) << 32 | be32(h + 12);
            head = 16;
        } else if (!len) {
            len = in.end - in.at;
        }
        if (len < head || len > in.end - in.at) {
            return false;
        }
        if (!memcmp(h + 4, type, 4) && !n--) {
            *out = (Part) { in.at + head, in.at + len };
            return true;
        }
        in.at += len;
    }
    return false;
}

static void add(Films *all, const char *s)
{
    size_t n = all->text ? strlen(all->text) : 0;

    all->text = realloc(all->text, n + strlen(s) + 1);
    if (!all->text) {
        abort();
    }
    strcpy(all->text + n, s);
}

static void add_hex(char *s, const uint8_t *b, unsigned n)
{
    s += strlen(s);
    while (n--) {
        s += sprintf(s, "%02x", *b++);
    }
}

/* Another film may have the same small set and be larger: then it gets a mark
 * of its own. */
static bool set_line(Films *all, const Set *s, const uint8_t *nal,
                     unsigned len, unsigned w, unsigned h, unsigned sw,
                     unsigned sh, uint8_t *small)
{
    for (unsigned mark = 0; mark < 4; mark++) {
        char line[4 * SET + 40] = "sets ";
        size_t n;
        const char *is;

        if (!set_small(s, sw, sh, mark, small, len)) {
            return false;
        }
        add_hex(line, small, len);
        strcat(line, " ");
        n = strlen(line);
        add_hex(line, nal, len);
        sprintf(line + strlen(line), " %u %u\n", w, h);
        is = all->text ? strstr(all->text, line) : NULL;
        if (is) {
            return true;                        /* the same again */
        }
        line[n] = 0;
        if (all->text && strstr(all->text, line)) {
            continue;
        }
        add_hex(line, nal, len);
        sprintf(line + strlen(line), " %u %u\n", w, h);
        add(all, line);
        return true;
    }
    return false;
}

static bool look(Films *all, const char *host, int fd)
{
    Part file = { 0, lseek(fd, 0, SEEK_END) }, moov, trak, mdia, b, tkhd, avcc;
    uint8_t h[86], av[8 + SET], small[SET], t[8];
    unsigned len, w, sw = 0, sh = 0, tall;
    Set set;
    char *line;
    bool found = false;

    if (!box(fd, file, "moov", 0, &moov)) {
        return false;
    }
    for (int n = 0; !found && box(fd, moov, "trak", n, &trak); n++) {
        found = box(fd, trak, "mdia", 0, &mdia) &&
                box(fd, mdia, "hdlr", 0, &b) &&
                pread(fd, h, 12, b.at) == 12 && !memcmp(h + 8, "vide", 4);
    }
    if (!found || !box(fd, mdia, "minf", 0, &b) ||
        !box(fd, b, "stbl", 0, &b) || !box(fd, b, "stsd", 0, &b) ||
        pread(fd, h, 86, b.at + 8) != 86 || memcmp(h + 4, "avc1", 4)) {
        return false;
    }
    b.at += 8;
    if (!box(fd, (Part) { b.at + 86, b.end }, "avcC", 0, &avcc) ||
        pread(fd, av, 8, avcc.at) != 8 || av[0] != 1) {
        return false;
    }
    len = av[6] << 8 | av[7];
    if (len > SET || pread(fd, av + 8, len, avcc.at + 8) != (ssize_t)len ||
        !set_read(&set, av + 8, len)) {
        return false;
    }
    w = set.wide * 16 - 2 * (set.cut[0] + set.cut[1]);
    tall = (set.tall << !set.whole) * 16 -
           (2 << !set.whole) * (set.cut[2] + set.cut[3]);
    if (set.wide * 16 <= WIDE && (set.tall << !set.whole) * 16 <= HIGH &&
        av[3] <= 31 && av[8 + 3] <= 31) {
        return true;
    }
    if (!set.whole || (av[5] & 31) != 1 || set.wide * set.tall > BLOCKS ||
        w < 16 || tall < 16 || w > 4096 || tall > 4096) {
        return false;
    }
    size_small(w, tall, &sw, &sh);
    if (!sw || !box(fd, trak, "tkhd", 0, &tkhd) || tkhd.end - tkhd.at < 84 ||
        pread(fd, t, 8, tkhd.end - 8) != 8 ||
        !set_line(all, &set, av + 8, len, w, tall, sw, sh, small)) {
        return false;
    }
    for (int i = 0; i < 2; i++) {
        uint32_t v = (uint64_t)be32(t + 4 * i) * (i ? sh : sw) / (i ? tall : w);

        t[4 * i] = v >> 24;
        t[4 * i + 1] = v >> 16;
        t[4 * i + 2] = v >> 8;
        t[4 * i + 3] = v;
    }
    line = calloc(1, strlen(host) + 4 * SET + 200);
    if (!line) {
        abort();
    }
    sprintf(line, "film %s\t%lld ", host, (long long)tkhd.end - 8);
    add_hex(line, t, 8);
    sprintf(line + strlen(line), " %lld %04x%04x %lld 1e %lld ",
            (long long)b.at + 32, sw, sh, (long long)avcc.at + 3,
            (long long)avcc.at + 8);
    add_hex(line, small, len);
    strcat(line, "\n");
    add(all, line);
    free(line);
    all->n++;
    return true;
}

int film_fits(Films *all, const char *host)
{
    int fd = open(host, O_RDONLY);
    bool ok = fd >= 0 && look(all, host, fd);

    if (fd >= 0) {
        close(fd);
    }
    return ok;
}
