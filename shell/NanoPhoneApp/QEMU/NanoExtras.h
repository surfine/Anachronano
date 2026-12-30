/* NanoExtras.h -- photos, videos, personal data, recordings and clock for the
 * SwiftUI sync sheet. Return codes only; Swift owns every user-visible string. */
#ifndef NANO_EXTRAS_H
#define NANO_EXTRAS_H
#import <Foundation/Foundation.h>
#include <stdint.h>
#if __has_include("nano7_link.h")
#include "nano7_link.h"
#else
#include "SharedSubsystem/nano7_link.h"
#endif

NS_ASSUME_NONNULL_BEGIN

enum {
    NANO_EX_OK = 0,
    NANO_EX_FAIL = 1,
    NANO_EX_CANCEL = 2,
    NANO_EX_BUSY = 3,
    NANO_EX_DENIED = 4,
    NANO_EX_FILM = 5,
    NANO_EX_NO_SONG = 6,
    NANO_EX_NOT_IN_LIBRARY = 7,
    NANO_EX_QUEUE = 8,
    NANO_EX_CHANGED = 9,
    NANO_EX_TIMEOUT = 10,
    NANO_EX_SPACE = 11
};

enum { NANO_VIDEO_IDLE = 0, NANO_VIDEO_WORK = 1, NANO_VIDEO_OK = 2,
       NANO_VIDEO_FAIL = 3, NANO_VIDEO_CANCELLED = 4 };

enum { NANO_HAND_IDLE = 0, NANO_HAND_WORK = 1, NANO_HAND_DONE = 2 };

enum { NANO_HAND_NONE = 0, NANO_HAND_TO_IPOD = 1, NANO_HAND_TO_MUSIC = 2 };

/* nano 7 counts from the published manifest. */
int nano_extras_photo_count(void);
int nano_extras_video_count(void);

int nano_extras_photos_begin(void);
int nano_extras_photos_add(const char *path);
int nano_extras_photos_publish(void);
void nano_extras_photos_cancel(void);
int nano_extras_photos_remove(void);

/* Writes Photos/ into treeRoot. paths are image files. */
int nano_extras_photos_six_write(const char *treeRoot, char *_Nonnull *_Nonnull paths, int n);
int nano_extras_mic_on(void);

int nano_extras_video_start(const char *path, const char *_Nullable title);
float nano_extras_video_progress(void);
int nano_extras_video_status(void);
int nano_extras_video_result(void);
void nano_extras_video_cancel(void);
int nano_extras_videos_remove(void);

unsigned nano_extras_pim_mask(void);
void nano_extras_pim_set(int kind, int on);
int nano_extras_pim_last(void);
int nano_extras_pim_authorized(int kind);

void nano_extras_rec_sync(void);
NSArray<NSDictionary<NSString *, id> *> *nano_extras_rec_files(void);

void nano_mic_set(int on);

int nano_clock_ready(void);
int nano_clock_timer_state(void);
int nano_clock_timer_remain_ms(void);
int nano_clock_timer_acked(void);
int nano_clock_timer_failed(void);
int nano_clock_timer_start(unsigned seconds);
int nano_clock_timer_pause(void);
int nano_clock_timer_resume(void);
int nano_clock_timer_cancel(void);
int nano_clock_alerts(void);
int nano_clock_alerts_failed(void);
void nano_clock_set_alerts(int on);
void nano_clock_set_notify_text(const char *title, const char *body);

int nano_clock_watch_state(void);
int nano_clock_watch_laps(void);
int nano_clock_watch_acked(void);
int nano_clock_watch_failed(void);
int64_t nano_clock_watch_total_ms(void);
int64_t nano_clock_watch_lap_ms(void);
uint32_t nano_clock_watch_lap(int i);
int nano_clock_watch_toggle(void);
int nano_clock_watch_secondary(void);

int nano_clock_setting(int key);
int nano_clock_setting_acked(void);
int nano_clock_setting_failed(void);
int nano_clock_set_toggle(int key, int on);

int nano_handoff_direction(void);
int nano_handoff_start(int toMusic);
int nano_handoff_status(void);
int nano_handoff_result(void);
int nano_handoff_needs_library(void);

NS_ASSUME_NONNULL_END
#endif
