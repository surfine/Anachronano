// SPDX-License-Identifier: MIT
/*
 * vols [CATEGORY VALUE] -- iOS's volumes, one for each kind of sound (0 to 1),
 * after setting one of them. "Audio/Video" is the one of music, "Ringtone" the
 * one of the ringer and alarms. Run it as mobile.
 */
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>

@interface VolumeControl : NSObject         /* AVSystemController */
+ (id)sharedAVSystemController;
- (BOOL)getVolume:(float *)v forCategory:(NSString *)c;
- (BOOL)setVolumeTo:(float)v forCategory:(NSString *)c;
@end

int main(int argc, char **argv)
{
    static const char *const kinds[] = {
        "Audio/Video", "Ringtone", "Alarm", "SystemSound", "UserAlert",
    };
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    VolumeControl *c;

    dlopen("/System/Library/PrivateFrameworks/Celestial.framework/Celestial",
           RTLD_NOW);
    c = [(id)objc_getClass("AVSystemController") sharedAVSystemController];
    if (argc > 2) {
        [c setVolumeTo:atof(argv[2])
           forCategory:[NSString stringWithUTF8String:argv[1]]];
    }
    for (unsigned i = 0; i < sizeof(kinds) / sizeof(kinds[0]); i++) {
        float v = -1;
        BOOL ok = [c getVolume:&v
                   forCategory:[NSString stringWithUTF8String:kinds[i]]];

        printf("%-14s %d %.3f\n", kinds[i], ok, v);
    }
    [pool release];
    return 0;
}
