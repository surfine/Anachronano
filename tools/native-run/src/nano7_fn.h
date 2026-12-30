// SPDX-License-Identifier: MIT
/*
 * Four functions of the OS (RetailOS 1.1.2) in C, for the native-run engine
 * (nano7_nrun.c, nr_fn_c) and for the test that runs the OS's own code next
 * to them (tools/native-run/fntest).
 *
 * They fill textures and draw through the uncached mirror of DRAM. There the
 * host has no mapping: each store was a stub, and those inside an IT block or
 * at a branch target an exception of 60 us. Opening the Clock app spent 0.8 s
 * in them, with nothing moving on the screen.
 *
 * r[0..12] and the flags in *psr go in as the guest calls the function and
 * come out as it leaves them; memory ends up the same. false: nothing was
 * done (an argument these do not deal with), the guest's own code runs.
 *
 * FN_HOST(ea, len): where the host has the guest's [ea, ea + len), or NULL.
 */
#ifndef NANO7_FN_H
#define NANO7_FN_H

#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
#include <arm_neon.h>
#define FN_NEON 1
#endif

#define FN_ZC       0x60000000u     /* flags after comparing two equals */

/* 0x0842d76c: r0 to (word aligned), r1 bytes, r2 the word to fill with */
static bool fn_fill(uint32_t *r, uint32_t *psr)
{
    uint32_t n = r[1], v = r[2];
    uint8_t *d;

    if ((r[0] & 3) || n > 0x4000000 || !(d = FN_HOST(r[0], n))) {
        return false;
    }
#ifdef FN_NEON
    if (n >= 128) {
        uint32x4_t q = vdupq_n_u32(v);

        for (; (uintptr_t)d & 15; d += 4, n -= 4) {
            *(uint32_t *)d = v;
        }
        for (; n >= 64; d += 64, n -= 64) {
            vst1q_u32((uint32_t *)d, q);
            vst1q_u32((uint32_t *)d + 4, q);
            vst1q_u32((uint32_t *)d + 8, q);
            vst1q_u32((uint32_t *)d + 12, q);
        }
    }
#endif
    for (; n >= 4; d += 4, n -= 4) {
        *(uint32_t *)d = v;
    }
    if (n & 2) {
        *(uint16_t *)d = v;
        d += 2;
    }
    if (n & 1) {
        *d = v;
    }
    n = r[1];
    r[0] += n;
    r[1] = n << 30;
    r[3] = r[12] = v;
    /* the last lsls (nothing left: C is the bit for four bytes), or the tst
     * for the odd byte */
    *psr = (*psr & 0x0fffffff) |
           (n & 3 ? (n & 1 ? 0 : 0x40000000) : 0x40000000 | (n & 4) << 27);
    return true;
}

static inline unsigned fn_log2up(uint32_t v)
{
    unsigned n = 0;

    for (uint32_t x = v; x > 1; x >>= 1) {
        n++;
    }
    return n + (!v || (v & (v - 1)));
}

/* one 2 x 2 group: y takes the low bit of the place, x the next */
#define FN_GROUP(type) do {                                                 \
        type *t = (type *)dst + (ox | oy);                                  \
        const type *f = (const type *)src + idx;                            \
        t[0] = f[0];                                                        \
        t[1] = f[stride];                                                   \
        t[2] = f[1];                                                        \
        t[3] = f[stride + 1];                                               \
    } while (0)

/*
 * 0x08167ea4 (16-bit texels), 0x08167f7a (32-bit): a picture into the order
 * the MBX wants, bits of y and x taking turns (0x083c6d1a), y first; once
 * the shorter side has no bits left the other's follow on. r0 to, r1 from,
 * r2 width, r3 height, on the stack the texels from one row to the next.
 * The sides are rounded up to a power of two; a group of four whose first
 * texel would come from behind width * height is left out.
 */
