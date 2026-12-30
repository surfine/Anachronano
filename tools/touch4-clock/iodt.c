// SPDX-License-Identifier: MIT
/* iodt [FILTER] -- dump IODeviceTree nodes whose name contains FILTER
 * (default: cpu|pmgr|clock|arm-io) with every property in hex; read only. */
#include <CoreFoundation/CoreFoundation.h>
/* the iOS SDK ships no IOKit headers: the few calls used here */
typedef unsigned int io_object_t, io_registry_entry_t, io_iterator_t, mach_port_t;
typedef char io_name_t[128];
typedef int kern_return_t;
#define KERN_SUCCESS 0
#define kIODeviceTreePlane "IODeviceTree"
extern const mach_port_t kIOMasterPortDefault;
io_registry_entry_t IORegistryGetRootEntry(mach_port_t);
kern_return_t IORegistryEntryGetNameInPlane(io_registry_entry_t, const char *, char *);
kern_return_t IORegistryEntryCreateCFProperties(io_registry_entry_t, CFMutableDictionaryRef *, CFAllocatorRef, unsigned);
kern_return_t IORegistryEntryGetChildIterator(io_registry_entry_t, const char *, io_iterator_t *);
io_object_t IOIteratorNext(io_iterator_t);
kern_return_t IOObjectRelease(io_object_t);
#include <stdio.h>
#include <string.h>
static const char *filt;
static void prop(const void *k, const void *v, void *ctx)
{
    char key[128]; CFStringGetCString(k, key, sizeof key, kCFStringEncodingUTF8);
    printf("    %s =", key);
    if (CFGetTypeID(v) == CFDataGetTypeID()) {
        CFIndex n = CFDataGetLength(v), i; const UInt8 *p = CFDataGetBytePtr(v);
        int text = n > 1 && p[n-1] == 0 && p[0];
        for (i = 0; i < n - 1 && text; i++) if (p[i] < 32 || p[i] > 126) text = 0;
        if (text) printf(" \"%s\"", p);
        else for (i = 0; i < n && i < 2048; i++) printf("%s%02x", i % 4 ? "" : " ", p[i]);
        if (n > 2048) printf(" ... (%ld bytes)", (long)n);
    } else if (CFGetTypeID(v) == CFNumberGetTypeID()) {
        long long x; CFNumberGetValue(v, kCFNumberLongLongType, &x); printf(" %lld", x);
    }
    printf("\n");
}
static void walk(io_registry_entry_t e, int depth)
{
    io_name_t name; io_iterator_t it; io_registry_entry_t c;
    IORegistryEntryGetNameInPlane(e, kIODeviceTreePlane, name);
    int hit = 0;
    if (filt) hit = strstr(name, filt) != NULL;
    else hit = strstr(name, "cpu") || strstr(name, "pmgr") || strstr(name, "clock") || !strcmp(name, "arm-io") || !strcmp(name, "device-tree");
    if (hit) {
        CFMutableDictionaryRef d = NULL;
        printf("%*s%s\n", depth * 2, "", name);
        if (IORegistryEntryCreateCFProperties(e, &d, NULL, 0) == KERN_SUCCESS && d) {
            CFDictionaryApplyFunction(d, prop, NULL); CFRelease(d);
        }
    }
    if (IORegistryEntryGetChildIterator(e, kIODeviceTreePlane, &it) == KERN_SUCCESS) {
        while ((c = IOIteratorNext(it))) { walk(c, depth + 1); IOObjectRelease(c); }
        IOObjectRelease(it);
    }
}
int main(int argc, char **argv)
{
    filt = argc > 1 ? argv[1] : NULL;
    walk(IORegistryGetRootEntry(kIOMasterPortDefault), 0);
    return 0;
}
