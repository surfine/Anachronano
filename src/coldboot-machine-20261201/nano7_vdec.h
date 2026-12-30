/*
 * nano7_vdec.h -- the H.264 decoder of the S5L8740.  See nano7_vdec.c.
 *
 * The pictures come from the host's own decoder, in a program of its own
 * (tools/native-run/videodec.c), as iOS 5 has it in a framework that must not
 * be loaded into the emulator there. Requests and answers go over a socket
 * (descriptor 3), the film and the pictures through memory both have (4).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_VDEC_H
#define NANO7_VDEC_H

#include <stdint.h>

#define NANO7_FILM_JOBS 3               /* pictures at a time, each with */
#define NANO7_FILM_AU   (1u << 16)      /* NAL units; parameter sets before it */
#define NANO7_FILM_OUT  (1u << 20)      /* the picture */
#define NANO7_FILM_SIZE (NANO7_FILM_OUT + 1280 * 736 * 3 / 2)

enum {
    NANO7_FILM_SETS = 1,        /* an avcC record, then 16 bits each: the
                                 * width and the height, and those the
                                 * pictures are to get (0: the same); no
                                 * answer */
    NANO7_FILM_PICTURE,         /* NAL units, each behind its length, 4 bytes */
};

typedef struct Nano7FilmReq {
    uint32_t what, len, job;    /* its memory begins at job * NANO7_FILM_SIZE */
} Nano7FilmReq;

/* the picture: Y, then Cb Cr (4:2:0), rows of w bytes without a gap */
typedef struct Nano7FilmRep {
    int32_t err;
    uint32_t w, h;
} Nano7FilmRep;

#ifndef NANO7_VIDEODEC
#include "exec/memory.h"
#include "hw/irq.h"

#define NANO7_IRQ_H264  35

void nano7_vdec_attach(MemoryRegion *parent, hwaddr base, qemu_irq irq);
/* the OS starts with a picture: where its driver keeps what it was given */
void nano7_vdec_picture(uint32_t driver);
/* the registers as the driver keeps them while the engine has no power, in
 * memory from there on: save them, or bring them back */
void nano7_vdec_regs(uint32_t at, bool save);
/* the OS closes the film, and gives the memory of its pictures back */
void nano7_vdec_close(void);
/* another number whenever there is a new picture whose Y begins there */
uint32_t nano7_vdec_serial(uint32_t y);
/* false: the OS takes it for decoded, but the helper still has it.
 * nano7_lcd_film_there is called when it comes. */
bool nano7_vdec_there(uint32_t y);
/* What the nano is to see of a film that is too large for it: opened by its
 * path here, NULL if it sees the film as it is; then b, which has the len
 * bytes of the file from off on, is changed where it has to be. dir: where
 * pixosync leaves "films" */
typedef struct Nano7Small Nano7Small;
const Nano7Small *nano7_vdec_small(const char *dir, const char *path);
void nano7_vdec_seen(const Nano7Small *f, uint64_t off, uint8_t *b,
                     size_t len);
/* the end of media.bin; f NULL: there is none */
bool nano7_vdec_save(FILE *f);
void nano7_vdec_load(FILE *f);
#endif

#endif