static bool fn_twiddle(uint32_t *r, uint32_t *psr, uint32_t stride,
                       unsigned size)
{
    uint32_t w = r[2], h = r[3], sl = w * h, total, mx, my, ox, oy, idx = 0;
    unsigned xb, yb, m;
    uint8_t *dst;
    const uint8_t *src;

    if (w < 2 || h < 2 || w > 4096 || h > 4096 || stride > 0x4000) {
        return false;
    }
    xb = fn_log2up(w);
    yb = fn_log2up(h);
    m = xb < yb ? xb : yb;
    total = 1u << (xb + yb);
    if (total > 0x1000000 || !(dst = FN_HOST(r[0], total * size)) ||
        !(src = FN_HOST(r[1], (sl + stride + 1) * size)) ||
        ((uintptr_t)dst | (uintptr_t)src) & (size - 1) ||
        (dst < src + (sl + stride + 1) * size && src < dst + total * size)) {
        return false;
    }
    /* the places x and y have in the order */
    mx = 0xaaaaaaaau & ((1u << 2 * m) - 1);
    my = mx >> 1;
    *(xb > yb ? &mx : &my) |= (total - 1) & ~((1u << 2 * m) - 1);

    oy = 0;
#ifdef FN_NEON
    if (m >= 2) {
        uint32_t y, mx4 = mx & ~15u, my4 = my & ~15u, lo = 1u << yb;

        for (y = 0; y < lo; y += 4, oy = (oy - my4) & my4) {
            uint32_t x = 0;

            ox = 0;
            idx = y * stride;
            /* whole 4 x 4 blocks, the last group's first texel inside */
            if (size == 4) {
                for (; x < (1u << xb) && idx + 2 * stride + 2 < sl;
                     x += 4, idx += 4, ox = (ox - mx4) & mx4) {
                    const uint32_t *f = (const uint32_t *)src + idx;
                    uint32_t *t = (uint32_t *)dst + (ox | oy);
                    uint32x4x2_t a = vzipq_u32(vld1q_u32(f),
                                               vld1q_u32(f + stride));
                    uint32x4x2_t b = vzipq_u32(vld1q_u32(f + 2 * stride),
                                               vld1q_u32(f + 3 * stride));

                    vst1q_u32(t, a.val[0]);
                    vst1q_u32(t + 4, b.val[0]);
                    vst1q_u32(t + 8, a.val[1]);
                    vst1q_u32(t + 12, b.val[1]);
                }
            } else {
                for (; x < (1u << xb) && idx + 2 * stride + 2 < sl;
                     x += 4, idx += 4, ox = (ox - mx4) & mx4) {
                    const uint16_t *f = (const uint16_t *)src + idx;
                    uint16_t *t = (uint16_t *)dst + (ox | oy);
                    uint16x4x2_t a = vzip_u16(vld1_u16(f),
                                              vld1_u16(f + stride));
                    uint16x4x2_t b = vzip_u16(vld1_u16(f + 2 * stride),
                                              vld1_u16(f + 3 * stride));

                    vst1_u16(t, a.val[0]);
                    vst1_u16(t + 4, b.val[0]);
                    vst1_u16(t + 8, a.val[1]);
                    vst1_u16(t + 12, b.val[1]);
                }
            }
            for (; x < (1u << xb); x += 4, ox = (ox - mx4) & mx4) {
                uint32_t bx = ox, by = oy;

                for (unsigned g = 0; g < 4; g++) {
                    idx = (y + (g & 1) * 2) * stride + x + (g & 2);
                    ox = bx | (g & 2) << 2;
                    oy = by | (g & 1) << 2;
                    if (idx < sl) {
                        if (size == 4) {
                            FN_GROUP(uint32_t);
                        } else {
                            FN_GROUP(uint16_t);
                        }
                    }
                }
                ox = bx;
                oy = by;
            }
        }
    } else
#endif
    {
        uint32_t mx2 = mx & ~3u, my2 = my & ~3u;

        for (uint32_t y = 0; y < 1u << yb; y += 2, oy = (oy - my2) & my2) {
            ox = 0;
            for (uint32_t x = 0; x < 1u << xb; x += 2, ox = (ox - mx2) & mx2) {
                idx = y * stride + x;
                if (idx < sl) {
                    if (size == 4) {
                        FN_GROUP(uint32_t);
                    } else {
                        FN_GROUP(uint16_t);
                    }
                }
            }
        }
    }
    /* what the last group left: in r0 and r1, and its x and y on the stack,
     * where r2 and r3 come back from */
    r[2] = (1u << xb) - 2;
    r[3] = (1u << yb) - 2;
    idx = r[3] * stride + r[2];
    if (idx < sl) {
        r[1] = r[0] + (total - 4) * size;
        r[0] = size == 4 ? ((const uint32_t *)src)[idx + stride + 1]
                         : ((const uint16_t *)src)[idx + stride + 1];
    } else {
        r[1] = r[3];
        r[0] = idx;
    }
    *psr = (*psr & 0x0fffffff) | FN_ZC;
    return true;
}

