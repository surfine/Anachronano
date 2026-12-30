// SPDX-License-Identifier: MIT
/*
 * nano7_iosapp.c -- glue between the nano 7 machine and the iPhone SE app
 * (arm64 iOS 15). Built only with -DNANO_SELF_IOS.
 */
#include "qemu/osdep.h"
#include "qemu/main-loop.h"
#include "sysemu/sysemu.h"
#include "sysemu/runstate.h"
#include "ui/console.h"
#include "ui/input.h"
#include "exec/memory.h"
#include "exec/address-spaces.h"
#include "cpu.h"
#include "hw/core/cpu.h"
#include "nano7_nrun.h"
#include "nano7_pmu.h"
#include "nano7_lcd.h"
#include "nano7_fmc.h"
#include "nano6.h"
#include "nano7_power.h"
#include "nano7_ui.h"
#ifdef CONFIG_TCG_THREADED_INTERPRETER
#define nano_ios_control nanotcti_ios_control
#endif
#include "nano6_i2c.h"
#include "nano6_lcd.h"
#include "nano6_touch.h"
#if defined(CONFIG_TCG_THREADED_INTERPRETER) && !defined(nano_ios_save_state)
#define nano_ios_save_state nanotcti_ios_save_state
#endif
#if defined(CONFIG_TCG_THREADED_INTERPRETER) && !defined(nano_ios_save_and_pause)
#define nano_ios_save_and_pause nanotcti_ios_save_and_pause
#endif
#if defined(CONFIG_TCG_THREADED_INTERPRETER) && !defined(nano_ios_multitouch)
#define nano_ios_multitouch nanotcti_ios_multitouch
#endif
#include "nano7_iosapp.h"

#ifdef NANO_SELF_IOS

/* ------------------------------------------- B2.2: TCG direct C hot funcs --- */
#define SE_DRAM_BASE 0x08000000u
#define SE_DRAM_SIZE (64u * 1024u * 1024u)
#define SE_IRAM_BASE 0x22000000u
#define SE_IRAM_SIZE (256u * 1024u)
#define SE_HLE_FN_CRC 0xd2ff66bfu

static uint8_t *se_dram_ptr;
static uint8_t *se_iram_ptr;
static int se_fn_code_ok;   /* 0 = unchecked, 1 = verified RetailOS 1.1.2, -1 = no */
static int se_fn_mul_ok;    /* 0 = unchecked, 1 = verified, -1 = no */
static uint64_t se_fn_hits[8];

static uint8_t *se_get_ram_region(hwaddr base, hwaddr size, uint8_t **cache)
{
    if (!*cache) {
        hwaddr xlat = 0, len = size;
        MemoryRegion *mr;
        RCU_READ_LOCK_GUARD();
        mr = address_space_translate(&address_space_memory, base,
                                     &xlat, &len, false, MEMTXATTRS_UNSPECIFIED);
        if (mr && memory_region_is_ram(mr) &&
            memory_region_size(mr) >= xlat + size) {
            *cache = (uint8_t *)memory_region_get_ram_ptr(mr) + xlat;
        }
    }
    return *cache;
}

static uint8_t *se_get_dram(void)
{
    return se_get_ram_region(SE_DRAM_BASE, SE_DRAM_SIZE, &se_dram_ptr);
}

static uint8_t *se_get_iram(void)
{
    return se_get_ram_region(SE_IRAM_BASE, SE_IRAM_SIZE, &se_iram_ptr);
}

static void *se_any_host(uint32_t ea, uint32_t len)
{
    if (ea - SE_IRAM_BASE < SE_IRAM_SIZE &&
        len <= SE_IRAM_BASE + SE_IRAM_SIZE - ea) {
        uint8_t *iram = se_get_iram();
        return iram ? iram + (ea - SE_IRAM_BASE) : NULL;
    }
    uint8_t *dram = se_get_dram();
    if (!dram) {
        return NULL;
    }
    if (ea - (SE_DRAM_BASE | 0x80000000u) < SE_DRAM_SIZE) {
        ea &= 0x7fffffffu;
    }
    if (ea - SE_DRAM_BASE >= SE_DRAM_SIZE ||
        len > SE_DRAM_BASE + SE_DRAM_SIZE - ea) {
        return NULL;
    }
    return dram + (ea - SE_DRAM_BASE);
}

