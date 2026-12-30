/*
 * nano6_i2c.h -- S5L8723 I2C0 controller + nano6 PMU (buttons, RTC, alarm,
 * backlight, battery, temperature) + audio codec model.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO6_I2C_H
#define NANO6_I2C_H

#include "exec/memory.h"
#include "hw/irq.h"

/* irq: VIC input 21 (I2C0 byte-done / stop-done level interrupt).
 * rtc: NULL/"0" = fixed epoch 0 (deterministic), "host" = host local clock,
 *      or Unix seconds string. */
void nano6_i2c_attach(MemoryRegion *parent, hwaddr base, qemu_irq irq);
void nano6_i2c_attach_rtc(MemoryRegion *parent, hwaddr base, qemu_irq irq,
                          const char *rtc);

/* Either volume key is down or has pending edges. */
bool nano6_pmu_volume_busy(void);

/* Press/release a hardware button using the shared NANO7_BTN_* enum
 * (NANO7_BTN_POWER = Sleep/Wake, NANO7_BTN_VOLUP, NANO7_BTN_VOLDOWN). */
void nano6_pmu_button(int btn, bool pressed);
bool nano6_pmu_key(int qcode, bool down);

/* One-call I2C0 transfer for native-run HLE (0 = ok, 1 = nack, -1 = fallback). */
int nano6_i2c_xfer(uint8_t addr, bool rx, uint8_t *buf, unsigned len,
                   unsigned *done);

/* The backlight the panel shows again, with the level the app may have asked
 * for, and whether the panel is lit. */
void nano6_pmu_refresh_backlight(void);
bool nano6_pmu_panel_lit(void);

/* Mirror host iOS battery percentage (batt_pct_plus1: 1..101, 0 = unknown)
 * and power state (NANO7_POWER_*) into the nano 6G PMU ADC and charger bit. */
void nano6_pmu_set_host_battery(unsigned batt_pct_plus1, unsigned power_state);

#endif /* NANO6_I2C_H */
