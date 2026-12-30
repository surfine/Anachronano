/*
 * videodec.c -- decodes H.264 for the emulated nano with the host's decoder
 * (VideoToolbox: the hardware's on touch 4 and on a Mac); what it is asked and
 * answers: src/coldboot-machine-20261201/nano7_vdec.h.
 *
 * iOS 5 has VideoToolbox as a private framework, with the same functions.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#define NANO7_VIDEODEC
#include <CoreMedia/CoreMedia.h>
#include <VideoToolbox/VideoToolbox.h>
#include <dlfcn.h>
#include <errno.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include "nano7_vdec.h"
#if TARGET_OS_IPHONE
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <pthread.h>
#endif

static __typeof__(&VTDecompressionSessionCreate) vt_create;
static __typeof__(&VTDecompressionSessionDecodeFrame) vt_decode;
static __typeof__(&VTDecompressionSessionInvalidate) vt_invalidate;
static __typeof__(&VTDecompressionSessionWaitForAsynchronousFrames) vt_wait;

static uint8_t *mem;             /* of this picture */
static CMVideoFormatDescriptionRef format;
static VTDecompressionSessionRef session;
static Nano7FilmRep rep;

static bool io(bool wr, void *p, size_t n)
{
    uint8_t *b = p;

    while (n) {
        ssize_t k = wr ? write(3, b, n) : read(3, b, n);

        if (k > 0) {
            b += k;
            n -= k;
        } else if (!k || errno != EINTR) {
            return false;
        }
    }
    return true;
}

#if TARGET_OS_IPHONE
/*
 * The driver of the decoder (AppleVXD375 of iOS 5.1) does not look whether it
 * has what it is told to close, and the whole touch 4 restarts: after a decoder
 * that it could not open, or a buffer that it could not take, iOS's own library
 * closes the decoder all the same.  So what the library asks the driver comes
 * through here.  After such a failure the driver is asked nothing more for that
 * decoder; it gives its things back when the library ends the connection.
 */
#define VXD "/System/Library/PrivateFrameworks/AppleVXD375Framework." \
            "framework/AppleVXD375Framework"
#define VXD_REFUSED ((kern_return_t)0xe00002bc) /* kIOReturnError */

enum { VXD_OPEN, VXD_CLOSE, VXD_DECODE, VXD_BUFFER };

typedef kern_return_t VxdAsk(mach_port_t, uint32_t, const void *, size_t,
                             void *, size_t *);

static VxdAsk *vxd_ask;
static struct Vxd {
    mach_port_t port;           /* 0: free */
    bool failed;
} vxds[8];
static pthread_mutex_t vxd_lock = PTHREAD_MUTEX_INITIALIZER;

static struct Vxd *vxd_find(mach_port_t port)
{
    for (unsigned i = 0; i < 8; i++) {
        if (vxds[i].port == port) {
            return &vxds[i];
        }
    }
    return NULL;
}

/* may the driver be asked this? */
static bool vxd_may(mach_port_t port, uint32_t what, const uint32_t *in,
                    size_t len)
{
    struct Vxd *v;
    bool may;

    pthread_mutex_lock(&vxd_lock);
    v = vxd_find(what == VXD_OPEN ? 0 : port);
    if (what == VXD_OPEN) {     /* width and height come first */
        may = v && len >= 8 && in[0] >= 16 && in[0] <= 1920 && in[1] >= 16 &&
              in[1] <= 1088;
        if (v) {
            *v = (struct Vxd) { port, !may };
        }
    } else {
        may = v && !v->failed;
        if (v && what == VXD_CLOSE) {
            v->port = 0;
        }
    }
    pthread_mutex_unlock(&vxd_lock);
    return may;
}

static kern_return_t vxd(mach_port_t port, uint32_t what, const void *in,
                         size_t len, void *out, size_t *out_len)
{
    static unsigned said;
    bool may = vxd_may(port, what, in, len);
    kern_return_t err = may ? vxd_ask(port, what, in, len, out, out_len) :
                        VXD_REFUSED;

    if (err && (what == VXD_OPEN || what == VXD_BUFFER)) {
        struct Vxd *v;

        pthread_mutex_lock(&vxd_lock);
        v = vxd_find(port);
        if (v) {
            v->failed = true;
        }
        pthread_mutex_unlock(&vxd_lock);
    }
    if (err && said++ < 20) {
        fprintf(stderr, "[nano7-vdec] the decoder's driver: %u %s: %x\n", what,
                may ? "failed" : "not asked", err);
    }
    if (!may && what == VXD_CLOSE) {
        memset(out, 0, *out_len);
        return KERN_SUCCESS;
    }
    return err;
}

