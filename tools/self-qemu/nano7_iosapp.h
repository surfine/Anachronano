/*
 * nano7_iosapp.h -- C API between the iPhone SE app (arm64 iOS 15) and the
 * in-process nano 7 QEMU backends (JIT and TCTI).
 */
#ifndef NANO7_IOSAPP_H
#define NANO7_IOSAPP_H

#include <stddef.h>
#include <stdint.h>

/* pixels are 32-bit xRGB, little endian (BGRA in memory) */
typedef void (*nano_frame_cb)(const void *pixels, int width, int height,
                              int stride, void *ctx);
/* zero-copy IOSurface lender: LCD writes directly into the returned buffer */
typedef uint32_t *(*nano_surface_cb)(const uint32_t *fb);

/* Runs the emulator; blocks until it quits. Call once per process. */
int nano_qemu_main(int argc, char **argv);
void nano_ios_set_frame_cb(nano_frame_cb cb, void *ctx);
void nano_ios_set_surface_cb(nano_surface_cb cb);
/* x, y in frame pixels; down: 1 press, 0 release, -1 move only */
void nano_ios_touch(int x, int y, int down);
/* 1- or 2-finger multitouch for iPod nano 6G (count: 0..2, phase: >0 down/move, 0 up) */
void nano_ios_multitouch(int count, int x0, int y0, int x1, int y1, int phase);
/* 0 home, 1 power, 2 play, 3 volume up, 4 volume down */
void nano_ios_button(int btn, int down);
/* stop or resume the guest (the app going to the background) */
void nano_ios_set_paused(int paused);
/* request an immediate save of slot0 (non-blocking) */
void nano_ios_save_state(void);
/* synchronously save slot0 under BQL and optionally pause the VM */
int nano_ios_save_and_pause(int pause_after);
enum {
    NANO_SAVE = 1,
    NANO_LOAD = 2,
    NANO_RESET = 3,
    NANO_PROFILE = 4,
    NANO_PROFILE_GET = 5,
    NANO_RELOAD_DISK = 6,
    NANO_N6_REBOOT = 7,
    NANO_N7_BOOT = 8,
    /* 0: take NANO7_APPS again, 1: status, 2: restart the OS in place.
     * 3: as 0 without starting iOS. Status: 1 working, 2 done, 3 waits for Home, 4 needs a restart. */
    NANO_APPS = 9,
};
int nano_ios_control(int command, int value);
void nano_ios_quit(void);

#ifdef NANO_SELF_IOS
#include <stdbool.h>
/* nano7_ui.c / nano6_lcd.c -> the app: the panel changed (NULL: display off) */
void nano_ios_guest_frame(const uint32_t *frame);
void nano_ios_guest_frame_sized(const uint32_t *frame, int w, int h);
/* nano7_ui.c: trigger slot0 save from the main loop */
void nano7_ui_save_now(void);
bool nano7_ui_save_sync(bool pause_after);
#endif

extern void *(*nano_jit_rx_alloc)(size_t size);

#ifndef NANO_SELF_IOS
/* Legacy plain TCI interpreter build (linked optionally in self-use ClioPod). */
int nanotci_qemu_main(int argc, char **argv);
void nanotci_ios_set_frame_cb(nano_frame_cb cb, void *ctx);
void nanotci_ios_touch(int x, int y, int down);
void nanotci_ios_button(int btn, int down);
void nanotci_ios_set_paused(int paused);
void nanotci_ios_quit(void);

/* The threaded-interpreter build (TCTI), linked alongside JIT for fallback. */
int nanotcti_qemu_main(int argc, char **argv);
void nanotcti_ios_set_frame_cb(nano_frame_cb cb, void *ctx);
void nanotcti_ios_set_surface_cb(nano_surface_cb cb);
void nanotcti_ios_touch(int x, int y, int down);
void nanotcti_ios_multitouch(int count, int x0, int y0, int x1, int y1, int phase);
void nanotcti_ios_button(int btn, int down);
void nanotcti_ios_set_paused(int paused);
void nanotcti_ios_save_state(void);
int nanotcti_ios_save_and_pause(int pause_after);
int nanotcti_ios_control(int command, int value);
void nanotcti_ios_quit(void);
#endif

#endif
