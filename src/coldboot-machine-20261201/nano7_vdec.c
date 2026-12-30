/*
 * nano7_vdec.c -- the H.264 decoder of the S5L8740 (0x38f00000, IRQ 35), as
 * RetailOS 1.1.2 drives it ("AppleM2H264MPDDriver", 0x082328f8 a picture).
 *
 * The OS reads the headers itself, with the help of the bit reader here, and
 * keeps the books on the pictures; the decoder does a slice at a time:
 *   +0x1004  reset: reads 0 (done)
 *   +0x1200 + 4 i  103 addresses of buffers, >> 10: 0 the piece of the film
 *   +0x180c, +0x1810  where in it the NAL unit begins and ends; +0x1600 bit 0:
 *            read its first byte; +0x1628 = 0x100 | that byte
 *   +0x1078  1: ue(v), 3: se(v).  +0x107c = 0x80 | the length of the code n,
 *            its value << 8; 0x40: too long for that, n is the zeros before it
 *   +0x1400 + 4 n  the next n bits (0: 32), and go on behind them
 *   +0x1030, +0x1034  width and height in blocks of 16; +0x106c  the buffers of
 *            the picture: Y | CbCr << 8, rows as wide as the picture
 *   +0x1000  1: decode the slice.  +0x1074 = 1: done, more bits: errors;
 *            IRQ 35 until +0x10c0 is written
 *
 * Here the first slice brings the whole picture: a helper decodes what the OS
 * gave its driver for it (nano7_vdec_picture).  The interrupt does not wait for
 * that, only until the helper could take one more: the OS prepares the next
 * pictures in the meantime.  One after the other took as long as a picture is
 * shown, and a film that had once fallen behind stayed there.  So a picture may
 * come to its buffers after the OS has taken it for decoded: the LCD asks
 * nano7_vdec_there before it shows one, and before a save, and before the OS
 * gives the buffers back (nano7_vdec_close), all are waited for.
 *
 * The other slices are done at once.  The driver waits 132 ms, then takes it
 * for done and reads +0x1074: that read waits as long as it takes, and there is
 * no interrupt any more, which would be the one for the next picture.
 *
 * A state saved while a film is open has the pictures since the last one that
 * stands alone, as they are in the film: after a load the helper, a new one,
 * gets them again, or it could not decode the next one.
 *
 * NANO7_VIDEODEC=path: the helper, else videodec next to this program.
 * NANO7_VDEC_TRACE=1: the slices.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "qemu/bswap.h"
#include "qemu/main-loop.h"
#include "sysemu/reset.h"
#include "sysemu/runstate.h"
#include "nano7_vdec.h"
#include "nano7_lcd.h"
#include "exec/address-spaces.h"
#include <zlib.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <spawn.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/wait.h>
#ifdef NANO_SELF_IOS
#include <pthread.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>
#endif

#define VDEC_SIZE   0x3000
#define VDEC_HEAD   2048        /* longest header the OS reads */
#define VDEC_SETS   18          /* parameter sets of a film */
#define VDEC_WAIT   3000        /* ms, for the helper to load the framework */
#define VDEC_SINCE  (6u << 20)  /* bytes; a film has 0.3 a second at most */
#define FILM_STAYS  5000        /* ms, the helper after the last picture */
#define FILM_ENDS   2000        /* ms, it has for its end */
#define FILM_GOOD   250         /* pictures: it may end three times again */

typedef struct VdecJob {
    hwaddr y, c;                /* the buffers; y 0: not for the OS */
    unsigned line, rows;
} VdecJob;

typedef struct Nano7Vdec {
    MemoryRegion mr;
    qemu_irq irq;
    uint32_t regs[VDEC_SIZE / 4];
    uint8_t head[VDEC_HEAD + 8]; /* of the NAL unit, as it was before 00 00 03 */
    unsigned bits, at;
    hwaddr nal;
    uint32_t nal_len;
    struct {
        uint16_t len;
        uint8_t b[512];
    } set[VDEC_SETS];           /* parameter sets, as they come */
    unsigned nsets;
    bool set_last;              /* the last NAL unit was one */
    bool set_new;               /* the helper does not have them */
    hwaddr au;                  /* the picture (access unit) */
    uint32_t au_len, au_prefix;
    bool given;                 /* the helper has got this picture */
    bool busy;                  /* and cannot take one more */
    VdecJob job[NANO7_FILM_JOBS]; /* what the helper has, from first on */
    unsigned first, jobs;
    GByteArray *since;          /* the pictures since the last one that stands
                                 * alone, each behind its length */
    unsigned again;             /* ... as far as the helper has them again */
    enum { UP_TO_DATE, BEHIND, CATCHES_UP } helper;
    hwaddr y, c;                /* the buffers of the last one */
    unsigned line, rows;
    bool trace;
} Nano7Vdec;

static Nano7Vdec vdec;

static struct {
    int fd, starts;             /* fd: 0 = not running */
    pid_t pid, old;             /* old: is to end */
#ifdef NANO_SELF_IOS
    pthread_t th;
    bool th_live;
#endif
    uint8_t *mem;
    unsigned good, seen;        /* pictures from this one */
    QEMUTimer *over, *reap;
} film;

extern char **environ;

#define REG(s, off) ((s)->regs[(off) / 4])

static void film_reap(void *opaque)
{
    if (film.old && !waitpid(film.old, NULL, WNOHANG)) {
        kill(film.old, SIGKILL);
        waitpid(film.old, NULL, 0);
    }
    film.old = 0;
}

/* The helper closes its decoder and ends when the socket is gone.  Killed at
 * once it would leave some of the decoder's memory in the host's kernel. */
