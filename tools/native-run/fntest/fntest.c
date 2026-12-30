// SPDX-License-Identifier: MIT
/*
 * fntest CODE.bin CASES: nano7_fn.h against the OS's own code, on the touch 4.
 *
 * CODE.bin holds pages of the OS image (fntest.sh): u32 count, then per page
 * its address and 4 KB. They go to their own addresses and are called there
 * with random arguments; the C function gets the same registers, flags and
 * a copy of the memory. Everything has to be the same afterwards: memory
 * (also around the target), r0-r12, the flags.  The four that are ARM code
 * (more_tests) run in the same way, with the function they stand for behind
 * them.
 */
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/time.h>
#include <libkern/OSCacheControl.h>

static uint8_t *host_from, *host_to;    /* the C side has its own copy of "to" */
static uint32_t host_len;
static void *fn_host(uint32_t ea, uint32_t len)
{
    return ea - (uint32_t)host_from <= host_len ?
           host_to + (ea - (uint32_t)host_from) : (void *)ea;
}
#define FN_HOST fn_host
#include "../src/nano7_fn.h"

#define F_FILL  0x0842d76cu
#define F_TW16  0x08167ea4u
#define F_TW32  0x08167f7au

/* call f with r[0..12], flags r[13] and *sp = r[14]; back come r[0..13] */
void guest_call(uint32_t *r, uint32_t f);
__asm__(
    ".text\n.arm\n.align 2\n.globl _guest_call\n_guest_call:\n"
    "push {r4-r11, lr}\n"
    "sub sp, sp, #20\n"                 /* sp: arg, 4: r, 8: f */
    "str r0, [sp, #4]\n"
    "str r1, [sp, #8]\n"
    "ldr r1, [r0, #56]\n"
    "str r1, [sp]\n"
    "ldr r1, [r0, #52]\n"
    "msr cpsr_f, r1\n"
    "mov lr, r0\n"
    "ldmia lr, {r0-r12}\n"
    "ldr lr, [sp, #8]\n"
    "blx lr\n"
    "str lr, [sp, #12]\n"
    "ldr lr, [sp, #4]\n"
    "stmia lr, {r0-r12}\n"
    "mrs r1, cpsr\n"
    "str r1, [lr, #52]\n"
    "add sp, sp, #20\n"
    "pop {r4-r11, pc}\n");

/* the OS's svc 0x46 (0x082f3828): number in ip, r3 its own, lr stays */
void guest_svc46(void);
void guest_svc10(void);
__asm__(
    ".text\n.arm\n.align 2\n.globl _guest_svc46\n_guest_svc46:\n"
    "push {lr}\n"
    "movw r3, #0xcf74\n"
    "movt r3, #0x0865\n"
    "blx r3\n"
    "pop {pc}\n"
    ".globl _guest_svc10\n_guest_svc10:\n"
    "mov r1, #0x5100\n"                /* the kernel's answer */
    "str r1, [r0, #4]\n"
    "bx lr\n");

static uint32_t rnd_s = 12345;
static uint32_t rnd(void)
{
    rnd_s ^= rnd_s << 13;
    rnd_s ^= rnd_s >> 17;
    rnd_s ^= rnd_s << 5;
    return rnd_s;
}

static double now(void)
{
    struct timeval t;

    gettimeofday(&t, NULL);
    return t.tv_sec * 1e3 + t.tv_usec / 1e3;
}

#define F_OVER  0x08586c00u
#define F_TAKE  0x0842af54u
#define F_GIVE  0x0842afc4u
#define F_COPY  0x0842dc10u
#define F_COPYB 0x0842d6e0u
#define DATA    0x09000000u             /* for them "DRAM" */
#define DATA_N  0x100000u

static uint32_t arm_bl(uint32_t from, uint32_t to, uint32_t op)
{
    return op | (((to - from - 8) >> 2) & 0xffffff);
}

