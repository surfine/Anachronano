// SPDX-License-Identifier: MIT
#ifndef NANO_AUDIO_CHECK_H
#define NANO_AUDIO_CHECK_H
#include <AudioToolbox/AudioToolbox.h>
#include <stdbool.h>
#include <string.h>

/* Check the actual stream. A readable container can still have a missing
 * payload, an encrypted track or a packet table pointing past EOF. */
static inline bool nano_audio_check(const char *path, bool aacOnly)
{
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL,
        (const UInt8 *)path, strlen(path), false);
    if (!url) return false;
    ExtAudioFileRef f = NULL;
    OSStatus rc = ExtAudioFileOpenURL(url, &f);
    CFRelease(url);
    if (rc || !f) return false;
    AudioStreamBasicDescription d = {0};
    SInt64 length = 0;
    UInt32 size = sizeof d;
    bool ok = !ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileDataFormat, &size, &d)
        && (d.mFormatID == kAudioFormatMPEG4AAC || (!aacOnly &&
            (d.mFormatID == kAudioFormatMPEGLayer3 || d.mFormatID == kAudioFormatAppleLossless)))
        && d.mSampleRate >= 8000 && d.mSampleRate <= 48000
        && d.mChannelsPerFrame >= 1 && d.mChannelsPerFrame <= 2;
    size = sizeof length;
    ok = ok && !ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileLengthFrames,
                                        &size, &length) && length > 0;
    UInt32 ch = d.mChannelsPerFrame;
    AudioStreamBasicDescription pcm = {d.mSampleRate, kAudioFormatLinearPCM,
        kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
        ch*2, 1, ch*2, ch, 16, 0};
    ok = ok && !ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat,
                                        sizeof pcm, &pcm);
    SInt16 samples[2048];
    for (int i = 0; ok && i < 2; i++) {
        if (i && length <= 8192) break;
        if (i && ExtAudioFileSeek(f, length - 8192)) { ok = false; break; }
        AudioBufferList list = {1, {{ch, sizeof samples, samples}}};
        UInt32 frames = 1024;
        ok = !ExtAudioFileRead(f, &frames, &list) && frames > 0;
    }
    ExtAudioFileDispose(f);
    return ok;
}
#endif
