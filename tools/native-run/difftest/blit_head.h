// SPDX-License-Identifier: MIT

#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define MIN(a,b) ((a)<(b)?(a):(b))
#define MAX(a,b) ((a)>(b)?(a):(b))
#define ROUND_UP(n,d) (((n)+(d)-1)/(d)*(d))
#define DISP_MAX_W 1024
#define DISP_MAX_H 1024
#define DISP_PREMUL (1u<<17)
#define g_autofree __attribute__((cleanup(afree)))
static void afree(void *p){ free(*(void**)p); }
#define g_new(t,n) ((t*)malloc(sizeof(t)*(n)))
#define g_malloc malloc
#define ARRAY_SIZE(a) (sizeof(a)/sizeof((a)[0]))
#define MEMTXATTRS_UNSPECIFIED 0
#ifndef MEM
#define MEM (1u<<24)
#endif
static uint8_t *mem;
static int address_space_memory;
static uint32_t wrapa(uint32_t a){ return a % MEM; }
static uint32_t address_space_ldl_le(int*as,uint32_t a,int at,void*r){ uint32_t v=0; for(int i=0;i<4;i++) v|=mem[wrapa(a+i)]<<(8*i); return v;}
static uint32_t address_space_lduw_le(int*as,uint32_t a,int at,void*r){ return mem[wrapa(a)]|mem[wrapa(a+1)]<<8;}
static void address_space_read(int*as,uint32_t a,int at,void*b,uint32_t n){ for(uint32_t i=0;i<n;i++) ((uint8_t*)b)[i]=mem[wrapa(a+i)];}
static void address_space_write(int*as,uint32_t a,int at,const void*b,uint32_t n){ for(uint32_t i=0;i<n;i++) mem[wrapa(a+i)]=((const uint8_t*)b)[i];}
static uint32_t ldl_le_p(const void*p){ uint32_t v; memcpy(&v,p,4); return v;}
static uint32_t lduw_le_p(const void*p){ uint16_t v; memcpy(&v,p,2); return v;}
static void stl_le_p(void*p,uint32_t v){ memcpy(p,&v,4);}
static void stw_le_p(void*p,uint16_t v){ memcpy(p,&v,2);}
static int32_t sextract32(uint32_t v,int s,int n){ return (int32_t)(v<<(32-n-s))>>(32-n);}
#define cpu_to_le32(x) (x)
/* mapping stubs (new_map / new_is_ram): direct pointers into mem when the
 * range does not wrap; map_fail forces the per-row fallback */
typedef uint64_t hwaddr;
typedef int MemoryRegion;
static MemoryRegion mr_ram, mr_io;
static int map_fail;
#define RCU_READ_LOCK_GUARD()
static MemoryRegion *address_space_translate(int*as,hwaddr a,hwaddr*x,hwaddr*l,bool w,int at){ *x=a; return (!map_fail && a+*l<=MEM)?&mr_ram:&mr_io; }
static bool memory_region_is_ram(MemoryRegion*m){ return m==&mr_ram; }
static bool memory_region_is_rom(MemoryRegion*m){ return false; }
static void *memory_region_get_ram_ptr(MemoryRegion*m){ return mem; }
static void *address_space_map(int*as,hwaddr a,hwaddr*l,bool w,int at){ return a+*l<=MEM? mem+a : NULL; }
static void address_space_unmap(int*as,void*p,hwaddr l,bool w,hwaddr al){}
#define le32_to_cpu(x) (x)
/* LATE: DispLate, from the new source */
typedef struct { uint32_t regs[0x400]; bool bit17; uint32_t warned_fmts; uint64_t blits, blit_px, last_px; DispLate late; bool may_wait; } Nano7DispState;