/* in place of the function in the library's table of what it calls */
static bool vxd_guard(void)
{
    void *lib = dlopen(VXD, RTLD_NOW);
    uintptr_t real = (uintptr_t)dlsym(RTLD_DEFAULT,
                                      "IOConnectCallStructMethod");
    bool done = false;

    for (uint32_t i = 0; lib && real && i < _dyld_image_count(); i++) {
        const struct mach_header *h = _dyld_get_image_header(i);
        const struct load_command *c = (const void *)(h + 1);

        if (strcmp(_dyld_get_image_name(i), VXD)) {
            continue;
        }
        for (uint32_t k = 0; k < h->ncmds; k++,
             c = (const void *)((const char *)c + c->cmdsize)) {
            const struct segment_command *g = (const void *)c;
            const struct section *s = (const void *)(g + 1);

            for (uint32_t n = 0; c->cmd == LC_SEGMENT && n < g->nsects; n++) {
                uint32_t type = s[n].flags & SECTION_TYPE;
                uintptr_t *p = (uintptr_t *)(s[n].addr +
                                             _dyld_get_image_vmaddr_slide(i));

                if (type != S_LAZY_SYMBOL_POINTERS &&
                    type != S_NON_LAZY_SYMBOL_POINTERS) {
                    continue;
                }
                for (uint32_t w = 0; w < s[n].size / sizeof(*p); w++) {
                    if ((p[w] | 1) == (real | 1)) {
                        p[w] = (uintptr_t)vxd;
                        done = true;
                    }
                }
            }
        }
    }
    vxd_ask = (VxdAsk *)real;
    return done;
}
#else
static bool vxd_guard(void)
{
    return true;
}
#endif

static bool load(void)
{
    void *f = dlopen("/System/Library/Frameworks/VideoToolbox.framework/"
                     "VideoToolbox", RTLD_LAZY);

    if (!f) {
        f = dlopen("/System/Library/PrivateFrameworks/VideoToolbox.framework/"
                   "VideoToolbox", RTLD_LAZY);
    }
    if (!f) {
        return false;
    }
    vt_create = dlsym(f, "VTDecompressionSessionCreate");
    vt_decode = dlsym(f, "VTDecompressionSessionDecodeFrame");
    vt_invalidate = dlsym(f, "VTDecompressionSessionInvalidate");
    vt_wait = dlsym(f, "VTDecompressionSessionWaitForAsynchronousFrames");
    return vt_create && vt_decode && vt_invalidate && vxd_guard();
}

static void picture(void *opaque, void *frame, OSStatus err,
                    VTDecodeInfoFlags flags, CVImageBufferRef b, CMTime at,
                    CMTime length)
{
    uint8_t *o = mem + NANO7_FILM_OUT;
    unsigned w, h;

    rep.err = err;
    if (err || !b) {
        rep.err = err ? err : -1;
        return;
    }
    w = CVPixelBufferGetWidth(b);
    h = CVPixelBufferGetHeight(b);
    if (!CVPixelBufferIsPlanar(b) || (w & 1) || (h & 1) ||
        w * h * 3 / 2 > NANO7_FILM_SIZE - NANO7_FILM_OUT ||
        CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly)) {
        rep.err = -2;
        return;
    }
    for (unsigned p = 0; p < 2; p++) {
        const uint8_t *from = CVPixelBufferGetBaseAddressOfPlane(b, p);
        size_t line = CVPixelBufferGetBytesPerRowOfPlane(b, p);

        for (unsigned y = 0; y < h >> p; y++, o += w, from += line) {
            memcpy(o, from, w);
        }
    }
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    rep.w = w;
    rep.h = h;
}

static void forget(void)
{
    if (session) {
        vt_invalidate(session);
        CFRelease(session);
        session = NULL;
    }
    if (format) {
        CFRelease(format);
        format = NULL;
    }
}

static uint8_t *kept;            /* the parameter sets and the two sizes */
static uint32_t kept_len;
static int tries;

/* iOS makes room for three bytes a pixel before it asks its driver whether it
 * can do that size at all */
static bool size_fits(const uint16_t *s)
{
    return s[0] >= 16 && s[0] <= 1920 && s[1] >= 16 && s[1] <= 1088;
}

