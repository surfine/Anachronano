/*
 * nano7_guest.h -- words of the guest's memory, by the addresses the OS uses
 * (with or without the uncached bit), for the files that know its objects.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_GUEST_H
#define NANO7_GUEST_H

#include "exec/address-spaces.h"
#include "exec/memory.h"

static inline uint32_t g32(uint32_t a)
{
    return address_space_ldl_le(&address_space_memory, a & 0x7fffffff,
                                MEMTXATTRS_UNSPECIFIED, NULL);
}

static inline uint64_t g64(uint32_t a)
{
    return g32(a) | (uint64_t)g32(a + 4) << 32;
}

static inline uint8_t g8(uint32_t a)
{
    return address_space_ldub(&address_space_memory, a & 0x7fffffff,
                              MEMTXATTRS_UNSPECIFIED, NULL);
}

static inline void p32(uint32_t a, uint32_t v)
{
    address_space_stl_le(&address_space_memory, a & 0x7fffffff, v,
                         MEMTXATTRS_UNSPECIFIED, NULL);
}

static inline bool in_ram(uint32_t a, uint32_t len)
{
    a &= 0x7fffffff;
    return a >= 0x08000000 && a < 0x0c000000 && len <= 0x0c000000 - a;
}

#endif
