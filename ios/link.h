// SPDX-License-Identifier: MIT
/* link.h -- the nano and iOS as one player: play / pause, song, volume and
 * brightness (link.m) */
#ifndef NANO_LINK_H
#define NANO_LINK_H

#import <UIKit/UIKit.h>

/* main thread; start is harmless when it runs already */
void nano_link_start(void);
/* the nano 6 keeps its volume and brightness in its own chips: the link for
 * it is a smaller one (nano6_link.c).  Before nano_link_start(). */
void nano_link_set_nano6(int yes);
void nano_link_stop(void);
/* QEMU saves and stops itself (SIGSTOP); unpark: not any more, 0 if it is too
 * late for that; saved: it is complete; parked: the same for whatever QEMU was
 * there last */
int nano_link_park(pid_t pid);
int nano_link_unpark(pid_t pid);
int nano_link_saved(pid_t pid);
int nano_link_parked(void);
/* a remote-control event (lock screen, headphone button, AirPods) */
void nano_link_remote(UIEvent *e);
/* the output went away, or iOS needs the speaker: pause.  resume: it was
 * the nano that was interrupted, play on */
#if defined(__aarch64__)
int nano_link_skip(int next);
#endif
void nano_link_pause(void);
void nano_link_resume(void);
/* the nano has a song, playing or paused: iOS's controls belong to it */
int nano_link_has_song(void);
int nano_link_playing(void);
/* ... and it is a film, on the screen, playing or paused */
int nano_link_film(void);
/* the nano's sound is heard so many ms after it made it (audio.m) */
void nano_link_late(unsigned ms);
/* the song's id in iOS's library and the position; 0 = none */
unsigned long long nano_link_song_at(unsigned *ms);
/* play these from there; 0 = not now, ask again.  repeat 0 off, 1 one, 2 all,
 * 3 as it is.  Then songs_done: 0 under way, 1 done, -1 failed */
int nano_link_play_songs(const uint64_t *id, unsigned n, unsigned index,
                         unsigned ms, int repeat, int play);
int nano_link_songs_done(void);
/* the nano's queue in the order it plays: ask, then songs() gives their
 * number, at most NANO7_LINK_SONGS; -1 = no answer yet */
void nano_link_songs_ask(void);
int nano_link_songs(uint64_t *id, unsigned *index, int *repeat);
/* the nano's screen: off while the app is not on the touch 4's screen */
void nano_link_screen(int on);
int nano_link_screen_off(void);
int nano_link_timer_over(void);
void nano_link_dimmed(int dimmed);
void nano_link_contact(void);
/* the timer of both Clock apps: 1 = the nano has it, from now on; 0 = iOS;
 * -1, after 0: the nano is not going to be stopped */
void nano_link_timer(int nano);

#endif
