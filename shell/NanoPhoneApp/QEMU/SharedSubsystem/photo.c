/*
 * photo.c -- iOS's photos for the nano.
 *
 * "Photo Database" is built like ArtworkDB: records with a four-letter name,
 * their own length and that of all they hold.
 *
 *   mhfd  mhsd 1  mhli  mhii (a photo) x n: mhod 2 { mhni, mhod 3 } x 2
 *         mhsd 2  mhla  mhba (an album) x k: mhod 1 (its name), mhia x its n
 *         mhsd 3  mhlf  mhif (a picture format) x 2
 *
 * What the nano 7 wants was found with its own OS: only the formats 1007 and
 * 1005; an mhba of 152 bytes; in an mhni the height and width together with
 * the black border at their side.
 */
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "photo.h"

static int FW = PHOTO_W, FH = PHOTO_H_, BIG = 1007, SMALL = 1005, STEP = PHOTO_STEP;

void photo_for_six(int on)
{
    FW = on ? PHOTO6_SIDE : PHOTO_W;
    FH = on ? PHOTO6_SIDE : PHOTO_H_;
    BIG = on ? 1093 : 1007;
    SMALL = on ? 1092 : 1005;
    STEP = on ? PHOTO6_BYTES : PHOTO_STEP;
}

/* ---------------------------------------------------------- the pictures */
static CGImageRef thumb(CGImageSourceRef s, int max)
{
    CFNumberRef m = CFNumberCreate(NULL, kCFNumberIntType, &max);
    const void *k[] = { kCGImageSourceCreateThumbnailFromImageAlways,
                        kCGImageSourceCreateThumbnailWithTransform,
                        kCGImageSourceThumbnailMaxPixelSize };
    const void *v[] = { kCFBooleanTrue, kCFBooleanTrue, m };
    CFDictionaryRef o = CFDictionaryCreate(NULL, k, v, 3,
                                           &kCFTypeDictionaryKeyCallBacks,
                                           &kCFTypeDictionaryValueCallBacks);
    CGImageRef im = CGImageSourceCreateThumbnailAtIndex(s, 0, o);

    CFRelease(o);
    CFRelease(m);
    return im;
}

/* the picture as it is, to be drawn smaller in one go: on a touch 4 half the
 * time of thumb(), which reads it, makes it smaller, and is then drawn */
static CGImageRef whole(CGImageSourceRef s)
{
    const void *k = kCGImageSourceShouldCache, *v = kCFBooleanFalse;
    CFDictionaryRef o = CFDictionaryCreate(NULL, &k, &v, 1,
                                           &kCFTypeDictionaryKeyCallBacks,
                                           &kCFTypeDictionaryValueCallBacks);
    CGImageRef im = CGImageSourceCreateImageAtIndex(s, 0, o);

    CFRelease(o);
    return im;
}

/* turn a picture as its EXIF orientation says, into w x h */
static CGAffineTransform upright(int o, int w, int h)
{
    switch (o) {
    case 2: return CGAffineTransformMake(-1, 0, 0, 1, w, 0);
    case 3: return CGAffineTransformMake(-1, 0, 0, -1, w, h);
    case 4: return CGAffineTransformMake(1, 0, 0, -1, 0, h);
    case 5: return CGAffineTransformMake(0, -1, -1, 0, w, h);
    case 6: return CGAffineTransformMake(0, -1, 1, 0, 0, h);
    case 7: return CGAffineTransformMake(0, 1, 1, 0, 0, 0);
    case 8: return CGAffineTransformMake(0, 1, -1, 0, w, 0);
    }
    return CGAffineTransformIdentity;
}

static int prop(CFDictionaryRef d, CFStringRef key)
{
    CFNumberRef n = d ? CFDictionaryGetValue(d, key) : NULL;
    int v = 0;

    if (n && CFGetTypeID(n) == CFNumberGetTypeID()) {
        CFNumberGetValue(n, kCFNumberIntType, &v);
    }
    return v;
}

