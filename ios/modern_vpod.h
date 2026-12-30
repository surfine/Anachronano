// SPDX-License-Identifier: MIT
/*
 * modern_vpod.h -- Pluggable Virtual iPod File & Developer Ecosystem Manager.
 *
 * Manages files inside the emulator's virtual iPod storage directly from iOS
 * (Documents/nano/disk, Documents/nano/apps, Documents/nano6/Disk) with a
 * data-driven plugin registry supporting:
 *   - NanoApps & napps.store (Apps .nanoapp, Library/resident.hbapp)
 *   - Themer (theme bundles / SilverDB / Themes)
 *   - iOSOniPodNano (/iOS/xnu_ios.bin, *.img, .autoboot)
 *   - watchOS-but-on-iPod-nano (/watchOS/, /iOS/ watchOS images)
 *   - OSoniPodNano (Android/apps .apk, FirefoxOS, Sailfish, webOS,
 *                   Nura, TempleOS, MacOSX, Linux)
 *   - User-provided JSON plugins in <modelDir>/plugins/ (*.json)
 *
 * MRC (-fno-objc-arc) compatible for both iOS 15+ (arm64) and iOS 5.1 (armv7).
 */
#ifndef NANO_MODERN_VPOD_H
#define NANO_MODERN_VPOD_H

#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    const char *pluginId;
    const char *title;
    const char *category;     /* "apps" | "theme" | "os" | "custom" */
    unsigned modelMask;       /* bit 0 = nano 7G, bit 1 = nano 6G */
    const char *rootSubpath;  /* relative to virtual disk root (or apps root) */
    const char *probePath;    /* optional file/dir to highlight status */
    const char *homepage;     /* optional docs/store URL */
    const char *hint;         /* brief developer hint */
} NanoEcosystemSlot;

/* Built-in declarative ecosystem slots (extensible via plugins JSON files). */
const NanoEcosystemSlot *nano_vpod_builtin_slots(size_t *outCount);

/* Present the Virtual iPod File & Ecosystem Manager for nanoDir
 * (Documents/nano for nano 7G, Documents/nano6 for nano 6G). */
void nano_vpod_present(UIViewController *host, NSString *modelDir,
                       BOOL isNano6, UIView *anchor);

/* Return a short multi-line status summary of detected ecosystem payloads. */
NSString *nano_vpod_ecosystem_summary(NSString *modelDir, BOOL isNano6);

#ifdef __cplusplus
}
#endif

#endif /* NANO_MODERN_VPOD_H */
