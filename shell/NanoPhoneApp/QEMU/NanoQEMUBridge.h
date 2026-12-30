/*
 * NanoQEMUBridge.h -- Self-use app (NanoOnWatchPhone) bridge between the
 * in-process nano 7 / nano 6 QEMU (Nano7Link + audio.shm + NANO7_MEDIA +
 * zero-copy IOSurface) and iOS (AudioQueue, Apple Music systemMusicPlayer,
 * and the full 8-item iOS Subsystem for Pixo OS shared from NanoOnTouch4).
 */
#ifndef NANO_QEMU_BRIDGE_H
#define NANO_QEMU_BRIDGE_H

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, NanoQEMUSyncMode) {
    NanoQEMUSyncModeAppleMusicProxy = 0,
    NanoQEMUSyncModeHybrid = 1,
    NanoQEMUSyncModeLocal = 2,
};

typedef void (^NanoQEMUSyncProgress)(NSInteger done, NSInteger total, NSString *stage);
/* info: tracks, proxyTracks, playlists, duplicates, skipped, cancelled. */
typedef void (^NanoQEMUSyncCompletion)(BOOL ok, NSString *message, NSDictionary<NSString *, NSNumber *> *info);

NSString *nano6_disk_mount(NSString *dir);
/* The nano 6's disk. Reading and writing take a while: not on the main thread. */
BOOL nano6_disk_is_original(void);
void nano6_disk_use_original(void);
BOOL nano6_disk_read(NSString *folder);
BOOL nano6_disk_write(NSString *folder);
BOOL nano6_disk_replace(NSString *path, NSString * _Nullable source);
BOOL nano6_disk_drop_music(void);
NSInteger nano6_disk_photos(void);
NSArray<NSString *> *nano6_disk_recordings(void);

/* Zero-copy IOSurface LCD presenter (mirrors NanoOnTouch4/ios/se_bridge.m). */
void nano_qemu_surface_attach(CALayer * _Nullable layer, int width, int height);
void nano_qemu_surface_detach(CALayer * _Nullable layer);
void nano_qemu_surface_set_pixelated(BOOL pixelated);
uint32_t * _Nullable nano_qemu_surface_lend(const uint32_t * _Nullable fb);
BOOL nano_qemu_surface_commit(const void *pixels, int width, int height, int stride,
                              BOOL wantStats, uint64_t * _Nullable outHash,
                              BOOL * _Nullable outBlank);
CGImageRef _Nullable nano_qemu_surface_snapshot(void) CF_RETURNS_RETAINED;

/* Audio, link, Apple Music, and iOS Subsystem bridge lifecycle. */
void nano_qemu_bridge_prepare_mic(void);
BOOL nano_qemu_bridge_mic_enabled(void);
void nano_qemu_bridge_start(NSString *linkPath, NSString *audioPath, NSString *mediaDir);
void nano_qemu_bridge_set_active(BOOL active);
void nano_qemu_bridge_reload_media(void);
BOOL nano_qemu_bridge_am_owns_playback(void);
NSString * _Nullable nano_qemu_bridge_now_playing_title(void);
NSString * _Nullable nano_qemu_bridge_take_notice(void);
BOOL nano_qemu_bridge_notice_calm(void);
void nano_qemu_bridge_touched(void);
void nano_qemu_bridge_prepare_media(NSString *mediaDir, BOOL coldBoot);

/* Songs the Music app plays for the iPod need no handoff. */
BOOL nano_qemu_bridge_handoff_auto(void);
BOOL nano_qemu_bridge_handoff_auto_ready(void);
/* The song on the iPod or in Music is one Music plays for the iPod. */
BOOL nano_qemu_bridge_handoff_is_shared(void);
void nano_qemu_bridge_wake(void);
BOOL nano_qemu_bridge_playing(void);

/* tracks, proxyTracks, waiting (not in the nano yet). */
NSDictionary<NSString *, NSNumber *> *nano_qemu_bridge_media_summary(NSString *mediaDir);
BOOL nano_qemu_bridge_clear_media_overlay(NSString *mediaDir);
NSArray<NSString *> *nano_qemu_bridge_synced_ids(NSString *mediaDir);

/* files: key, path, title, artist, ...; fileLists: key, name, keys. */
void nano_qemu_bridge_catalog(NanoQEMUSyncMode mode, NSString *mediaDir,
                              NSArray<NSDictionary *> *files, NSArray<NSDictionary *> *fileLists,
                              void (^done)(NSArray<NSDictionary<NSString *, id> *> *songs,
                                           NSArray<NSDictionary<NSString *, id> *> *playlists));
void nano_qemu_bridge_sync_library(NanoQEMUSyncMode mode, NSString *mediaDir,
                                   NSArray<NSDictionary *> *files, NSArray<NSDictionary *> *fileLists,
                                   NSArray<NSString *> * _Nullable only,
                                   NanoQEMUSyncProgress _Nullable progress,
                                   NanoQEMUSyncCompletion completion);
void nano_qemu_bridge_cancel_sync(void);

/* The accelerometer for the nano 7: samples a second it wants (0 = none), and
 * one sample in g on iOS's axes. Callable from any thread. */
unsigned nano_qemu_bridge_accel_rate(void);
void nano_qemu_bridge_accel_push(double x, double y, double z);

NS_ASSUME_NONNULL_END

#endif /* NANO_QEMU_BRIDGE_H */
