/*
 * nano7_picmem.c -- more memory for the OS's pictures when it has none left.
 *
 * The OS keeps its pictures in three heaps: two of 1.6 MB for the program on
 * the screen and one of 5.6 MB for all.  With many homebrew programs on the
 * disk their icons take half of the last one for good when Settings is opened
 * for the first time; the Clock with its three pages then does not fit, and
 * the OS stops itself.  Its general heap has 6 MB or more to spare.
 *
 * Before the OS gives up it calls an empty function (PLACE; what a debug
 * version writes there is gone).  Here the thread gets a piece of the general
 * heap instead, by the OS's own functions and under the picture heap's lock,
 * adds it to the picture heap as one more free block, and tries again.  What
 * OpenGL draws with comes out of the same heap, so the graphics chip has to
 * see the piece as well: whole pages of it, in its own address space of 32 MB.
 * The OS uses the first 12 MB for what is there for good and goes on behind
 * that with what is not; the pieces go in from the end.
 *
 * How far it is stands in the thread's own registers, so several threads can
 * be here and a saved state has it all: r4 is the picture as before, r5 (the
 * manager, a fixed object) the piece, r6 (not in use there) the step.
 *
 * Addresses are RetailOS 1.1.2's.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_guest.h"
#include "nano7_osui.h"
#include "nano7_picmem.h"

#define CALLER      0x08065a52u     /* where PLACE comes back to: the end */
#define RETRY       0x08065a26u     /* the common heap once more */

#define OS_MANAGER  0x08909b60u     /* -> +28 the common heap's owner: +8 the
                                     * heap, +64 its lock */
#define OS_HEAP     0x08909134u     /* -> the general heap */
#define OS_ALLOC    0x0842b440u     /* (size, 2) -> 0 if there is none */
#define OS_LOCK     0x0842b490u     /* (lock) */
#define OS_UNLOCK   0x0842b496u
#define OS_GPU      0x089098b8u     /* -> the graphics chip's address space */
#define OS_GPU_AT   0x080c455cu     /* (OS_GPU, address) -> as the chip has it */
#define HEAP_ADD    0x0849d244u     /* (heap, block): into the free list */

/* a heap: +188 its size, +192 in use, +204 free blocks.  A block: its size
 * with bit 0 = free, bit 1 = the one before it is; a tag; the memory.  A free
 * one has its size in its last word, too. */
#define HEAP_VT     0x087e8d00u
#define FREE        1u
#define AFTER_FREE  2u

/* the chip's address space: a table for each 4 MB with the address in RAM of
 * every page; for every page of RAM where the chip has it; the lowest one it
 * has; 1 if all this is in use */
#define GPU_NONE    0xdbdbdbdbu
#define GPU_OF      124u
#define GPU_LOWEST  0x1008cu
#define GPU_READY   0x100d4u
#define GPU_END     (32u << 20)
#define GPU_FROM    (20u << 20)     /* the OS's part has never come so far */

#define PAGE        4096u
#define SPARE       (5u << 19)      /* what the general heap should keep */
#define STEP        0x50494300u

static uint32_t general_free(void)
{
    uint32_t h = g32(OS_HEAP);

    return in_ram(h, 208) && g32(h) == HEAP_VT ?
           g32(h + 188) - g32(h + 192) : 0;
}

/* where the chip's address v is looked up */
static uint32_t gpu_entry(uint32_t g, uint32_t v)
{
    uint32_t t = g32(g + (v >> 22) * 4);

    return in_ram(t, PAGE) ? t + (v >> 12 & 1023) * 4 : 0;
}

/* let the chip see these pages, one behind the other */
static bool gpu_map(uint32_t at, uint32_t end)
{
    uint32_t g = g32(OS_GPU), v = GPU_END, e;

    if (!in_ram(g, GPU_READY + 4) || g32(g + GPU_READY) != 1) {
        return false;
    }
    while (v > GPU_FROM && (e = gpu_entry(g, v - PAGE)) && g32(e) != GPU_NONE) {
        v -= PAGE;                  /* the pieces before */
    }
    if (v < GPU_FROM + (end - at)) {
        return false;
    }
    v -= end - at;
    for (uint32_t i = 0; i < end - at; i += PAGE) {
        e = gpu_entry(g, v + i);
        if (!e || g32(e) != GPU_NONE) {
            return false;
        }
    }
    for (; at < end; at += PAGE, v += PAGE) {
        p32(gpu_entry(g, v), at);
        p32(g + GPU_OF + (at >> 12 & 0x3fff) * 4, v);
        p32(g + GPU_LOWEST, MIN(g32(g + GPU_LOWEST), at));
    }
    return true;
}

