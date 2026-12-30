// SPDX-License-Identifier: MIT
/* Exact physical PPI lookup for every iPhone and iPod touch (2007-2026),
 * with physical-pixel fallback for Simulator, Display Zoom, and future models. */
#ifndef NANO_DEVICES_H
#define NANO_DEVICES_H
#include <string.h>

typedef struct {
    const char *machine;
    int ppi;
} NanoDevicePpi;

static const NanoDevicePpi kNanoDevicePpiTable[] = {
    /* iPod touch 1st-7th gen */
    {"iPod1,1", 163}, {"iPod2,1", 163}, {"iPod3,1", 163},
    {"iPod4,1", 326}, {"iPod5,1", 326}, {"iPod7,1", 326}, {"iPod9,1", 326},

    /* iPhone 2G / 3G / 3GS (3.5" 320x480) */
    {"iPhone1,1", 163}, {"iPhone1,2", 163}, {"iPhone2,1", 163},

    /* iPhone 4 / 4s (3.5" 640x960) */
    {"iPhone3,1", 326}, {"iPhone3,2", 326}, {"iPhone3,3", 326}, {"iPhone4,1", 326},

    /* iPhone 5 / 5c / 5s / SE 1st gen (4.0" 640x1136) */
    {"iPhone5,1", 326}, {"iPhone5,2", 326}, {"iPhone5,3", 326}, {"iPhone5,4", 326},
    {"iPhone6,1", 326}, {"iPhone6,2", 326}, {"iPhone8,4", 326},

    /* iPhone 6 / 6s / 7 / 8 / SE 2 / SE 3 (4.7" 750x1334) */
    {"iPhone7,2", 326}, {"iPhone8,1", 326}, {"iPhone9,1", 326}, {"iPhone9,3", 326},
    {"iPhone10,1", 326}, {"iPhone10,4", 326}, {"iPhone12,8", 326}, {"iPhone14,6", 326},

    /* iPhone 6 / 6s / 7 / 8 Plus (5.5" 1080x1920) */
    {"iPhone7,1", 401}, {"iPhone8,2", 401}, {"iPhone9,2", 401}, {"iPhone9,4", 401},
    {"iPhone10,2", 401}, {"iPhone10,5", 401},

    /* iPhone XR / 11 (6.1" Liquid Retina 828x1792) */
    {"iPhone11,8", 326}, {"iPhone12,1", 326},

    /* iPhone X / XS / XS Max / 11 Pro / 11 Pro Max (458 ppi OLED) */
    {"iPhone10,3", 458}, {"iPhone10,6", 458},
    {"iPhone11,2", 458}, {"iPhone11,4", 458}, {"iPhone11,6", 458},
    {"iPhone12,3", 458}, {"iPhone12,5", 458},

    /* iPhone 12 mini / 13 mini (5.4" 1080x2340, 476 ppi OLED) */
    {"iPhone13,1", 476}, {"iPhone14,4", 476},

    /* iPhone 12 Pro Max / 13 Pro Max / 14 Plus (6.7" 1284x2778, 458 ppi OLED) */
    {"iPhone13,4", 458}, {"iPhone14,3", 458}, {"iPhone14,8", 458},

    /* iPhone 12 / 12 Pro / 13 / 13 Pro / 14 / 16e / 17e (6.1" 1170x2532, 460 ppi) */
    {"iPhone13,2", 460}, {"iPhone13,3", 460}, {"iPhone14,2", 460}, {"iPhone14,5", 460},
    {"iPhone14,7", 460}, {"iPhone17,5", 460}, {"iPhone18,5", 460},

    /* iPhone 14 Pro / 14 Pro Max / 15 / 15 Plus / 15 Pro / 15 Pro Max / 16 / 16 Plus (460 ppi) */
    {"iPhone15,2", 460}, {"iPhone15,3", 460}, {"iPhone15,4", 460}, {"iPhone15,5", 460},
    {"iPhone16,1", 460}, {"iPhone16,2", 460}, {"iPhone17,3", 460}, {"iPhone17,4", 460},

    /* iPhone 16 Pro / 16 Pro Max (6.3" 1206x2622, 6.9" 1320x2868, 460 ppi) */
    {"iPhone17,1", 460}, {"iPhone17,2", 460},

    /* iPhone 17 / 17 Pro / 17 Pro Max / iPhone Air (460 ppi) */
    {"iPhone18,1", 460}, {"iPhone18,2", 460}, {"iPhone18,3", 460}, {"iPhone18,4", 460},

    /* iPhone 18 / 18 Pro / 18 Pro Max (460 ppi) */
    {"iPhone19,1", 460}, {"iPhone19,2", 460}, {"iPhone19,3", 460}, {"iPhone19,7", 460},
};

static inline int nano_device_ppi(const char *machine, int shortPx, int longPx, double nativeScale)
{
    if (shortPx > longPx) {
        int tmp = shortPx; shortPx = longPx; longPx = tmp;
    }
    /* Dual-screen foldable iPhone Duo (iPhone19,4): outer 1398x2034 @ 460 ppi,
     * inner 1878x2670 @ 430 ppi. Distinguish by active panel width. */
    if (machine && strcmp(machine, "iPhone19,4") == 0) {
        return shortPx >= 1600 ? 430 : 460;
    }
    if (machine && *machine) {
        size_t n = sizeof(kNanoDevicePpiTable) / sizeof(kNanoDevicePpiTable[0]);
        for (size_t i = 0; i < n; i++) {
            if (strcmp(machine, kNanoDevicePpiTable[i].machine) == 0) {
                return kNanoDevicePpiTable[i].ppi;
            }
        }
    }
    /* Physical-pixel fallback (covers Simulator, Display Zoom, and new models). */
    if (shortPx == 320 && longPx == 480) return 163;
    if ((shortPx == 640 && (longPx == 960 || longPx == 1136)) ||
        (shortPx == 750 && longPx == 1334) ||
        (shortPx == 828 && longPx == 1792)) return 326;
    if (shortPx == 1080 && longPx == 1920) return 401;
    if (shortPx == 1080 && longPx == 2340) return 476;
    if ((shortPx == 1125 && longPx == 2436) ||
        (shortPx == 1242 && longPx == 2688) ||
        (shortPx == 1284 && longPx == 2778)) return 458;
    if (shortPx == 1878 && longPx == 2670) return 430;
    if ((shortPx == 1170 && longPx == 2532) ||
        (shortPx == 1179 && longPx == 2556) ||
        (shortPx == 1206 && longPx == 2622) ||
        (shortPx == 1260 && longPx == 2736) ||
        (shortPx == 1290 && longPx == 2796) ||
        (shortPx == 1320 && longPx == 2868) ||
        (shortPx == 1398 && longPx == 2034)) return 460;
    if (nativeScale >= 2.5) return 460;
    if (nativeScale >= 1.5) return 326;
    return 163;
}
#endif