static void *se_fn_host(uint32_t ea, uint32_t len)
{
    uint8_t *dram = se_get_dram();
    if (!dram) {
        return NULL;
    }
    /* RetailOS maps 0x88000000..0x8bffffff as the uncached mirror of DRAM. */
    if (ea - (SE_DRAM_BASE | 0x80000000u) < SE_DRAM_SIZE) {
        ea &= 0x7fffffffu;
    }
    if (ea - SE_DRAM_BASE >= SE_DRAM_SIZE ||
        len > SE_DRAM_BASE + SE_DRAM_SIZE - ea) {
        return NULL;
    }
    return dram + (ea - SE_DRAM_BASE);
}

#define FN_HOST se_fn_host
#include "nano7_fn.h"

static uint32_t se_crc32_ranges(const uint32_t (*r)[2], int n)
{
    uint32_t crc = 0;
    for (int k = 0; k < n && r[k][0]; k++) {
        uint32_t len = r[k][1] - r[k][0];
        const uint8_t *p = se_any_host(r[k][0], len);
        if (!p) {
            return 0;
        }
        crc ^= ~0u;
        for (uint32_t i = 0; i < len; i++) {
            crc ^= p[i];
            for (int b = 0; b < 8; b++) {
                crc = (crc >> 1) ^ (0xedb88320u & -(crc & 1));
            }
        }
        crc ^= ~0u;
    }
    return crc;
}

static bool se_check_fn_code(void)
{
    if (!se_fn_code_ok) {
        static const uint32_t rr[3][2] = {
            { 0x0842d76c, 0x0842d7b6 },
            { 0x08167ea4, 0x0816804e },
            { 0x083c6d1a, 0x083c6d6c },
        };
        se_fn_code_ok = (se_crc32_ranges(rr, 3) == SE_HLE_FN_CRC) ? 1 : -1;
    }
    return se_fn_code_ok > 0;
}

static bool se_fn_lock_take(uint32_t *r, uint32_t *psr)
{
    uint32_t num = r[0];
    uint32_t ip = num - 1u;
    if (ip >= 0x821u) {
        return false;
    }
    uint32_t maddr = 0x08a9cdc8u + (num << 5);
    uint32_t *m = se_fn_host(maddr, 32);
    uint32_t *mep = se_fn_host(0x0890b950u, 4);
    if (!m || !mep) {
        return false;
    }
    uint32_t me = *mep;
    uint32_t owner = m[0];
    if (owner != 0 && owner != me) {
        return false;
    }
    m[6] += 1u;
    if (owner == 0) {
        r[0] = 0;
        m[0] = me;
        r[1] = 0;
    } else {
        uint16_t cnt = (uint16_t)(m[1] & 0xffffu) + 1u;
        m[1] = (m[1] & 0xffff0000u) | cnt;
        r[0] = 10;
        r[1] = cnt;
    }
    r[2] = maddr;
    r[3] = me;
    r[12] = 11;
    /* cmp r0, #1 -> r0==0: N=1,Z=0,C=0,V=0 (0x80000000); r0==10: C=1 (0x20000000) */
    *psr = (*psr & 0x0fffffffu) | (r[0] == 0 ? 0x80000000u : 0x20000000u);
    return true;
}

static bool se_fn_lock_give(uint32_t *r, uint32_t *psr)
{
    uint32_t num = r[0];
    uint32_t ip = num - 1u;
    if (ip >= 0x821u) {
        return false;
    }
    uint32_t maddr = 0x08a9cdc8u + (num << 5);
    uint32_t *m = se_fn_host(maddr, 32);
    uint32_t *mep = se_fn_host(0x0890b950u, 4);
    if (!m || !mep) {
        return false;
    }
    uint32_t me = *mep;
    if (m[0] != me) {
        return false;
    }
    int16_t cnt = (int16_t)(m[1] & 0xffffu);
    if (cnt > 1) {
        uint16_t nc = (uint16_t)(cnt - 1);
        m[1] = (m[1] & 0xffff0000u) | nc;
        r[0] = 10;
        r[1] = (uint32_t)(int32_t)(cnt - 1);
    } else {
        if (m[2] != 0) {
            return false;
        }
        m[0] = 0;
        m[1] &= 0xffff0000u;
        r[0] = 0;
        r[1] = 0;
    }
    r[2] = maddr;
    r[3] = me;
    r[12] = 11;
    *psr = (*psr & 0x0fffffffu) | (r[0] == 0 ? 0x80000000u : 0x20000000u);
    return true;
}