/* w[] and behind it the function's first instruction and a branch back */
static uint32_t stub(const uint32_t *w, unsigned len, uint32_t addr)
{
    static uint32_t *at, room;
    uint32_t *p;

    if (!at) {
        at = mmap((void *)0x07c50000, 4096, PROT_READ | PROT_WRITE,
                  MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0);
        room = (uint32_t)at;
    }
    p = (uint32_t *)room;
    mprotect(at, 4096, PROT_READ | PROT_WRITE);
    memcpy(p, w, len);
    p[len / 4] = *(uint32_t *)addr;
    p[len / 4 + 1] = arm_bl((uint32_t)(p + len / 4 + 1), addr + 4, 0xea000000);
    room += len + 8;
    sys_dcache_flush(at, 4096);
    sys_icache_invalidate(at, 4096);
    mprotect(at, 4096, PROT_READ | PROT_EXEC);
    return (uint32_t)p;
}

static void patch(uint32_t at, uint32_t to)
{
    void *pg = (void *)(at & ~4095);

    mprotect(pg, 4096, PROT_READ | PROT_WRITE);
    *(uint32_t *)at = arm_bl(at, to, 0xeb000000);
    sys_dcache_flush(pg, 4096);
    sys_icache_invalidate(pg, 4096);
    mprotect(pg, 4096, PROT_READ | PROT_EXEC);
}

static unsigned differ(const char *name, unsigned c, uint32_t *g, uint32_t *q,
                       bool mem, uint32_t regs)
{
    unsigned bad = mem;

    g[13] &= 0xf0000000;
    q[13] &= 0xf0000000;
    for (int i = 0; i < 14; i++) {
        bad |= (regs >> i & 1) && g[i] != q[i];
    }
    if (bad) {
        printf("%s: case %u differs (memory %s)\n", name, c,
               mem ? "too" : "same");
        for (int i = 0; i < 14; i++) {
            if (g[i] != q[i]) {
                printf("  r%d guest %08x here %08x\n", i, g[i], q[i]);
            }
        }
    }
    return bad;
}