/*
 * 0x08586c00: a picture with alpha over another, 32-bit pixels, the alpha in
 * the last byte. r1 the job: +0 the picture, +12 from one of its pixels to the
 * next, +16 from one row to the next; +20, +32, +36 the same for the one
 * below; +40 width, +44 height; +56, +60 scale, 1 << 16: none. A picture's
 * pixels are at its +8. The OS multiplies by a table of its own, FN_MUL
 * [a][v] = (a + 1) * v >> 8, and does nothing where the alpha is 0 and copies
 * where it is 255, which comes to the same.
 */
#define FN_MUL      0x08a45b70u

static bool fn_mul_ok(void)
{
    const uint8_t *t = FN_HOST(FN_MUL, 0x10000);

    for (unsigned i = 0; t && i < 0x10000; i++) {
        if (t[i] != ((i >> 8) + 1) * (i & 255) >> 8) {
            return false;
        }
    }
    return t;
}

static bool fn_over(const uint32_t *r)
{
    const uint32_t *j = r[1] & 3 ? NULL : FN_HOST(r[1], 64), *sf, *df;
    uint32_t w, h, ss, ds;
    const uint8_t *s;
    uint8_t *d;

    if (!j || j[14] != 0x10000 || j[15] != 0x10000 || j[3] != 1 ||
        j[8] != 1 || (j[0] | j[5]) & 3 || !(sf = FN_HOST(j[0], 12)) ||
        !(df = FN_HOST(j[5], 12))) {
        return false;
    }
    w = j[10];
    h = j[11];
    ss = j[4];
    ds = j[9];
    if (!w || !h || w > ss || w > ds || h > 4096 || ss > 4096 || ds > 4096 ||
        (sf[2] | df[2]) & 3 || !(s = FN_HOST(sf[2], (h * ss) * 4)) ||
        !(d = FN_HOST(df[2], (h * ds) * 4)) ||
        (d < s + h * ss * 4 && s < d + h * ds * 4)) {
        return false;
    }
    for (; h; h--, s += ss * 4, d += ds * 4) {
        uint32_t x = 0;

#ifdef FN_NEON
        for (; x + 8 <= w; x += 8) {
            uint8x8x4_t a = vld4_u8(s + 4 * x), b = vld4_u8(d + 4 * x);
            uint8x8_t n = vmvn_u8(a.val[3]);

            for (int i = 0; i < 4; i++) {
                uint8x8_t u = vshrn_n_u16(vaddw_u8(vmull_u8(b.val[i], n),
                                                   b.val[i]), 8);

                b.val[i] = vqadd_u8(u, i == 3 ? a.val[3] :
                                    vshrn_n_u16(vaddw_u8(vmull_u8(a.val[i],
                                                                  a.val[3]),
                                                         a.val[i]), 8));
            }
            vst4_u8(d + 4 * x, b);
        }
#endif
        for (; x < w; x++) {
            unsigned a = s[4 * x + 3];

            for (int i = 0; i < 4; i++) {
                unsigned v = ((256 - a) * d[4 * x + i] >> 8) +
                             (i == 3 ? a : (a + 1) * s[4 * x + i] >> 8);

                d[4 * x + i] = v > 255 ? 255 : v;
            }
        }
    }
    return true;
}

