/*
 * nano7_iosapp.c -- glue between the nano 7 machine and the self-use iPhone
 * app (NanoOnWatchPhone). Built only with -DNANO_SELF_IOS; copied into
 * hw/arm/ by tools/self-qemu/build-qemu.sh.
 *
 * The app links QEMU into its own process, calls nano_qemu_main() on a
 * background thread, gets every changed frame through a callback, and
 * sends touches and button presses back.
 */
#include "qemu/osdep.h"
#include "qemu/main-loop.h"
#include "sysemu/sysemu.h"
#include "sysemu/runstate.h"
#include "ui/console.h"
#include "ui/input.h"
#include "nano7_pmu.h"
#include "nano7_lcd.h"
#include "nano6.h"
#include "nano6_i2c.h"
#include "nano6_lcd.h"
#include "nano6_touch.h"
#include "nano7_power.h"
#include "nano7_ui.h"
#ifdef CONFIG_TCG_THREADED_INTERPRETER
#define nano_ios_control nanotcti_ios_control
#endif
#if defined(CONFIG_TCG_THREADED_INTERPRETER) && !defined(nano_ios_multitouch)
#define nano_ios_multitouch nanotcti_ios_multitouch
#endif
#include "exec/cpu_ldst.h"
#include "exec/memopidx.h"
#include "nano7_iosapp.h"

#ifdef NANO_SELF_IOS

static nano_frame_cb frame_cb;
static void *frame_ctx;
static DisplaySurface *cur_surface;
static bool dirty;
/* push: hand over each frame the guest's LCD shows (nano_ios_guest_frame),
 * at the moment it shows it. poll (NANO_IOS_FRAMES=poll, for comparison):
 * QEMU's console polls the screen every NANO_IOS_REFRESH_MS ms. */
static bool push_frames = true;
static int ready;

void *(*nano_jit_rx_alloc)(size_t size);

/* The shared QEMU tree lets the SE app take over a few guest functions (the
 * "fn" fast paths). The self-use app does not do that, but the tree still
 * calls into the hook, so it has to exist: saying no leaves the guest to run
 * the function itself. */
bool nano7_se_fn_hook(uint32_t k, uint32_t *r, uint32_t *psr, bool mmu_on)
{
    return false;
}

/* Called by nano7_ui.c (vCPU thread, BQL held) when the panel changes:
 * a new 240x432 frame, or NULL while the display is off. The nano 6's LCD
 * calls the sized variant below with its own 240x240 panel. */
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

/* Zero-copy IOSurface lender: the panel writes straight into the buffer the
 * app returns from cb (nano7_lcd_surface is read by the LCD model). */
void nano_ios_set_surface_cb(nano_surface_cb cb)
{
    nano7_lcd_surface = cb;
    nano6_lcd_surface = cb;
}

void nano7_nrun_early_init(void);
void nano7_apps_init(void);
void nano7_media_init(void);
extern bool nano7_media_on;

#ifdef CONFIG_TCG_INTERPRETER
/*
 * TLB fast path for TCI's guest loads and stores (hooked in tcg/tci.c by
 * apply-ios.py): the same check the JIT backends emit inline. The entry
 * matches only for a page with no flags (no MMIO, watchpoint, not-dirty
 * code page, ...) and an access aligned to its size, so never crosses a
 * page; then the guest's bytes are at addr + addend in host memory. Any
 * other case returns false and TCI calls the usual helper.
 */
extern bool (*tci_fast_ld)(CPUArchState *env, uint64_t addr, MemOpIdx oi,
                           uint64_t *val);
extern bool (*tci_fast_st)(CPUArchState *env, uint64_t addr, uint64_t val,
                           MemOpIdx oi);

static inline void *tlb_host(CPUArchState *env, uint64_t addr, MemOpIdx oi,
                             MMUAccessType type)
{
    MemOp mop = get_memop(oi);
    CPUTLBEntry *e;

    if (mop & MO_BSWAP) {
        return NULL;
    }
    e = tlb_entry(env_cpu(env), get_mmuidx(oi), addr);
    if ((addr & (TARGET_PAGE_MASK | (memop_size(mop) - 1))) !=
        tlb_read_idx(e, type)) {
        return NULL;
    }
    return (void *)((uintptr_t)addr + e->addend);
}

static bool ios_tci_ld(CPUArchState *env, uint64_t addr, MemOpIdx oi,
                       uint64_t *val)
{
    void *h = tlb_host(env, addr, oi, MMU_DATA_LOAD);

    if (!h) {
        return false;
    }
    switch (get_memop(oi) & MO_SSIZE) {
    case MO_UB: *val = *(uint8_t *)h; break;
    case MO_SB: *val = (int64_t)*(int8_t *)h; break;
    case MO_UW: *val = *(uint16_t *)h; break;
    case MO_SW: *val = (int64_t)*(int16_t *)h; break;
    case MO_UL: *val = *(uint32_t *)h; break;
    case MO_SL: *val = (int64_t)*(int32_t *)h; break;
    case MO_UQ: *val = *(uint64_t *)h; break;
    default: return false;
    }
    return true;
}

static bool ios_tci_st(CPUArchState *env, uint64_t addr, uint64_t val,
                       MemOpIdx oi)
{
    void *h = tlb_host(env, addr, oi, MMU_DATA_STORE);

    if (!h) {
        return false;
    }
    switch (get_memop(oi) & MO_SIZE) {
    case MO_8:  *(uint8_t *)h = val; break;
    case MO_16: *(uint16_t *)h = val; break;
    case MO_32: *(uint32_t *)h = val; break;
    case MO_64: *(uint64_t *)h = val; break;
    default: return false;
    }
    return true;
}
#endif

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
        /* Keep the nano 7 RetailOS 1.1.2 address hooks off when running nano 6. */
        nano7_media_on = false;
    }
#ifdef CONFIG_TCG_INTERPRETER
    /* NANO_TCI_FAST=0 turns the fast path off, to compare */
    const char *fast = getenv("NANO_TCI_FAST");
    if (!fast || strcmp(fast, "0")) {
        tci_fast_ld = ios_tci_ld;
        tci_fast_st = ios_tci_st;
    }
#endif
    qemu_init(argc, argv);
    const char *mode = getenv("NANO_IOS_FRAMES");
    push_frames = !(mode && !strcmp(mode, "poll"));
    ios_dcl.con = qemu_console_lookup_by_index(0);
    register_displaychangelistener(&ios_dcl);
    /* poll: read the guest's frame buffer every 16 ms (QEMU's default is
     * 30 ms, which caps the shown rate near 33 fps). push needs no polling;
     * the listener only tracks the console surface for touch mapping. */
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
        /* The nano 6 has no PMU of the nano 7's kind: its three keys
         * (Sleep / Wake, Volume +, Volume -) sit on the I2C PMU. */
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
bool nano7_ui_restart(void);
int nano7_apps_live(int what);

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
    case NANO_APPS:
        if (!nano6_is_active()) {
            res = value == 2 ? nano7_ui_restart() : nano7_apps_live(value);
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