int photo_render(const char *path, int *pw, int *ph, uint8_t small[PHOTO_SMALL])
{
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        NULL, (const UInt8 *)path, strlen(path), false);
    CGImageSourceRef s = url ? CGImageSourceCreateWithURL(url, NULL) : NULL;
    CFDictionaryRef d = s ? CGImageSourceCopyPropertiesAtIndex(s, 0, NULL) :
                        NULL;
    int w = prop(d, kCGImagePropertyPixelWidth), t;
    int h = prop(d, kCGImagePropertyPixelHeight), r = -1;
    CGImageRef im = NULL;
    double k;

    if (prop(d, kCGImagePropertyOrientation) >= 5) {    /* lies on its side */
        t = w;
        w = h;
        h = t;
    }
    if (w > 0 && h > 0) {
        k = w * (double)FH > h * (double)FW ? FW / (double)w :
            FH / (double)h;
        *pw = w * k + 0.5 < 1 ? 1 : w * k + 0.5;
        *ph = h * k + 0.5 < 1 ? 1 : h * k + 0.5;
        t = w > h ? 80.0 * w / h + 1 : 80.0 * h / w + 1;
        im = thumb(s, t > 800 ? 800 : t);
    }
    if (im) {
        uint8_t *px = calloc(80, 80 * 4);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef c = CGBitmapContextCreate(px, 80, 80, 8, 80 * 4, cs,
                                               kCGImageAlphaNoneSkipLast);

        CGColorSpaceRelease(cs);
        if (c) {
            double iw = CGImageGetWidth(im), ih = CGImageGetHeight(im);

            k = iw < ih ? 80 / iw : 80 / ih;
            CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
            CGContextDrawImage(c, CGRectMake((80 - iw * k) / 2,
                                             (80 - ih * k) / 2, iw * k, ih * k),
                               im);
            CGContextRelease(c);
            for (int i = 0; i < 80 * 80; i++) {
                unsigned v = (px[4 * i] >> 3) << 11 |
                             (px[4 * i + 1] >> 2) << 5 | px[4 * i + 2] >> 3;

                small[2 * i] = v;
                small[2 * i + 1] = v >> 8;
            }
            r = 0;
        }
        free(px);
        CGImageRelease(im);
    }
    if (d) {
        CFRelease(d);
    }
    if (s) {
        CFRelease(s);
    }
    if (url) {
        CFRelease(url);
    }
    return r;
}

/* 8 bits -> 5 or 6, so that an area keeps its mean: each place of a 4 x 4
 * pattern rounds up from another point on.  The nano's viewer shows it at half
 * the size, mostly out of the pixels at even places, so these four of the 16
 * are a pattern of their own. */
static uint8_t lev5[16][256], lev6[16][256];

static void levels_init(void)
{
    static const uint8_t at[16] = { 1, 3, 9, 11, 2, 0, 10, 8,
                                    13, 15, 5, 7, 14, 12, 6, 4 };

    if (lev6[0][255]) {
        return;
    }
    for (int k = 0; k < 16; k++) {
        int t = (2 * at[k] + 1) * 255 / 32;

        for (int v = 0; v < 256; v++) {
            lev5[k][v] = (v * 31 + t) / 255;
            lev6[k][v] = (v * 63 + t) / 255;
        }
    }
}

static CGImageSourceRef source(const char *path)
{
    static const UInt8 dot[] = {        /* a PNG of one pixel */
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d,
        0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53, 0xde, 0x00, 0x00, 0x00,
        0x0c, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0x60, 0x60, 0x60, 0x00,
        0x00, 0x00, 0x04, 0x00, 0x01, 0xf6, 0x17, 0x38, 0x55, 0x00, 0x00, 0x00,
        0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82
    };
    CFTypeRef o = path ? (CFTypeRef)CFURLCreateFromFileSystemRepresentation(
                             NULL, (const UInt8 *)path, strlen(path), false) :
                         CFDataCreate(NULL, dot, sizeof(dot));
    CGImageSourceRef s = NULL;

    if (o) {
        s = path ? CGImageSourceCreateWithURL(o, NULL) :
                   CGImageSourceCreateWithData(o, NULL);
        CFRelease(o);
    }
    return s;
}

