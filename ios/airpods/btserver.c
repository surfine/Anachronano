/*
 * btserver.c -- AirPods control channel (AAP) inside iOS 5.1's BTServer.
 *
 * iOS 5 plays to AirPods as to any A2DP headset; what it lacks is Apple's
 * accessory protocol on L2CAP PSM 0x1001 (listening modes, battery, ears).
 * Loaded by Mobile Substrate, this opens that channel with BTServer's own
 * L2CAP functions once A2DP is up.
 *
 * Nothing is patched in the code: two pointers of the A2DP callback table (in
 * writable data) go through here.  All addresses belong to one build of
 * BTServer (iPod4,1 9B176); with any other the table stays as it is.
 *
 * Every function below that the stack calls runs with the stack's lock held:
 * no locking, no waiting.
 */
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <syslog.h>
#include <unistd.h>
#include "aap.h"
#include "airpods.h"

typedef uint8_t u8;
typedef uint16_t u16;

typedef struct {
    u16 mtu, flush, link;
    u8 depth, prio, mode, pad[3];
    uint32_t opt[3];
} L2cfg;
typedef struct {
    uint32_t type;
    const u8 *uuid;
    uint32_t pad[4];
} SecSvc;

typedef void (*ConnectCfm)(u16 cid, u16 in, u16 out, int status);
typedef void (*DisconnectInd)(u16 cid, int reason);
typedef void (*RecvInd)(u16 cid, u8 *data, u16 len);
typedef void (*WriteCfm)(u16 cid, const void *data, u16 len, int status);

typedef char L2cfg_is_24[sizeof(L2cfg) == 24 ? 1 : -1];
typedef char SecSvc_is_24[sizeof(SecSvc) == 24 || sizeof(void *) != 4 ? 1 : -1];

static const u8 image_uuid[16] = {
    0xf3, 0x60, 0x7d, 0x96, 0x48, 0xb9, 0x3b, 0xe6,
    0x9f, 0xbe, 0xc2, 0xe2, 0xe7, 0xbb, 0x7c, 0x97,
};
/* the functions used, and how they start */
enum { F_CONNECT, F_SEND, F_CLOSE, F_ACL, F_TIMER, F_CFM, F_DISC, F_COUNT };
static const struct { uint32_t at; u8 code[16]; } fn[F_COUNT] = {
    { 0xb68a8, { 0xf0,0xb5,0x03,0xaf,0x2d,0xe9,0x00,0x0d,
                 0x82,0xb0,0x84,0x46,0x65,0x20,0xcd,0xf8 } },
    { 0xb5870, { 0xf0,0xb5,0x03,0xaf,0x2d,0xe9,0x00,0x0d,
                 0x92,0xb0,0x14,0x46,0x02,0x46,0x65,0x20 } },
    { 0xb73d0, { 0x90,0xb5,0x01,0xaf,0x81,0xb0,0x69,0x46,
                 0x04,0x46,0xfd,0xf7,0xb5,0xfe,0x4f,0xf4 } },
    { 0xac350, { 0xb0,0xb5,0x02,0xaf,0x4a,0xf2,0xbe,0x41,
                 0xc0,0xf2,0x15,0x01,0x04,0x46,0x79,0x44 } },
    { 0xd0ce0, { 0xf0,0xb5,0x03,0xaf,0x2d,0xe9,0x00,0x0d,
                 0x82,0xb0,0x0c,0x46,0x01,0x93,0x00,0x90 } },
    { 0x80e90, { 0xb0,0xb5,0x02,0xaf,0x0c,0x46,0x05,0x46,
                 0x00,0xf0,0x66,0xfd,0x29,0x46,0x22,0x46 } },
    { 0x80ea8, { 0xb0,0xb5,0x02,0xaf,0x0c,0x46,0x05,0x46,
                 0x00,0xf0,0x5a,0xfd,0x29,0x46,0x22,0x46 } },
};
#define SLOT_CFM    0x11dc8c
#define SLOT_DISC   0x11dc90

static intptr_t slide;
#ifndef FN                      /* tests/ has a stand-in for the stack */
#define FN(i, type) ((type)(fn[i].at + slide + 1))
#endif

typedef int (*A2dpCb)(const u8 bd[6], int status);

