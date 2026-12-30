// SPDX-License-Identifier: MIT
#ifndef TEST_MEMORY
#define TEST_MEMORY
#include "exec/cpu-common.h"
#define MEMTXATTRS_UNSPECIFIED 0
#define address_space_memory ram[0]
static inline uint32_t address_space_ldl_le(void *as, uint32_t a, int t, void *r)
{
    uint32_t v;
    cpu_physical_memory_read(a, &v, 4);
    return v;
}
static inline uint8_t address_space_ldub(void *as, uint32_t a, int t, void *r)
{
    return ram[a - RAM_AT];
}
static inline void address_space_stl_le(void *as, uint32_t a, uint32_t v, int t,
                                        void *r)
{
    cpu_physical_memory_write(a, &v, 4);
}
#endif