static uint8_t at_other[20000];         /* not in the guest's DRAM */
static unsigned more_tests(unsigned cases)
{
    uint32_t take, give, copy, copyb, *me = (uint32_t *)0x0890b950, slow = 0, no = 0;
    uint8_t *d = (uint8_t *)DATA, *was = malloc(DATA_N), *g1 = malloc(DATA_N);
    unsigned bad = 0, c;
    double t, to = 0, tn = 0;

    for (uint32_t a = 0x08a9c000; a < 0x08aae000; a += 4096) {
        mmap((void *)a, 4096, PROT_READ | PROT_WRITE,
             MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0);
    }
    mmap((void *)0x0890b000, 4096, PROT_READ | PROT_WRITE,
         MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mmap(d, DATA_N, PROT_READ | PROT_WRITE,
             MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0) != d) {
        perror("data");
        return 1;
    }
    take = stub(fn_lock_take, sizeof(fn_lock_take), F_TAKE);
    give = stub(fn_lock_give, sizeof(fn_lock_give), F_GIVE);
    copy = stub(fn_copy, sizeof(fn_copy), F_COPY);
    copyb = stub(fn_copy_bytes, sizeof(fn_copy_bytes), F_COPYB);
    /* two bridges within a bl's reach */
    {
        uint32_t *b = (uint32_t *)0x07c40000;

        mmap(b, 4096, PROT_READ | PROT_WRITE,
             MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0);
        b[0] = b[2] = 0xe51ff004;       /* ldr pc, [pc, #-4] */
        b[1] = (uint32_t)guest_svc46;
        b[3] = (uint32_t)guest_svc10;
        sys_dcache_flush(b, 4096);
        sys_icache_invalidate(b, 4096);
        mprotect(b, 4096, PROT_READ | PROT_EXEC);
        patch(0x0842af7c, (uint32_t)b);
        patch(0x0842afec, (uint32_t)b);
        patch(0x0842afac, (uint32_t)(b + 2));
        patch(0x0842b010, (uint32_t)(b + 2));
    }
    for (c = 0; c < cases && bad < 5; c++) {
        static const uint16_t count[] = { 0, 1, 2, 3, 0x7ffe, 0x7fff, 0x8000,
                                          0xffff };
        uint32_t g[15], q[15], x = rnd(), n = 1 + rnd() % 2081;
        uint32_t *m, m0[8], m1[8];

        n = x & 0xf00 ? n : x & 0x1000 ? 2081 : 1;
        m = (uint32_t *)(0x08a9cdc8 + 32 * n);
        for (int i = 0; i < 15; i++) {
            g[i] = rnd();
        }
        g[0] = n;
        g[13] = (g[13] & 0xf0000000) | 0x10;
        memcpy(q, g, sizeof(q));
        *me = x & 0x2000 ? 0 : 0x08aad6a0 + 0x3c * (rnd() % 77);
        for (int i = 0; i < 8; i++) {
            m[i] = rnd();
        }
        m[0] = (x & 3) == 0 ? 0 : (x & 3) == 3 ? rnd() : *me;
        m[1] = (m[1] & 0xffff0000) | (x & 0xc ? count[x >> 4 & 7] : rnd() & 0xffff);
        m[2] = x & 0xc000 ? 0 : m[2];
        memcpy(m0, m, sizeof(m0));
        t = now();
        guest_call(g, x & 0x80 ? F_TAKE : F_GIVE);
        to += now() - t;
        memcpy(m1, m, sizeof(m1));
        memcpy(m, m0, sizeof(m0));
        t = now();
        guest_call(q, x & 0x80 ? take : give);
        tn += now() - t;
        slow += g[0] == 0x5100;
        bad += differ(x & 0x80 ? "take" : "give", c, g, q,
                      memcmp(m, m1, sizeof(m1)), 0x3fff);
    }
    printf("mutex      %5u cases, %u for the kernel; guest %.1f ms, here %.1f ms\n",
           c, slow, to, tn);
    to = tn = 0;
    for (c = 0; c < cases && bad < 5; c++) {
        uint32_t g[15], q[15], x = rnd(), n, a, b;

        n = x & 1 ? rnd() % 80 : x & 6 ? rnd() % 4000 : rnd() % 300000;
        a = (rnd() % (0x80000 - n)) & ~3;
        b = 0x80000 + ((rnd() % (0x80000 - n)) & ~3);
        for (unsigned i = 0; i < n + 8; i++) {
            d[a + i] = rnd();
        }
        for (unsigned i = b - 8; i < b + n + 8 && i < DATA_N; i++) {
            d[i] = rnd();
        }
        for (int i = 0; i < 15; i++) {
            g[i] = rnd();
        }
        g[0] = DATA + b;
        g[1] = DATA + a;
        g[2] = n;
        g[13] = (g[13] & 0xf0000000) | 0x10;
        memcpy(q, g, sizeof(q));
        q[0] |= x & 0x10 ? 1u << 31 : 0;        /* none: the function itself */
        q[1] |= x & 0x20 ? 1u << 31 : 0;
        memcpy(was, d, DATA_N);
        t = now();
        guest_call(g, F_COPY);
        to += now() - t;
        memcpy(g1, d, DATA_N);
        memcpy(d, was, DATA_N);
        t = now();
        guest_call(q, copy);
        tn += now() - t;
        no += !(x & 0x30);
        g[0] |= x & 0x10 ? 1u << 31 : 0;
        g[1] |= x & 0x20 ? 1u << 31 : 0;
        bad += differ("copy", c, g, q, memcmp(d, g1, DATA_N), 0x3fff);
    }
    printf("copy       %5u cases, %u without the mirror; guest %.1f ms, here "
           "%.1f ms\n", c, no, to, tn);
    /* any two addresses; every fourth has one that is not DRAM */
    to = tn = no = 0;
    for (c = 0; c < cases * 4 && bad < 5; c++) {
        uint32_t g[15], q[15], x = rnd(), n, a, b;
        bool out = !(x & 0xc00);

        n = x & 1 ? rnd() % 40 : x & 6 ? rnd() % 300 : rnd() % 20000;
        a = rnd() % (0x80000 - n);
        b = 0x80010 + rnd() % (0x7ffe0 - n);
        b = x & 0x40 ? (b & ~3) | (a & 3) : b;
        for (unsigned i = 0; i < n + 8; i++) {
            d[a + i] = rnd();
            d[b - 4 + i] = rnd();
        }
        for (int i = 0; i < 15; i++) {
            g[i] = rnd();
        }
        g[0] = DATA + b;
        g[1] = DATA + a;
        g[2] = n;
        if (out) {
            memcpy(at_other, d + a, n);
            g[1] = (uint32_t)at_other;
        }
        g[13] = (g[13] & 0xf0000000) | 0x10;
        memcpy(q, g, sizeof(q));
        q[0] |= !out && x & 0x10 ? 1u << 31 : 0;
        q[1] |= !out && x & 0x20 ? 1u << 31 : 0;
        memcpy(was, d + b - 16, n + 32);
        t = now();
        guest_call(g, F_COPYB);
        to += now() - t;
        memcpy(g1, d + b - 16, n + 32);
        memcpy(d + b - 16, was, n + 32);
        t = now();
        guest_call(q, copyb);
        tn += now() - t;
        no += out;
        g[0] |= q[0] & 1u << 31;
        g[1] |= q[1] & 1u << 31;
        bad += differ("copy bytes", c, g, q,
                      memcmp(d + b - 16, g1, n + 32), 0x3fff);
    }
    printf("copy bytes %5u cases, %u not in DRAM; guest %.1f ms, here %.1f ms\n",
           c, no, to, tn);
    /* a picture over another: job, two surfaces, table, pixels */
    to = tn = no = 0;
    if (!fn_mul_ok()) {
        printf("over: the OS's table is another one\n");
        return bad + 1;
    }
    host_from = d;
    host_to = g1;
    host_len = DATA_N;
    for (c = 0; c < cases && bad < 5; c++) {
        uint32_t g[15], q[15], x = rnd(), *j = (uint32_t *)d;
        uint32_t w = 1 + rnd() % (x & 1 ? 20 : 240);
        uint32_t h = 1 + rnd() % (x & 2 ? 8 : 100);
        uint32_t *s, *b;
        bool ok;

        for (int i = 0; i < 64; i++) {
            j[i] = rnd();
        }
        j[0] = DATA + 128;
        j[5] = DATA + 160;
        j[3] = j[8] = 1;
        j[4] = w + (x & 4 ? rnd() % 30 : 0);
        j[9] = w + (x & 8 ? rnd() % 60 : 0);
        j[10] = w;
        j[11] = h;
        j[14] = j[15] = 0x10000;
        j[34] = DATA + 0x1000 + (rnd() & 60);
        j[42] = DATA + 0x80000 + (rnd() & 60);
        s = (uint32_t *)j[34];
        b = (uint32_t *)j[42];
        for (unsigned i = 0; i < j[4] * h; i++) {
            uint32_t v = rnd();

            s[i] = !(v & 0x300) ? v : !(v & 0xc00) ? v | 0xff000000 :
                   x & 16 ? v & 0xffffff : (v & 0x3f3f3f) | (v & 0xff000000);
        }
        for (unsigned i = 0; i < j[9] * h + 8; i++) {
            b[i] = rnd();
        }
        for (int i = 0; i < 15; i++) {
            g[i] = rnd();
        }
        g[1] = DATA;
        g[13] = (g[13] & 0xf0000000) | 0x10;
        memcpy(q, g, sizeof(q));
        memcpy(g1, d, DATA_N);
        t = now();
        ok = fn_over(q);
        tn += now() - t;
        no += !ok;
        t = now();
        guest_call(g, F_OVER | 1);
        to += now() - t;
        bad += !ok || differ("over", c, g, q, memcmp(d, g1, DATA_N), 0xff0);
    }
    printf("over       %5u cases, %u left to the guest; guest %.1f ms, C %.1f ms\n",
           c, no, to, tn);
    return bad;
}

