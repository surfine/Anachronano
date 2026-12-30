// SPDX-License-Identifier: MIT
/* the guest's memory is an array */
#ifndef TEST_RAM
#define TEST_RAM
#define RAM_AT  0x08000000u
#define RAM_LEN 0x04000000u
extern uint8_t ram[RAM_LEN];
static inline void cpu_physical_memory_read(uint32_t a, void *b, uint32_t n)
{
    memcpy(b, ram + (a - RAM_AT), n);
}
static inline void cpu_physical_memory_write(uint32_t a, const void *b,
                                             uint32_t n)
{
    memcpy(ram + (a - RAM_AT), b, n);
}
#endif
