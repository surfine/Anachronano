/*
 * nano7_pke.c -- public key engine (PKE) at 0x3d000000 for the iPod nano 7G
 * (S5L8740), as the VROM and iBoot's Pke.dll drive it for RSA signature
 * checks (RE'd from Pke.dll 0x0bc4470c modexp and 0x0bc44bf4 R^2 setup):
 *   +0x00  size: bits 0-1 = m-1, bits 3-6 = c-1; operands are m*c*16 words?
 *          (n = ((cfg >> 3 & 0xf) + 1) * ((cfg & 3) + 1) * 4 bytes / 4)
 *   +0x08  go: a command with bit0 set runs the op in +0x0c; reads 0 (done)
 *   +0x0c  op: a << 24 | b << 16 | dst (operand segment numbers)
 *   +0x10  per-segment flag bits (software clears/copies them; kept 0)
 *   +0x14  bits 6-7 = segment size (0: 0x100, 1: 0x80, 2: 0x40 bytes),
 *          bit1 = "times one" (dst = a * R^-1: in/out of Montgomery form)
 *   +0x800..+0xfff  operand memory, little-endian 32-bit words, segment 0
 *          holds the modulus N
 * Every op is a Montgomery product dst = a * b * R^-1 mod N, fully reduced.
 * R = 2^(32 n + 16 m) (m = (cfg & 3) + 1), the size Pke.dll's R^2 setup
 * assumes; NANO7_PKE_REXTRA=k forces 2^(32 n + k) for experiments.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_pke.h"
#include "exec/address-spaces.h"
#include "hw/core/cpu.h"

#define PKE_MEM     0x800
#define PKE_SIZE    0x1000
#define PKE_MAXW    64

typedef struct Nano7PkeState {
    MemoryRegion mr;
    uint32_t regs[PKE_MEM / 4];
    uint32_t mem[PKE_MEM / 4];
    uint64_t ops;
    int rextra;
} Nano7PkeState;

static Nano7PkeState pke;

static unsigned pke_words(Nano7PkeState *s)
{
    uint32_t cfg = s->regs[0];
    unsigned n = (((cfg >> 3) & 0xf) + 1) * ((cfg & 3) + 1);

    return MIN(n, (unsigned)PKE_MAXW);
}

static uint32_t *pke_seg(Nano7PkeState *s, unsigned i)
{
    unsigned sz = 0x100 >> ((s->regs[0x14 / 4] >> 6) & 3);

    return &s->mem[((i * sz) & (PKE_MEM - 1)) / 4];
}

/* t (n + 1 words) >= N (n words)? */
static bool pke_ge(const uint32_t *t, const uint32_t *N, unsigned n)
{
    int i;

    if (t[n]) {
        return true;
    }
    for (i = n - 1; i >= 0; i--) {
        if (t[i] != N[i]) {
            return t[i] > N[i];
        }
    }
    return true;
}