#define TO_LEN  (4 << 20)
#define SRC_LEN (4 << 20)

int main(int argc, char **argv)
{
    static const char *const name[] = { "fill", "twiddle 16", "twiddle 32" };
    static const uint32_t addr[] = { F_FILL, F_TW16, F_TW32 };
    uint8_t *to = malloc(TO_LEN), *to2 = malloc(TO_LEN), *src = malloc(SRC_LEN);
    unsigned cases = argc > 2 ? atoi(argv[2]) : 1000, bad = 0, no[3] = { 0 };
    unsigned done[3] = { 0 };
    double tg[3] = { 0 }, tc[3] = { 0 };
    uint32_t n, a;
    FILE *f = fopen(argv[1], "rb");

    if (!f || fread(&n, 4, 1, f) != 1 || !to || !to2 || !src) {
        perror(argv[1]);
        return 2;
    }
    while (n--) {
        if (fread(&a, 4, 1, f) != 1 ||
            mmap((void *)a, 4096, PROT_READ | PROT_WRITE,
                 MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0) != (void *)a ||
            fread((void *)a, 4096, 1, f) != 1) {
            fprintf(stderr, "page %08x: %s\n", a, strerror(errno));
            return 2;
        }
        sys_dcache_flush((void *)a, 4096);
        sys_icache_invalidate((void *)a, 4096);
        if (mprotect((void *)a, 4096, PROT_READ | PROT_EXEC)) {
            fprintf(stderr, "page %08x: %s\n", a, strerror(errno));
            return 2;
        }
    }
    fclose(f);
    for (a = 0; a < SRC_LEN; a += 4) {
        *(uint32_t *)(src + a) = rnd();
    }
    host_from = to;
    host_to = to2;
    host_len = TO_LEN;
    for (unsigned c = 0; c < cases && bad < 10; c++) {
        unsigned k = c % 3, size = k == 2 ? 4 : 2, lo, used, big = c % 50 < 3;
        uint32_t r[15], q[15], x = rnd(), off;
        double t;
        bool ok;

        for (int i = 0; i < 15; i++) {
            r[i] = rnd();
        }
        r[13] = (r[13] & 0xf0000000) | 0x10;
        if (k == 0) {
            n = big ? rnd() % 600000 : x & 1 ? rnd() % 300 : rnd() % 5000;
            off = (rnd() % 256 + 16) & ~3;
            r[0] = (uint32_t)to + off;
            r[1] = n;
            used = n + 32;
        } else {
            uint32_t w = 2 + rnd() % (big ? 500 : x & 1 ? 20 : 130);
            uint32_t h = 2 + rnd() % (big ? 500 : x & 2 ? 20 : 130);

            if (x & 4) {
                w = 1u << (1 + rnd() % (big ? 9 : 7));
            }
            if (x & 8) {
                h = 1u << (1 + rnd() % (big ? 9 : 7));
            }
            off = 64 + rnd() % 64 * size;
            r[0] = (uint32_t)to + off;
            r[1] = (uint32_t)src + rnd() % 1024 * size;
            r[2] = w;
            r[3] = h;
            r[14] = x & 0x30 ? w + (x & 0x40 ? rnd() % 40 : 0) : rnd() % 200;
            used = (size << (fn_log2up(w) + fn_log2up(h))) + 32;
        }
        lo = off - 16;
        for (a = lo & ~3; a < off + used; a += 4) {
            *(uint32_t *)(to + a) = rnd();
        }
        memcpy(to2 + (lo & ~3), to + (lo & ~3), off + used - (lo & ~3));
        memcpy(q, r, sizeof(q));
        t = now();
        ok = k ? fn_twiddle(q, &q[13], r[14], size) : fn_fill(q, &q[13]);
        tc[k] += now() - t;
        if (!ok) {
            no[k]++;
            continue;
        }
        memcpy(&n, &r[14], 4);
        {
            uint32_t g[15];

            memcpy(g, r, sizeof(g));
            t = now();
            guest_call(g, addr[k] | 1);
            tg[k] += now() - t;
            g[13] &= 0xf8000000;
            q[13] &= 0xf8000000;
            done[k]++;
            if (memcmp(g, q, 14 * 4) ||
                memcmp(to + (lo & ~3), to2 + (lo & ~3), off + used - (lo & ~3))) {
                bad++;
                printf("%s: case %u differs (memory %s); args %x %x %x %x %x\n",
                       name[k], c, memcmp(to + (lo & ~3), to2 + (lo & ~3),
                                          off + used - (lo & ~3)) ? "too" : "same",
                       r[0], r[1], r[2], r[3], r[14]);
                for (int i = 0; i < 14; i++) {
                    if (g[i] != q[i]) {
                        printf("  r%d guest %08x C %08x\n", i, g[i], q[i]);
                    }
                }
            }
        }
    }
    for (int k = 0; k < 3; k++) {
        printf("%-10s %5u cases, %u left to the guest; guest %.1f ms, C %.1f ms\n",
               name[k], done[k], no[k], tg[k], tc[k]);
    }
    bad += more_tests(cases);
    printf("%u differ\n", bad);
    return bad != 0;
}