static void start(void)
{
    uint32_t len = kept_len;
    CFDataRef avcc;
    CFStringRef atom = CFSTR("avcC");
    CFDictionaryRef atoms, ext, want;
    const void *what[] = {
        kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey,
        kCVPixelBufferHeightKey,
    };
    CFNumberRef how[3];
    int32_t v[3] = { kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange };
    uint16_t size[4];           /* of the film, and of the pictures to make */
    VTDecompressionOutputCallbackRecord cb = { picture, NULL };
    CFStringRef key = CFSTR("SampleDescriptionExtensionAtoms");
    OSStatus err;

    forget();
    memcpy(size, kept + len, sizeof(size));
    if (!size_fits(size) || (size[2] && !size_fits(size + 2))) {
        fprintf(stderr, "[nano7-vdec] no decoder for a film of %ux%u\n",
                size[0], size[1]);
        tries = 0;
        return;
    }
    avcc = CFDataCreate(NULL, kept, len);
    atoms = CFDictionaryCreate(NULL, (const void **)&atom,
                               (const void **)&avcc, 1,
                               &kCFTypeDictionaryKeyCallBacks,
                               &kCFTypeDictionaryValueCallBacks);
    ext = CFDictionaryCreate(NULL, (const void **)&key, (const void **)&atoms,
                             1, &kCFTypeDictionaryKeyCallBacks,
                             &kCFTypeDictionaryValueCallBacks);
    v[1] = size[2];
    v[2] = size[3];
    for (int i = 0; i < 3; i++) {
        how[i] = CFNumberCreate(NULL, kCFNumberSInt32Type, &v[i]);
    }
    want = CFDictionaryCreate(NULL, what, (const void **)how,
                              size[2] ? 3 : 1, &kCFTypeDictionaryKeyCallBacks,
                              &kCFTypeDictionaryValueCallBacks);
    err = CMVideoFormatDescriptionCreate(NULL, kCMVideoCodecType_H264, size[0],
                                         size[1], ext, &format);
    if (!err) {
        err = vt_create(NULL, format, NULL, want, &cb, &session);
    }
    if (err) {
        fprintf(stderr, "[nano7-vdec] no decoder for this film: %d\n",
                (int)err);
        session = NULL;
    }
    CFRelease(avcc);
    CFRelease(atoms);
    CFRelease(ext);
    for (int i = 0; i < 3; i++) {
        CFRelease(how[i]);
    }
    CFRelease(want);
}

static void sets(uint32_t len)
{
    free(kept);
    kept = malloc(len + 8);
    if (!kept) {
        _exit(1);
    }
    memcpy(kept, mem, len + 8);
    kept_len = len;
    tries = 8;
    start();
}

/* a picture that refers to no other: the first one a new decoder can do */
static bool stands_alone(const uint8_t *p, uint32_t len)
{
    while (len > 4) {
        uint32_t n = p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3];

        if ((p[4] & 31) == 5) {
            return true;
        }
        if (n > len - 4) {
            break;
        }
        p += 4 + n;
        len -= 4 + n;
    }
    return false;
}

static void decode(uint32_t len)
{
    CMBlockBufferRef block = NULL;
    CMSampleBufferRef sample = NULL;
    size_t size = len;
    OSStatus err;

    rep = (Nano7FilmRep) { .err = -3 };
    /* iOS may have had no memory for it a moment ago */
    if (!session && kept && tries > 0 &&
        stands_alone(mem + NANO7_FILM_AU, len)) {
        tries--;
        start();
    }
    if (!session) {
        return;
    }
    err = CMBlockBufferCreateWithMemoryBlock(NULL, mem + NANO7_FILM_AU, len,
                                             kCFAllocatorNull, NULL, 0, len, 0,
                                             &block);
    if (!err) {
        err = CMSampleBufferCreate(NULL, block, true, NULL, NULL, format, 1, 0,
                                   NULL, 1, &size, &sample);
    }
    if (!err) {
        err = vt_decode(session, sample, 0, NULL, NULL);
        if (vt_wait) {
            vt_wait(session);
        }
    }
    if (err) {
        rep.err = err;
    }
    if (sample) {
        CFRelease(sample);
    }
    if (block) {
        CFRelease(block);
    }
}

int main(void)
{
    Nano7FilmReq q;
    uint8_t *all = mmap(NULL, NANO7_FILM_SIZE * NANO7_FILM_JOBS,
                        PROT_READ | PROT_WRITE, MAP_SHARED, 4, 0);

    if (all == MAP_FAILED || !load()) {
        fprintf(stderr, "[nano7-vdec] videodec: cannot be used here\n");
        return 1;
    }
    while (io(false, &q, sizeof(q)) && q.job < NANO7_FILM_JOBS) {
        mem = all + q.job * NANO7_FILM_SIZE;
        if (q.what == NANO7_FILM_SETS && q.len + 8 <= NANO7_FILM_AU) {
            sets(q.len);
        } else if (q.what != NANO7_FILM_PICTURE ||
                   q.len > NANO7_FILM_OUT - NANO7_FILM_AU) {
            return 1;
        } else {
            decode(q.len);
            if (!io(true, &rep, sizeof(rep))) {
                break;
            }
        }
    }
    forget();                   /* the driver keeps what is not closed */
    return 0;
}
