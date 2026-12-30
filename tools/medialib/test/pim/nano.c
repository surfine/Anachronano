/*
 * nano.c -- the nano's side for cases.py: the real nano7_share.c, and in front
 * of it apps that ask for files the way the nano's do, function by function.
 *
 *   nano.run DIR COMMAND..
 *     cat PATH          read it all            head PATH    its first 28 bytes
 *     put PATH TEXT     write a file           rm PATH      mkdir PATH
 *     ls PATH           exists PATH            size PATH
 *     scan PATH         ls, and how each note begins (as the app does it: that
 *                       is read before the next name is asked for)
 *     save FILE         load FILE              (a saved state)
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include <assert.h>
#include "nano7_guest.h"
#include "nano7_osui.h"
#include "nano7_share.h"

uint8_t ram[RAM_LEN];
static const char *dir;

#define OBJ     0x08900000u
#define PATHAT  0x08901000u
#define BUF     0x08910000u
#define OUT     0x08902000u
#define STACK   0x08a00000u
#define BACK    0x09000001u

bool nano7_osui_call_ok(void)
{
    return true;
}

static struct { uint32_t fn, a[4], back; bool set; } os_call;

void nano7_os_call(uint32_t *r, const uint32_t *was, uint32_t fn,
                   const uint32_t a[4], uint32_t s1, uint32_t back)
{
    os_call.fn = fn;
    memcpy(os_call.a, a, sizeof(os_call.a));
    os_call.back = back;
    os_call.set = true;
    r[13] = was[13];
}

static uint32_t ask(int k, uint32_t a, uint32_t b, uint32_t c, uint32_t d)
{
    uint32_t r[15] = { a, b, c, d };

    r[4] = 0x44444444;
    r[13] = STACK;
    r[14] = BACK;
    if (!nano7_share_hook(k, dir, r)) {
        printf("(the nano's own disk)\n");
        exit(3);
    }
    if (!os_call.set) {
        assert(r[13] == STACK && r[14] == BACK && r[4] == 0x44444444);
    }
    return r[0];
}

static uint32_t text(const char *s)
{
    char p[256];

    snprintf(p, sizeof(p), "/Data/%s", s);
    memcpy(ram + (PATHAT - RAM_AT), p, strlen(p) + 1);
    return PATHAT;
}

static void cat(const char *p, uint32_t most)
{
    uint32_t n;

    ask(NANO7_SHARE_OPEN, OBJ, text(p), 1, 0);
    if (!ask(NANO7_SHARE_READY, OBJ, 0, 0, 0)) {
        ask(NANO7_SHARE_CLOSE, OBJ, 0, 0, 0);
        printf("(none)\n");
        return;
    }
    assert(!ask(NANO7_SHARE_READ, OBJ, most, BUF, OUT));
    n = g32(OUT);
    ask(NANO7_SHARE_CLOSE, OBJ, 0, 0, 0);
    fwrite(ram + (BUF - RAM_AT), n, 1, stdout);
    printf("\n");
}

static void head(const char *p)
{
    ask(NANO7_SHARE_OPEN, OBJ + 0x100, text(p), 1, 0);
    if (ask(NANO7_SHARE_READY, OBJ + 0x100, 0, 0, 0)) {
        assert(!ask(NANO7_SHARE_READ, OBJ + 0x100, 28, BUF, OUT));
    }
    ask(NANO7_SHARE_CLOSE, OBJ + 0x100, 0, 0, 0);
}

static void put(const char *p, const char *t)
{
    uint32_t n = strlen(t);

    ask(NANO7_SHARE_OPEN, OBJ, text(p), 0, 0);
    if (!ask(NANO7_SHARE_READY, OBJ, 0, 0, 0)) {
        ask(NANO7_SHARE_CLOSE, OBJ, 0, 0, 0);
        printf("(not possible)\n");
        return;
    }
    memcpy(ram + (BUF - RAM_AT), t, n);
    assert(!n || !ask(NANO7_SHARE_WRITE, OBJ, n, BUF, OUT));
    assert(!n || g32(OUT) == n);
    assert(!ask(NANO7_SHARE_CUT, OBJ, n, 0, 0));
    assert(!ask(NANO7_SHARE_FLUSH, OBJ, 0, 0, 0));
    ask(NANO7_SHARE_CLOSE, OBJ, 0, 0, 0);
}

static void ls(const char *p, bool heads)
{
    char note[256];

    ask(NANO7_SHARE_LIST, OBJ, text(p), 0, 0);
    for (;;) {
        os_call.set = false;
        if (!ask(NANO7_SHARE_NEXT, OBJ, 0x08903000, OUT, 0) && !os_call.set) {
            break;
        }
        assert(os_call.set && os_call.a[0] == 0x08903000 &&
               os_call.a[1] == OBJ && g32(STACK - 8) == 0x44444444 &&
               g32(STACK - 4) == BACK);
        printf("%s%s\n", (char *)ram + (OBJ - RAM_AT), g8(OUT) ? "/" : "");
        if (heads && !g8(OUT)) {
            snprintf(note, sizeof(note), "%s/%s", p,
                     (char *)ram + (OBJ - RAM_AT));
            os_call.set = false;
            head(note);
        }
    }
    os_call.set = false;
    ask(NANO7_SHARE_LISTED, OBJ, 0, 0, 0);
}

int main(int c, char **v)
{
    p32(0x080010b8, 0xbd102001);
    p32(0x084255d4, 0xf001b510);
    dir = v[1];
    for (int i = 2; i < c; i++) {
        const char *k = v[i];

        if (!strcmp(k, "cat") || !strcmp(k, "head")) {
            cat(v[++i], k[0] == 'c' ? 31743 : 28);
        } else if (!strcmp(k, "put")) {
            put(v[i + 1], v[i + 2]);
            i += 2;
        } else if (!strcmp(k, "rm")) {
            if (ask(NANO7_SHARE_REMOVE, text(v[++i]), 0, 0, 0)) {
                printf("(not possible)\n");
            }
        } else if (!strcmp(k, "mkdir")) {
            uint32_t r = ask(NANO7_SHARE_MKDIR, text(v[++i]), 0, 0, 0);

            if (r) {
                printf("(%u)\n", r);
            }
        } else if (!strcmp(k, "exists")) {
            printf("%u\n", ask(NANO7_SHARE_EXISTS, text(v[++i]), 0, 0, 0));
        } else if (!strcmp(k, "size")) {
            uint32_t r = ask(NANO7_SHARE_SIZE, text(v[++i]), OUT, 0, 0);

            printf("%d %u\n", r, g32(OUT));
        } else if (!strcmp(k, "ls") || !strcmp(k, "scan")) {
            ls(v[++i], k[0] == 's');
        } else if (!strcmp(k, "save") || !strcmp(k, "load")) {
            FILE *f = fopen(v[++i], k[0] == 's' ? "wb" : "rb");

            assert(f);
            if (k[0] == 's') {
                assert(nano7_share_save(f));
                fwrite("after it", 8, 1, f);
            } else {
                char b[9] = "";

                nano7_share_load(f);
                assert(fread(b, 8, 1, f) == 1 && !strcmp(b, "after it"));
            }
            fclose(f);
        } else {
            printf("? %s\n", k);
            return 2;
        }
    }
    return 0;
}