/*
 * Three more, in ARM code, stay ARM code: these words, and behind them the
 * function's first instruction and a branch to its second, for all that they
 * do not do themselves.
 *
 * The mutexes: 0x0842af54(number) takes one, 0x0842afc4(number) gives it
 * back, each an svc 0x46 to 0x0865cf74 and, only if a thread has to wait or
 * one waits, an svc 10 to the kernel. Whatever two threads share has a mutex:
 * 9 % of the time while a list scrolls. The record of one is at 0x08a9cdc8 +
 * 32 * number: +0 the thread that has it, +4 how many times (16 bits), +8 who
 * waits, +24 how often it was taken. Without anybody waiting this does what
 * the service does and leaves the same registers and flags. The service masks
 * the interrupts; the engine lets none in before a stub is through.
 */
static const uint32_t fn_lock_take[] = {
    0xe240c001,         /* sub ip, r0, #1 */
    0xe59f1058,         /* ldr r1, =0x821 */
    0xe15c0001,         /* cmp ip, r1 */
    0xe59f2054,         /* ldr r2, =0x8a9cdc8 */
    0xe59f3054,         /* ldr r3, =0x890b950 */
    0x2a000015,         /* bcs the function itself */
    0xe0822280,         /* add r2, r2, r0, lsl #5 */
    0xe5933000,         /* ldr r3, [r3] */
    0xe5921000,         /* ldr r1, [r2] */
    0xe3510000,         /* cmp r1, #0 */
    0x11510003,         /* cmpne r1, r3 */
    0x1a00000f,         /* bne the function itself */
    0xe592c018,         /* ldr ip, [r2, #24] */
    0xe28cc001,         /* add ip, ip, #1 */
    0xe582c018,         /* str ip, [r2, #24] */
    0xe3510000,         /* cmp r1, #0 */
    0x03a00000,         /* moveq r0, #0 */
    0x05823000,         /* streq r3, [r2] */
    0x13a0000a,         /* movne r0, #10 */
    0x11d210b4,         /* ldrhne r1, [r2, #4] */
    0xe2811001,         /* add r1, r1, #1 */
    0xe1c210b4,         /* strh r1, [r2, #4] */
    0xe3a0c00b,         /* mov ip, #11 */
    0xe3500001,         /* cmp r0, #1 */
    0xe12fff1e,         /* bx lr */
    0x00000821,         /* .word 0x821 */
    0x08a9cdc8,         /* .word 0x8a9cdc8 */
    0x0890b950,         /* .word 0x890b950 */
};

static const uint32_t fn_lock_give[] = {
    0xe240c001,         /* sub ip, r0, #1 */
    0xe59f1058,         /* ldr r1, =0x821 */
    0xe15c0001,         /* cmp ip, r1 */
    0xe59f2054,         /* ldr r2, =0x8a9cdc8 */
    0xe59f3054,         /* ldr r3, =0x890b950 */
    0x2a000015,         /* bcs the function itself */
    0xe0822280,         /* add r2, r2, r0, lsl #5 */
    0xe5933000,         /* ldr r3, [r3] */
    0xe5921000,         /* ldr r1, [r2] */
    0xe1510003,         /* cmp r1, r3 */
    0x1a000010,         /* bne the function itself */
    0xe1d210f4,         /* ldrsh r1, [r2, #4] */
    0xe3510001,         /* cmp r1, #1 */
    0xc2411001,         /* subgt r1, r1, #1 */
    0xc3a0000a,         /* movgt r0, #10 */
    0xca000004,         /* bgt +6 */
    0xe5921008,         /* ldr r1, [r2, #8] */
    0xe3510000,         /* cmp r1, #0 */
    0x1a000008,         /* bne the function itself */
    0xe5821000,         /* str r1, [r2] */
    0xe3a00000,         /* mov r0, #0 */
    0xe1c210b4,         /* strh r1, [r2, #4] */
    0xe3a0c00b,         /* mov ip, #11 */
    0xe3500001,         /* cmp r0, #1 */
    0xe12fff1e,         /* bx lr */
    0x00000821,         /* .word 0x821 */
    0x08a9cdc8,         /* .word 0x8a9cdc8 */
    0x0890b950,         /* .word 0x890b950 */
};

