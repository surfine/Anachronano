// SPDX-License-Identifier: MIT
/*
 * devstat.c -- battery, temperature and screen brightness of the touch 4.
 *
 *   devstat            print battery level, charging, temperature, voltage
 *   devstat -b LEVEL   also set the backlight (0.0-1.0) the way SpringBoard
 *                      does (GraphicsServices), e.g. -b 0.1 during long runs
 *
 * The device has no ps/uptime/ioreg, and the boot timings vary with its
 * state (the same binary ran 1.5x slower one evening), so runs record this.
 * Uses IOKit's IOPMPowerSource and GraphicsServices through dlsym, so it
 * builds with the bare cross toolchain (-Wl,-undefined,dynamic_lookup).
 */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <CoreFoundation/CoreFoundation.h>

typedef unsigned int io_t;

static void *sym(void *h, const char *n)
{
    void *p = dlsym(h, n);
    if (!p) {
        fprintf(stderr, "devstat: no %s\n", n);
        exit(1);
    }
    return p;
}

static long num(CFDictionaryRef d, const char *key, int *ok)
{
    CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
    const void *v = CFDictionaryGetValue(d, k);
    long r = 0;

    CFRelease(k);
    *ok = 0;
    if (v && CFGetTypeID(v) == CFNumberGetTypeID()) {
        *ok = CFNumberGetValue(v, kCFNumberLongType, &r);
    } else if (v && CFGetTypeID(v) == CFBooleanGetTypeID()) {
        r = CFBooleanGetValue(v);
        *ok = 1;
    }
    return r;
}

int main(int argc, char **argv)
{
    void *iok = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    CFMutableDictionaryRef (*matching)(const char *);
    io_t (*get)(unsigned int, CFDictionaryRef);
    int (*props)(io_t, CFMutableDictionaryRef *, CFAllocatorRef, unsigned int);
    CFMutableDictionaryRef d = NULL;
    io_t svc;
    int ok;

    if (!iok) {
        fprintf(stderr, "devstat: %s\n", dlerror());
        return 1;
    }
    matching = sym(iok, "IOServiceMatching");
    get = sym(iok, "IOServiceGetMatchingService");
    props = sym(iok, "IORegistryEntryCreateCFProperties");
    svc = get(0, matching("IOPMPowerSource"));
    if (!svc || props(svc, &d, NULL, 0) || !d) {
        fprintf(stderr, "devstat: no IOPMPowerSource\n");
        return 1;
    }
    {
        long cur = num(d, "CurrentCapacity", &ok), max = num(d, "MaxCapacity", &ok);
        long t = num(d, "Temperature", &ok);
        int tok = ok;
        long chg = num(d, "IsCharging", &ok), ext = num(d, "ExternalConnected", &ok);
        long mv = num(d, "Voltage", &ok);

        printf("battery %ld/%ld (%ld%%) %s%s, %ld mV", cur, max,
               max ? cur * 100 / max : 0, chg ? "charging" : "not charging",
               ext ? ", external power" : "", mv);
        if (tok) {
            printf(", %.1f C", t / 100.0);
        }
        printf("\n");
    }
    if (argc == 3 && !strcmp(argv[1], "-b")) {
        void *gs = dlopen("/System/Library/PrivateFrameworks/GraphicsServices.framework/GraphicsServices", RTLD_NOW);
        void (*setbl)(float);

        if (!gs) {
            fprintf(stderr, "devstat: %s\n", dlerror());
            return 1;
        }
        setbl = sym(gs, "GSEventSetBacklightLevel");
        setbl(strtof(argv[2], NULL));
        printf("backlight set to %s\n", argv[2]);
    }
    return 0;
}
