// SPDX-License-Identifier: MIT
/* Host-side test for nano_qemu_argv(): builds the same argv the iOS app does
 * and checks the pieces that matter.  Run on macOS:
 *   clang -fobjc-arc -framework Foundation -Isrc tools/nanoargs_test.m src/nanoargs.m -o /tmp/nanoargs_test
 */
#import <Foundation/Foundation.h>
#import "nanoargs.h"
#include <stdio.h>

static int failures;

static void expect(BOOL cond, const char *what)
{
    printf("%s %s\n", cond ? "ok  " : "FAIL", what);
    if (!cond) {
        failures++;
    }
}

static void touch(NSString *dir, NSString *rel)
{
    NSString *p = [dir stringByAppendingPathComponent:rel];
    [[NSFileManager defaultManager] createDirectoryAtPath:
        [p stringByDeletingLastPathComponent]
                             withIntermediateDirectories:YES attributes:nil error:NULL];
    [@"" writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

static NSString *join(NSArray *a) { return [a componentsJoinedByString:@" "]; }

static NSString *marg(NSArray *a)
{
    NSUInteger i;
    for (i = 1; i + 1 < [a count]; i++) {
        if ([[a objectAtIndex:i] isEqualToString:@"-M"]) {
            return [a objectAtIndex:i + 1];
        }
    }
    return nil;
}

int main(void)
{
    NSString *tmp = @"/tmp/nanoargs-test/nano";
    NSString *exe = @"/tmp/NanoOnTouch4.app/qemu-system-arm";
    int port = -1;
    NSArray *a;
    NSString *M;

    [[NSFileManager defaultManager] removeItemAtPath:@"/tmp/nanoargs-test" error:NULL];
    touch(tmp, @"snapshot/ram-full.bin");
    touch(tmp, @"snapshot/iram.bin");
    touch(tmp, @"snapshot/overlay.bin");
    touch(tmp, @"snapshot/torn-map.bin");
    touch(tmp, @"fixups/ctx.bin");
    touch(tmp, @"ipod-disk.dd");

    /* ---- default: full snap6 resume, own ctx preferred, no rsrc/bootrom */
    a = nano_qemu_argv(exe, tmp, @"qemu-system-arm", nil, &port);
    M = marg(a);
    printf("argv: %s\n", [join(a) UTF8String]);
    expect(M != nil, "default has -M");
    expect([M rangeOfString:@"os-image="].location != NSNotFound, "os-image");
    expect([M rangeOfString:@"iram-image="].location != NSNotFound, "iram-image");
    expect([M rangeOfString:@"overlay="].location != NSNotFound, "overlay");
    expect([M rangeOfString:@"torn-map="].location != NSNotFound, "torn-map");
    expect([M rangeOfString:@"fixups/ctx.bin"].location != NSNotFound, "uses own ctx");
    expect([M rangeOfString:@"snap6-ctx"].location == NSNotFound, "skips snap6 ctx");
    expect([M rangeOfString:@"nand-disk-offset=49216"].location != NSNotFound, "nand-disk offset");
    expect([M rangeOfString:@"nand-rsrc"].location == NSNotFound, "no rsrc (absent)");
    expect([M rangeOfString:@"bootrom"].location == NSNotFound, "no bootrom (absent)");
    expect([M rangeOfString:@"nand-miss=oracle"].location != NSNotFound, "nand-miss=oracle");
    expect([M rangeOfString:@"mmu=0x08b28000"].location != NSNotFound, "mmu");
    expect([M rangeOfString:@"buttons=3:home:300"].location != NSNotFound, "buttons");
    expect([a containsObject:@"-accel"], "TCG gets -accel");
    expect([a containsObject:@"tcg,tb-size=16"], "tb-size=16");
    expect(port == 0, "port 0");
    {
        NSUInteger i, at = NSNotFound;
        for (i = 1; i + 1 < [a count]; i++) {
            if ([[a objectAtIndex:i] isEqualToString:@"-L"]) {
                at = i;
            }
        }
        expect(at != NSNotFound, "injects -L for the keymap data dir");
        if (at != NSNotFound) {
            expect([[a objectAtIndex:at + 1] isEqualToString:@"/tmp/NanoOnTouch4.app/pc-bios"],
                   "-L points at the bundle's pc-bios");
        }
    }

    /* ---- TCI: no -accel */
    a = nano_qemu_argv(exe, tmp, @"qemu-system-arm-tci", nil, &port);
    expect(![a containsObject:@"-accel"], "TCI has no -accel");

    /* ---- args.txt in run.sh style: -nographic, no -vnc; $DOC expansion */
    a = nano_qemu_argv(exe, tmp, @"qemu-system-arm",
                       @"-M\nnano7,os-image=$DOC/nano/snapshot/ram-full.bin\n"
                        "-nographic\n-serial\nnone\n", &port);
    printf("argv2: %s\n", [join(a) UTF8String]);
    expect([a containsObject:@"-vnc"], "injects -vnc");
    expect(![a containsObject:@"-display"], "keeps -nographic, no -display");
    expect([join(a) rangeOfString:@"/tmp/nanoargs-test/nano/snapshot/ram-full.bin"].location != NSNotFound,
           "$DOC expanded");

    /* ---- explicit -vnc with a port */
    a = nano_qemu_argv(exe, tmp, @"qemu-system-arm",
                       @"-M\nnano7\n-vnc\n127.0.0.1:7\n", &port);
    expect(port == 7, "port parsed from args.txt");

    printf(failures ? "\n%d FAILURES\n" : "\nall checks passed\n", failures);
    return failures ? 1 : 0;
}