static bool se_fn_copy(uint32_t *r, bool word_aligned)
{
    uint32_t n = r[2];
    if (n < 32u || n > 0x4000000u) {
        return false;
    }
    if (word_aligned && ((r[0] | r[1]) & 3u)) {
        return false;
    }
    uint8_t *d = se_fn_host(r[0], n);
    const uint8_t *s = se_fn_host(r[1], n);
    if (!d || !s) {
        return false;
    }
    if (d < s + n && s < d + n) {
        return false; /* overlapping: let guest code handle */
    }
    if (n) {
        memcpy(d, s, n);
    }
    r[0] += n;
    r[1] += n;
    return true;
}

bool nano7_se_fn_hook(uint32_t k, uint32_t *r, uint32_t *psr, bool mmu_on)
{
    if (nano6_is_active() || !mmu_on || !se_check_fn_code()) {
        return false;
    }
    bool ok = false;
    switch (k) {
    case 0: /* 0x0842d76c fn_fill */
        ok = fn_fill(r, psr);
        break;
    case 1: /* 0x08167ea4 fn_twiddle 16-bit */
    case 2: { /* 0x08167f7a fn_twiddle 32-bit */
        uint32_t *spp = (r[13] & 3u) ? NULL : se_fn_host(r[13], 4);
        ok = spp && fn_twiddle(r, psr, *spp, k == 1 ? 2 : 4);
        break;
    }
    case 3: /* 0x08586c00 fn_over */
        if (!se_fn_mul_ok) {
            se_fn_mul_ok = fn_mul_ok() ? 1 : -1;
        }
        ok = (se_fn_mul_ok > 0) && fn_over(r);
        break;
    case 4: /* 0x0842af54 fn_lock_take */
        ok = se_fn_lock_take(r, psr);
        break;
    case 5: /* 0x0842afc4 fn_lock_give */
        ok = se_fn_lock_give(r, psr);
        break;
    case 6: /* 0x0842dc10 fn_copy */
        ok = se_fn_copy(r, true);
        break;
    case 7: /* 0x0842d6e0 fn_copy_bytes */
        ok = se_fn_copy(r, false);
        break;
    default:
        return false;
    }
    if (ok && k < 8) {
        se_fn_hits[k]++;
    }
    return ok;
}

void nano7_se_fn_stats(uint64_t out[8])
{
    memcpy(out, se_fn_hits, sizeof(se_fn_hits));
}

/* ------------------------------------------- B2.5: Idle 1 kHz plain ticks --- */
bool nano7_vic_fast(uint32_t offset, uint32_t *v, bool wr);

#define SE_RT_VARS     0x0890b948u
#define SE_RT_HOOK     0x0890b980u
#define SE_RT_THOUSAND 0x08763cd0u
#define SE_RT_THREADS  0x08aad6a0u
#define SE_RT_IDLE_SVC 0x2200144cu
#define SE_RT_CRC      0xc94f131bu

static int se_tick_code;
static uint32_t se_tick_frame;

static inline uint32_t se_rd32(uint32_t ea)
{
    const uint32_t *p = se_any_host(ea, 4);
    return p ? *p : 0;
}

static bool se_tick_check(void)
{
    static const uint32_t r[][2] = {
        { 0x0862b754, 0x0862b854 }, { 0x0800ab78, 0x0800aba8 },
        { 0x08406ac4, 0x08406ae0 }, { 0x0800d324, 0x0800d37c },
        { 0x08000b38, 0x08000c58 }, { 0x08000820, 0x08000840 },
        { 0x0862b378, 0x0862b47c }, { 0x0862d23c, 0x0862d294 },
        { 0x22001444, 0x22001474 }, { 0x082f3828, 0x082f3874 },
        { 0x08002390, 0x080023a0 }, { 0x22000eb8, 0x22000ec8 },
        { 0x22000f5c, 0x22000f6c }, { 0x0862adc0, 0x0862adf4 },
    };
    const char *e = getenv("NANO7_SE_TICK_SLOW");
    if (e && atoi(e)) {
        return false;
    }
    return se_crc32_ranges(r, ARRAY_SIZE(r)) == SE_RT_CRC;
}

