// SPDX-License-Identifier: MIT
/*
 * mic.m -- iOS's microphone for the nano's voice recorder.
 *
 * A nano records with the microphone of its earphones.  Here it is told that it
 * has such earphones, and while its Voice Memos is open the emulator asks for
 * sound (`want` in the shared ring /nano7.mic, nano7_audioring.h).  An
 * AudioQueue writes into the ring what iOS hears, with whatever iOS records:
 * the touch's own microphone or that of a headset.
 *
 * The audio session is then one for both directions (audio.m).  It stops what
 * other apps play, so while one does, the nano hears nothing until it records.
 * When a call, an alarm or a player takes the sound, what is recorded goes on
 * with silence until that is over.
 *
 * MRC, iOS 5.1 APIs.
 */
#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <QuartzCore/QuartzCore.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>
#include "nano7_audioring.h"
#import "audio.h"
#import "link.h"
#import "mic.h"
#import "testhooks.h"

#if defined(__aarch64__)
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#include <sys/stat.h>
static BOOL sessionConsent;
static NSString *ringFile;
void nano_mic_prepare(void)
{
    if (!ringFile) ringFile = [[NSTemporaryDirectory()
        stringByAppendingPathComponent:NSUUID.UUID.UUIDString] copy];
    setenv("NANO7_MIC",[[@"file:" stringByAppendingString:ringFile] fileSystemRepresentation],1);
}
BOOL nano_mic_enabled(void) { return sessionConsent; }
void nano_mic_toggle(UIViewController *vc)
{
    if (sessionConsent) {
        sessionConsent = NO;
        nano_mic_stop();
        nano_audio_record(0);
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"本次使用麥克風"
        message:@"進入 Pixo OS 的 Voice Memos 時會開啟麥克風顯示音量。按下錄音後，切到背景仍會繼續錄音。錄音完成後會同步到「檔案」的 Nano Recordings。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"允許本次使用" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){
        [AVAudioSession.sharedInstance requestRecordPermission:^(BOOL granted){
            dispatch_async(dispatch_get_main_queue(), ^{
                sessionConsent = granted;
                if (granted) return;
                UIAlertController *denied = [UIAlertController alertControllerWithTitle:@"麥克風未開啟"
                    message:@"請在 iOS 設定允許使用麥克風。" preferredStyle:UIAlertControllerStyleAlert];
                [denied addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
                [vc presentViewController:denied animated:YES completion:nil];
            });
        }];
    }]];
    [vc presentViewController:alert animated:YES completion:nil];
}
#endif

#define NBUF        4
#define BUF_FRAMES  1024        /* 23 ms at 44.1 kHz */
#define ASKS        3.0         /* seconds; it pauses when a recording begins */
#define ASKS_PLAY   0.5         /* a memo is played */
#define AGAIN       2.0         /* after it did not work */
#define DEAD        2.0         /* nothing comes, and nobody has said why */
#define QUIET       8           /* looks without a sound: it is over */

static Nano7AudioRing *g_ring;
static AudioQueueRef g_q;
static uint32_t g_rate;
static double g_failed = -AGAIN;
static double g_moved;          /* something came */
static BOOL g_lost;             /* another app has the sound */
static int g_quiet;

/* 0: it does not listen, or has not taken anything for a while */
static uint32_t want(void)
{
#ifdef NANO_TEST
    if (!access(TEST_DIR "ap/noinput", F_OK)) {
        return 0;
    }
#endif
#if defined(__aarch64__)
    if (!sessionConsent || !ringFile) return 0;
#endif
    static uint32_t asks;
    static double when;
    double now = CACurrentMediaTime();

    if (!g_ring) {
#if defined(__aarch64__)
        int fd = open(ringFile.fileSystemRepresentation,O_RDWR);
        struct stat st;
        if (fd < 0) return 0;
        if (fstat(fd,&st) || st.st_size < sizeof(Nano7AudioRing)+NANO7_RING_BYTES) {
            close(fd); return 0;
        }
#else
        int fd = shm_open(NANO7_MIC_NAME, O_RDWR);
#endif
        void *p = fd < 0 ? MAP_FAILED :
                  mmap(NULL, sizeof(Nano7AudioRing) + NANO7_RING_BYTES,
                       PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);

        if (fd >= 0) {
            close(fd);
        }
        if (p == MAP_FAILED) {
            return 0;                   /* QEMU has not made it (yet) */
        }
#if defined(__aarch64__)
        /* Both peers keep their mapping. No samples remain in a named file. */
        if (unlink(ringFile.fileSystemRepresentation)) {
            munmap(p,sizeof(Nano7AudioRing)+NANO7_RING_BYTES); return 0;
        }
#endif
        g_ring = p;
        asks = g_ring->asks;
        when = -ASKS;
    }
    if (g_ring->magic != NANO7_RING_MAGIC) {
        return 0;
    }
    if (g_ring->asks != asks) {
        asks = g_ring->asks;
        when = now;
    }
    return now - when < (nano_link_playing() ? ASKS_PLAY : ASKS) ?
           g_ring->want : 0;
}