/*
 * 0x0842dc10(to, from, bytes): copies words, 32 bytes at a time. With one of
 * the addresses in the mirror each ldm or stm was a stub of its own. The same
 * instructions on the addresses without the mirror's bit, which r0 and r1 get
 * back in the end.
 */
static const uint32_t fn_copy[] = {
    0xe190c001,         /* orrs ip, r0, r1 */
    0x5a000022,         /* bpl the function itself */
    0xe200c31f,         /* and ip, r0, #0x7c000000 */
    0xe35c0302,         /* cmp ip, #0x08000000 */
    0x0201c31f,         /* andeq ip, r1, #0x7c000000 */
    0x035c0302,         /* cmpeq ip, #0x08000000 */
    0x1a00001d,         /* bne the function itself */
    0xe92d4070,         /* push {r4, r5, r6, lr} */
    0xe2005102,         /* and r5, r0, #0x80000000 */
    0xe2016102,         /* and r6, r1, #0x80000000 */
    0xe3c00102,         /* bic r0, r0, #0x80000000 */
    0xe3c11102,         /* bic r1, r1, #0x80000000 */
    0xe2522020,         /* subs r2, r2, #32 */
    0x3a000005,         /* bcc +7 */
    0xe8b15018,         /* ldm r1!, {r3, r4, ip, lr} */
    0xe2522020,         /* subs r2, r2, #32 */
    0xe8a05018,         /* stm r0!, {r3, r4, ip, lr} */
    0xe8b15018,         /* ldm r1!, {r3, r4, ip, lr} */
    0xe8a05018,         /* stm r0!, {r3, r4, ip, lr} */
    0x2afffff9,         /* bcs -5 */
    0xe1b0ce02,         /* lsls ip, r2, #28 */
    0x28b15018,         /* ldmcs r1!, {r3, r4, ip, lr} */
    0x28a05018,         /* stmcs r0!, {r3, r4, ip, lr} */
    0x48b10018,         /* ldmmi r1!, {r3, r4} */
    0x48a00018,         /* stmmi r0!, {r3, r4} */
    0xe1b0cf02,         /* lsls ip, r2, #30 */
    0x24913004,         /* ldrcs r3, [r1], #4 */
    0x24803004,         /* strcs r3, [r0], #4 */
    0x0a000004,         /* beq +6 */
    0xe1b02f82,         /* lsls r2, r2, #31 */
    0x20d130b2,         /* ldrhcs r3, [r1], #2 */
    0x44d12001,         /* ldrbmi r2, [r1], #1 */
    0x20c030b2,         /* strhcs r3, [r0], #2 */
    0x44c02001,         /* strbmi r2, [r0], #1 */
    0xe1800005,         /* orr r0, r0, r5 */
    0xe1811006,         /* orr r1, r1, r6 */
    0xe8bd8070,         /* pop {r4, r5, r6, pc} */
};

/*
 * 0x0842d6e0(to, from, bytes): the same for any two addresses; it goes on to
 * the one above when both are whole words.  Once one of its loads or stores
 * had met the mirror, that went through C for everybody: 20,000 times while
 * "Albums" opens, most of them for a few bytes of a name.  So all of the DRAM,
 * by either address, is done here.
 */
