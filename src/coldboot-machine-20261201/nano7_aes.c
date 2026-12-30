/*
 * nano7_aes.c -- AES engine at 0x38c00000 for the iPod nano 7G (S5L8747).
 *
 * Register use, as RetailOS drives it (Session 32 RE, driver 0x0841140c
 * aes(enc, keytype, key, src, dst, len, iv)):
 *   +0x00  enable        1 before the job, 0 after
 *   +0x04  go            1 starts the job
 *   +0x08  reset         write 1, poll until it reads 0 (skipped for type 3)
 *   +0x0c  status        write 7 clears; bit0 = done (polled)
 *   +0x14  mode          0xe | encrypt (bit0)
 *   +0x18  length        bytes (multiple of 16)
 *   +0x20  destination   +0x24 its length
 *   +0x28  source        +0x2c its length (+0x30/+0x34: same again)
 *          (Session 32 had these the other way round; iBoot's image
 *          decryption, which is not in place, settles it)
 *   +0x5c..+0x68  custom key (AES-128), only for key type 0
 *   +0x6c  key type      0 custom, 1/2 hardware keys (GID / UID class),
 *                        3 = keep the previous key; +0x88 = ~type
 *   +0x70  1 before every job
 *   +0x74..+0x80  IV (zeros when the caller passes none)
 *
 * Model: GO runs the whole job at once (AES-128-CBC over guest memory) and
 * sets status bit0. The hardware keys are burned into the silicon and not
 * known here: with aes-gid-key= / aes-uid-key= (32 hex digits) they are
 * used; otherwise the job is a plain copy, and logged with its caller and
 * first bytes so the consumer can be identified.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_aes.h"
#include "hw/core/cpu.h"
#include "target/arm/cpu.h"
#include "target/arm/internals.h"
#include "exec/address-spaces.h"
#include "migration/vmstate.h"
#include "crypto/aes.h"
#include "qemu/error-report.h"

#define AES_REGS        0x100
#define AES_MAX_JOB     (16u << 20)
#define AES_LOG_MAX     64

typedef struct Nano7AesState {
    MemoryRegion mr;
    uint32_t regs[AES_REGS / 4];
    uint32_t status;
    uint8_t hwkey[3][16];
    bool have_hwkey[3];
    unsigned logged;
    uint64_t jobs, hw_jobs, passthru;
} Nano7AesState;

static Nano7AesState *aes_dev;

/* return address of the driver's caller: 0x0841140c pushes r4-r10, lr */
static uint32_t aes_caller(void)
{
    uint8_t b[4];
    CPUState *cs = current_cpu;

    if (!cs || cpu_memory_rw_debug(cs, ARM_CPU(cs)->env.regs[13] + 0x1c,
                                   b, 4, false)) {
        return 0;
    }
    return ldl_le_p(b);
}

/*
 * GID answer table (NANO7_AES_GID_TABLE=file, from tools/coldboot/gidtab.py):
 * the GID key never leaves the silicon, but its answers are known for every
 * block the firmware asks about: the device decrypted its images once
 * (wInd3x decrypt: D(C_i) = P_i ^ C_{i-1}), and every IMG1 header carries
 * E(SHA1(header[0:0x40])[0:16]) at +0x40. A GID job whose blocks are all in
 * the table is answered as the hardware would (CBC chaining done here), so
 * the bootrom and iBoot run unmodified on the signed, encrypted originals.
 * File: "N7GID1\0\0" + {u8 dir (0 decrypt, 1 encrypt), in[16], out[16]}.
 *
 * The file has the blocks of an image in their order, the bootloader's first,
 * so a block is in the record after the last one, or the search starts at the
 * first record. The table is used where it is, in the mapped file: building a
 * hash table of its 861,042 records was ~2 s of every wake from standby on an
 * iPod touch 4, for the 9,088 blocks of the bootloader.
 *
 * The few answers for encrypting are the first records, and only those are
 * looked at for it. RetailOS encrypts files of its own with this key, as when
 * the Radio is left (the list of stations); no answer is there for them, and
 * reading the 28 MB of the table to find that out took a second.
 */
bool nano7_os_loaded;
#define GID_REC 33
static const uint8_t *gid_rec;  /* the records */
static size_t gid_n;            /* how many */
static size_t gid_enc;          /* how many of them, the first, to encrypt */
static uint64_t gid_hits, gid_miss;

static void gid_load(void)
{
    const char *path = getenv("NANO7_AES_GID_TABLE");
    GMappedFile *f;
    gsize len;

    if (!path || gid_rec) {
        return;
    }
    f = g_mapped_file_new(path, false, NULL);
    len = f ? g_mapped_file_get_length(f) : 0;
    if (len < 8 + GID_REC || memcmp(g_mapped_file_get_contents(f), "N7GID1", 6)) {
        error_report("nano7: aes gid table %s unreadable", path);
        g_clear_pointer(&f, g_mapped_file_unref);
        return;
    }
    gid_rec = (const uint8_t *)g_mapped_file_get_contents(f) + 8;
    gid_n = (len - 8) / GID_REC;
    while (gid_enc < gid_n && (gid_rec[gid_enc * GID_REC] & 1)) {
        gid_enc++;
    }
    fprintf(stderr, "[nano7-aes] gid table %s: %zu blocks\n", path, gid_n);
}

