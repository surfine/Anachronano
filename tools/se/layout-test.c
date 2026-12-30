// SPDX-License-Identifier: MIT
#include <assert.h>
#include <stdio.h>
#include "../../ios/nano_devices.h"
#include "../../ios/nano_layout.h"

static int apart(NanoRect a, NanoRect b, double pad) {
    return a.x+a.w+pad<=b.x || b.x+b.w+pad<=a.x ||
           a.y+a.h+pad<=b.y || b.y+b.h+pad<=a.y;
}

typedef struct {
    const char *name, *machine;
    double w, h, px;
    int shortPx, longPx, expectPpi;
} Case;

int main(void) {
    static const Case cases[] = {
        /* 3.5" non-Retina (163 ppi) */
        {"iPhone 3GS / touch 3",          "iPod3,1",   320, 460, 1.0,        320,  480, 163},
        /* 3.5" Retina (326 ppi) */
        {"iPod touch 4 / iPhone 4s",      "iPod4,1",   320, 460, 2.0,        640,  960, 326},
        {"iPod touch 4 full",             "iPhone4,1", 320, 480, 2.0,        640,  960, 326},
        /* 4.0" Retina (326 ppi) */
        {"iPhone SE 1 / touch 5-7",       "iPhone8,4", 320, 548, 2.0,        640, 1136, 326},
        {"iPod touch 7 full",             "iPod9,1",   320, 568, 2.0,        640, 1136, 326},
        /* 4.7" Retina (326 ppi) */
        {"iPhone 6-8 / SE 2-3",           "iPhone14,6",375, 647, 2.0,        750, 1334, 326},
        {"iPhone SE 3 Display Zoom",      "iPhone14,6",320, 548, 750./320,   750, 1334, 326},
        /* 5.5" Plus (401 ppi) */
        {"iPhone 6-8 Plus",               "iPhone10,5",414, 716, 1080./414, 1080, 1920, 401},
        {"iPhone 8 Plus Display Zoom",    "iPhone10,5",375, 647, 1080./375, 1080, 1920, 401},
        /* 6.1" Liquid Retina (326 ppi) */
        {"iPhone XR / 11",                "iPhone12,1",414, 814, 2.0,        828, 1792, 326},
        {"iPhone 11 Display Zoom",        "iPhone12,1",375, 730, 828./375,   828, 1792, 326},
        /* 5.4" mini OLED (476 ppi) */
        {"iPhone 12/13 mini",             "iPhone14,4",375, 728, 1080./375, 1080, 2340, 476},
        {"iPhone 13 mini Display Zoom",   "iPhone14,4",320, 610, 1080./320, 1080, 2340, 476},
        /* 5.8" OLED (458 ppi) */
        {"iPhone X / XS / 11 Pro",        "iPhone12,3",375, 734, 3.0,       1125, 2436, 458},
        /* 6.5" OLED (458 ppi) */
        {"iPhone XS Max / 11 Pro Max",    "iPhone12,5",414, 818, 3.0,       1242, 2688, 458},
        /* 6.1" OLED (460 ppi) */
        {"iPhone 12-14 / 16e / 17e",      "iPhone18,5",390, 763, 3.0,       1170, 2532, 460},
        {"iPhone 14 Pro / 15 / 16",       "iPhone17,3",393, 759, 3.0,       1179, 2556, 460},
        /* 6.3" OLED (460 ppi) */
        {"iPhone 16 Pro / 17 / 18 Pro",   "iPhone19,2",402, 778, 3.0,       1206, 2622, 460},
        {"iPhone 18 Pro Display Zoom",    "iPhone19,2",375, 720, 1206./375, 1206, 2622, 460},
        /* 6.5" Air OLED (460 ppi) */
        {"iPhone Air",                    "iPhone18,4",420, 816, 3.0,       1260, 2736, 460},
        /* 6.7" OLED (458 & 460 ppi) */
        {"iPhone 12/13 Pro Max / 14 Plus","iPhone14,8",428, 845, 3.0,       1284, 2778, 458},
        {"iPhone 14/15 Pro Max / 16 Plus","iPhone17,4",430, 839, 3.0,       1290, 2796, 460},
        /* 6.9" Pro Max OLED (460 ppi) */
        {"iPhone 16/17/18 Pro Max",       "iPhone19,3",440, 860, 3.0,       1320, 2868, 460},
        /* Foldable iPhone Duo (outer 460 ppi, inner 430 ppi) */
        {"iPhone Duo outer",              "iPhone19,4",466, 610, 3.0,       1398, 2034, 460},
        {"iPhone Duo inner",              "iPhone19,4",626, 830, 3.0,       1878, 2670, 430},
    };
    size_t count = sizeof(cases) / sizeof(cases[0]);
    for (size_t k = 0; k < count; k++) {
        const Case *c = &cases[k];
        int ppi_id = nano_device_ppi(c->machine, c->shortPx, c->longPx, c->px);
        int ppi_fb = nano_device_ppi("arm64", c->shortPx, c->longPx, c->px);
        assert(ppi_id == c->expectPpi && ppi_fb == c->expectPpi);
        double realW = 0;
        for (int z = 0; z < 2; z++) {
            NanoLayout r = nano_layout(c->w, c->h, c->px, ppi_id, z);
            assert(r.bleedL >= 11.999 && r.bleedR >= 11.999 && r.bleedT >= 11.999 && r.bleedB >= 11.999);
            NanoRect hit = {r.lcd.x - r.bleedL, r.lcd.y - r.bleedT,
                            r.lcd.w + r.bleedL + r.bleedR, r.lcd.h + r.bleedT + r.bleedB};
            assert(hit.x >= -0.001 && hit.y >= -0.001 &&
                   hit.x + hit.w <= c->w + 0.001 && hit.y + hit.h <= c->h + 0.001);
            assert(r.lcd.x >= 12 && r.lcd.y >= 12 &&
                   r.lcd.x + r.lcd.w + 12 <= c->w + 0.001 && r.lcd.y + r.lcd.h + 12 <= c->h + 0.001);
            double physMm = r.lcd.w * c->px * 25.4 / ppi_id;
            if (!z) {
                assert(fabs(physMm - 30.18) < 0.15);
                realW = r.lcd.w;
            } else {
                /* Zoom must always be strictly larger than real size. */
                assert(r.lcd.w > realW + 10.0);
            }
            for (int i = 0; i < 7; i++) {
                NanoRect b = r.keys[i];
                assert(b.w >= 44 && b.h >= 44 && b.x >= 0 && b.y >= 0 &&
                       b.x + b.w <= c->w + 0.001 && b.y + b.h <= c->h + 0.001);
                assert(apart(r.lcd, b, 11.999));
                assert(apart(hit, b, -0.001));
                for (int j = 0; j < i; j++) assert(apart(b, r.keys[j], 0));
            }
            printf("%-32s z=%d ppi=%d %.0fx%.0fpx (%.1fmm) bleed=%.0f/%.0f OK\n",
                   c->name, z, ppi_id, r.lcd.w * c->px, r.lcd.h * c->px, physMm, r.bleedL, r.bleedR);
        }
    }

    /* Header reserve: the app's header row keeps its top 52 pt clear on every
     * device, so the LCD edge-swipe bleed and every key stay below it. */
    for (size_t k = 0; k < count; k++) {
        const Case *c = &cases[k];
        int ppi_id = nano_device_ppi(c->machine, c->shortPx, c->longPx, c->px);
        for (int z = 0; z < 2; z++) {
            NanoLayout r = nano_layout_nano7(c->w, c->h, c->px, ppi_id, z, 52);
            assert(r.topClearance >= 52 - 0.001);
            NanoRect hit = {r.lcd.x - r.bleedL, r.lcd.y - r.bleedT,
                            r.lcd.w + r.bleedL + r.bleedR, r.lcd.h + r.bleedT + r.bleedB};
            assert(hit.y >= 52 - 0.001);
            assert(hit.x >= -0.001 && hit.x + hit.w <= c->w + 0.001 && hit.y + hit.h <= c->h + 0.001);
            for (int i = 0; i < 7; i++) {
                NanoRect b = r.keys[i];
                assert(b.w >= 44 && b.h >= 44 && b.x >= 0 && b.y >= 52 - 0.001 &&
                       b.x + b.w <= c->w + 0.001 && b.y + b.h <= c->h + 0.001);
                assert(apart(r.lcd, b, 11.999));
                assert(apart(hit, b, -0.001));
                for (int j = 0; j < i; j++) assert(apart(b, r.keys[j], 0));
            }
        }
    }

    /* nano 6 placeholder panel: 240x240, 1.54" -> 220 ppi, touch only (no
     * Play/Pause, no Home). The same layout must fit its 5 controls. */
    for (size_t k = 0; k < count; k++) {
        const Case *c = &cases[k];
        int ppi_id = nano_device_ppi(c->machine, c->shortPx, c->longPx, c->px);
        for (int z = 0; z < 2; z++) {
            NanoLayout r = nano_layout_nano6(c->w, c->h, c->px, ppi_id, z, 52);
            assert(r.topClearance >= 52 - 0.001);
            NanoRect hit = {r.lcd.x - r.bleedL, r.lcd.y - r.bleedT,
                            r.lcd.w + r.bleedL + r.bleedR, r.lcd.h + r.bleedT + r.bleedB};
            assert(hit.y >= 52 - 0.001);
            assert(hit.x >= -0.001 && hit.x + hit.w <= c->w + 0.001 && hit.y + hit.h <= c->h + 0.001);
            assert(r.lcd.w > 0 && fabs(r.lcd.w - r.lcd.h) < 0.5);
            double diagMm = hypot(r.lcd.w, r.lcd.h) * c->px * 25.4 / ppi_id;
            if (!z) assert(fabs(diagMm - 39.2) < 0.8);
            assert(r.keys[1].w == 0 && r.keys[5].w == 0);
            for (int i = 0; i < 7; i++) {
                if (!(i == 0 || i == 2 || i == 3 || i == 4 || i == 6)) continue;
                NanoRect b = r.keys[i];
                assert(b.w >= 44 && b.h >= 44 && b.x >= 0 && b.y >= 52 - 0.001 &&
                       b.x + b.w <= c->w + 0.001 && b.y + b.h <= c->h + 0.001);
                assert(apart(r.lcd, b, 11.999));
                assert(apart(hit, b, -0.001));
                for (int j = 0; j < i; j++)
                    if (r.keys[j].w > 0) assert(apart(b, r.keys[j], 0));
            }
            printf("%-32s nano6 z=%d ppi=%d %.0fx%.0fpx (%.1fmm diag) OK\n",
                   c->name, z, ppi_id, r.lcd.w * c->px, r.lcd.h * c->px, diagMm);
        }
    }
    return 0;
}
