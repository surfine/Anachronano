/*
 * nano6_lcd.h -- 0x38300000 DSI bridge, 0x38900000 240x240 RGB LCD scan-out
 * controller, and 0x38501000 auxiliary register of the iPod nano 6G (S5L8723).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO6_LCD_HEADER
#define NANO6_LCD_HEADER

#include "exec/memory.h"

#define NANO6_LCD_W       240
#define NANO6_LCD_H       240
#define NANO6_FBSHM_MAGIC 0x4E364642u /* "N6FB" */

#define NANO6_FBSHM_FLAG_BACKLIGHT (1u << 0)
#define NANO6_FBSHM_FLAG_PAUSED    (1u << 1)
#define NANO6_FBSHM_FLAG_MUTED     (1u << 2)
#define NANO6_FBSHM_FLAG_SAVED     (1u << 3)

typedef struct Nano6FbShm {
    uint32_t magic;
    uint32_t version;
    uint32_t width;
    uint32_t height;
    uint32_t seq;           /* odd while writing, even when stable */
    uint32_t flags;
    uint32_t speed;         /* 0 paused, 1/2/4 */
    int32_t  profile;       /* -1 GUEST, 0 STOCK, 1 SAFE, 2 MAX */
    float    fps;
    float    cpu_pct;
    float    gpu_pct;
    float    cpu_mhz;
    float    gpu_mhz;
    float    temp_c;
    uint32_t lcd_presents;
    uint32_t state_seq;     /* increments on state save/load */
    uint32_t pixels[NANO6_LCD_W * NANO6_LCD_H]; /* 0xffRRGGBB */
} Nano6FbShm;

/* Optional zero-copy surface hook (iOS IOSurface lending). */
extern uint32_t *(*nano6_lcd_surface)(const uint32_t *fb);

void nano6_lcd_attach(MemoryRegion *parent, hwaddr base);
void nano6_disp_lcd_attach(MemoryRegion *parent, hwaddr base);
void nano6_disp_lcd_attach_shm(MemoryRegion *parent, hwaddr base,
                               const char *fb_shm_path);
void nano6_aux_attach(MemoryRegion *parent, hwaddr base);
void nano6_lcd_reset(void);
void nano6_aux_reset(void);

/* Backlight DAC code (0..0x1ff; 0x180 = stock 40%) and power on/off. */
void nano6_lcd_set_backlight(unsigned code, bool on);
bool nano6_lcd_is_on(void);
int nano6_lcd_volume_hud(void);
void nano6_lcd_refresh(void);

/* Update desktop HUD/status metadata in fb-shm (called on state changes). */
void nano6_lcd_set_status(bool paused, int speed, bool muted,
                          bool bump_state_seq);
uint32_t *nano6_disp_lcd_field(uint32_t off, bool wr);

#endif