static void film_stop(const char *why)
{
    fprintf(stderr, "[nano7-vdec] videodec: %s\n", why);
    if (film.fd) {
        qemu_set_fd_handler(film.fd, NULL, NULL, NULL);
        close(film.fd);
        film.fd = 0;
    }
#ifdef NANO_SELF_IOS
    if (film.th_live) {
        pthread_join(film.th, NULL);
        film.th_live = false;
    }
#endif
    if (film.pid > 0) {
        film_reap(NULL);
        film.old = film.pid;
        film.pid = 0;
        timer_mod(film.reap, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) +
                  FILM_ENDS);
    }
    vdec.jobs = 0;
}

static void film_answer(void *opaque);

/* The film has been closed: nobody needs the helper and the pictures. */
static void film_over(void *opaque)
{
    Nano7Vdec *s = opaque;

    if (s->jobs || film.good != film.seen || nano7_lcd_film()) {
        film.seen = film.good;
        timer_mod(film.over, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) +
                  FILM_STAYS);
        return;
    }
    if (film.fd) {
        film_stop("the film is closed");
    }
    if (film.mem) {
        munmap(film.mem, NANO7_FILM_SIZE * NANO7_FILM_JOBS);
        film.mem = NULL;
    }
    film.starts = 0;
    g_byte_array_unref(s->since);
    s->since = g_byte_array_new();
}

/* It ends with the socket.  The memory loses its name at once, but not before
 * it has its size: iOS 5 would keep it, in both cases, after the two programs
 * have ended, until the next boot. */
#ifdef NANO_SELF_IOS
typedef struct {
    int fd;
    uint8_t *all;
} SeVdecArg;

typedef struct {
    uint8_t *mem;
    CMVideoFormatDescriptionRef format;
    VTDecompressionSessionRef session;
    Nano7FilmRep rep;
    uint8_t *kept;
    uint32_t kept_len;
    int tries;
} SeVdecCtx;

static bool se_vdec_io(int fd, bool wr, void *p, size_t n)
{
    uint8_t *b = p;
    while (n) {
        ssize_t k = wr ? write(fd, b, n) : read(fd, b, n);
        if (k > 0) {
            b += k;
            n -= k;
        } else if (!k || errno != EINTR) {
            return false;
        }
    }
    return true;
}

static void se_vdec_picture(void *opaque, void *frame, OSStatus err,
                            VTDecodeInfoFlags flags, CVImageBufferRef b,
                            CMTime at, CMTime length)
{
    SeVdecCtx *ctx = (SeVdecCtx *)opaque;
    uint8_t *o = ctx->mem + NANO7_FILM_OUT;
    unsigned w, h;

    (void)frame; (void)flags; (void)at; (void)length;
    ctx->rep.err = err;
    if (err || !b) {
        ctx->rep.err = err ? err : -1;
        return;
    }
    w = (unsigned)CVPixelBufferGetWidth(b);
    h = (unsigned)CVPixelBufferGetHeight(b);
    if (!CVPixelBufferIsPlanar(b) || (w & 1) || (h & 1) ||
        w * h * 3 / 2 > NANO7_FILM_SIZE - NANO7_FILM_OUT ||
        CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly)) {
        ctx->rep.err = -2;
        return;
    }
    for (unsigned p = 0; p < 2; p++) {
        const uint8_t *from = CVPixelBufferGetBaseAddressOfPlane(b, p);
        size_t line = CVPixelBufferGetBytesPerRowOfPlane(b, p);
        for (unsigned y = 0; y < (h >> p); y++, o += w, from += line) {
            memcpy(o, from, w);
        }
    }
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    ctx->rep.w = w;
    ctx->rep.h = h;
}

static void se_vdec_forget(SeVdecCtx *ctx)
{
    if (ctx->session) {
        VTDecompressionSessionInvalidate(ctx->session);
        CFRelease(ctx->session);
        ctx->session = NULL;
    }
    if (ctx->format) {
        CFRelease(ctx->format);
        ctx->format = NULL;
    }
}

static bool se_vdec_size_fits(const uint16_t *s)
{
    return s[0] >= 16 && s[0] <= 1920 && s[1] >= 16 && s[1] <= 1088;
}

static void se_vdec_start_session(SeVdecCtx *ctx)
{
    uint32_t len = ctx->kept_len;
    CFDataRef avcc;
    CFStringRef atom = CFSTR("avcC");
    CFDictionaryRef atoms, ext, want;
    const void *what[] = {
        kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey,
        kCVPixelBufferHeightKey,
    };
    CFNumberRef how[3];
    int32_t v[3] = { kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange };
    uint16_t size[4];
    VTDecompressionOutputCallbackRecord cb = { se_vdec_picture, ctx };
    CFStringRef key = CFSTR("SampleDescriptionExtensionAtoms");
    OSStatus err;

    se_vdec_forget(ctx);
    memcpy(size, ctx->kept + len, sizeof(size));
    if (!se_vdec_size_fits(size) || (size[2] && !se_vdec_size_fits(size + 2))) {
        ctx->tries = 0;
        return;
    }
    avcc = CFDataCreate(NULL, ctx->kept, len);
    atoms = CFDictionaryCreate(NULL, (const void **)&atom, (const void **)&avcc,
                               1, &kCFTypeDictionaryKeyCallBacks,
                               &kCFTypeDictionaryValueCallBacks);
    ext = CFDictionaryCreate(NULL, (const void **)&key, (const void **)&atoms,
                             1, &kCFTypeDictionaryKeyCallBacks,
                             &kCFTypeDictionaryValueCallBacks);
    v[1] = size[2];
    v[2] = size[3];
    for (int i = 0; i < 3; i++) {
        how[i] = CFNumberCreate(NULL, kCFNumberSInt32Type, &v[i]);
    }
    want = CFDictionaryCreate(NULL, what, (const void **)how, size[2] ? 3 : 1,
                              &kCFTypeDictionaryKeyCallBacks,
                              &kCFTypeDictionaryValueCallBacks);
    err = CMVideoFormatDescriptionCreate(NULL, kCMVideoCodecType_H264, size[0],
                                         size[1], ext, &ctx->format);
    if (!err) {
        err = VTDecompressionSessionCreate(NULL, ctx->format, NULL, want, &cb,
                                           &ctx->session);
    }
    if (err) {
        ctx->session = NULL;
    }
    CFRelease(avcc);
    CFRelease(atoms);
    CFRelease(ext);
    for (int i = 0; i < 3; i++) {
        CFRelease(how[i]);
    }
    CFRelease(want);
}