unsigned nano7_nrun_tick_room(void)
{
    CPUState *cs = first_cpu;
    CPUARMState *env;
    uint32_t t, room = 0xffff, sp;
    uint8_t *rv;

    if (nano6_is_active() || !cs || se_tick_code < 0 || !nano7_tick_wait || !cs->halted) {
        return 0;
    }
    env = cpu_env(cs);
    if (env->regs[15] != 0x0862adec || env->thumb ||
        (env->uncached_cpsr & CPSR_M) != ARM_CPU_MODE_SVC ||
        (env->spsr & (CPSR_M | CPSR_I | CPSR_T)) != ARM_CPU_MODE_SYS) {
        return 0;
    }
    if (!se_tick_code) {
        se_tick_code = se_tick_check() ? 1 : -1;
        if (se_tick_code < 0) {
            return 0;
        }
    }
    sp = env->regs[13];
    if (!se_fn_host(sp, 16) || se_rd32(sp + 4) != 0x082f3868 ||
        se_rd32(sp + 12) != SE_RT_IDLE_SVC + 4 ||
        se_rd32(SE_RT_VARS + 8) != SE_RT_THREADS) {
        return 0;
    }
    rv = se_fn_host(SE_RT_VARS, 64);
    if (!rv) {
        return 0;
    }
    se_tick_frame = env->banked_r13[0] - 64;
    if (rv[0] || rv[1] || se_rd32(SE_RT_VARS + 16) != se_rd32(SE_RT_VARS + 20) ||
        se_rd32(SE_RT_HOOK) || se_rd32(SE_RT_VARS + 48) >= se_rd32(SE_RT_THOUSAND) ||
        se_rd32(SE_RT_THOUSAND) > 0xffff || se_rd32(0x08918220) != 0x08ae67b8 ||
        se_rd32(0x08ae67b8 + 8 + 4 * 8) != 0x08000b39 ||
        se_rd32(0x08ae21b0) != 0x08000821) {
        return 0;
    }
    t = se_rd32(SE_RT_VARS + 8);
    if (t - SE_RT_THREADS >= 110 * 0x3c || (t - SE_RT_THREADS) % 0x3c) {
        return 0;
    }
    uint8_t *tp = se_fn_host(t, 0x3c);
    if (!tp) {
        return 0;
    }
    if (tp[42]) {
        room = (uint8_t)(tp[41] - 1);
    }
    t = se_rd32(SE_RT_VARS + 40);
    if (t) {
        if (!se_fn_host(t, 12)) {
            return 0;
        }
        int32_t d = (int32_t)(se_rd32(t + 8) - se_rd32(SE_RT_VARS + 28) - 1);
        room = MIN(room, (uint32_t)MAX(d, 0));
    }
    return room;
}

void nano7_nrun_tick_count(unsigned n)
{
    uint32_t *v = se_fn_host(SE_RT_VARS, 64);
    if (!v) {
        return;
    }
    uint32_t *t = se_fn_host(v[2], 0x3c);
    if (!t) {
        return;
    }
    uint32_t rest = v[12] + n, k = se_rd32(SE_RT_THOUSAND), irq8 = 1u << 8;

    v[7] += n;
    for (; rest >= k; rest -= k) {
        v[8]++;
    }
    v[12] = rest;
    if (((uint8_t *)t)[42]) {
        ((uint8_t *)t)[41] -= n;
    }
    t[14] += n;
    if (se_tick_frame != 1) {
        t[4] = se_tick_frame;
    }
    nano7_vic_fast(0x2008, &irq8, true);
}

static nano_frame_cb frame_cb;
static void *frame_ctx;
static DisplaySurface *cur_surface;
static bool dirty;
static int ready;
static bool push_frames = true;

void *(*nano_jit_rx_alloc)(size_t size);

