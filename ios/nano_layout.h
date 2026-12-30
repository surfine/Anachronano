// SPDX-License-Identifier: MIT
/* Points in the safe area. The LCD is measured in physical panel pixels.
 *
 * The geometry is panel-parameterised so every touch-screen iPod shares it:
 * nano 7 is 240x432 effective 202 ppi with 7 controls; a later nano 6
 * (240x240, 1.54", no click wheel and no Home button) is the same code with
 * another panel triple and key mask. Touch mapping scales to the running
 * firmware's frame buffer, not to a fixed 240x432. */
#ifndef NANO_LAYOUT_H
#define NANO_LAYOUT_H
#include <math.h>

typedef struct { double x, y, w, h; } NanoRect;

/* Controls the app shows around the LCD, as a bitmask. Keys 0-3 and 5 are
 * guest hardware buttons; 4 (Library/Sync) and 6 (Zoom) are app controls. */
enum {
    NANO_KEY_VOLUP   = 1u << 0,
    NANO_KEY_PLAY    = 1u << 1,
    NANO_KEY_VOLDOWN = 1u << 2,
    NANO_KEY_SLEEP   = 1u << 3,
    NANO_KEY_LIBRARY = 1u << 4,
    NANO_KEY_HOME    = 1u << 5,
    NANO_KEY_ZOOM    = 1u << 6,
    NANO_KEY_ALL     = 0x7fu
};

/* nano 6 is touch-only with volume and Sleep/Wake; press-and-hold on the
 * screen goes Home (no Home button). Placeholder until its firmware is wired. */
#define NANO_KEY_NANO6 (NANO_KEY_VOLUP | NANO_KEY_VOLDOWN | NANO_KEY_SLEEP | \
                        NANO_KEY_LIBRARY | NANO_KEY_ZOOM)

typedef struct {
    NanoRect lcd, keys[7];
    double bleed;
    double bleedL, bleedR, bleedT, bleedB;
    double topClearance; /* free points above LCD and keys (0 = none) */
} NanoLayout;