/* w x h pixels, B G R x, of the picture as it is to be seen; NULL: none */
static CGContextRef draw(CGImageSourceRef s, int w, int h)
{
    CFDictionaryRef d = CGImageSourceCopyPropertiesAtIndex(s, 0, NULL);
    int iw = prop(d, kCGImagePropertyPixelWidth), o = 0;
    int ih = prop(d, kCGImagePropertyPixelHeight);
    CGContextRef c = NULL;
    CGImageRef im;

    /* a drawn pixel is made of four: not enough for less than half */
    if (iw > 0 && ih > 0 && iw * (double)ih <= 4 * w * h) {
        o = prop(d, kCGImagePropertyOrientation);
        im = whole(s);
    } else {
        im = thumb(s, w > h ? w : h);
    }
    if (d) {
        CFRelease(d);
    }
    if (im) {
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();

        c = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs,
                                  kCGImageAlphaNoneSkipFirst |
                                  kCGBitmapByteOrder32Little);
        CGColorSpaceRelease(cs);
    }
    if (c) {
        CGContextSetInterpolationQuality(c, kCGInterpolationLow);
        CGContextConcatCTM(c, upright(o, w, h));
        CGContextDrawImage(c, o >= 5 ? CGRectMake(0, 0, h, w) :
                                       CGRectMake(0, 0, w, h), im);
    }
    if (im) {
        CGImageRelease(im);
    }
    return c;
}

static bool fits(int w, int h)
{
    return w > 0 && w <= FW && h > 0 && h <= FH;
}

int photo_frame(const char *path, int w, int h, uint8_t px[(FW * FH * 2)])
{
    CGImageSourceRef s = source(path);
    CGContextRef c = s && fits(w, h) ? draw(s, w, h) : NULL;

    memset(px, 0, (FW * FH * 2));
    if (c) {
        const uint8_t *b = CGBitmapContextGetData(c);

        levels_init();
        for (int y = 0; y < h; y++) {
            const uint8_t *q = b + y * w * 4;
            uint8_t *d = px + (((FH - h) / 2 + y) * FW +
                               (FW - w) / 2) * 2;

            for (int x = 0; x < w; x++, q += 4, d += 2) {
                unsigned k = (y & 3) * 4 + (x & 3);
                unsigned v = lev5[k][q[2]] << 11 | lev6[k][q[1]] << 5 |
                             lev5[k][q[0]];

                d[0] = v;
                d[1] = v >> 8;
            }
        }
        CGContextRelease(c);
    }
    if (s) {
        CFRelease(s);
    }
    return c ? 0 : -1;
}

/* A JPEG of 480 x 720 takes 50 ms on a touch 4, one of a megapixel twice
 * that, a PNG of the screen three times, and four times one that has to be
 * turned (the camera's, held upright). */
static bool slow(CGImageSourceRef s)
{
    CFDictionaryRef d = CGImageSourceCopyPropertiesAtIndex(s, 0, NULL);
    CFStringRef t = CGImageSourceGetType(s);
    double n = prop(d, kCGImagePropertyPixelWidth) *
               (double)prop(d, kCGImagePropertyPixelHeight);
    bool quick = t && CFEqual(t, CFSTR("public.jpeg")) &&
                 prop(d, kCGImagePropertyOrientation) < 5;

    if (d) {
        CFRelease(d);
    }
    return n > (quick ? 1e6 : 2e5);
}