/* the answer for a block, or NULL */
static const uint8_t *gid_find(const uint8_t *in, bool enc)
{
    static size_t next[2];      /* the record after the last answer */
    uint32_t first = ldl_he_p(in);
    size_t n = enc ? gid_enc : gid_n;

    for (size_t k = 0; k <= n; k++) {
        size_t i = k ? k - 1 : next[enc];
        const uint8_t *r = gid_rec + i * GID_REC;

        if (i < n && ldl_he_p(r + 1) == first && (r[0] & 1) == enc &&
            !memcmp(r + 1, in, 16)) {
            next[enc] = i + 1;
            return r + 17;
        }
    }
    return NULL;
}

/* GID-key CBC job from the table; false (buffer untouched) if a block is
 * unknown */
static bool gid_run(uint8_t *buf, uint32_t len, const uint8_t *iv0, bool enc)
{
    uint8_t prev[16], t[16], *out;
    uint32_t i, j;

    gid_load();
    if (!gid_rec) {
        return false;
    }
    out = g_malloc(len ? len : 1);
    memcpy(prev, iv0, 16);
    for (i = 0; i < len; i += 16) {
        const uint8_t *r;

        if (enc) {
            for (j = 0; j < 16; j++) {
                t[j] = buf[i + j] ^ prev[j];
            }
            r = gid_find(t, true);
            if (!r) {
                break;
            }
            memcpy(out + i, r, 16);
            memcpy(prev, r, 16);
        } else {
            r = gid_find(buf + i, false);
            if (!r) {
                break;
            }
            for (j = 0; j < 16; j++) {
                out[i + j] = r[j] ^ prev[j];
            }
            memcpy(prev, buf + i, 16);
        }
    }
    if (i < len) {
        gid_miss++;
        g_free(out);
        return false;
    }
    memcpy(buf, out, len);
    g_free(out);
    gid_hits++;
    return true;
}

static void aes_run(Nano7AesState *s)
{
    uint32_t mode = s->regs[0x14 >> 2];
    uint32_t len = s->regs[0x18 >> 2];
    /* +0x28 is the source, +0x20 the destination: iBoot's ROMBootValidator
     * decrypts an image body (at header + 0x400) down onto the header that
     * way (Aes.dll 0x0bc4a26c); in-place jobs look the same either way.
     * bit31 = DRAM alias. */
    uint32_t src = s->regs[0x28 >> 2] & 0x7fffffffu;
    uint32_t dst = s->regs[0x20 >> 2] & 0x7fffffffu;
    uint32_t type = s->regs[0x6c >> 2];
    bool enc = mode & 1;
    uint8_t key[16], iv[16], *buf;
    bool cipher = true;
    AES_KEY k;
    uint32_t i, j;

    s->jobs++;
    len &= ~15u;
    if (len > AES_MAX_JOB) {
        len = AES_MAX_JOB;
    }
    for (i = 0; i < 4; i++) {
        stl_be_p(key + 4 * i, s->regs[(0x5c >> 2) + i]);
        stl_be_p(iv + 4 * i, s->regs[(0x74 >> 2) + i]);
    }
    if (type >= 1 && type <= 3) {
        s->hw_jobs++;
        if (type <= 2 && s->have_hwkey[type]) {
            memcpy(key, s->hwkey[type], 16);
        } else {
            cipher = false;
        }
    }
    buf = g_malloc(len ? len : 1);
    address_space_read(&address_space_memory, src, MEMTXATTRS_UNSPECIFIED,
                       buf, len);
    /* what was copied when it should have been encrypted comes back as it is */
    if (!cipher && type == 1 && (enc || len < 16 || memcmp(buf, "<?xml", 5)) &&
        gid_run(buf, len, iv, enc)) {
        fprintf(stderr, "[nano7-aes] gid table %s len %u 0x%08x -> 0x%08x\n",
                enc ? "encrypt" : "decrypt", len, src, dst);
        if (!enc && dst == 0x08000000 && len > (1u << 20)) {
            nano7_os_loaded = true;     /* RetailOS image in place */
        }
        if (!enc && dst == 0x08000000 && len > (1u << 20) &&
            getenv("NANO7_OS_ALIGN_OFF") && current_cpu) {
            /* experiment: the OS image just landed; drop SCTLR.A that
             * iBoot's SEC set (RetailOS reads unaligned words) */
            CPUARMState *env = &ARM_CPU(current_cpu)->env;

            env->cp15.sctlr_s &= ~SCTLR_A;
            env->cp15.sctlr_ns &= ~SCTLR_A;
            arm_rebuild_hflags(env);
            fprintf(stderr, "[nano7-aes] OS image loaded: SCTLR.A cleared\n");
        }
        address_space_write(&address_space_memory, dst,
                            MEMTXATTRS_UNSPECIFIED, buf, len);
        g_free(buf);
        s->status |= 1;
        return;
    }
    if (s->logged < AES_LOG_MAX) {
        s->logged++;
        fprintf(stderr, "[nano7-aes] %s key %u%s len %u 0x%08x -> 0x%08x "
                "caller 0x%08x in", enc ? "encrypt" : "decrypt", type,
                cipher ? "" : " (unknown: copy)", len, src, dst,
                aes_caller());
        for (i = 0; i < MIN(len, 16u); i++) {
            fprintf(stderr, " %02x", buf[i]);
        }
        fprintf(stderr, "\n");
        fflush(stderr);
    }
    if (cipher) {
        /* AES-128-CBC, CBC chained over the whole job */
        if (enc) {
            AES_set_encrypt_key(key, 128, &k);
        } else {
            AES_set_decrypt_key(key, 128, &k);
        }
        for (i = 0; i < len; i += 16) {
            uint8_t t[16];

            if (enc) {
                for (j = 0; j < 16; j++) {
                    t[j] = buf[i + j] ^ iv[j];
                }
                AES_encrypt(t, buf + i, &k);
                memcpy(iv, buf + i, 16);
            } else {
                memcpy(t, buf + i, 16);
                AES_decrypt(t, buf + i, &k);
                for (j = 0; j < 16; j++) {
                    buf[i + j] ^= iv[j];
                }
                memcpy(iv, t, 16);
            }
        }
    } else {
        s->passthru++;
    }
    address_space_write(&address_space_memory, dst, MEMTXATTRS_UNSPECIFIED,
                        buf, len);
    g_free(buf);
    s->status |= 1;
}

