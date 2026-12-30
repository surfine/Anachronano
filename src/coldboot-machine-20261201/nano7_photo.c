/*
 * nano7_photo.c -- iOS's photos as pixels for the nano, made when it reads
 * them.
 *
 * The nano 7 keeps each photo as 480 x 864 raw RGB565 pixels, 829,440 bytes,
 * in /Photos/Thumbs/F1007_1.ithmb.  A few hundred of them would fill the
 * touch, so that file is only a list here (tools/medialib writes it):
 *
 *   N7PHOTO1
 *   <width> <height>\t<picture>        one line per frame
 *
 * and a frame is made from the picture when the OS asks for it: width x
 * height pixels in the middle of black.  A picture that is gone is black.
 *
 * Another program makes them, NANO7_PHOTO_HELPER with the argument -r
 * (tools/medialib/pixosync): it gets the lines of the list and answers each
 * with the frame.  The native engine on the touch 4 has the nano's device
 * registers where iOS keeps the data of its frameworks, so ImageIO cannot run
 * in this process.
 *
 * A thread asks for the frames.  After the one that is wanted ("+" before its
 * line) the next one in the same direction is made ahead, because the OS's
 * viewer loads it after the next swipe.  After IDLE_S seconds without a call
 * the frames are given back, and the helper ends.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "qemu/main-loop.h"
#include "qemu/thread.h"
#include "qemu/bswap.h"
#include "nano7_photo.h"

#include <spawn.h>
#include <sys/socket.h>
#include <sys/wait.h>

extern char **environ;

#define FRAMES      3
#define IDLE_S      20
#define HELPER_S    20              /* no picture takes that long */

struct Nano7Photos {
    char **line;                    /* line[1 + n]: frame n */
    uint32_t n;
};

typedef struct Frame {
    const Nano7Photos *of;          /* NULL: free */
    uint32_t n;
    uint64_t used;
    uint8_t *px;
} Frame;

static struct {
    QemuMutex lock;
    QemuCond work, done;
    bool ready, running, soon;
    Frame f[FRAMES];
    uint64_t clock;
    /* what the thread is to do: want first (someone waits), then ahead */
    const Nano7Photos *of;
    int64_t want, ahead, doing, last;
    int64_t began, usual;           /* µs; ms that one takes of late */
    unsigned made, ms;
} ph;

/* ------------------------------------------------------------ one frame */
static struct {
    pid_t pid;
    int fd;                         /* -1: not running */
} helper = { .fd = -1 };

static void helper_end(void)
{
    if (helper.fd >= 0) {
        close(helper.fd);
        helper.fd = -1;
        kill(helper.pid, SIGKILL);
        waitpid(helper.pid, NULL, 0);
    }
}

