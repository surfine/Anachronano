// SPDX-License-Identifier: MIT
/* Minimal RFB (VNC) client for driving the iPod nano 7G emulator from an
 * iOS 6 armv7 app.  Raw encoding only; 32bpp RGBX little-endian pixels.
 *
 * The QEMU nano7 machine exposes its LCD through QEMU's VNC server, so the
 * app only needs this client: render frames, send pointer/key events.
 */
#include "rfb.h"

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include <stdio.h>
#include <pthread.h>

struct rfb {
    int fd;
    int w, h;
    uint8_t *fb;                 /* w*h*4, RGBX */
    rfb_frame_cb cb;
    void *ud;
    int want_full;
    volatile int input_only;     /* no more update requests */
    pthread_mutex_t wlock;       /* serialises client->server messages */
};

static int send_all(int fd, const void *buf, size_t len)
{
    const uint8_t *p = buf;
    while (len) {
        ssize_t n = send(fd, p, len, 0);
        if (n < 0 && (errno == EINTR || errno == EAGAIN)) {
            continue;
        }
        if (n <= 0) {
            return -1;
        }
        p += n;
        len -= (size_t)n;
    }
    return 0;
}

/* the RFB client writes from the UI thread (pointer/keys/refresh) and from
 * the pump thread (next-update request): never let two messages interleave */
static int send_msg(rfb_t *r, const void *buf, size_t len)
{
    int rc;

    pthread_mutex_lock(&r->wlock);
    rc = send_all(r->fd, buf, len);
    pthread_mutex_unlock(&r->wlock);
    return rc;
}

static int recv_all(int fd, void *buf, size_t len)
{
    uint8_t *p = buf;
    while (len) {
        ssize_t n = recv(fd, p, len, 0);
        if (n < 0 && (errno == EINTR || errno == EAGAIN)) {
            continue;
        }
        if (n <= 0) {
            return -1;
        }
        p += n;
        len -= (size_t)n;
    }
    return 0;
}

static int rd16(const uint8_t *p)
{
    return (p[0] << 8) | p[1];
}

/* The pixel-format body is 16 bytes: bpp, depth, bigendian, truecolour,
 * red-max(2), green-max(2), blue-max(2), red-shift, green-shift, blue-shift,
 * padding(3).  Build it explicitly to avoid pack/order mistakes. */
static int set_pixel_format_exact(rfb_t *r)
{
    uint8_t msg[4 + 16];
    memset(msg, 0, sizeof(msg));
    msg[0] = 0;                        /* message type */
    msg[4] = 32;                       /* bits per pixel */
    msg[5] = 24;                       /* depth */
    msg[6] = 0;                        /* little endian flag */
    msg[7] = 1;                        /* true colour */
    msg[8] = 0; msg[9] = 255;          /* red max */
    msg[10] = 0; msg[11] = 255;        /* green max */
    msg[12] = 0; msg[13] = 255;        /* blue max */
    msg[14] = 0;                       /* red shift */
    msg[15] = 8;                       /* green shift */
    msg[16] = 16;                      /* blue shift */
    return send_msg(r, msg, sizeof(msg));
}

static int request_update(rfb_t *r, int incremental);

