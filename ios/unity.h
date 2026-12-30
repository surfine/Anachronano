// SPDX-License-Identifier: MIT
/* unity.h -- one song on both sides (unity.m) */
#ifndef NANO_UNITY_H
#define NANO_UNITY_H

/* main thread.  The app is in front: the nano goes on with what iOS's Music
 * app plays, or shows the song it is paused in.  onlyPlaying: leave a paused
 * one alone, the nano's own is newer. */
void nano_unity_enter(int onlyPlaying);
/* The app is on its way out: Music goes on with the nano's song.  done(1):
 * Music has it, the nano is paused; done(0): Music has not, the nano has to
 * play on; done(-1): Music has not, the nano is paused. */
void nano_unity_leave(void (^done)(int how));
/* four times a second, while the nano answers (link.m); 1 = a song is on its
 * way in */
int nano_unity_tick(void);
/* the same question at any time */
int nano_unity_busy(void);
/* A song of the nano is about to be heard: Music pauses.  An interruption by
 * the nano's sound would leave it neither playing nor paused. */
void nano_unity_sound(void);
/* the touch 4 is locked, which is not leaving: the nano plays on */
int nano_unity_locked(void);
/* is this the item Music plays, or is paused in? */
int nano_unity_has(unsigned long long pid);

#endif
