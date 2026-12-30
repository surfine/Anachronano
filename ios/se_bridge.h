// SPDX-License-Identifier: MIT
/*
 * se_bridge.h -- iPhone SE (arm64 iOS 15) in-process QEMU bridge, triple-buffered
 * IOSurface display, B0 benchmark hooks, and read-only iOS 15 interop helpers.
 * Compiled only on arm64 (SE); touch 4 (armv7) never includes or links this.
 */
#ifndef NANO_SE_BRIDGE_H
#define NANO_SE_BRIDGE_H

#if defined(__aarch64__)

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

enum {
    NANO_MODEL_NANO7 = 0,
    NANO_MODEL_NANO6 = 1,
};

/* Active emulated iPod nano model (persisted in NSUserDefaults "NanoModel"). */
int nano_se_model(void);
void nano_se_set_model(int model);
NSString *nano_se_model_dir(int model);
int nano_se_control(int command, int value);
int nano_se_reload_nano6_mode(NSString *nano6Dir, NSString *mode);
int nano_se_reload_nano6_disk(NSString *nano6Dir);
int nano_se_reload_nano7_nand(NSString *nanoDir);
int nano_se_model_ready(int model);
int nano_se_lcd_w(void);
int nano_se_lcd_h(void);

/* 1 if this process can map executable JIT pages (split-wx or MAP_JIT). */
int nano_se_can_jit(void);
/* 1 if iOS 26+ still needs StikDebug before JIT can start. */
int nano_se_waiting_for_jit(void);
/* 1 if TCTI fallback is active (either no JIT or -nanoForceTCTI / force-tcti). */
int nano_se_using_tcti(void);
int nano_se_forced_tcti(void);
int nano_se_benchmarking(void);
/* Path to file-backed IPC mmap files inside Documents/nano/.ipc/ */
const char *nano_se_link_path(void);
const char *nano_se_audio_path(void);

/* Configure environment & build QEMU argv for SE cold-boot / saved-state resume.
 * Returns NULL if required firmware files are missing from nanoDir. */
NSArray *nano_se_build_argv(NSString *nanoDir, NSString *bundlePath);

/* Start QEMU in-process (JIT or TCTI), pushing frames directly to directLayer
 * via IOSurface ring with zero VNC/CGImage copies. onFirstFrame runs on main queue. */
void nano_se_start(NSArray *argv, CALayer *directLayer,
                   void (^onFirstFrame)(void), void (^onExit)(int rc));

/* Direct in-process input & lifecycle */
void nano_se_touch(int x, int y, int down);
void nano_se_multitouch(int count, int x0, int y0, int x1, int y1, int phase);
void nano_se_button_keysym(uint32_t ks, int down);
void nano_se_pause_and_save(void);
void nano_se_pause_and_save_done(void (^done)(void));
void nano_se_resume(void);
void nano_se_quit(void);

/* B3 iOS 15 interop helpers (strictly read-only for MediaLibrary) */
void nano_se_setup_remote_commands(void);
float nano_se_get_volume(void);
void nano_se_set_volume(float v, UIView *hostView);
void nano_se_scan_readonly_library(NSString *nanoDir);

/* B0 in-app telemetry snapshot (JSON summary written to Documents/nano/b0-status.json) */
void nano_se_write_telemetry(NSString *nanoDir);
/* Copy the latest guest framebuffer (240x432 or 240x240 BGRA) to a PNG file. 1 on success. */
int nano_se_guest_png(const char *path, int *outW, int *outH, uint64_t *outFrame);

#endif /* __aarch64__ */
#endif /* NANO_SE_BRIDGE_H */
