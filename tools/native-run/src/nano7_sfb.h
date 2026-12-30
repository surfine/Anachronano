/*
 * nano7_sfb.h -- the panel picture in surfaces shared with NanoOnTouch4.app.
 * See nano7_sfb.c.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_SFB_H
#define NANO7_SFB_H

/* find the app's surfaces; before nano7_nrun_early_init() unmaps the shared
 * cache's symbol tables (the frameworks do not work after that) */
void nano7_sfb_init(void);
bool nano7_sfb_on(void);
/* the panel shows px (240 x H XRGB; NULL: black), which differs from the
 * last frame in the rows y0 up to but not including y1. BQL held. */
void nano7_sfb_frame(const uint32_t *px, unsigned y0, unsigned y1);
/* record a frame timestamp in the shared ring (for machines not using nano7_lcd_sent) */
void nano7_sfb_sent(void);
/* no picture for the app now: a saved state is about to be loaded */
extern bool nano7_sfb_hold;

/* keep the CPU at its high clock for the next ms; after input; for a frame */
void nano7_boost(unsigned ms);
void nano7_boost_input(void);
void nano7_boost_frame(void);

/* ui/vnc.c: does a client wait for a picture (or for its disconnect)? */
bool nano7_vnc_wanted(void);

#endif