void nano_ios_guest_frame_sized(const uint32_t *frame, int w, int h)
{
    static uint32_t black[NANO7_LCD_W * NANO7_LCD_H];

    if (push_frames && frame_cb) {
        frame_cb(frame ? frame : black, w, h, w * 4, frame_ctx);
    }
}

void nano_ios_guest_frame(const uint32_t *frame)
{
    nano_ios_guest_frame_sized(frame, NANO7_LCD_W, NANO7_LCD_H);
}

static void ios_refresh(DisplayChangeListener *dcl)
{
    if (push_frames) {
        return;
    }
    graphic_hw_update(dcl->con);
    if (dirty && cur_surface && frame_cb) {
        dirty = false;
        frame_cb(surface_data(cur_surface), surface_width(cur_surface),
                 surface_height(cur_surface), surface_stride(cur_surface),
                 frame_ctx);
    }
}

static void ios_update(DisplayChangeListener *dcl, int x, int y, int w, int h)
{
    dirty = true;
}

static void ios_switch(DisplayChangeListener *dcl, DisplaySurface *s)
{
    cur_surface = s;
    dirty = true;
}

static const DisplayChangeListenerOps ios_ops = {
    .dpy_name       = "nano-ios",
    .dpy_refresh    = ios_refresh,
    .dpy_gfx_update = ios_update,
    .dpy_gfx_switch = ios_switch,
};

static DisplayChangeListener ios_dcl = { .ops = &ios_ops };

void nano_ios_set_frame_cb(nano_frame_cb cb, void *ctx)
{
    frame_ctx = ctx;
    frame_cb = cb;
}

void nano_ios_set_surface_cb(nano_surface_cb cb)
{
    nano7_lcd_surface = cb;
    nano6_lcd_surface = cb;
}

void nano7_nrun_early_init(void);
void nano7_apps_init(void);
void nano7_media_init(void);
extern bool nano7_media_on;

int nano_qemu_main(int argc, char **argv)
{
    int status;
    bool is_nano6 = false;

    for (int i = 1; i + 1 < argc; i++) {
        if ((!strcmp(argv[i], "-M") || !strcmp(argv[i], "-machine")) &&
            (!strcmp(argv[i + 1], "nano6") ||
             !strncmp(argv[i + 1], "nano6,", 6))) {
            is_nano6 = true;
            break;
        }
    }

    if (!is_nano6) {
        /* Ensure NANO7_MEDIA / NANO7_APPS / UI-thread hooks are initialized
         * even when the app called setenv() after C constructors ran. */
        nano7_media_init();
        nano7_apps_init();
        nano7_media_on = true;
        nano7_nrun_early_init();
    } else {
        /* Keep nano7 RetailOS 1.1.2 address hooks off when running nano 6. */
        nano7_media_on = false;
    }
    qemu_init(argc, argv);
    const char *mode = getenv("NANO_IOS_FRAMES");
    push_frames = !(mode && !strcmp(mode, "poll"));
    ios_dcl.con = qemu_console_lookup_by_index(0);
    register_displaychangelistener(&ios_dcl);
    const char *ms = getenv("NANO_IOS_REFRESH_MS");
    update_displaychangelistener(&ios_dcl, push_frames ? 1000 : ms ? atoi(ms) : 16);
    qatomic_set(&ready, 1);
    status = qemu_main_loop();
    qatomic_set(&ready, 0);
    qemu_cleanup(status);
    return status;
}

void nano_ios_touch(int x, int y, int down)
{
    if (!qatomic_read(&ready)) return;
    QemuConsole *con = ios_dcl.con;
    int w, h;

    qemu_mutex_lock_iothread();
    if (!con || !cur_surface) {
        qemu_mutex_unlock_iothread();
        return;
    }
    w = surface_width(cur_surface);
    h = surface_height(cur_surface);
    qemu_input_queue_abs(con, INPUT_AXIS_X, MAX(0, MIN(x, w - 1)), 0, w);
    qemu_input_queue_abs(con, INPUT_AXIS_Y, MAX(0, MIN(y, h - 1)), 0, h);
    qemu_input_event_sync();
    if (down >= 0) {
        qemu_input_queue_btn(con, INPUT_BUTTON_LEFT, down);
        qemu_input_event_sync();
    }
    qemu_mutex_unlock_iothread();
}