static uint64_t aes_read(void *opaque, hwaddr offset, unsigned size)
{
    Nano7AesState *s = opaque;

    switch (offset) {
    case 0x04:
    case 0x08:
        return 0;               /* go / reset self-clear */
    case 0x0c:
        return s->status;
    default:
        return offset < AES_REGS ? s->regs[offset >> 2] : 0;
    }
}

static void aes_write(void *opaque, hwaddr offset, uint64_t value,
                      unsigned size)
{
    Nano7AesState *s = opaque;
    uint32_t v = value;

    if (offset >= AES_REGS) {
        return;
    }
    switch (offset) {
    case 0x04:
        if (v & 1) {
            aes_run(s);
        }
        break;
    case 0x08:
        if (v & 1) {
            s->status = 0;
        }
        break;
    case 0x0c:
        s->status &= ~v;
        break;
    default:
        s->regs[offset >> 2] = v;
        break;
    }
}

static const MemoryRegionOps aes_ops = {
    .read = aes_read,
    .write = aes_write,
    .endianness = DEVICE_NATIVE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
};

static const VMStateDescription vmstate_aes = {
    .name = "nano7-aes",
    .version_id = 1,
    .minimum_version_id = 1,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32_ARRAY(regs, Nano7AesState, AES_REGS / 4),
        VMSTATE_UINT32(status, Nano7AesState),
        VMSTATE_END_OF_LIST()
    },
};

static void aes_summary(void)
{
    if (aes_dev && aes_dev->jobs) {
        fprintf(stderr, "[nano7-aes] summary: %" PRIu64 " jobs, %" PRIu64
                " with a hardware key (%" PRIu64 " copied: key unknown)\n",
                aes_dev->jobs, aes_dev->hw_jobs, aes_dev->passthru);
        if (gid_rec) {
            fprintf(stderr, "[nano7-aes] gid table: %" PRIu64 " jobs "
                    "decrypted, %" PRIu64 " with unknown blocks\n", gid_hits,
                    gid_miss);
        }
    }
}

static bool aes_parse_key(const char *hex, uint8_t *out)
{
    int i;

    if (!hex || strlen(hex) != 32) {
        return false;
    }
    for (i = 0; i < 16; i++) {
        char t[3] = { hex[2 * i], hex[2 * i + 1], 0 };
        char *end;

        out[i] = strtoul(t, &end, 16);
        if (*end) {
            return false;
        }
    }
    return true;
}

void nano7_aes_attach(MemoryRegion *parent, hwaddr base, const char *gid_key,
                      const char *uid_key)
{
    Nano7AesState *s = g_new0(Nano7AesState, 1);

    if (gid_key) {
        s->have_hwkey[1] = aes_parse_key(gid_key, s->hwkey[1]);
        if (!s->have_hwkey[1]) {
            error_report("nano7: aes-gid-key needs 32 hex digits");
            exit(1);
        }
    }
    if (uid_key) {
        s->have_hwkey[2] = aes_parse_key(uid_key, s->hwkey[2]);
        if (!s->have_hwkey[2]) {
            error_report("nano7: aes-uid-key needs 32 hex digits");
            exit(1);
        }
    }
    memory_region_init_io(&s->mr, NULL, &aes_ops, s, "nano7.aes", 0x1000);
    memory_region_add_subregion(parent, base, &s->mr);
    vmstate_register_any(NULL, &vmstate_aes, s);
    aes_dev = s;
    atexit(aes_summary);
}