static inline NanoLayout nano_layout_core(double w, double h, double px, double devicePpi,
                                          int zoom, double pw, double ph, double panelPpi,
                                          unsigned keys)
{
    NanoLayout r = {0};
    double realScale = devicePpi / panelPpi;
    double scale = realScale;
    int compact = 0;
    if (zoom) {
        /* Pick the largest crisp integer scale strictly larger than real size
         * that fits with >= 12 pt side bleed and top/bottom button rows (112 pt). */
        int best = 0;
        for (int k = 8; k >= 1; k--) {
            if ((double)k <= realScale + 0.05) break;
            if (pw * k / px + 24.0 <= w + 0.01 &&
                ph * k / px + 112.0 <= h + 0.01) {
                best = k;
                break;
            }
        }
        if (best > 0) {
            scale = (double)best;
        } else {
            /* Short 3.5" screens (e.g. touch 4 / iPhone 4s / 3GS): use compact
             * single left-rail controls with the largest integer scale that fits. */
            scale = ceil(realScale + 0.05);
            if (scale < 1.0) scale = 1.0;
            compact = 1;
            if (h < ph * scale / px + 24.0)
                scale = fmin(scale, (h - 24.0) * px / ph);
            if (w < pw * scale / px + 72.0)
                scale = fmin(scale, (w - 72.0) * px / pw);
        }
    } else if (h < ph * scale / px + 24.0 || w < pw * scale / px + 24.0) {
        scale = fmin((w - 24.0) * px / pw, (h - 24.0) * px / ph);
    }
    double a = round(pw * scale) / px, b = round(ph * scale) / px;
    double x = floor((w - a) * px / 2) / px;
    double y = floor((h - b) * px / 2) / px;
    r.bleed = 12;
    if (compact) {
        /* On a 480 pt screen two 44 pt side rails would cover the LCD. */
        x = 60;
        double step = fmin(58, (h-52)/6);
        int order[] = {1,2,3,0,6,4,5};
        for (int i=0;i<7;i++)
            r.keys[i] = (NanoRect){4, h/2 + (order[i]-3)*step - 22,44,44};
    } else if (x < 56 || (zoom && x < 72)) {
        /* Large LCD: move the volume cluster above it, Home below. */
        double top = y-56, bottom = y+b+12;
        for (int i=0;i<4;i++)
            r.keys[i]=(NanoRect){w*(2*i+1)/8-22,top,44,44};
        r.keys[4]=(NanoRect){w-56,bottom,44,44};
        r.keys[5]=(NanoRect){w/2-22,bottom,44,44};
        r.keys[6]=(NanoRect){12,bottom,44,44};
    } else {
        double l = floor((x-56)/2), right = w-l-44;
        for (int i=0;i<3;i++)
            r.keys[i]=(NanoRect){l,y+b*0.40+(i-1)*56-24,44,48};
        r.keys[3]=(NanoRect){right,y,44,48};
        r.keys[4]=(NanoRect){right,y+b-48,44,48};
        r.keys[5]=(NanoRect){right,y+b/2-24,44,48};
        r.keys[6]=(NanoRect){l,y+b-48,44,48};
        /* A square panel (nano 6) is shorter than the 56 pt rail spacing plus
         * the zoom key: move the zoom key below the volume rail instead. */
        if (r.keys[6].y < r.keys[2].y + r.keys[2].h)
            r.keys[6].y = r.keys[2].y + r.keys[2].h;
    }
    r.lcd=(NanoRect){x,y,a,b};
    /* Expand left/right edge-swipe zones where buttons and bezel leave room. */
    r.bleedT = 12;
    r.bleedB = 12;
    r.bleedL = fmin(24.0, fmax(12.0, x - 4.0));
    r.bleedR = fmin(24.0, fmax(12.0, (w - (x + a)) - 4.0));
    for (int i=0;i<7;i++) {
        if (!(keys & (1u << i))) { r.keys[i] = (NanoRect){0,0,0,0}; continue; }
        NanoRect k = r.keys[i];
        if (k.y < y + b + r.bleedB && k.y + k.h > y - r.bleedT) {
            if (k.x + k.w <= x) {
                double gap = x - (k.x + k.w);
                r.bleedL = fmin(r.bleedL, gap >= 16.0 ? gap - 4.0 : gap);
            } else if (k.x >= x + a) {
                double gap = k.x - (x + a);
                r.bleedR = fmin(r.bleedR, gap >= 16.0 ? gap - 4.0 : gap);
            }
        }
    }
    r.topClearance = r.lcd.y - r.bleedT;
    for (int i=0;i<7;i++) {
        if (!(keys & (1u << i))) continue;
        if (r.keys[i].y < r.topClearance) r.topClearance = r.keys[i].y;
    }
    return r;
}

/* Lay out one panel inside (w, h) points. topReserve keeps a header-strip of
 * that many points clear at the top: if the LCD or a key would enter it, the
 * layout is recomputed in the remaining height and shifted down, so header
 * controls never cover the LCD or steal its edge-swipe bleed zone. */
static inline NanoLayout nano_layout_for(double w, double h, double px, double devicePpi,
                                         int zoom, double pw, double ph, double panelPpi,
                                         unsigned keys, double topReserve)
{
    NanoLayout r = nano_layout_core(w, h, px, devicePpi, zoom, pw, ph, panelPpi, keys);
    if (topReserve > 0 && r.topClearance < topReserve - 0.001 && h - topReserve > 24.0) {
        NanoLayout s = nano_layout_core(w, h - topReserve, px, devicePpi, zoom, pw, ph, panelPpi, keys);
        s.lcd.y += topReserve;
        for (int i=0;i<7;i++) if (s.keys[i].w > 0) s.keys[i].y += topReserve;
        s.topClearance += topReserve;
        r = s;
    }
    return r;
}

static inline NanoLayout nano_layout_nano7(double w, double h, double px, double devicePpi,
                                           int zoom, double topReserve)
{
    return nano_layout_for(w, h, px, devicePpi, zoom, 240, 432, 202, NANO_KEY_ALL, topReserve);
}

/* 240x240, 1.54" diagonal -> 220 ppi; touch-only key set. */
static inline NanoLayout nano_layout_nano6(double w, double h, double px, double devicePpi,
                                           int zoom, double topReserve)
{
    return nano_layout_for(w, h, px, devicePpi, zoom, 240, 240, 220, NANO_KEY_NANO6, topReserve);
}

static inline NanoLayout nano_layout(double w, double h, double px, int ppi, int zoom)
{
    return nano_layout_nano7(w, h, px, (double)ppi, zoom, 0);
}
#endif