static bool se_vdec_stands_alone(const uint8_t *p, uint32_t len)
{
    while (len > 4) {
        uint32_t n = (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 |
                     (uint32_t)p[2] << 8 | p[3];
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

static void *se_vdec_thread(void *arg)
{
    SeVdecArg *a = (SeVdecArg *)arg;
    int fd = a->fd;
    uint8_t *all = a->all;
    SeVdecCtx ctx = { 0 };
    Nano7FilmReq q;

    free(a);
    while (se_vdec_io(fd, false, &q, sizeof(q)) && q.job < NANO7_FILM_JOBS) {
        ctx.mem = all + (size_t)q.job * NANO7_FILM_SIZE;
        if (q.what == NANO7_FILM_SETS && q.len + 8 <= NANO7_FILM_AU) {
            free(ctx.kept);
            ctx.kept = malloc(q.len + 8);
            if (!ctx.kept) {
                break;
            }
            memcpy(ctx.kept, ctx.mem, q.len + 8);
            ctx.kept_len = q.len;
            ctx.tries = 8;
            se_vdec_start_session(&ctx);
        } else if (q.what != NANO7_FILM_PICTURE ||
                   q.len > NANO7_FILM_OUT - NANO7_FILM_AU) {
            break;
        } else {
            CMBlockBufferRef block = NULL;
            CMSampleBufferRef sample = NULL;
            size_t sz = q.len;
            OSStatus err;

            ctx.rep = (Nano7FilmRep) { .err = -3 };
            if (!ctx.session && ctx.kept && ctx.tries > 0 &&
                se_vdec_stands_alone(ctx.mem + NANO7_FILM_AU, q.len)) {
                ctx.tries--;
                se_vdec_start_session(&ctx);
            }
            if (ctx.session) {
                err = CMBlockBufferCreateWithMemoryBlock(
                    NULL, ctx.mem + NANO7_FILM_AU, q.len, kCFAllocatorNull,
                    NULL, 0, q.len, 0, &block);
                if (!err) {
                    err = CMSampleBufferCreate(NULL, block, true, NULL, NULL,
                                               ctx.format, 1, 0, NULL, 1, &sz,
                                               &sample);
                }
                if (!err) {
                    err = VTDecompressionSessionDecodeFrame(
                        ctx.session, sample, 0, NULL, NULL);
                    VTDecompressionSessionWaitForAsynchronousFrames(ctx.session);
                }
                if (err) {
                    ctx.rep.err = err;
                }
                if (sample) {
                    CFRelease(sample);
                }
                if (block) {
                    CFRelease(block);
                }
            }
            if (!se_vdec_io(fd, true, &ctx.rep, sizeof(ctx.rep))) {
                break;
            }
        }
    }
    se_vdec_forget(&ctx);
    free(ctx.kept);
    close(fd);
    return NULL;
}
#endif /* NANO_SELF_IOS */

static bool film_start(Nano7Vdec *s)
{
#ifdef NANO_SELF_IOS
    int sv[2], one = 1;
    SeVdecArg *arg;

    if (film.fd) {
        return true;
    }
    if (film.starts++ >= 3) {
        return false;
    }
    if (!film.mem) {
        void *p = mmap(NULL, NANO7_FILM_SIZE * NANO7_FILM_JOBS,
                       PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        film.mem = p == MAP_FAILED ? NULL : p;
    }
    if (!film.mem || socketpair(AF_UNIX, SOCK_STREAM, 0, sv)) {
        film_stop("no memory");
        return false;
    }
    setsockopt(sv[0], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    setsockopt(sv[1], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    arg = malloc(sizeof(*arg));
    if (!arg) {
        close(sv[0]);
        close(sv[1]);
        film_stop("no memory");
        return false;
    }
    arg->fd = sv[1];
    arg->all = film.mem;
    if (pthread_create(&film.th, NULL, se_vdec_thread, arg) != 0) {
        free(arg);
        close(sv[0]);
        close(sv[1]);
        film_stop("cannot start thread");
        return false;
    }
    film.th_live = true;
    film.fd = sv[0];
    qemu_set_fd_handler(film.fd, film_answer, NULL, s);
    film.good = film.seen = 0;
    timer_mod(film.over, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + FILM_STAYS);
    s->set_new = true;
    s->again = 0;
    s->helper = s->since->len ? BEHIND : UP_TO_DATE;
    return true;
#else
    char path[1100], name[32];
    const char *helper = getenv("NANO7_VIDEODEC");
    uint32_t sz = 1024;
    posix_spawn_file_actions_t fa;
    int sv[2], fd, one = 1, err;
    char *argv[2] = { NULL, NULL }, *slash;

    if (film.fd) {
        return true;
    }
    if (film.starts++ >= 3) {
        return false;
    }
    if (!helper) {
        if (_NSGetExecutablePath(path, &sz) || !(slash = strrchr(path, '/'))) {
            return false;
        }
        strcpy(slash, "/videodec");
        helper = path;
    }
    snprintf(name, sizeof(name), "/n7film.%d", (int)getpid());
    shm_unlink(name);
    fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
    if (film.mem) {
        munmap(film.mem, NANO7_FILM_SIZE * NANO7_FILM_JOBS);
        film.mem = NULL;
    }
    if (fd >= 0 && !ftruncate(fd, NANO7_FILM_SIZE * NANO7_FILM_JOBS)) {
        void *p = mmap(NULL, NANO7_FILM_SIZE * NANO7_FILM_JOBS,
                       PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);

        film.mem = p == MAP_FAILED ? NULL : p;
    }
    shm_unlink(name);
    if (!film.mem || socketpair(AF_UNIX, SOCK_STREAM, 0, sv)) {
        if (fd >= 0) {
            close(fd);
        }
        film_stop("no memory");
        return false;
    }
    setsockopt(sv[0], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    fcntl(sv[0], F_SETFD, FD_CLOEXEC);
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, sv[1], 3);
    posix_spawn_file_actions_adddup2(&fa, fd, 4);
    argv[0] = (char *)helper;
    err = posix_spawn(&film.pid, helper, &fa, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    close(sv[1]);
    close(fd);
    film.fd = sv[0];
    if (err) {
        film.pid = 0;
        film_stop("cannot be started");
        return false;
    }
    qemu_set_fd_handler(film.fd, film_answer, NULL, s);
    film.good = film.seen = 0;
    timer_mod(film.over, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + FILM_STAYS);
    s->set_new = true;
    s->again = 0;
    s->helper = s->since->len ? BEHIND : UP_TO_DATE;
    return true;
#endif
}

/* the place of the next picture for the helper, and its memory */
static unsigned vdec_next(const Nano7Vdec *s)
{
    return (s->first + s->jobs) % NANO7_FILM_JOBS;
}

static uint8_t *vdec_mem(unsigned job)
{
    return film.mem + (size_t)job * NANO7_FILM_SIZE;
}

static bool film_ask(Nano7Vdec *s, uint32_t what, uint32_t len)
{
    Nano7FilmReq q = { what, len, vdec_next(s) };

    if (!film.fd) {
        return false;
    }
    if (write(film.fd, &q, sizeof(q)) != sizeof(q)) {
        film_stop("gone");
        return false;
    }
    return true;
}

/* 1: n bytes read, 0: nothing within ms, -1: the helper is gone */
static int film_read(void *p, size_t n, int ms)
{
    uint8_t *b = p;

    while (n) {
        struct pollfd f = { .fd = film.fd, .events = POLLIN };
        ssize_t k;

        if (poll(&f, 1, ms) == 0) {
            return 0;
        }
        k = read(film.fd, b, n);
        if (k > 0) {
            b += k;
            n -= k;
        } else if (!k || (errno != EINTR && errno != EAGAIN)) {
            return -1;
        }
    }
    return 1;
}

static uint32_t vdec_buf(Nano7Vdec *s, unsigned i)
{
    return REG(s, 0x1200 + 4 * (i & 0x7f)) << 10 & 0x7fffffff;
}

/* the pictures there are: the driver has up to 17 places */
static struct {
    uint32_t y, n;
} vdec_there[32];

static void vdec_note(uint32_t y)
{
    static uint32_t n;
    unsigned i;

    for (i = 0; i < ARRAY_SIZE(vdec_there) - 1 && vdec_there[i].y &&
         vdec_there[i].y != y; i++) {
    }
    vdec_there[i].y = y;
    vdec_there[i].n = ++n;
}

bool nano7_vdec_there(uint32_t y)
{
    const Nano7Vdec *s = &vdec;

    for (unsigned i = 0; i < s->jobs; i++) {
        if (s->job[(s->first + i) % NANO7_FILM_JOBS].y == (y & 0x7fffffff)) {
            return false;
        }
    }
    return true;
}

uint32_t nano7_vdec_serial(uint32_t y)
{
    for (unsigned i = 0; i < ARRAY_SIZE(vdec_there); i++) {
        if (vdec_there[i].y == (y & 0x7fffffff)) {
            return vdec_there[i].n;
        }
    }
    return 0;
}

/* a plane of the picture to the OS's buffer; from NULL: black */
static void vdec_plane(unsigned line, hwaddr at, const uint8_t *from,
                       unsigned w, unsigned h, unsigned rows, uint8_t black)
{
    hwaddr need = (hwaddr)line * rows, len = need;
    uint8_t *p = address_space_map(&address_space_memory, at, &len, true,
                                   MEMTXATTRS_UNSPECIFIED);

    if (p && len == need) {
        if (!from) {
            memset(p, black, need);
        } else if (w == line) {
            memcpy(p, from, (size_t)w * MIN(h, rows));
        } else {
            for (unsigned y = 0; y < MIN(h, rows); y++) {
                memcpy(p + (size_t)y * line, from + (size_t)y * w,
                       MIN(w, line));
            }
        }
    }
    if (p) {
        address_space_unmap(&address_space_memory, p, len, true, len);
    }
}

static void vdec_done(Nano7Vdec *s)
{
    s->busy = false;
    REG(s, 0x1074) = 1;
}

static void vdec_take(Nano7Vdec *s, const VdecJob *j, const Nano7FilmRep *a)
{
    const uint8_t *p = vdec_mem(j - s->job) + NANO7_FILM_OUT;
    size_t n = (size_t)a->w * a->h;

    if (a->err || n * 3 / 2 > NANO7_FILM_SIZE - NANO7_FILM_OUT) {
        static unsigned told;

        if (told++ < 8) {
            fprintf(stderr, "[nano7-vdec] picture not decoded: %d\n", a->err);
        }
        return;
    }
    vdec_plane(j->line, j->y, p, a->w, a->h, j->rows, 16);
    vdec_plane(j->line, j->c, p + n, a->w, a->h / 2, j->rows / 2, 128);
    vdec_note(j->y);
    if (++film.good == FILM_GOOD) {
        film.starts = 0;
    }
    if (s->trace) {
        fprintf(stderr, "[nano7-vdec] picture %u x %u, crc 0x%08x\n", a->w,
                a->h, (unsigned)crc32(0, p, n));
    }
}

static bool vdec_ask(Nano7Vdec *s);
static bool vdec_again(Nano7Vdec *s);

/* the helper's next answer; true: the OS waited for it, and goes on */
static bool vdec_answer(Nano7Vdec *s, int ms)
{
    Nano7FilmRep a;

    if (film_read(&a, sizeof(a), ms) <= 0) {
        film_stop("does not answer");
        s->helper = UP_TO_DATE;         /* as far as it goes */
    } else {
        const VdecJob *j = &s->job[s->first];

        s->first = (s->first + 1) % NANO7_FILM_JOBS;
        s->jobs--;
        if (s->helper == CATCHES_UP) {
            if (!vdec_again(s) && s->busy) {
                vdec_ask(s);
            }
        } else if (j->y) {
            vdec_take(s, j, &a);
        }
    }
    nano7_lcd_film_there();
    if (!s->busy || s->jobs == NANO7_FILM_JOBS || s->helper == CATCHES_UP) {
        return false;
    }
    vdec_done(s);
    return true;
}

static void film_answer(void *opaque)
{
    Nano7Vdec *s = opaque;
    struct pollfd f = { .fd = film.fd, .events = POLLIN };

    /* the vCPU may have read it while the main loop was on its way here */
    if (film.fd && poll(&f, 1, 0) > 0 && vdec_answer(s, 1000)) {
        qemu_irq_raise(s->irq);
    }
}

/* the OS does not wait for the interrupt any more */
static void vdec_finish(Nano7Vdec *s)
{
    while (s->busy && !vdec_answer(s, VDEC_WAIT)) {
    }
}

/* until every picture that the OS takes for decoded is in its buffers */
static void vdec_all(Nano7Vdec *s)
{
    while (s->busy || (s->jobs && s->job[s->first].y)) {
        if (vdec_answer(s, VDEC_WAIT)) {
            qemu_irq_raise(s->irq);
        }
    }
}

void nano7_vdec_close(void)
{
    QEMU_IOTHREAD_LOCK_GUARD();

    vdec_all(&vdec);
}

/* ---------------------------------------------------------- large films */
/*
 * The nano's OS restarts with a picture of 1280 x 720.  Of such a film it
 * sees another size (tools/medialib/film.c), and so asks for small pictures,
 * which the helper makes of the large ones.
 */
struct Nano7Small {
    char *path;
    struct { uint64_t off; GByteArray *b; } at[4];
    Nano7Small *next;
};

static struct {
    struct timespec seen;
    Nano7Small *film;           /* those of before stay, somebody has them */
    char **sets;                /* "<seen> <right> <width> <height>" */
} small;

static GByteArray *small_hex(const char *s, const char *end)
{
    GByteArray *a = g_byte_array_new();

    for (; s + 1 < end && g_ascii_isxdigit(*s) && g_ascii_isxdigit(s[1]);
         s += 2) {
        guint8 v = g_ascii_xdigit_value(*s) << 4 | g_ascii_xdigit_value(s[1]);

        g_byte_array_append(a, &v, 1);
    }
    return a;
}

static void small_film(char *s)
{
    char *t = strchr(s, '\t');
    Nano7Small *f;

    if (!t) {
        return;
    }
    *t++ = 0;
    f = g_new0(Nano7Small, 1);
    f->path = g_strdup(s);
    for (unsigned i = 0; i < ARRAY_SIZE(f->at) && *t; i++) {
        char *e;

        f->at[i].off = g_ascii_strtoull(t, &t, 10);
        t += strspn(t, " ");
        e = t + strcspn(t, " ");
        f->at[i].b = small_hex(t, e);
        t = e + strspn(e, " ");
    }
    f->next = small.film;
    small.film = f;
}

const Nano7Small *nano7_vdec_small(const char *dir, const char *path)
{
    g_autofree char *p = g_build_filename(dir, "films", NULL);
    g_autofree char *text = NULL;
    const Nano7Small *f;
    struct stat st;

    if (stat(p, &st)) {
        return NULL;
    }
    if ((st.st_mtimespec.tv_sec != small.seen.tv_sec ||
         st.st_mtimespec.tv_nsec != small.seen.tv_nsec) &&
        g_file_get_contents(p, &text, NULL, NULL)) {
        g_auto(GStrv) l = g_strsplit(text, "\n", -1);
        g_autoptr(GPtrArray) sets = g_ptr_array_new();

        small.seen = st.st_mtimespec;
        for (int i = 0; l[i]; i++) {
            if (g_str_has_prefix(l[i], "film ")) {
                small_film(l[i] + 5);
            } else if (g_str_has_prefix(l[i], "sets ")) {
                g_ptr_array_add(sets, g_strdup(l[i] + 5));
            }
        }
        g_ptr_array_add(sets, NULL);
        g_strfreev(small.sets);
        small.sets = (char **)g_ptr_array_free(g_steal_pointer(&sets), false);
    }
    for (f = small.film; f && strcmp(f->path, path); f = f->next) {
    }
    return f;
}

void nano7_vdec_seen(const Nano7Small *f, uint64_t off, uint8_t *b,
                     size_t len)
{
    for (unsigned i = 0; i < ARRAY_SIZE(f->at) && f->at[i].b; i++) {
        for (unsigned k = 0; k < f->at[i].b->len; k++) {
            uint64_t at = f->at[i].off + k;

            if (at >= off && at - off < len) {
                b[at - off] = f->at[i].b->data[k];
            }
        }
    }
}

/* the right parameter set for one that is of such a film, and its size */
static GByteArray *small_set(const uint8_t *b, unsigned len, uint16_t size[2])
{
    for (char **l = small.sets; l && *l; l++) {
        char *e = strchr(*l, ' ');
        g_autoptr(GByteArray) is = e ? small_hex(*l, e) : NULL;

        if (is && is->len == len && !memcmp(is->data, b, len)) {
            char *f = strchr(e + 1, ' ');
            char *end;

            if (f) {
                size[0] = g_ascii_strtoull(f, &end, 10);
                size[1] = g_ascii_strtoull(end, NULL, 10);
                return small_hex(e + 1, f);
            }
        }
    }
    return NULL;
}

/* the parameter sets as an avcC record, the length of a NAL unit in 4 bytes */
static bool vdec_sets(Nano7Vdec *s)
{
    uint8_t *mem = vdec_mem(vdec_next(s)), *o = mem;
    uint16_t size[4] = { REG(s, 0x1030) * 16, REG(s, 0x1034) * 16 };

    for (int type = 7; type <= 8; type++) {
        uint8_t *count;

        if (type == 7) {
            *o++ = 1;
            o += 3;                         /* the first set has them */
            *o++ = 0xff;
        }
        count = o++;
        *count = type == 7 ? 0xe0 : 0;
        for (unsigned i = 0; i < s->nsets; i++) {
            const uint8_t *b = s->set[i].b;
            unsigned len = s->set[i].len;
            uint16_t right[2];
            g_autoptr(GByteArray) large = NULL;

            if ((b[0] & 31) != type) {
                continue;
            }
            if (type == 7) {
                large = small_set(b, len, right);
                if (large) {
                    b = large->data;
                    len = large->len;
                    size[2] = size[0];
                    size[3] = size[1];
                    memcpy(size, right, sizeof(right));
                }
                if (*count == 0xe0) {
                    memcpy(mem + 1, b + 1, 3);
                }
            }
            stw_be_p(o, len);
            memcpy(o + 2, b, len);
            o += 2 + len;
            ++*count;
        }
        if (type == 7 && *count == 0xe0) {
            return false;
        }
    }
    memcpy(o, size, sizeof(size));
    s->set_new = false;
    return film_ask(s, NANO7_FILM_SETS, o - mem);
}

/* the next one of those pictures to the helper; false: it has them all */
static bool vdec_again(Nano7Vdec *s)
{
    uint32_t n;

    if (film_start(s) && (!s->set_new || vdec_sets(s)) &&
        s->again + sizeof(n) <= s->since->len) {
        memcpy(&n, s->since->data + s->again, sizeof(n));
        s->again += sizeof(n);
        if (n <= MIN(s->since->len - s->again,
                     NANO7_FILM_OUT - NANO7_FILM_AU)) {
            memcpy(vdec_mem(vdec_next(s)) + NANO7_FILM_AU,
                   s->since->data + s->again, n);
            s->again += n;
            if (film_ask(s, NANO7_FILM_PICTURE, n)) {
                s->job[vdec_next(s)].y = 0;
                s->jobs++;
                s->helper = CATCHES_UP;
                return true;
            }
        }
    }
    s->helper = UP_TO_DATE;
    return false;
}

/* n bytes of a picture that the helper gets; alone: it refers to no other */
static void vdec_keep(Nano7Vdec *s, const uint8_t *p, uint32_t n, bool alone)
{
    if (alone || s->since->len + n > VDEC_SINCE) {
        g_byte_array_set_size(s->since, 0);
    }
    if (alone || s->since->len) {
        g_byte_array_append(s->since, (const uint8_t *)&n, sizeof(n));
        g_byte_array_append(s->since, p, n);
    }
}

/* give the picture to the helper; false: there is none */
static bool vdec_ask(Nano7Vdec *s)
{
    uint8_t *mem, *o, *end;
    uint32_t pic = REG(s, 0x106c), at, n;
    uint8_t len[4];
    bool alone = false;

    s->y = vdec_buf(s, pic);
    s->c = vdec_buf(s, pic >> 8);
    s->line = (REG(s, 0x1030) & 0xff) * 16;
    s->rows = (REG(s, 0x1034) & 0xff) * 16;
    if (!film_start(s)) {
        vdec_plane(s->line, s->y, NULL, 0, 0, s->rows, 16);
        vdec_plane(s->line, s->c, NULL, 0, 0, s->rows / 2, 128);
        vdec_note(s->y);
        return false;
    }
    if (s->helper == CATCHES_UP || (s->helper == BEHIND && vdec_again(s))) {
        return true;            /* this one is next after those */
    }
    if (s->set_new && !vdec_sets(s)) {
        return false;
    }
    mem = vdec_mem(vdec_next(s));
    o = mem + NANO7_FILM_AU;
    end = mem + NANO7_FILM_OUT;
    if (!s->au_prefix || s->au_prefix > 4) {    /* not known: this slice */
        if (s->nal_len > end - o - 4) {
            return false;
        }
        stl_be_p(o, s->nal_len);
        address_space_read(&address_space_memory, s->nal,
                           MEMTXATTRS_UNSPECIFIED, o + 4, s->nal_len);
        alone = (o[4] & 31) == 5 && (o[5] & 0x80);      /* its first slice */
        o += 4 + s->nal_len;
    }
    for (at = 0; s->au_prefix && at + s->au_prefix < s->au_len; at += n) {
        address_space_read(&address_space_memory, s->au + at,
                           MEMTXATTRS_UNSPECIFIED, len, s->au_prefix);
        n = 0;
        for (unsigned i = 0; i < s->au_prefix; i++) {
            n = n << 8 | len[i];
        }
        at += s->au_prefix;
        if (n > s->au_len - at || n > end - o - 4) {
            break;
        }
        stl_be_p(o, n);
        address_space_read(&address_space_memory, s->au + at,
                           MEMTXATTRS_UNSPECIFIED, o + 4, n);
        alone |= n && (o[4] & 31) == 5;
        o += 4 + n;
    }
    n = o - mem - NANO7_FILM_AU;
    vdec_keep(s, mem + NANO7_FILM_AU, n, alone);
    if (!film_ask(s, NANO7_FILM_PICTURE, n)) {
        return false;
    }
    s->job[vdec_next(s)] = (VdecJob) { s->y, s->c, s->line, s->rows };
    s->jobs++;
    return true;
}

void nano7_vdec_picture(uint32_t driver)
{
    Nano7Vdec *s = &vdec;
    uint32_t w[4];              /* +12: where, how long, -, length's length */

    address_space_read(&address_space_memory, (driver & 0x7fffffff) + 12,
                       MEMTXATTRS_UNSPECIFIED, w, sizeof(w));
    s->au = le32_to_cpu(w[0]) & 0x7fffffff;
    s->au_len = le32_to_cpu(w[1]);
    s->au_prefix = le32_to_cpu(w[3]);
    s->given = false;
}

static void vdec_open(Nano7Vdec *s)
{
    uint8_t raw[VDEC_HEAD];
    uint32_t from = REG(s, 0x180c) & 0x7fffff, to = REG(s, 0x1810) & 0x7fffff;
    unsigned n, k = 0, zeros = 0, type;

    s->nal = vdec_buf(s, 0) + from;
    s->nal_len = to > from ? to - from : 0;
    n = MIN(s->nal_len, sizeof(raw));
    address_space_read(&address_space_memory, s->nal, MEMTXATTRS_UNSPECIFIED,
                       raw, n);
    memset(s->head, 0, sizeof(s->head));
    for (unsigned i = 0; i < n; i++) {
        if (zeros >= 2 && raw[i] == 3) {
            zeros = 0;
            continue;
        }
        zeros = raw[i] ? 0 : zeros + 1;
        s->head[k++] = raw[i];
    }
    s->bits = k * 8;
    s->at = 8;
    REG(s, 0x1628) = 0x100 | s->head[0];
    type = s->head[0] & 31;
    if (type == 7 || type == 8) {
        if (!s->set_last) {     /* another film */
            vdec_all(s);
            s->nsets = 0;
        }
        if (s->nsets < VDEC_SETS && n && s->nal_len <= sizeof(s->set[0].b)) {
            s->set[s->nsets].len = n;
            memcpy(s->set[s->nsets++].b, raw, n);
        }
        s->set_new = true;
    }
    s->set_last = type == 7 || type == 8;
}

/* n <= 32 bits from the place at; behind the end there are zeros */
static uint32_t vdec_peek(const Nano7Vdec *s, unsigned at, unsigned n)
{
    uint64_t v;

    if (!n || at / 8 >= VDEC_HEAD) {
        return 0;
    }
    v = ldq_be_p(s->head + at / 8);
    return v << (at % 8) >> (64 - n);
}

static uint32_t vdec_code(const Nano7Vdec *s, uint32_t cmd)
{
    unsigned z = 0;
    uint32_t v;

    while (z < 32 && s->at + z < s->bits && !vdec_peek(s, s->at + z, 1)) {
        z++;
    }
    if (z > 12) {
        return 0xc0 | z;
    }
    v = vdec_peek(s, s->at + z, z + 1) - 1;
    if (cmd == 3) {
        v = v & 1 ? (v + 1) / 2 : -(v / 2);
    }
    return v << 8 | 0x80 | (2 * z + 1);
}

static void vdec_slice(Nano7Vdec *s)
{
    uint32_t pic = REG(s, 0x106c);

    if (s->trace) {
        fprintf(stderr, "[nano7-vdec] slice type %u, %u bytes at 0x%08x of "
                "%u at 0x%08x, %u x %u, Y 0x%08x C 0x%08x\n", s->head[0] & 31,
                s->nal_len, (uint32_t)s->nal, s->au_len, (uint32_t)s->au,
                REG(s, 0x1030) * 16, REG(s, 0x1034) * 16,
                vdec_buf(s, pic), vdec_buf(s, pic >> 8));
    }
    vdec_finish(s);
    if (!s->given || !s->au_prefix) {
        s->given = true;
        if (vdec_ask(s) && (s->jobs == NANO7_FILM_JOBS ||
                            s->helper == CATCHES_UP)) {
            s->busy = true;
            return;
        }
    }
    vdec_done(s);
    qemu_irq_raise(s->irq);
}

static uint64_t vdec_read(void *opaque, hwaddr off, unsigned size)
{
    Nano7Vdec *s = opaque;
    uint32_t v;

    if (off == 0x1004) {
        return 0;
    }
    if (off == 0x1074) {
        vdec_finish(s);
    }
    if (off >= 0x1400 && off < 0x1480) {
        unsigned n = (off - 0x1400) / 4 ? (off - 0x1400) / 4 : 32;

        v = vdec_peek(s, s->at, n);
        s->at += n;
        return v;
    }
    if (off == 0x107c) {
        return vdec_code(s, REG(s, 0x1078));
    }
    return REG(s, off);
}

static void vdec_write(void *opaque, hwaddr off, uint64_t v, unsigned size)
{
    Nano7Vdec *s = opaque;

    switch (off) {
    case 0x1000:
        if (v & 1) {
            vdec_slice(s);
        }
        break;
    case 0x1074:
        REG(s, off) &= ~v;
        break;
    case 0x10c0:
        qemu_irq_lower(s->irq);
        break;
    case 0x1600:
        REG(s, off) = v & ~1;
        if (v & 1) {
            vdec_open(s);
        }
        break;
    default:
        REG(s, off) = v;
    }
}

void nano7_vdec_regs(uint32_t at, bool save)
{
    static const struct { uint16_t off, len; } part[] = {
        { 0, 0x340 }, { 0x400, 0x900 }, { 0x1200, 0x200 },
    };

    for (unsigned i = 0; i < ARRAY_SIZE(part); at += part[i++].len) {
        address_space_rw(&address_space_memory, at, MEMTXATTRS_UNSPECIFIED,
                         &REG(&vdec, part[i].off), part[i].len, save);
    }
}

/* ---------------------------------------------------------------- saves */
/*
 * At the end of media.bin, which versions without videos do not read: the
 * decoder as below, the pictures, how many bytes that is, "FILM".  Only while
 * a film is on the screen.
 */
#define FILM_MAGIC  0x4d4c4946u
#define KEPT(x)     { offsetof(Nano7Vdec, x), sizeof(vdec.x) }

static const struct { uint32_t at, len; } vdec_kept[] = {
    KEPT(regs), KEPT(head), KEPT(bits), KEPT(at), KEPT(nal), KEPT(nal_len),
    KEPT(set), KEPT(nsets), KEPT(set_last), KEPT(au), KEPT(au_len),
    KEPT(au_prefix), KEPT(given), KEPT(y), KEPT(c), KEPT(line), KEPT(rows),
};

bool nano7_vdec_save(FILE *f)
{
    Nano7Vdec *s = &vdec;
    uint32_t end[2] = { s->since->len, FILM_MAGIC };
    bool ok = true;

    if (!s->since->len || !nano7_lcd_film()) {
        return true;
    }
    for (unsigned i = 0; i < ARRAY_SIZE(vdec_kept); i++) {
        end[0] += vdec_kept[i].len;
        ok = ok && fwrite((char *)s + vdec_kept[i].at, vdec_kept[i].len, 1,
                          f) == 1;
    }
    return ok && fwrite(s->since->data, s->since->len, 1, f) == 1 &&
           fwrite(end, sizeof(end), 1, f) == 1;
}

void nano7_vdec_load(FILE *f)
{
    Nano7Vdec *s = &vdec;
    uint32_t end[2], len = 0;
    bool ok;

    if (film.fd) {              /* it is at another film, or another place */
        film_stop("another state");
        film.starts--;
    }
    s->busy = s->given = false;
    s->nsets = 0;
    s->helper = UP_TO_DATE;
    g_byte_array_set_size(s->since, 0);
    for (unsigned i = 0; i < ARRAY_SIZE(vdec_kept); i++) {
        len += vdec_kept[i].len;
    }
    if (!f || fseek(f, -(long)sizeof(end), SEEK_END) ||
        fread(end, sizeof(end), 1, f) != 1 || end[1] != FILM_MAGIC ||
        end[0] <= len || end[0] - len > VDEC_SINCE ||
        fseek(f, -(long)(end[0] + sizeof(end)), SEEK_END)) {
        return;
    }
    ok = true;
    for (unsigned i = 0; i < ARRAY_SIZE(vdec_kept); i++) {
        ok = ok && fread((char *)s + vdec_kept[i].at, vdec_kept[i].len, 1,
                         f) == 1;
    }
    g_byte_array_set_size(s->since, end[0] - len);
    if (!ok || fread(s->since->data, s->since->len, 1, f) != 1 ||
        s->nsets > VDEC_SETS || s->bits > VDEC_HEAD * 8) {
        s->nsets = 0;
        g_byte_array_set_size(s->since, 0);
        return;
    }
    vdec_again(s);              /* until somebody presses Play */
}

/* a save finds no picture half done */
static void vdec_stopped(void *opaque, bool running, RunState state)
{
    if (!running) {
        vdec_all(opaque);
    }
}

/* the OS starts anew, and has other things where the pictures were */
static void vdec_reset(void *opaque)
{
    Nano7Vdec *s = opaque;

    for (unsigned i = 0; i < NANO7_FILM_JOBS; i++) {
        s->job[i].y = 0;
    }
    s->busy = false;
}

static const MemoryRegionOps vdec_ops = {
    .read = vdec_read,
    .write = vdec_write,
    .endianness = DEVICE_NATIVE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
};

void nano7_vdec_attach(MemoryRegion *parent, hwaddr base, qemu_irq irq)
{
    Nano7Vdec *s = &vdec;

    s->irq = irq;
    s->since = g_byte_array_new();
    s->trace = getenv("NANO7_VDEC_TRACE");
    film.over = timer_new_ms(QEMU_CLOCK_REALTIME, film_over, s);
    film.reap = timer_new_ms(QEMU_CLOCK_REALTIME, film_reap, NULL);
    qemu_add_vm_change_state_handler(vdec_stopped, s);
    qemu_register_reset(vdec_reset, s);
    memory_region_init_io(&s->mr, NULL, &vdec_ops, s, "nano7-vdec", VDEC_SIZE);
    memory_region_add_subregion(parent, base, &s->mr);
}
