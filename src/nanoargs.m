// SPDX-License-Identifier: MIT
#import "nanoargs.h"
#include <sys/stat.h>

static int fileExists(NSString *p)
{
    struct stat st;
    return p && stat([p fileSystemRepresentation], &st) == 0;
}

/* nano7 machine values are comma separated; a comma in a path is doubled */
static NSString *mval(NSString *v)
{
    return [v stringByReplacingOccurrencesOfString:@"," withString:@",,"];
}

/* Accept "127.0.0.1:5", ":5", "host:5,password" */
static int vncPortFromArg(NSString *v)
{
    NSRange colon = [v rangeOfString:@":" options:NSBackwardsSearch];
    NSString *num;

    if (colon.location == NSNotFound) {
        return 0;
    }
    num = [v substringFromIndex:colon.location + 1];
    num = [[num componentsSeparatedByString:@","] objectAtIndex:0];
    return [num intValue];
}

static NSString *joinPath(NSString *dir, NSString *rel)
{
    return [dir stringByAppendingPathComponent:rel];
}

NSArray *nano_qemu_argv(NSString *exePath, NSString *nanoDir, NSString *binaryName,
                        NSString *argsText, int *vncPortOut)
{
    NSMutableArray *args = [NSMutableArray array];
    int port = 0;

    [args addObject:exePath];

    if (argsText) {
        NSArray *lines = [argsText componentsSeparatedByString:@"\n"];
        for (NSString *line in lines) {
            NSString *s = [line stringByTrimmingCharactersInSet:
                                      [NSCharacterSet whitespaceCharacterSet]];
            if ([s length] == 0 || [s hasPrefix:@"#"]) {
                continue;
            }
            s = [s stringByReplacingOccurrencesOfString:@"$DOC"
                                             withString:[nanoDir stringByDeletingLastPathComponent]];
            [args addObject:s];
        }
    } else {
        /* the resume command NanoEmu's macOS launcher builds (snap6 capture) */
        NSMutableString *m = [NSMutableString stringWithFormat:
            @"nano7,state-dir=%@,screens-dir=%@",
            mval(joinPath(nanoDir, @"state")), mval(joinPath(nanoDir, @"screens"))];
        NSArray *specs = [NSArray arrayWithObjects:
            @"os-image:snapshot/ram-full.bin",
            @"iram-image:snapshot/iram.bin",
            @"overlay:snapshot/overlay.bin",
            @"torn-map:snapshot/torn-map.bin",
            @"ctx:fixups/ctx.bin",
            @"ctx:fixups/snap6-ctx.bin",
            @"os-poke-file:fixups/snap6-resume.poke",
            @"nand-disk:ipod-disk.dd",
            @"nand-rsrc:rsrc.img1",
            @"bootrom:bootrom-vrom.bin", nil];

        for (NSString *spec in specs) {
            NSRange colon = [spec rangeOfString:@":"];
            NSString *key = [spec substringToIndex:colon.location];
            NSString *rel = [spec substringFromIndex:colon.location + 1];
            NSString *path = joinPath(nanoDir, rel);
            NSString *needle = [NSString stringWithFormat:@",%@=", key];

            if (!fileExists(path) || [m rangeOfString:needle].location != NSNotFound) {
                continue;
            }
            [m appendFormat:@",%@=%@", key, mval(path)];
            if ([key isEqualToString:@"nand-disk"]) {
                [m appendString:@",nand-disk-offset=49216"];
            }
        }
        /* the snap6 capture resumes inside the DumpRAM probe app: three Home
         * taps leave it and land on the nano's first home page */
        [m appendString:@",nand-miss=oracle,mmu=0x08b28000"
                      @",torn-ignore-pc=0x093d2a80:0x093d4100"
                      @",buttons=3:home:300/6:home:300/9:home:300"];
        [args addObject:@"-M"];
        [args addObject:m];
        [args addObject:@"-vnc"];
        [args addObject:@"127.0.0.1:0"];
        [args addObject:@"-display"];
        [args addObject:@"none"];
    }

    /* QEMU needs its data dir for the VNC keymap ('could not read keymap file:
     * en-us' exits the process); the app ships pc-bios/keymaps next to the app
     * binary, so point -L at it unless the caller did. */
    {
        BOOL hasL = NO;
        NSUInteger i;
        NSString *dataDir = [[exePath stringByDeletingLastPathComponent]
                                stringByAppendingPathComponent:@"pc-bios"];
        for (i = 1; i < [args count]; i++) {
            if ([[args objectAtIndex:i] isEqualToString:@"-L"]) {
                hasL = YES;
            }
        }
        if (!hasL) {
            [args addObject:@"-L"];
            [args addObject:dataDir];
        }
    }

    /* the app needs a VNC display even when args.txt came from run.sh */
    {
        BOOL hasVnc = NO, hasDisplay = NO, hasAccel = NO;
        NSUInteger i;
        for (i = 1; i < [args count]; i++) {
            NSString *a = [args objectAtIndex:i];
            if ([a isEqualToString:@"-vnc"]) {
                hasVnc = YES;
                if (i + 1 < [args count]) {
                    port = vncPortFromArg([args objectAtIndex:i + 1]);
                }
            } else if ([a hasPrefix:@"-vnc"]) {
                hasVnc = YES;
            } else if ([a isEqualToString:@"-display"] ||
                       [a isEqualToString:@"-nographic"]) {
                hasDisplay = YES;
            } else if ([a isEqualToString:@"-accel"]) {
                hasAccel = YES;
            }
        }
        if (!hasVnc) {
            [args addObject:@"-vnc"];
            [args addObject:@"127.0.0.1:0"];
            port = 0;
        }
        if (!hasDisplay) {
            [args addObject:@"-display"];
            [args addObject:@"none"];
        }
        /* 256 MiB device: keep TCG's translation cache small */
        if (!hasAccel && [binaryName isEqualToString:@"qemu-system-arm"]) {
            [args addObject:@"-accel"];
            [args addObject:@"tcg,tb-size=16"];
        }
    }

    if (vncPortOut) {
        *vncPortOut = port;
    }
    return args;
}