#ifdef NANO_TEST
/* a tone in place of what the room sounds like */
static void hum(int16_t *s, int n)
{
    static uint32_t at;

    for (; n > 0; n--, at++) {
        *s++ = (at / 50 & 1 ? 4000 : -4000) + (at / 44100 & 1 ? 2000 : 0);
    }
}
#endif

/* AudioQueue's thread */
static void heard(void *ud, AudioQueueRef q, AudioQueueBufferRef b,
                  const AudioTimeStamp *when, UInt32 packets,
                  const AudioStreamPacketDescription *d)
{
    const uint8_t *from = b->mAudioData;
    uint32_t wr = g_ring->wr, n = b->mAudioDataByteSize & ~1u;
    uint32_t at = wr & (NANO7_RING_BYTES - 1);
    uint32_t first = MIN(n, NANO7_RING_BYTES - at);

#ifdef NANO_TEST
    hum(b->mAudioData, n / 2);
#endif
    memcpy(g_ring->data + at, from, first);
    memcpy(g_ring->data, from + first, n - first);
    __atomic_store_n(&g_ring->wr, wr + n, __ATOMIC_RELEASE);
    AudioQueueEnqueueBuffer(q, b, 0, NULL);
}

static BOOL start(uint32_t rate)
{
    AudioStreamBasicDescription f = {
        .mSampleRate = rate, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kLinearPCMFormatFlagIsSignedInteger |
                        kLinearPCMFormatFlagIsPacked,
        .mChannelsPerFrame = 1, .mBitsPerChannel = 16, .mBytesPerFrame = 2,
        .mFramesPerPacket = 1, .mBytesPerPacket = 2,
    };

    if (AudioQueueNewInput(&f, heard, NULL, NULL, NULL, 0, &g_q) != noErr) {
        g_q = NULL;
        return NO;
    }
    g_rate = rate;
    for (int i = 0; i < NBUF; i++) {
        AudioQueueBufferRef b;

        if (AudioQueueAllocateBuffer(g_q, BUF_FRAMES * 2, &b) == noErr) {
            AudioQueueEnqueueBuffer(g_q, b, 0, NULL);
        }
    }
    return AudioQueueStart(g_q, NULL) == noErr;
}

void nano_mic_stop(void)
{
    if (g_q) {
        AudioQueueStop(g_q, true);
        AudioQueueDispose(g_q, true);   /* the buffers, too */
        g_q = NULL;
    }
}

void nano_mic_lost(int lost)
{
    nano_mic_stop();
    g_lost = lost;
    g_quiet = 0;
}

void nano_mic_look(void)
{
    static uint32_t wr;
    uint32_t w = want(), rate = w && g_ring->rate ? g_ring->rate : 44100;
    double now = CACurrentMediaTime();
    int others;

    if (g_q && g_ring->wr != wr) {
        wr = g_ring->wr;
        g_moved = now;
    }
    if (g_q && (!w || rate != g_rate || now - g_moved > DEAD)) {
        nano_mic_stop();
        nano_audio_record(0);
    }
    if (!w) {
        g_lost = NO;
    }
    if (g_q || !w || now - g_failed < AGAIN) {
        return;
    }
    others = nano_audio_others();
    if (g_lost) {
        g_quiet = others ? 0 : g_quiet + 1;
        if (g_quiet < QUIET) {
            return;
        }
    } else if (others == 1 && w < 2) {
        return;
    }
    if (nano_audio_record(1) && start(rate)) {
        g_lost = NO;
        g_moved = now;
    } else {
        g_failed = now;
        nano_mic_stop();
        nano_audio_record(0);
    }
}

int nano_mic_open(void)
{
    return want();
}

int nano_mic_recording(void)
{
    return g_q && want() == 2;
}
