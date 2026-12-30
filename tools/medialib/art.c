// SPDX-License-Identifier: MIT
/*
 * art.c -- cover pictures for the nano.
 *
 * The nano 7 has every cover in four fixed sizes, raw RGB565, each size in a
 * file of its own; ArtworkDB says which song has which frame.
 */
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#include <stdlib.h>
#include <string.h>
#include "art.h"
#include "art_atoms.h"

/* 1016: 57 pixels in a line of 58 */
const struct art_size art_size[ART_SIZES] = {
    { 1010, 240, 240, 115200 }, { 1013, 50, 50, 5000 },
    { 1015, 58, 58, 6728 }, { 1016, 57, 57, 6612 },
};

static int draw(CGImageRef im, const struct art_size *s, uint8_t *out)
{
    int stride = s->bytes / s->h;
    uint8_t *px = calloc(s->h, s->w * 4);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef c = CGBitmapContextCreate(px, s->w, s->h, 8, s->w * 4, cs,
                                           kCGImageAlphaNoneSkipLast);
    double w = CGImageGetWidth(im), h = CGImageGetHeight(im), k;

    CGColorSpaceRelease(cs);
    if (!c || w < 1 || h < 1) {
        CGContextRelease(c);
        free(px);
        return -1;
    }
    /* all of it, in the middle, on black, as iOS shows it */
    k = w > h ? s->w / w : s->h / h;
    CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
    CGContextDrawImage(c, CGRectMake((s->w - w * k) / 2, (s->h - h * k) / 2,
                                     w * k, h * k), im);
    CGContextRelease(c);
    memset(out, 0, s->bytes);
    for (int y = 0; y < s->h; y++) {
        for (int x = 0; x < s->w; x++) {
            const uint8_t *p = px + (y * s->w + x) * 4;
            unsigned v = (p[0] >> 3) << 11 | (p[1] >> 2) << 5 | p[2] >> 3;

            out[y * stride + 2 * x] = v;
            out[y * stride + 2 * x + 1] = v >> 8;
        }
    }
    free(px);
    return 0;
}

int art_render(const void *img, size_t len, uint8_t *out)
{
    CFDataRef d = CFDataCreate(NULL, img, len);
    CGImageSourceRef s = d ? CGImageSourceCreateWithData(d, NULL) : NULL;
    CGImageRef im = s ? CGImageSourceCreateImageAtIndex(s, 0, NULL) : NULL;
    int r = im ? 0 : -1;

    for (int i = 0; i < ART_SIZES && !r; i++) {
        r = draw(im, &art_size[i], out);
        out += art_size[i].bytes;
    }
    CGImageRelease(im);
    if (s) {
        CFRelease(s);
    }
    if (d) {
        CFRelease(d);
    }
    return r;
}

static uint32_t be32(const uint8_t *p)
{
    return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3];
}

void *art_from_m4a(const char *path, size_t *len)
{
    static const char *const way[] = { "moov", "udta", "meta", "ilst", "covr",
                                       "data" };
    FILE *f = fopen(path, "rb");
    uint64_t at = 0, end;
    void *r = NULL;

    if (!f) {
        return NULL;
    }
    fseeko(f, 0, SEEK_END);
    end = ftello(f);
    for (int k = 0; k < 6; k++) {
        uint64_t n = 0, head = 8;
        uint8_t h[16];

        for (;; at += n) {
            if (at + 8 > end || fseeko(f, at, SEEK_SET) ||
                fread(h, 8, 1, f) != 1) {
                goto out;
            }
            n = be32(h);
            head = 8;
            if (n == 1) {
                if (fread(h + 8, 8, 1, f) != 1) {
                    goto out;
                }
                n = (uint64_t)be32(h + 8) << 32 | be32(h + 12);
                head = 16;
            } else if (n == 0) {
                n = end - at;
            }
            if (n < head || n > end - at) {
                goto out;
            }
            if (!memcmp(h + 4, way[k], 4)) {
                break;
            }
        }
        end = at + n;
        at += head + (k == 2 ? 4 : 0);      /* "meta" has a version */
    }
    at += 8;                                /* type, language */
    if (at < end && end - at < 32 << 20 && !fseeko(f, at, SEEK_SET) &&
        (r = malloc(end - at))) {
        *len = end - at;
        if (fread(r, *len, 1, f) != 1) {
            free(r);
            r = NULL;
        }
    }
out:
    fclose(f);
    return r;
}

static void le32(uint8_t *p, uint32_t v)
{
    p[0] = v;
    p[1] = v >> 8;
    p[2] = v >> 16;
    p[3] = v >> 24;
}

static void mhsd(FILE *f, int index, uint32_t total)
{
    uint8_t b[96] = "mhsd";

    le32(b + 4, sizeof(b));
    le32(b + 8, total);
    b[12] = index;
    fwrite(b, sizeof(b), 1, f);
}

int art_db(FILE *f, int n, const int64_t *song, const int *slot)
{
    static const uint8_t *const ni[] = { mhni_1010, mhni_1013, mhni_1015,
                                         mhni_1016 };
    static const uint8_t *const nm[] = { strmhod_1010, strmhod_1013,
                                         strmhod_1015, strmhod_1016 };
    enum { MHII = sizeof(mhii_header) + sizeof(mhod_mhaf) + ART_SIZES *
           (sizeof(mhod_container) + sizeof(mhni_1010) + sizeof(strmhod_1010)) };
    uint32_t img = 96 + sizeof(mhli_template) + n * MHII;
    uint32_t alb = 96 + sizeof(mhla_template);
    uint32_t fil = 96 + sizeof(mhlf_template) + sizeof(mhif_all);
    uint8_t h[256];

    memcpy(h, mhfd_template, sizeof(mhfd_template));
    le32(h + 8, sizeof(mhfd_template) + img + alb + fil);
    le32(h + 20, 3);
    le32(h + 28, ART_FIRST + n);
    fwrite(h, sizeof(mhfd_template), 1, f);
    mhsd(f, 1, img);
    memcpy(h, mhli_template, sizeof(mhli_template));
    le32(h + 8, n);
    fwrite(h, sizeof(mhli_template), 1, f);
    for (int i = 0; i < n; i++) {
        memcpy(h, mhii_header, sizeof(mhii_header));
        le32(h + 16, ART_FIRST + i);
        le32(h + 20, song[i]);
        le32(h + 24, (uint64_t)song[i] >> 32);
        fwrite(h, sizeof(mhii_header), 1, f);
        for (int k = 0; k < ART_SIZES; k++) {
            fwrite(mhod_container, sizeof(mhod_container), 1, f);
            memcpy(h, ni[k], sizeof(mhni_1010));
            le32(h + 20, slot[i] * art_size[k].bytes);
            fwrite(h, sizeof(mhni_1010), 1, f);
            fwrite(nm[k], sizeof(strmhod_1010), 1, f);
        }
        fwrite(mhod_mhaf, sizeof(mhod_mhaf), 1, f);
    }
    mhsd(f, 2, alb);
    fwrite(mhla_template, sizeof(mhla_template), 1, f);
    mhsd(f, 3, fil);
    fwrite(mhlf_template, sizeof(mhlf_template), 1, f);
    fwrite(mhif_all, sizeof(mhif_all), 1, f);
    return ferror(f) ? -1 : 0;
}
