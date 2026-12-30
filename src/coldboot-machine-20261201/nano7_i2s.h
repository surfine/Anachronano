/*
 * nano7_i2s.h -- I2S controller 0 (audio out) for the iPod nano 7G
 * machine. See nano7_i2s.c.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_I2S_H
#define NANO7_I2S_H

#include "exec/memory.h"

/* audio_out: PCM sink (raw s16le stereo, "*.wav" adds a WAV header, a FIFO
 * gets the raw stream without blocking); audiodev: id of a QEMU -audiodev
 * to play through (coreaudio, pa, ...); both NULL = samples are discarded */
void nano6_i2s_attach(MemoryRegion *parent, hwaddr base,
                      const char *audio_out, const char *audiodev);
void nano7_i2s_attach(MemoryRegion *parent, hwaddr base,
                      const char *audio_out, const char *audiodev);

/* A DMA pass of 16-bit samples to addr: the same as a halfword store for
 * each. False when addr is not the TX FIFO (nothing done). */
bool nano7_i2s_tx(hwaddr addr, const void *samples, size_t bytes);

/* The voice recorder's side.  A DMA pass of 16-bit samples, two channels, from
 * NANO7_MIC_FIFO; waits: there are so many; wait: there are not, and it is
 * worth while to wait for them; recording: the OS has started it */
#define NANO7_MIC_FIFO  0x3ca00038u
void nano7_i2s_rx(void *samples, size_t bytes);
bool nano7_i2s_rx_waits(size_t bytes);
bool nano7_i2s_rx_wait(size_t bytes);
bool nano7_i2s_recording(void);
void nano7_i2s_kept(void);          /* what was heard is encoded, for a file */

/* host audio mute (the macOS menu's Mute; the guest keeps playing) */
void nano7_i2s_set_mute(bool mute);
bool nano7_i2s_muted(void);
bool nano7_i2s_playing(void);

/* NANO7_DIAG: the guest's output sample ring object (fixed address in the
 * OS image): base, read pointer, write pointer, size in bytes */
void nano7_i2s_ring_info(uint32_t *base, uint32_t *rd, uint32_t *wr,
                         uint32_t *size);

/* NANO7_DIAG: the guest's output sample ring object (fixed address in the
 * OS image): base, read pointer, write pointer, size in bytes */
void nano7_i2s_ring_info(uint32_t *base, uint32_t *rd, uint32_t *wr,
                         uint32_t *size);

#endif