static AirPodsShared *shm;
static const u8 aap_uuid[16] = {
    0x74, 0xec, 0x21, 0x72, 0x0b, 0xad, 0x4d, 0x01,
    0x8f, 0x77, 0x99, 0x7b, 0x2b, 0xe0, 0x72, 0x2a,
};
static SecSvc svc = { 0x00100003, aap_uuid };       /* the stack keeps it */
static const L2cfg cfg = { 672, 0, 5000, 4, 3 };

#define TICK        2       /* 0.1 s: how often requests are looked at */
#define FIRST       15      /* after A2DP came up: endpoint discovery first */
#define AGAIN       30
#define TRIES       3       /* a headset without AAP refuses the channel */

static struct {
    u8 bd[6];
    int a2dp;               /* the headset is connected */
    int opening, open;
    u16 cid;
    int tries;
    int armed;              /* the timer runs */
    int writing;
    unsigned step;          /* of the greeting */
    unsigned refused;       /* sends refused in a row */
    int ears;               /* buds in ears, -1: not told yet */
    int paused;             /* a bud was taken out: how many were in */
} g;

static void arm(u16 tenths);

/* A bud taken out pauses what plays (iOS's Music or whatever else holds the
 * controls), and back in its ear goes on, if this paused it.  Not on the
 * stack's thread. */
#ifndef MEDIA
#define MEDIA(on) media(on)
static void media(int on)
{
    static dispatch_queue_t q;
    static int (*command)(int, CFDictionaryRef);
    static void (*info)(dispatch_queue_t, void (^)(CFDictionaryRef));
    static int stopped;

    if (!q) {
        void *m = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/"
                         "MediaRemote", RTLD_LAZY);

        command = m ? dlsym(m, "MRMediaRemoteSendCommand") : NULL;
        info = m ? dlsym(m, "MRMediaRemoteGetNowPlayingInfo") : NULL;
        q = dispatch_queue_create("touch4.airpods", NULL);
    }
    if (!command || !info) {
        return;
    }
    if (on) {
        dispatch_async(q, ^{
            if (stopped) {
                stopped = 0;
                command(0, NULL);       /* play */
            }
        });
        return;
    }
    info(q, ^(CFDictionaryRef d) {
        CFNumberRef n = d ? CFDictionaryGetValue(d,
                CFSTR("kMRMediaRemoteNowPlayingInfoPlaybackRate")) : NULL;
        float rate = 0;

        if (n && CFNumberGetValue(n, kCFNumberFloatType, &rate) && rate > 0) {
            stopped = 1;
            command(1, NULL);           /* pause */
        }
    });
}
#endif

static void ears(int now)
{
    int was = g.ears;

    g.ears = now;
    if (was < 0) {
        return;
    }
    if (now < was && !g.paused) {
        g.paused = was;
        MEDIA(0);
    } else if (g.paused && now >= g.paused) {
        g.paused = 0;
        MEDIA(1);
    }
}

static void changed(void)
{
    if (shm) {
        __atomic_fetch_add(&shm->change, 1, __ATOMIC_RELEASE);
    }
}

static void set_state(uint32_t st)
{
    if (!shm) {
        return;
    }
    shm->state = st;
    if (st != AIRPODS_READY) {
        shm->mode = shm->allowed = shm->aware = 0;
        shm->left = shm->right = shm->kase = -1;
        shm->ear = 0;
        memset(shm->addr, 0, sizeof(shm->addr));
        shm->name[0] = shm->model[0] = 0;
        shm->ack = shm->seq;            /* too late for an old request */
    }
    changed();
}

static void on_written(u16 cid, const void *data, u16 len, int status)
{
    if (cid == g.cid) {
        g.writing = 0;
    }
}

static int put(const u8 *p, int len)
{
    int r;

    if (len <= 0) {
        return -1;
    }
    g.writing = 1;
    r = FN(F_SEND, int (*)(WriteCfm, u16, const u8 *, const void *, u16))(
            on_written, g.cid, NULL, p, len);
    if (r) {
        g.writing = 0;
        if (++g.refused < 5) {
            syslog(LOG_NOTICE, "airpods: send refused: 0x%x", r);
        }
    } else {
        g.refused = 0;
    }
    return r;
}

/* hello, what to report, which features the host has: in this order, one a
 * tick; then requests */