int photo_copy(const char *path, int w, int h, const char *to)
{
    CGImageSourceRef s = source(path);
    CGContextRef c = NULL;
    CGImageRef im = NULL;
    int r = -1;

    if (s && fits(w, h)) {
        if (!slow(s)) {
            r = 1;
        } else if ((c = draw(s, w, h))) {
            im = CGBitmapContextCreateImage(c);
        }
    }
    if (im) {
        const void *k = kCGImageDestinationLossyCompressionQuality;
        const float q = 0.9;
        CFNumberRef v = CFNumberCreate(NULL, kCFNumberFloatType, &q);
        CFDictionaryRef o = CFDictionaryCreate(NULL, &k, (const void **)&v, 1,
                                               &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
        CFURLRef u = CFURLCreateFromFileSystemRepresentation(
            NULL, (const UInt8 *)to, strlen(to), false);
        CGImageDestinationRef out = u ? CGImageDestinationCreateWithURL(
            u, CFSTR("public.jpeg"), 1, NULL) : NULL;

        if (out) {
            CGImageDestinationAddImage(out, im, o);
            r = CGImageDestinationFinalize(out) ? 0 : -1;
            CFRelease(out);
        }
        if (u) {
            CFRelease(u);
        }
        CFRelease(o);
        CFRelease(v);
        CGImageRelease(im);
    }
    if (c) {
        CGContextRelease(c);
    }
    if (s) {
        CFRelease(s);
    }
    return r;
}

/* ---------------------------------------------------------- the database */
#define FIRST   100                 /* the number of the first photo */
enum { NI_NAME = 24 + 12 + 44,      /* ":Thumbs:F1007_1.ithmb" as mhod 3 */
       MHII = 152 + 2 * (24 + 76 + NI_NAME) };

static void le16(uint8_t *p, unsigned v)
{
    p[0] = v;
    p[1] = v >> 8;
}

static void le32(uint8_t *p, uint32_t v)
{
    le16(p, v);
    le16(p + 2, v >> 16);
}

/* a record: name, length of its head, second number; the rest is zero */
static uint8_t *rec(uint8_t b[160], const char *name, uint32_t len, uint32_t v)
{
    memset(b, 0, 160);
    memcpy(b, name, 4);
    le32(b + 4, len);
    le32(b + 8, v);
    return b;
}

static void mhsd(FILE *f, int k, uint32_t inside)
{
    uint8_t b[160];

    rec(b, "mhsd", 96, 96 + inside);
    b[12] = k;
    fwrite(b, 96, 1, f);
}

static void list(FILE *f, const char *name, int n)
{
    uint8_t b[160];

    fwrite(rec(b, name, 92, n), 92, 1, f);
}

/* the picture of one size: an mhod with an mhni, in it the file's name */
static void mhni(FILE *f, int id, uint32_t off, int w, int h, int fw, int fh)
{
    static const char name[] = ":Thumbs:F1007_1.ithmb";
    uint8_t b[160], s[NI_NAME] = "mhod";

    rec(b, "mhod", 24, 24 + 76 + NI_NAME);
    b[12] = 2;
    fwrite(b, 24, 1, f);
    rec(b, "mhni", 76, 76 + NI_NAME);
    b[12] = 1;
    le32(b + 16, id);
    le32(b + 20, off);
    le32(b + 24, fw * fh * 2);
    le16(b + 28, (fh - h) / 2);
    le16(b + 30, (fw - w) / 2);
    le16(b + 32, (fh - h) / 2 + h);
    le16(b + 34, (fw - w) / 2 + w);
    le32(b + 40, fw * fh * 2);
    fwrite(b, 76, 1, f);
    le32(s + 4, 24);
    le32(s + 8, NI_NAME);
    s[12] = 3;
    s[15] = 2;                      /* bytes added for a length of 4 x n */
    le32(s + 24, 42);
    s[28] = 2;                      /* UTF-16 */
    for (int i = 0; i < 21; i++) {
        s[36 + 2 * i] = name[i];
    }
    for (int i = 0, v = id; i < 4; i++, v /= 10) {
        s[36 + 2 * (12 - i)] = '0' + v % 10;
    }
    fwrite(s, sizeof(s), 1, f);
}

static uint32_t name_len(const char *s)
{
    return 24 + 12 + ((strlen(s) + 3) & ~3u);
}

static uint32_t mhba_len(const PhotoAlbum *a)
{
    return 152 + name_len(a->name) + a->n * 40;
}

static void mhba(FILE *f, int k, int id, const PhotoAlbum *a)
{
    uint32_t len = strlen(a->name), pad = -len & 3;
    uint8_t b[160];

    rec(b, "mhba", 152, mhba_len(a));
    b[12] = 1;
    le32(b + 16, a->n);
    le32(b + 20, id + k);
    b[30] = k ? 2 : 1;              /* 1: all photos */
    le32(b + 60, k ? id + k - 1 : 0);
    fwrite(b, 152, 1, f);
    rec(b, "mhod", 24, name_len(a->name));
    b[12] = 1;
    b[15] = pad;
    le32(b + 24, len);
    b[28] = 1;                      /* UTF-8 */
    fwrite(b, 36, 1, f);
    fwrite(a->name, len, 1, f);
    fwrite("\0\0\0", pad, 1, f);
    for (int i = 0; i < a->n; i++) {
        rec(b, "mhia", 40, 40);
        le32(b + 16, FIRST + (a->photo ? a->photo[i] : i));
        fwrite(b, 40, 1, f);
    }
}

int photo_db(FILE *f, int n, const Photo *p, int albums, const PhotoAlbum *a)
{
    PhotoAlbum all = { (char *)"Photo Library", n, NULL };
    uint32_t len = mhba_len(&all);
    uint8_t b[160];

    for (int k = 0; k < albums; k++) {
        len += mhba_len(&a[k]);
    }
    rec(b, "mhfd", 132, 132 + 3 * (96 + 92) + n * MHII + len + 2 * 124);
    le32(b + 16, 6);
    le32(b + 20, 3);
    le32(b + 28, FIRST + n + albums + 2);
    le32(b + 48, 2);
    fwrite(b, 132, 1, f);

    mhsd(f, 1, 92 + n * MHII);
    list(f, "mhli", n);
    for (int i = 0; i < n; i++) {
        time_t t = p[i].date;
        struct tm tm;
        uint32_t d;

        /* the iPods' dates: seconds since 1904, on the clock where one is */
        localtime_r(&t, &tm);
        d = p[i].date + tm.tm_gmtoff + 2082844800u;
        rec(b, "mhii", 152, MHII);
        le32(b + 12, 2);
        le32(b + 16, FIRST + i);
        le32(b + 20, FIRST + 2 + i);
        le32(b + 40, d);
        le32(b + 44, d);
        le32(b + 56, 1);
        le32(b + 60, 1);
        le16(b + 82, 0x7ff8);       /* where it was taken: not a number */
        le16(b + 90, 0x7ff8);
        fwrite(b, 152, 1, f);
        mhni(f, BIG, i * STEP, p[i].w, p[i].h, FW, FH);
        mhni(f, SMALL, p[i].slot * PHOTO_SMALL, 80, 80, 80, 80);
    }

    mhsd(f, 2, 92 + len);
    list(f, "mhla", 1 + albums);
    mhba(f, 0, FIRST + n, &all);
    for (int k = 0; k < albums; k++) {
        mhba(f, 1 + k, FIRST + n, &a[k]);
    }

    mhsd(f, 3, 92 + 2 * 124);
    list(f, "mhlf", 2);
    for (int k = 0; k < 2; k++) {
        rec(b, "mhif", 124, 124);
        le32(b + 16, k ? SMALL : BIG);
        le32(b + 20, k ? PHOTO_SMALL : FW * FH * 2);
        fwrite(b, 124, 1, f);
    }
    return ferror(f) ? -1 : 0;
}
