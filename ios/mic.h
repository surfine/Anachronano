// SPDX-License-Identifier: MIT
/* mic.h -- iOS's microphone for the nano's voice recorder (mic.m) */
#ifndef NANO_MIC_H
#define NANO_MIC_H
#if defined(__aarch64__) && defined(__OBJC__)
@class UIViewController;
void nano_mic_prepare(void);
BOOL nano_mic_enabled(void);
void nano_mic_toggle(UIViewController *vc);
#endif

/* main thread, several times a second: does the nano listen? */
void nano_mic_look(void);
/* another app has taken the sound, or gives it back */
void nano_mic_lost(int lost);
void nano_mic_stop(void);
/* 1: the nano listens, its recorder is open; 2: it records */
int nano_mic_open(void);
/* a voice memo is being recorded */
int nano_mic_recording(void);

#endif
