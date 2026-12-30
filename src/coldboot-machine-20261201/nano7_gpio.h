/*
 * nano7_gpio.h -- GPIO interrupt groups (0x39700080..) and modeled GPIO
 * input levels for the iPod nano 7G machine. See nano7_gpio.c.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_GPIO_H
#define NANO7_GPIO_H

#include "exec/memory.h"
#include "hw/irq.h"

#define NANO7_GPIO_PMU_IRQ  0x56    /* PMU event line, active-low */
#define NANO7_GPIO_CODEC_IRQ 0x55   /* codec event line (jack), active-low */
#define NANO7_GPIO_LCD_TE   14      /* panel tearing-effect line */
#define NANO7_GPIO_TOUCH    0x26    /* touch controller report ready */
#define NANO7_GPIO_VOL_UP   0x28    /* volume up button, active-low */
#define NANO7_GPIO_VOL_DOWN 0x29    /* volume down button, active-low */

/* vic_in: the VIC's input lines (groups raise IRQ 33/32/31/3/2) */
void nano7_gpio_attach(MemoryRegion *parent, qemu_irq *vic_in);
/* make GPIO n a modeled input (its level bit is overlaid), initial level */
void nano7_gpio_model_pin(unsigned n, int level);
/* same, but a rising edge latches pending too */
void nano7_gpio_model_pin_both_edges(unsigned n, int level);
/* is GPIO n's interrupt unmasked (the OS waiting for its next edge)? */
bool nano7_gpio_irq_armed(unsigned n);
/* drive a modeled input pin; a falling edge latches its pending bit */
void nano7_gpio_set_level(unsigned n, int level);
/* drive it low (a falling edge) until guest time t: no timer is needed for
 * the rising edge, which only shows in the level */
void nano7_gpio_low_until(unsigned n, int64_t t);
/* lock-free read of a modeled GPIO bank level word (0x3cf00000 + bank*0x20 + 4) */
bool nano7_gpio_lvl_fast(unsigned bank, uint32_t *v);
/* true when bank has modeled pins overlaid at 0x3cf00000 + bank*0x20 + 4 */
bool nano7_gpio_bank_modeled(unsigned bank);

#endif