/* t = a * b * 2^-(32 n + extra) mod N (N odd), result n words */
static void pke_montmul(uint32_t *out, const uint32_t *a, const uint32_t *b,
                        bool times_one, const uint32_t *N, unsigned n,
                        int extra)
{
    uint32_t t[2 * PKE_MAXW + 2] = { 0 };
    uint32_t ninv = 1;
    unsigned i, j;

    for (i = 0; i < 5; i++) {               /* -N^-1 mod 2^32, Newton */
        ninv *= 2 - N[0] * ninv;
    }
    ninv = -ninv;
    /* full product into t */
    for (i = 0; i < n; i++) {
        uint64_t carry = 0, bi = times_one ? (i == 0) : b[i];

        for (j = 0; j < n; j++) {
            uint64_t p = (uint64_t)a[j] * bi + t[i + j] + carry;

            t[i + j] = p;
            carry = p >> 32;
        }
        for (j = i + n; carry; j++) {
            uint64_t p = (uint64_t)t[j] + carry;

            t[j] = p;
            carry = p >> 32;
        }
    }
    /* word-wise Montgomery reduction: n words */
    for (i = 0; i < n; i++) {
        uint32_t m = t[i] * ninv;
        uint64_t carry = 0;

        for (j = 0; j < n; j++) {
            uint64_t p = (uint64_t)m * N[j] + t[i + j] + carry;

            t[i + j] = p;
            carry = p >> 32;
        }
        for (j = i + n; carry && j < 2 * PKE_MAXW + 2; j++) {
            uint64_t p = (uint64_t)t[j] + carry;

            t[j] = p;
            carry = p >> 32;
        }
    }
    memmove(t, t + n, (n + 2) * 4);
    memset(t + n + 2, 0, (n) * 4);
    /* bit-wise reduction for R bits beyond 32 n */
    for (i = 0; i < (unsigned)extra; i++) {
        uint64_t carry = 0;

        if (t[0] & 1) {
            for (j = 0; j <= n + 1; j++) {
                uint64_t p = (uint64_t)t[j] + (j < n ? N[j] : 0) + carry;

                t[j] = p;
                carry = p >> 32;
            }
        }
        for (j = 0; j <= n + 1; j++) {
            t[j] = (t[j] >> 1) | (j <= n ? t[j + 1] << 31 : 0);
        }
    }
    while (t[n + 1] || pke_ge(t, N, n)) {
        uint64_t borrow = 0;

        for (j = 0; j <= n + 1; j++) {
            uint64_t d = (uint64_t)t[j] - (j < n ? N[j] : 0) - borrow;

            t[j] = d;
            borrow = (d >> 63) & 1;
        }
    }
    memcpy(out, t, n * 4);
}

static void pke_run(Nano7PkeState *s)
{
    uint32_t op = s->regs[0x0c / 4];
    unsigned n = pke_words(s);
    uint32_t a[PKE_MAXW], b[PKE_MAXW], N[PKE_MAXW], r[PKE_MAXW];

    memcpy(N, pke_seg(s, 0), n * 4);
    memcpy(a, pke_seg(s, op >> 24), n * 4);
    memcpy(b, pke_seg(s, (op >> 16) & 0xff), n * 4);
    if (!(N[0] & 1)) {
        return;
    }
    /* R = 2^((32 c + 16) m): Pke.dll's R^2 setup sizes it so */
    pke_montmul(r, a, b, s->regs[0x14 / 4] & 2, N, n,
                s->rextra >= 0 ? s->rextra : 16 * ((s->regs[0] & 3) + 1));
    memcpy(pke_seg(s, op & 0xff), r, n * 4);
    if (s->ops++ < 4 || getenv("NANO7_PKE_TRACE")) {
        fprintf(stderr, "[nano7-pke] op 0x%08x cmd 0x%x n %u words%s\n", op,
                s->regs[0x08 / 4], n, (s->regs[0x14 / 4] & 2) ? " (x1)" : "");
    }
}

static uint64_t pke_read(void *opaque, hwaddr off, unsigned size)
{
    Nano7PkeState *s = opaque;

    if (off >= PKE_MEM) {
        return s->mem[(off - PKE_MEM) / 4];
    }
    if (off == 0x08) {
        return 0;
    }
    return s->regs[off / 4];
}

static void pke_write(void *opaque, hwaddr off, uint64_t v, unsigned size)
{
    Nano7PkeState *s = opaque;

    if (off >= PKE_MEM) {
        s->mem[(off - PKE_MEM) / 4] = v;
        return;
    }
    s->regs[off / 4] = v;
    if (off == 0x08 && (v & 1)) {
        pke_run(s);
    }
}

static const MemoryRegionOps pke_ops = {
    .read = pke_read,
    .write = pke_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
};

static void pke_summary(void)
{
    if (pke.ops) {
        fprintf(stderr, "[nano7-pke] summary: %" PRIu64 " Montgomery ops\n",
                pke.ops);
    }
}

void nano7_pke_attach(MemoryRegion *parent, hwaddr base)
{
    const char *x = getenv("NANO7_PKE_REXTRA");

    pke.rextra = x ? atoi(x) : -1;
    memory_region_init_io(&pke.mr, NULL, &pke_ops, &pke, "nano7.pke",
                          PKE_SIZE);
    memory_region_add_subregion(parent, base, &pke.mr);
    atexit(pke_summary);
}