static void pump(void)
{
    u8 b[32];
    uint32_t seq;

    if (g.writing) {
        return;
    }
    switch (g.step) {
    case 0:
        g.step += !put(b, aap_encode_handshake(b, sizeof(b)));
        return;
    case 1:
        g.step += !put(b, aap_encode_subscribe(b, sizeof(b)));
        return;
    case 2:
        g.step += !put(b, aap_encode_feature_enable(b, sizeof(b),
                                                    AAP_FEATURES_DEFAULT));
        return;
    }
    if (!shm) {
        return;
    }
    seq = __atomic_load_n(&shm->seq, __ATOMIC_ACQUIRE);
    if (seq != shm->ack) {
        /* only the settings a user has a switch for */
        if ((shm->cmd != AAP_CTL_LISTENING_MODE || shm->arg < 1 || shm->arg > 4) &&
            (shm->cmd != AAP_CTL_CONV_AWARENESS || shm->arg < 1 || shm->arg > 2)) {
            shm->ack = seq;
        } else if (!put(b, aap_encode_control(b, sizeof(b), shm->cmd, shm->arg,
                                              0, 0, 0))) {
            shm->ack = seq;
        }
    }
}

static void on_data(u16 cid, u8 *data, u16 len)
{
    static unsigned logged;
    aap_event_t e;
    unsigned i;

    if (cid != g.cid || !shm) {
        return;
    }
    if (logged < 12) {
        logged++;
        syslog(LOG_NOTICE, "airpods: %u bytes, %02x%02x%02x%02x %02x%02x", len,
               len > 0 ? data[0] : 0, len > 1 ? data[1] : 0,
               len > 2 ? data[2] : 0, len > 3 ? data[3] : 0,
               len > 4 ? data[4] : 0, len > 5 ? data[5] : 0);
    }
    if (aap_decode(data, len, &e) != AAP_OK) {
        return;
    }
    switch (e.type) {
    case AAP_EVENT_LISTENING_MODE:
        shm->mode = e.u.listening_mode.mode;
        if (!shm->allowed) {            /* it has modes: a newer model */
            shm->allowed = 0x0f;
        }
        break;
    case AAP_EVENT_CONV_AWARENESS:
        shm->aware = e.u.conv_awareness.enabled ? 1 : 2;
        break;
    case AAP_EVENT_EAR_DETECTION:
        shm->ear = e.u.ear.primary | e.u.ear.secondary << 8;
        ears((e.u.ear.primary == AAP_EAR_IN_EAR) +
             (e.u.ear.secondary == AAP_EAR_IN_EAR));
        break;
    case AAP_EVENT_BATTERY:
        for (i = 0; i < e.u.battery.count; i++) {
            const aap_battery_entry_t *b = &e.u.battery.entries[i];

            if (b->component == AAP_BATT_COMP_LEFT) {
                shm->left = b->level;
            } else if (b->component == AAP_BATT_COMP_RIGHT) {
                shm->right = b->level;
            } else if (b->component == AAP_BATT_COMP_CASE) {
                shm->kase = b->level;
            } else if (b->component == AAP_BATT_COMP_SINGLE) {
                shm->left = shm->right = b->level;
            }
        }
        break;
    case AAP_EVENT_DEVICE_INFO: {
        uint32_t modes = aap_model_allowed_mode_mask(
                aap_model_find(0, e.u.device_info.model_number,
                               e.u.device_info.name));

        strlcpy(shm->name, e.u.device_info.name, sizeof(shm->name));
        strlcpy(shm->model, e.u.device_info.model_number, sizeof(shm->model));
        /* a model newer than the table still tells its mode */
        shm->allowed = modes || !shm->mode ? modes : 0x0f;
        break;
    }
    default:
        return;
    }
    changed();
}

static void on_connected(u16 cid, u16 in, u16 out, int status)
{
    if (cid != g.cid) {
        return;
    }
    syslog(LOG_NOTICE, "airpods: channel %u: status 0x%x, mtu %u/%u", cid, status,
           in, out);
    g.opening = 0;
    if (shm) {
        shm->error = status;
    }
    if (status) {
        g.cid = 0;
        set_state(AIRPODS_NONE);
        arm(AGAIN);
        return;
    }
    g.open = 1;
    g.step = 0;
    g.writing = 0;
    g.ears = -1;
    g.paused = 0;
    if (shm) {
        memcpy(shm->addr, g.bd, 6);
    }
    set_state(AIRPODS_READY);
    pump();                             /* the AirPods wait for the hello */
    arm(TICK);
}

static void on_closed(u16 cid, int reason)
{
    if (cid != g.cid) {
        return;
    }
    syslog(LOG_NOTICE, "airpods: channel closed: 0x%x", reason);
    g.open = g.opening = g.writing = 0;
    g.cid = 0;
    set_state(AIRPODS_NONE);
    arm(AGAIN);
}

