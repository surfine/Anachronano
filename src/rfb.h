// SPDX-License-Identifier: MIT
/* Minimal RFB (VNC) client for the iPod nano 7G emulator on iOS 6.
 * Only raw encoding, 32bpp RGBX pixel format; pointer = absolute touch. */
#ifndef NANO_RFB_H
#define NANO_RFB_H

#include <stdint.h>

typedef struct rfb rfb_t;
typedef void (*rfb_frame_cb)(void *ud, const uint8_t *rgba, int w, int h);

rfb_t *rfb_open(const char *host, int port, int shared);
/* read one server message and handle it; 0 = ok, -1 = error/closed */
int rfb_pump(rfb_t *r);
int rfb_width(rfb_t *r);
int rfb_height(rfb_t *r);
uint8_t *rfb_pixels(rfb_t *r);
void rfb_set_frame_cb(rfb_t *r, rfb_frame_cb cb, void *ud);
void rfb_request_full(rfb_t *r);
void rfb_refresh(rfb_t *r);
void rfb_input_only(rfb_t *r);
void rfb_pointer(rfb_t *r, int down, int x, int y);
void rfb_key(rfb_t *r, int down, uint32_t keysym);
void rfb_close(rfb_t *r);

#endif
