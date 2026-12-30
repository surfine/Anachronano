/*
 * nano7_busy.c -- the OS's notes of what it is busy with, without messages.
 *
 * Before and after it reads the disk, decodes sound and so on, the OS notes
 * that, for the clock to stay up: 19 kinds of work, each of them on, off, or
 * on for some more time (30 ms after the disk).  Such a note is a message to a
 * thread of its own.  That one puts it into its tables, asks the PMU for one
 * bit, and tells the thread of the power manager whether there is any work at
 * all, each time: four changes of thread and a dozen calls of the kernel for
 * every read.  "Songs" opens with a thousand reads, and a third of the time
 * until the page moves went into this.
 *
 * Mostly there is no news: there was work before the note, and there is after
 * it.  While that thread only waits, its tables can be written without it.  It
 * finds them the next time it wakes up, for a message or because the time it
 * waits for is over.  So that is done here, and all other notes go the OS's
 * way.
 *
 * Addresses are RetailOS 1.1.2's.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_guest.h"
#include "nano7_busy.h"

#define KINDS       19
#define ON          0x08a8db98u     /* [kind], a byte */
#define LEFT        0x08a8dbacu     /* [kind]: for so many ticks, -1 no end */
#define NOTED       0x08a8dbf8u     /* [kind], a byte: the last note */
#define ANY         0x0890c510u     /* a kind that waits for power, or 0; is
                                     * any on */
#define TICKS       0x0890b964u     /* the kernel's */
#define THREAD      0x08aad970u     /* +12 its function, +16 its stack, +28
                                     * bits: what it waits for */
#define THREAD_FN   0x08566f8du
#define FOR_MESSAGE 0x20u
#define RECEIVE     5u

static uint8_t *ram;                /* the guest's, from 0x08000000 */

#define B(a)        (ram + (a) - 0x08000000)
#define W(a)        (*(uint32_t *)B(a))

static bool have_ram(void)
{
    hwaddr at, len = 0x04000000;
    MemoryRegion *mr;

    if (!ram) {
        RCU_READ_LOCK_GUARD();
        mr = address_space_translate(&address_space_memory, 0x08000000, &at,
                                     &len, true, MEMTXATTRS_UNSPECIFIED);
        if (memory_region_is_ram(mr) && len >= 0x04000000) {
            ram = (uint8_t *)memory_region_get_ram_ptr(mr) + at;
        }
    }
    return ram;
}

/*
 * What the thread does: 0 it is at work, 1 it waits for a message, 2 the same
 * for some time only.  Its stack has the registers (the pc may be one in
 * native-run's copies), then the frame of the call it waits in, which begins
 * with the kernel's number for that, then its own; there it keeps the tick at
 * which it began, by which it later tells how much of LEFT is over.
 */
static int waits(uint32_t *since)
{
    uint32_t sp = W(THREAD + 16);

    if (W(THREAD + 12) != THREAD_FN || !(W(THREAD + 28) & FOR_MESSAGE) ||
        (sp & 3) || !in_ram(sp, 0xc0) || sp >> 31 || W(sp + 0x40) != RECEIVE) {
        return 0;
    }
    if (W(sp + 0x6c) == 0x08566fd5) {
        *since = W(sp + 0x88);
        return 1;
    }
    if (W(sp + 0x9c) == 0x08566fc9) {
        *since = W(sp + 0xb8);
        return 2;
    }
    return 0;
}

bool nano7_busy_hook(uint32_t *r, bool begin)
{
    uint32_t kind = begin ? r[4] : r[0], since;
    int how, i;

    if (kind >= KINDS || (begin && ((r[13] & 3) || !in_ram(r[13], 48) ||
                                    r[13] >> 31)) ||
        !have_ram() || W(ANY) || !W(ANY + 4) || !(how = waits(&since))) {
        return false;
    }
    if (begin) {
        *B(ON + kind) = 1;
        W(LEFT + 4 * kind) = -1;
        *B(NOTED + kind) = 1;
        /* the end of the function: add sp, #40; pop {r4, pc} */
        r[0] = 1;
        r[4] = W(r[13] + 40);
        r[14] = W(r[13] + 44);
        r[13] += 48;
        return true;
    }
    /* the last one without an end: it has to watch the time from now on */
    for (i = 0; how == 1 && i < KINDS &&
                (i == kind || !*B(ON + i) || W(LEFT + 4 * i) != -1); i++) {
    }
    if (i == KINDS || (how == 2 && !r[1])) {
        return false;
    }
    if (!r[1]) {
        *B(ON + kind) = 0;
    }
    /* when its time is over it takes off what went by and 10 more */
    W(LEFT + 4 * kind) = r[1] ? W(TICKS) - since + r[1] + 10 : 0;
    *B(NOTED + kind) = 0;
    return true;
}