void nano_ios_multitouch(int count, int x0, int y0, int x1, int y1, int phase)
{
    if (!qatomic_read(&ready)) return;
    qemu_mutex_lock_iothread();
    if (nano6_is_active()) {
        nano6_touch_multitouch(count, x0, y0, x1, y1, phase);
    }
    qemu_mutex_unlock_iothread();
}

void nano_ios_button(int btn, int down)
{
    if (btn < 0 || btn >= NANO7_BTN_COUNT) {
        return;
    }
    if (!qatomic_read(&ready)) return;
    qemu_mutex_lock_iothread();
    if (nano6_is_active()) {
        nano6_pmu_button(btn, down != 0);
    } else {
        nano7_pmu_button(btn, down);
    }
    qemu_mutex_unlock_iothread();
}

void nano_ios_set_paused(int paused)
{
    if (!qatomic_read(&ready)) return;
    qemu_mutex_lock_iothread();
    if (paused && runstate_is_running()) {
        vm_stop(RUN_STATE_PAUSED);
    } else if (!paused && !runstate_is_running()) {
        vm_start();
    }
    qemu_mutex_unlock_iothread();
}

void nano_ios_save_state(void)
{
    if (!qatomic_read(&ready)) return;
    qemu_mutex_lock_iothread();
    if (nano6_is_active()) {
        nano6_save_state_async();
    } else {
        nano7_ui_save_now();
    }
    qemu_mutex_unlock_iothread();
}

int nano_ios_save_and_pause(int pause_after)
{
    if (!qatomic_read(&ready)) return 0;
    qemu_mutex_lock_iothread();
    bool ok = nano6_is_active() ? nano6_save_state_sync(pause_after != 0)
                                : nano7_ui_save_sync(pause_after != 0);
    qemu_mutex_unlock_iothread();
    return ok ? 1 : 0;
}

bool nano7_ui_boot_mode(int mode, const char *path);
bool nano7_ui_checkpoint(bool load);
bool nano7_ui_poweron(void);

int nano_ios_control(int command, int value)
{
    if (!qatomic_read(&ready)) return 0;
    qemu_mutex_lock_iothread();
    int res = 0;
    switch (command) {
    case NANO_PROFILE_GET:
        res = nano7_power_profile();
        break;
    case NANO_PROFILE:
        if (value >= 0 && value < NANO7_PROFILE_COUNT) {
            nano7_power_set_profile(value);
            res = (nano7_power_profile() == value) ? 1 : 0;
        }
        break;
    case NANO_SAVE:
    case NANO_LOAD:
        if (runstate_is_running()) {
            bool ok = nano6_is_active() ? nano6_checkpoint(command == NANO_LOAD)
                                        : nano7_ui_checkpoint(command == NANO_LOAD);
            res = ok ? 1 : 0;
        }
        break;
    case NANO_RESET:
        if (runstate_is_running()) {
            if (nano6_is_active()) {
                qemu_system_reset_request(SHUTDOWN_CAUSE_GUEST_RESET);
                res = 1;
            } else {
                res = (nano7_ui_poweron() || nano7_ui_reset()) ? 1 : 0;
            }
        }
        break;
    case NANO_RELOAD_DISK:
        if (nano6_is_active()) {
            res = nano6_hot_reboot(true, false) ? 1 : 0;
        } else {
            const char *path = getenv("NANO7_NAND_RELOAD_PATH");
            if (!runstate_is_running()) {
                vm_start();
            }
            res = nano7_ui_boot_mode(0, path);
        }
        break;
    case NANO_N7_BOOT:
        if (!nano6_is_active()) {
            res = nano7_ui_boot_mode(value, getenv("NANO7_NAND_RELOAD_PATH"));
        }
        break;
    case NANO_N6_REBOOT:
        if (nano6_is_active()) {
            res = nano6_hot_reboot(false, value != 0) ? 1 : 0;
        }
        break;
    }
    qemu_mutex_unlock_iothread();
    return res;
}

void nano_ios_quit(void)
{
    if (!qatomic_read(&ready)) return;
    qemu_mutex_lock_iothread();
    qemu_system_shutdown_request(SHUTDOWN_CAUSE_HOST_UI);
    qemu_mutex_unlock_iothread();
}

#endif /* NANO_SELF_IOS */