static const uint32_t fn_copy_bytes[] = {
    0xe92d4070,         /* push {r4, r5, r6, lr} */
    0xe200431f,         /* and r4, r0, #0x7c000000 */
    0xe3540302,         /* cmp r4, #0x08000000 */
    0x0201431f,         /* andeq r4, r1, #0x7c000000 */
    0x03540302,         /* cmpeq r4, #0x08000000 */
    0x1a00003d,         /* bne the function itself */
    0xe2005102,         /* and r5, r0, #0x80000000 */
    0xe2016102,         /* and r6, r1, #0x80000000 */
    0xe3c00102,         /* bic r0, r0, #0x80000000 */
    0xe3c11102,         /* bic r1, r1, #0x80000000 */
    0xe3520003,         /* cmp r2, #3 */
    0x9a000016,         /* bls +24 */
    0xe210c003,         /* ands ip, r0, #3 */
    0x0a000008,         /* beq +10 */
    0xe4d13001,         /* ldrb r3, [r1], #1 */
    0xe35c0002,         /* cmp ip, #2 */
    0xe082200c,         /* add r2, r2, ip */
    0x94d1c001,         /* ldrbls ip, [r1], #1 */
    0xe4c03001,         /* strb r3, [r0], #1 */
    0x34d13001,         /* ldrbcc r3, [r1], #1 */
    0x94c0c001,         /* strbls ip, [r0], #1 */
    0xe2422004,         /* sub r2, r2, #4 */
    0x34c03001,         /* strbcc r3, [r0], #1 */
    0xe2113003,         /* ands r3, r1, #3 */
    0x0a000011,         /* beq +19 */
    0xe2522008,         /* subs r2, r2, #8 */
    0x3a000004,         /* bcc +6 */
    0xe4913004,         /* ldr r3, [r1], #4 */
    0xe2522008,         /* subs r2, r2, #8 */
    0xe491c004,         /* ldr ip, [r1], #4 */
    0xe8a01008,         /* stm r0!, {r3, ip} */
    0xeafffff9,         /* b -5 */
    0xe2922004,         /* adds r2, r2, #4 */
    0x54913004,         /* ldrpl r3, [r1], #4 */
    0x54803004,         /* strpl r3, [r0], #4 */
    0xe1b02f82,         /* lsls r2, r2, #31 */
    0x24d13001,         /* ldrbcs r3, [r1], #1 */
    0x24d1c001,         /* ldrbcs ip, [r1], #1 */
    0x44d12001,         /* ldrbmi r2, [r1], #1 */
    0x24c03001,         /* strbcs r3, [r0], #1 */
    0x24c0c001,         /* strbcs ip, [r0], #1 */
    0x44c02001,         /* strbmi r2, [r0], #1 */
    0xea000015,         /* b +23 */
    0xe2522020,         /* subs r2, r2, #32 */
    0x3a000005,         /* bcc +7 */
    0xe8b15018,         /* ldm r1!, {r3, r4, ip, lr} */
    0xe2522020,         /* subs r2, r2, #32 */
    0xe8a05018,         /* stm r0!, {r3, r4, ip, lr} */
    0xe8b15018,         /* ldm r1!, {r3, r4, ip, lr} */
    0xe8a05018,         /* stm r0!, {r3, r4, ip, lr} */
    0x2afffff9,         /* bcs -5 */
    0xe1b0ce02,         /* lsls ip, r2, #28 */
    0x28b15018,         /* ldmcs r1!, {r3, r4, ip, lr} */
    0x28a05018,         /* stmcs r0!, {r3, r4, ip, lr} */
    0x48b10018,         /* ldmmi r1!, {r3, r4} */
    0x48a00018,         /* stmmi r0!, {r3, r4} */
    0xe1b0cf02,         /* lsls ip, r2, #30 */
    0x24913004,         /* ldrcs r3, [r1], #4 */
    0x24803004,         /* strcs r3, [r0], #4 */
    0x0a000004,         /* beq +6 */
    0xe1b02f82,         /* lsls r2, r2, #31 */
    0x20d130b2,         /* ldrhcs r3, [r1], #2 */
    0x44d12001,         /* ldrbmi r2, [r1], #1 */
    0x20c030b2,         /* strhcs r3, [r0], #2 */
    0x44c02001,         /* strbmi r2, [r0], #1 */
    0xe1800005,         /* orr r0, r0, r5 */
    0xe1811006,         /* orr r1, r1, r6 */
    0xe8bd8070,         /* pop {r4, r5, r6, pc} */
    0xe8bd4070,         /* pop {r4, r5, r6, lr} */
};

#endif
