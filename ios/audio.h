// SPDX-License-Identifier: MIT
/* audio.h -- the nano's sound through iOS (audio.m) */
#ifndef NANO_AUDIO_H
#define NANO_AUDIO_H

/* start polling the shared ring */
void nano_audio_start(void);
/* a pause was asked for: silent now, the nano itself needs a second (it waits
 * for a double click).  on = 0: play again */
void nano_audio_hush(int on);
/* another player goes on with the song: the session is its own */
void nano_audio_release(void);
/* Apple Music proxy playback owns the audio session while active */
void nano_audio_proxy(int active);
/* stop playing and give the audio session back */
void nano_audio_stop(void);
/* the microphone is needed as well, or not any more; 0: iOS does not give it */
int nano_audio_record(int on);
/* 1: another app plays, 2: something rings */
int nano_audio_others(void);
/* the nano made sound in the last second */
int nano_audio_playing(void);

#endif