static bool helper_start(void)
{
    const char *e = getenv("NANO7_PHOTO_HELPER");
    char *argv[] = { (char *)e, (char *)"-r", NULL };
    int sv[2], one = 1, big = 256 * 1024;
    struct timeval most = { .tv_sec = HELPER_S };
    posix_spawn_file_actions_t fa;
    static bool said;
    bool ok;

    if (!e || !*e || socketpair(AF_UNIX, SOCK_STREAM, 0, sv)) {
        ok = false;
    } else {
#ifdef SO_NOSIGPIPE
        setsockopt(sv[0], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
        setsockopt(sv[0], SOL_SOCKET, SO_RCVTIMEO, &most, sizeof(most));
        setsockopt(sv[0], SOL_SOCKET, SO_RCVBUF, &big, sizeof(big));
        setsockopt(sv[1], SOL_SOCKET, SO_SNDBUF, &big, sizeof(big));
        fcntl(sv[0], F_SETFD, FD_CLOEXEC);
        fcntl(sv[1], F_SETFD, FD_CLOEXEC);
        posix_spawn_file_actions_init(&fa);
        posix_spawn_file_actions_adddup2(&fa, sv[1], 0);
        posix_spawn_file_actions_adddup2(&fa, sv[1], 1);
        ok = !posix_spawn(&helper.pid, e, &fa, NULL, argv, environ);
        posix_spawn_file_actions_destroy(&fa);
        close(sv[1]);
        if (ok) {
            helper.fd = sv[0];
        } else {
            close(sv[0]);
        }
    }
    if (!ok && !said) {
        said = true;
        fprintf(stderr, "[nano7-photo] NANO7_PHOTO_HELPER does not start: "
                "photos are black\n");
    }
    return ok;
}

static void make(const char *line, bool wanted, uint8_t *out)
{
    g_autofree char *q = g_strconcat(wanted ? "+" : "", line, "\n", NULL);
    size_t len = strlen(q), at = 0;
    ssize_t k;

    if (helper.fd >= 0 || helper_start()) {
        if (write(helper.fd, q, len) == (ssize_t)len) {
            while (at < NANO7_PHOTO_BYTES &&
                   ((k = read(helper.fd, out + at, NANO7_PHOTO_BYTES - at)) > 0 ||
                    (k < 0 && errno == EINTR))) {
                at += MAX(k, 0);
            }
        }
        if (at < NANO7_PHOTO_BYTES) {   /* a picture that brought it down */
            helper_end();
        }
    }
    memset(out + at, 0, NANO7_PHOTO_BYTES - at);
}

/* ----------------------------------------------------------- the thread */
static Frame *frame_of(const Nano7Photos *p, int64_t n)
{
    for (int i = 0; i < FRAMES; i++) {
        if (ph.f[i].of == p && ph.f[i].n == n) {
            return &ph.f[i];
        }
    }
    return NULL;
}

static void *photo_thread(void *opaque)
{
    qemu_mutex_lock(&ph.lock);
    for (;;) {
        int64_t n = ph.want >= 0 ? ph.want : ph.ahead;
        bool wanted = ph.want >= 0;
        const Nano7Photos *p = ph.of;
        Frame *f = &ph.f[0];
        uint8_t *px;
        int64_t t;

        if (ph.soon) {
            ph.soon = false;
            if (helper.fd < 0) {
                qemu_mutex_unlock(&ph.lock);
                helper_start();
                qemu_mutex_lock(&ph.lock);
                continue;
            }
        }
        if (n < 0 || !p) {
            if (!qemu_cond_timedwait(&ph.work, &ph.lock, IDLE_S * 1000) &&
                ph.want < 0 && ph.ahead < 0) {
                break;
            }
            continue;
        }
        if (ph.ahead == n) {
            ph.ahead = -1;
        }
        if (n >= p->n || frame_of(p, n)) {
            if (n == ph.want) {
                ph.want = -1;
                qemu_cond_broadcast(&ph.done);
            }
            continue;
        }
        for (int i = 1; i < FRAMES; i++) {      /* the one not used longest */
            if (f->of && (!ph.f[i].of || ph.f[i].used < f->used)) {
                f = &ph.f[i];
            }
        }
        f->of = NULL;
        px = f->px ?: g_malloc(NANO7_PHOTO_BYTES);
        f->px = NULL;
        ph.doing = n;
        ph.began = g_get_monotonic_time();
        qemu_mutex_unlock(&ph.lock);
        make(p->line[1 + n], wanted, px);
        qemu_mutex_lock(&ph.lock);
        t = (g_get_monotonic_time() - ph.began) / 1000;
        ph.usual = (3 * ph.usual + t) / 4;
        ph.doing = -1;
        ph.made++;
        ph.ms += t;
        f->px = px;
        if (ph.of == p) {
            f->of = p;
            f->n = n;
            f->used = ++ph.clock;
        }
        if (n == ph.want) {
            ph.want = -1;
        }
        qemu_cond_broadcast(&ph.done);
    }
    for (int i = 0; i < FRAMES; i++) {
        ph.f[i].of = NULL;
        g_clear_pointer(&ph.f[i].px, g_free);
    }
    helper_end();
    ph.running = false;
    qemu_mutex_unlock(&ph.lock);
    return NULL;
}

static void photo_end(void)
{
    if (ph.made) {
        fprintf(stderr, "[nano7-photo] %u pictures made, %u ms each\n",
                ph.made, ph.ms / ph.made);
    }
}

static void init(void)
{
    if (!ph.ready) {
        qemu_mutex_init(&ph.lock);
        qemu_cond_init(&ph.work);
        qemu_cond_init(&ph.done);
        ph.want = ph.ahead = ph.doing = ph.last = -1;
        ph.usual = 60;
        atexit(photo_end);
        ph.ready = true;
    }
}

static void wake(void)
{
    if (!ph.running) {
        QemuThread t;

        ph.running = true;
        ph.doing = -1;
        qemu_thread_create(&t, "photo", photo_thread, NULL,
                           QEMU_THREAD_DETACHED);
    }
    qemu_cond_signal(&ph.work);
}

/* frame n is what the OS waits for */
static void ask_for(const Nano7Photos *p, uint32_t n)
{
    ph.of = p;
    ph.want = n;
    wake();
}

void nano7_photos_soon(void)
{
    init();
    qemu_mutex_lock(&ph.lock);
    if (!ph.running) {
        ph.soon = true;
        wake();
    }
    qemu_mutex_unlock(&ph.lock);
}

/* Each question costs a millisecond (a timer, an interrupt, a change of
 * threads in the OS), which the picture then takes longer: few of them, and
 * closer together when it is nearly done. */
unsigned nano7_photos_wait(Nano7Photos *p, uint64_t off, size_t len)
{
    uint32_t n = off / NANO7_PHOTO_STEP, end = (off + len - 1) / NANO7_PHOTO_STEP;
    int64_t left = 0;

    if (off % NANO7_PHOTO_STEP >= NANO7_PHOTO_BYTES) {
        n++;
    }
    qemu_mutex_lock(&ph.lock);
    for (; !left && n <= end && n < p->n; n++) {
        Frame *f = frame_of(p, n);

        if (f) {
            f->used = ++ph.clock;
            continue;
        }
        left = ph.doing < 0 ? ph.usual :
               MAX(ph.usual - (g_get_monotonic_time() - ph.began) / 1000, 0) +
               (ph.doing == n ? 0 : ph.usual);
        left = MIN(MAX(left * 3 / 4, 4), 100);
        ask_for(p, n);
    }
    qemu_mutex_unlock(&ph.lock);
    return left;
}

void nano7_photos_read(Nano7Photos *p, uint64_t off, uint8_t *b, size_t len)
{
    bool bql = qemu_mutex_iothread_locked();

    if (bql) {
        qemu_mutex_unlock_iothread();   /* a thread that waits for the lock
                                         * below never has this one */
    }
    qemu_mutex_lock(&ph.lock);
    while (len) {
        uint32_t n = off / NANO7_PHOTO_STEP, at = off % NANO7_PHOTO_STEP;
        size_t k = MIN(len, (at < NANO7_PHOTO_BYTES ? NANO7_PHOTO_BYTES :
                             NANO7_PHOTO_STEP) - at);
        Frame *f;

        if (n >= p->n || at >= NANO7_PHOTO_BYTES) {
            memset(b, 0, k);
            off += k;
            b += k;
            len -= k;
            continue;
        }
        while (!(f = frame_of(p, n))) {
            ask_for(p, n);
            qemu_cond_wait(&ph.done, &ph.lock);
        }
        f->used = ++ph.clock;
        memcpy(b, f->px + at, k);
        if (n != ph.last) {
            ph.of = p;
            ph.ahead = n < ph.last ? (int64_t)n - 1 : n + 1;
            ph.last = n;
            qemu_cond_signal(&ph.work);
        }
        off += k;
        b += k;
        len -= k;
    }
    qemu_mutex_unlock(&ph.lock);
    if (bql) {
        qemu_mutex_lock_iothread();
    }
}

Nano7Photos *nano7_photos_open(const char *list)
{
    Nano7Photos *p = g_new0(Nano7Photos, 1);
    g_autofree char *text = NULL;

    init();
    if (!g_file_get_contents(list, &text, NULL, NULL) ||
        !g_str_has_prefix(text, "N7PHOTO1\n")) {
        fprintf(stderr, "[nano7-photo] no list of photos: %s\n", list);
        return p;
    }
    p->line = g_strsplit(text, "\n", -1);
    p->n = g_strv_length(p->line) - 1;
    return p;
}

void nano7_photos_close(Nano7Photos *p)
{
    if (!p) {
        return;
    }
    qemu_mutex_lock(&ph.lock);
    ph.of = NULL;
    ph.want = ph.ahead = ph.last = -1;
    while (ph.doing >= 0) {
        qemu_cond_wait(&ph.done, &ph.lock);
    }
    for (int i = 0; i < FRAMES; i++) {
        if (ph.f[i].of == p) {
            ph.f[i].of = NULL;
        }
    }
    qemu_mutex_unlock(&ph.lock);
    g_strfreev(p->line);
    g_free(p);
}