rfb_t *rfb_open(const char *host, int port, int shared)
{
    struct sockaddr_in sin;
    char ver[13];
    uint8_t ntypes = 0, types[32], chosen = 1;
    uint8_t result[4];
    uint8_t client_init = shared ? 1 : 0;
    uint8_t si[24];
    uint32_t namelen, i;
    uint8_t *name;
    rfb_t *r = calloc(1, sizeof(*r));

    if (!r) {
        return NULL;
    }
    pthread_mutex_init(&r->wlock, NULL);
    r->fd = socket(AF_INET, SOCK_STREAM, 0);
    if (r->fd < 0) {
        pthread_mutex_destroy(&r->wlock);
        free(r);
        return NULL;
    }
    memset(&sin, 0, sizeof(sin));
    sin.sin_family = AF_INET;
    sin.sin_port = htons((uint16_t)port);
    sin.sin_addr.s_addr = inet_addr(host);
    if (connect(r->fd, (struct sockaddr *)&sin, sizeof(sin)) < 0) {
        goto fail;
    }
    {
        int one = 1;
        setsockopt(r->fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    }

    if (recv_all(r->fd, ver, 12) < 0) {
        goto fail;
    }
    ver[12] = '\0';
    if (strncmp(ver, "RFB ", 4) != 0) {
        goto fail;
    }
    if (send_msg(r, "RFB 003.008\n", 12) < 0) {
        goto fail;
    }
    if (recv_all(r->fd, &ntypes, 1) < 0) {
        goto fail;
    }
    if (ntypes == 0) {
        goto fail;               /* server refused the version */
    }
    if (ntypes > sizeof(types)) {
        goto fail;
    }
    if (recv_all(r->fd, types, ntypes) < 0) {
        goto fail;
    }
    chosen = 0;
    for (i = 0; i < ntypes; i++) {
        if (types[i] == 1) {     /* None */
            chosen = 1;
            break;
        }
    }
    if (!chosen) {
        goto fail;               /* only VNC auth offered: no password support */
    }
    if (send_msg(r, &chosen, 1) < 0) {
        goto fail;
    }
    if (recv_all(r->fd, result, 4) < 0) {
        goto fail;
    }
    if ((result[0] | result[1] | result[2] | result[3]) != 0) {
        goto fail;
    }
    if (send_msg(r, &client_init, 1) < 0) {
        goto fail;
    }
    if (recv_all(r->fd, si, 24) < 0) {
        goto fail;
    }
    r->w = rd16(si);
    r->h = rd16(si + 2);
    namelen = ((uint32_t)si[20] << 24) | ((uint32_t)si[21] << 16) |
              ((uint32_t)si[22] << 8) | si[23];
    if (namelen > 0 && namelen < 4096) {
        name = malloc(namelen);
        if (name) {
            if (recv_all(r->fd, name, namelen) < 0) {
                free(name);
                goto fail;
            }
            free(name);
        }
    } else if (namelen >= 4096) {
        goto fail;
    }
    r->fb = calloc(1, (size_t)r->w * r->h * 4);
    if (!r->fb) {
        goto fail;
    }
    if (set_pixel_format_exact(r) < 0) {
        goto fail;
    }
    {
        uint8_t enc[4 + 4];
        int32_t raw = 0;
        memset(enc, 0, sizeof(enc));
        enc[0] = 2;              /* SetEncodings */
        enc[2] = 0; enc[3] = 1;  /* one encoding */
        raw = htonl(0);          /* Raw */
        memcpy(enc + 4, &raw, 4);
        if (send_msg(r, enc, sizeof(enc)) < 0) {
            goto fail;
        }
    }
    r->want_full = 0;
    /* the server sends nothing until asked: request the first full frame */
    if (request_update(r, 0) < 0) {
        goto fail;
    }
    return r;

fail:
    if (r->fd >= 0) {
        close(r->fd);
    }
    pthread_mutex_destroy(&r->wlock);
    free(r->fb);
    free(r);
    return NULL;
}

void rfb_set_frame_cb(rfb_t *r, rfb_frame_cb cb, void *ud)
{
    r->cb = cb;
    r->ud = ud;
}

int rfb_width(rfb_t *r) { return r->w; }
int rfb_height(rfb_t *r) { return r->h; }
uint8_t *rfb_pixels(rfb_t *r) { return r->fb; }

void rfb_request_full(rfb_t *r)
{
    r->want_full = 1;
}

/* ask for the whole screen right now (non-incremental): used by the app as a
 * keep-fresh poke so a static guest screen always reaches the display */
void rfb_refresh(rfb_t *r)
{
    request_update(r, 0);
}

/* the picture comes another way: only send input from now on */
void rfb_input_only(rfb_t *r)
{
    r->input_only = 1;
}

static int request_update(rfb_t *r, int incremental)
{
    uint8_t msg[10];

    if (r->input_only) {
        return 0;
    }
    memset(msg, 0, sizeof(msg));
    msg[0] = 3;                      /* FramebufferUpdateRequest */
    msg[1] = incremental ? 1 : 0;
    msg[6] = (uint8_t)(r->w >> 8);   msg[7] = (uint8_t)r->w;
    msg[8] = (uint8_t)(r->h >> 8);   msg[9] = (uint8_t)r->h;
    return send_msg(r, msg, sizeof(msg));
}

static int handle_fb_update(rfb_t *r)
{
    uint8_t hdr[3];              /* padding + number-of-rectangles */
    int nrects, i;

    if (recv_all(r->fd, hdr, 3) < 0) {
        return -1;
    }
    nrects = rd16(hdr + 1);
    if (getenv("RFB_DEBUG")) {
        fprintf(stderr, "fbu hdr: %02x %02x %02x -> nrects=%d\n",
                hdr[0], hdr[1], hdr[2], nrects);
    }
    for (i = 0; i < nrects; i++) {
        uint8_t rh[12];
        int x, y, w, h;
        int32_t enc;

        if (recv_all(r->fd, rh, 12) < 0) {
            return -1;
        }
        x = rd16(rh);
        y = rd16(rh + 2);
        w = rd16(rh + 4);
        h = rd16(rh + 6);
        memcpy(&enc, rh + 8, 4);
        enc = (int32_t)ntohl((uint32_t)enc);
        if (getenv("RFB_DEBUG")) {
            fprintf(stderr, "rect %d,%d %dx%d enc=%d\n", x, y, w, h, (int)enc);
        }
        if (enc == 0) {
            int row;
            if (x + w > r->w || y + h > r->h) {
                return -1;
            }
            /* Full-width rectangles (including page transitions) are
             * contiguous. recv_all already handles fragmented TCP reads. */
            if (w == r->w && h) {
                if (recv_all(r->fd, r->fb + (size_t)y * w * 4,
                             (size_t)w * h * 4) < 0) {
                    return -1;
                }
                continue;
            }
            for (row = 0; row < h; row++) {
                uint8_t *dst = r->fb + ((size_t)(y + row) * r->w + x) * 4;
                if (recv_all(r->fd, dst, (size_t)w * 4) < 0) {
                    return -1;
                }
            }
        } else {
            /* any other encoding was not requested: protocol error */
            fprintf(stderr, "unexpected encoding %d (%d,%d %dx%d)\n",
                    (int)enc, x, y, w, h);
            return -1;
        }
    }
    if (r->cb) {
        r->cb(r->ud, r->fb, r->w, r->h);
    }
    return 0;
}

int rfb_pump(rfb_t *r)
{
    uint8_t type;

    for (;;) {
        if (recv_all(r->fd, &type, 1) < 0) {
            return -1;
        }
        if (getenv("RFB_DEBUG")) {
            fprintf(stderr, "server msg type=%d\n", type);
        }
        switch (type) {
        case 0:
            if (handle_fb_update(r) < 0) {
                return -1;
            }
            return request_update(r, r->want_full ? 0 : 1), (r->want_full = 0), 0;
        case 1: {                /* SetColourMapEntries */
            uint8_t h[5];
            int n;
            if (recv_all(r->fd, h, 5) < 0) {
                return -1;
            }
            n = rd16(h + 3);
            {
                uint8_t *buf = malloc((size_t)n * 6);
                if (!buf) {
                    return -1;
                }
                if (recv_all(r->fd, buf, (size_t)n * 6) < 0) {
                    free(buf);
                    return -1;
                }
                free(buf);
            }
            break;
        }
        case 2:                  /* Bell */
            break;
        case 3: {                /* ServerCutText */
            uint8_t h[7];
            uint32_t n;
            if (recv_all(r->fd, h, 7) < 0) {
                return -1;
            }
            n = ((uint32_t)h[3] << 24) | ((uint32_t)h[4] << 16) |
                ((uint32_t)h[5] << 8) | h[6];
            while (n) {
                uint8_t tmp[1024];
                size_t chunk = n > sizeof(tmp) ? sizeof(tmp) : n;
                if (recv_all(r->fd, tmp, chunk) < 0) {
                    return -1;
                }
                n -= (uint32_t)chunk;
            }
            break;
        }
        default:
            return -1;
        }
    }
}

void rfb_pointer(rfb_t *r, int down, int x, int y)
{
    uint8_t msg[6];
    msg[0] = 5;                      /* PointerEvent */
    msg[1] = down ? 1 : 0;
    msg[2] = (uint8_t)(x >> 8);
    msg[3] = (uint8_t)x;
    msg[4] = (uint8_t)(y >> 8);
    msg[5] = (uint8_t)y;
    if (send_msg(r, msg, sizeof(msg)) < 0) {
        return;
    }
    request_update(r, 1);
}

void rfb_key(rfb_t *r, int down, uint32_t keysym)
{
    uint8_t msg[8];
    msg[0] = 4;                      /* KeyEvent */
    msg[1] = down ? 1 : 0;
    msg[2] = 0; msg[3] = 0;
    msg[4] = (uint8_t)(keysym >> 24);
    msg[5] = (uint8_t)(keysym >> 16);
    msg[6] = (uint8_t)(keysym >> 8);
    msg[7] = (uint8_t)keysym;
    if (send_msg(r, msg, sizeof(msg)) < 0) {
        return;
    }
    request_update(r, 1);
}

void rfb_close(rfb_t *r)
{
    if (!r) {
        return;
    }
    if (r->fd >= 0) {
        close(r->fd);
    }
    free(r->fb);
    pthread_mutex_destroy(&r->wlock);
    free(r);
}