/* how much to ask for, less than the last time */
static uint32_t piece(uint32_t need, uint32_t last)
{
    uint32_t has = general_free(), n;

    need = ROUND_UP(need + 256, PAGE) + 2 * PAGE;
    for (n = 2 << 20; n >= 256 << 10; n /= 2) {
        if (n < last && n >= need && has >= n + SPARE) {
            return n;
        }
    }
    return need < last && has >= need ? need : 0;
}

static bool known(void)
{
    static const uint32_t w[][2] = {
        { CALLER - 6, 0xf00f4628 }, { RETRY + 2, 0xd50706c0 },
        { OS_ALLOC, 0x4605b570 }, { OS_LOCK, 0xf7c86800 },
        { HEAP_ADD, 0x4605b570 }, { OS_GPU_AT, 0xf1a1b570 },
    };

    for (int i = 0; i < ARRAY_SIZE(w); i++) {
        if (g32(w[i][0]) != w[i][1]) {
            return false;
        }
    }
    return nano7_osui_call_ok();
}

static bool go(uint32_t *r, uint32_t fn, uint32_t a0, uint32_t a1, uint32_t a2,
               int step, uint32_t keep)
{
    uint32_t was[15], a[4] = { a0, a1, a2 };

    memcpy(was, r, sizeof(was));
    nano7_os_call(r, was, fn, a, 0, NANO7_PICMEM_PLACE);
    r[5] = keep;
    r[6] = STEP | step;
    return true;
}

bool nano7_picmem_hook(uint32_t *r)
{
    uint32_t mgr = g32(OS_MANAGER), own, heap, need, n, at;
    int step = (r[6] & ~7u) == STEP ? r[6] & 7 : 0;

    own = in_ram(mgr, 48) ? g32(mgr + 28) : 0;
    heap = in_ram(own, 72) ? g32(own + 8) : 0;
    need = in_ram(r[4], 52) ? g32(r[4] + 44) : 0;
    switch (step) {
    case 0:
        if (r[14] != (CALLER | 1) || !known() || !in_ram(heap, 208) ||
            g32(heap) != HEAP_VT || !need || need > 4 << 20 ||
            !(g32(r[4] + 20) & 0x10)) {     /* it must not go there */
            return false;
        }
        r[0] = 0;
        r[5] = UINT32_MAX;
        /* fall through */
    case 1:
        if (!r[0]) {
            n = piece(need, r[5]);
            if (n) {
                return go(r, OS_ALLOC, n, 2, 0, 1, n);
            }
            fprintf(stderr, "[nano7-picmem] no room for a picture of %u KB\n",
                    need >> 10);
            r[5] = mgr;
            r[14] = CALLER | 1;
            return true;
        }
        fprintf(stderr, "[nano7-picmem] %u KB more for the OS's pictures, for "
                "one of %u KB; the rest has %u KB\n", r[5] >> 10, need >> 10,
                general_free() >> 10);
        /* the size goes into the piece until the lock is there */
        p32(r[0], r[5]);
        return go(r, OS_LOCK, own + 64, 0, 0, 2, r[0]);
    case 2:
        at = ROUND_UP(r[5], PAGE);
        n = (r[5] + g32(r[5])) & -PAGE;
        if (!gpu_map(at, n)) {
            fprintf(stderr, "[nano7-picmem] the graphics chip has no address"
                    " for that\n");
        }
        n = (n - at - 8) & ~63u;
        p32(at, n | FREE);
        p32(at + 4, 0);
        p32(at + 8, 0);
        p32(at + n - 4, n);
        p32(at + n, 8 | AFTER_FREE);        /* the end: never free */
        p32(at + n + 4, 0x00240000);
        p32(heap + 188, g32(heap + 188) + n);
        p32(heap + 204, g32(heap + 204) + 1);
        return go(r, HEAP_ADD, heap, at, 0, 3, at);
    case 3:
        return go(r, OS_UNLOCK, own + 64, 0, 0, 4, 0);
    default:
        r[5] = mgr;
        r[6] = 0;
        r[14] = RETRY | 1;
        return true;
    }
}