static void on_timer(void *arg)
{
    int r;

    g.armed = 0;
    if (!g.a2dp) {
        return;
    }
    if (g.open) {
        pump();
        arm(TICK);
        return;
    }
    if (g.opening || g.tries >= TRIES ||
        !FN(F_ACL, void *(*)(const u8 *))(g.bd)) {
        return;
    }
    g.tries++;
    g.opening = 1;
    set_state(AIRPODS_CONNECTING);
    r = FN(F_CONNECT, int (*)(ConnectCfm, DisconnectInd, RecvInd, u16, const u8 *,
                              const L2cfg *, u16 *, const SecSvc *))(
            on_connected, on_closed, on_data, AAP_L2CAP_PSM, g.bd, &cfg, &g.cid,
            &svc);
    if (r) {
        syslog(LOG_NOTICE, "airpods: connect refused: 0x%x", r);
        if (shm) {
            shm->error = r;
        }
        g.opening = 0;
        g.cid = 0;
        set_state(AIRPODS_NONE);
        arm(AGAIN);
    }
}

static void arm(u16 tenths)
{
    static uint32_t id;

    if (!g.armed && g.a2dp) {
        g.armed = !FN(F_TIMER, int (*)(void (*)(void *), void *, u16, uint32_t *))(
                      on_timer, NULL, tenths, &id);
    }
}

/* a headset's A2DP is up */
static int a2dp_connected(const u8 bd[6], int status)
{
    u8 who[6];
    int r;

    memcpy(who, bd, 6);
    r = FN(F_CFM, A2dpCb)(bd, status);
    if (!status && !g.a2dp && !g.cid) {
        memcpy(g.bd, who, 6);
        g.a2dp = 1;
        g.tries = 0;
        syslog(LOG_NOTICE, "airpods: a headset is connected");
        arm(FIRST);
    }
    return r;
}

static int a2dp_gone(const u8 bd[6], int reason)
{
    if (g.a2dp && !memcmp(bd, g.bd, 6)) {
        g.a2dp = 0;
        if (g.open) {
            /* left open, it would keep the radio link up */
            FN(F_CLOSE, int (*)(u16))(g.cid);
        }
    }
    return FN(F_DISC, A2dpCb)(bd, reason);
}

/* the image is the build the addresses are from */
static int known(const struct mach_header *mh)
{
    const struct load_command *lc = (const void *)(mh + 1);
    uint32_t i;
    int same = 0;

    for (i = 0; i < mh->ncmds; i++) {
        if (lc->cmd == LC_UUID) {
            same = !memcmp(((const struct uuid_command *)lc)->uuid, image_uuid, 16);
        }
        lc = (const void *)((const char *)lc + lc->cmdsize);
    }
    for (i = 0; same && i < F_COUNT; i++) {
        same = !memcmp((const void *)(fn[i].at + slide), fn[i].code, 16);
    }
    return same && *(uint32_t *)(SLOT_CFM + slide) == fn[F_CFM].at + slide + 1 &&
           *(uint32_t *)(SLOT_DISC + slide) == fn[F_DISC].at + slide + 1;
}

__attribute__((constructor)) static void start(void)
{
    int fd;
    void *p;

    if (_dyld_get_image_header(0)->filetype != MH_EXECUTE) {
        return;
    }
    slide = _dyld_get_image_vmaddr_slide(0);
    if (!known(_dyld_get_image_header(0))) {
        syslog(LOG_NOTICE, "airpods: another BTServer: nothing done");
        return;
    }
    fd = shm_open(AIRPODS_SHM, O_RDWR | O_CREAT, 0666);
    if (fd >= 0) {
        ftruncate(fd, sizeof(AirPodsShared));       /* fails if it has a size */
        p = mmap(NULL, sizeof(AirPodsShared), PROT_READ | PROT_WRITE, MAP_SHARED,
                 fd, 0);
        close(fd);
        if (p != MAP_FAILED) {
            shm = p;
            shm->magic = AIRPODS_MAGIC;
            set_state(AIRPODS_NONE);
        }
    }
    *(uint32_t *)(SLOT_CFM + slide) = (uint32_t)(uintptr_t)a2dp_connected;
    *(uint32_t *)(SLOT_DISC + slide) = (uint32_t)(uintptr_t)a2dp_gone;
    syslog(LOG_NOTICE, "airpods: ready%s", shm ? "" : " (no shared memory)");
}
