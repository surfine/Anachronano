// SPDX-License-Identifier: MIT

#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#define MIN(a,b) ((a)<(b)?(a):(b))
#define MAX(a,b) ((a)>(b)?(a):(b))
#define MIP_MAX 12
#define TEX_TIE_BIAS 1e-4f
#define MBXR_INLINE inline
#define MBXR_UNUSED __attribute__((unused))
static uint32_t ldl_le_p(const void*p){ uint32_t v; memcpy(&v,p,4); return v;}
static uint32_t lduw_le_p(const void*p){ uint16_t v; memcpy(&v,p,2); return v;}
static uint32_t texel16(unsigned f, uint32_t p){ return p; }   /* lazy path unused here */
