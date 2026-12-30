// SPDX-License-Identifier: MIT
/* Included by nano7_ui.c on iOS. Run on the control queue with BQL held.
 * Let the N31 bootloader select the image from the firmware partition. */
static int n7_mode;
static QEMUTimer *n7_release_timer;

static void n7_release_keys(void *opaque)
{
    nano7_pmu_button(NANO7_BTN_VOLUP, false);
    nano7_pmu_button(NANO7_BTN_VOLDOWN, false);
    if (n7_mode == 2) {
        nano7_pmu_button(NANO7_BTN_POWER, false);
        nano7_pmu_button(NANO7_BTN_HOME, false);
    }
}

bool nano7_ui_boot_mode(int mode, const char *path);
bool nano7_ui_boot_mode(int mode, const char *path)
{
    if (!ui || !ui_po_data || ui->pending != UI_NONE || ui_load_first ||
        !runstate_is_running() || mode < 0 || mode > 2 || !path || !*path) {
        return false;
    }
    if (!n7_mode && mode && !ui_save_state("slot0")) {
        return false;
    }
    if (!nano7_fmc_reload_store(path)) {
        return false;
    }
    if (n7_release_timer && timer_pending(n7_release_timer)) {
        timer_del(n7_release_timer);
        n7_release_keys(NULL);
    }
    g_autofree char *root = g_path_get_dirname(path);
    g_free(ui->state_dir);
    ui->state_dir = g_build_filename(root, mode == 1 ? "state-disk" :
                                    mode == 2 ? "state-diag" : "state", NULL);
    bool resume = n7_mode && !mode;
    n7_mode = mode;
    nano7_ui_set_display(true);
    if (resume && ui_load_state("slot0")) {
        return true;
    }
    /* Reset retained IRAM boot hints and scratch RAM, never the VROM. */
    for (unsigned i = 0; i < ui->nram; ++i) {
        if (strcmp(ui->ram[i].name, "vrom")) {
            memset(memory_region_get_ram_ptr(ui->ram[i].mr), 0,
                   memory_region_size(ui->ram[i].mr));
        }
    }
    ui_poweron_load(false);
    if (!runstate_is_running()) {
        return false;
    }
    if (mode) {
        if (!n7_release_timer) {
            n7_release_timer = timer_new_ms(QEMU_CLOCK_VIRTUAL, n7_release_keys, NULL);
        }
        if (mode == 2) {
            nano7_pmu_button(NANO7_BTN_HOME, true);
            nano7_pmu_button(NANO7_BTN_POWER, true);
        }
        nano7_pmu_button(NANO7_BTN_VOLUP, true);
        nano7_pmu_button(NANO7_BTN_VOLDOWN, true);
        timer_mod(n7_release_timer, qemu_clock_get_ms(QEMU_CLOCK_VIRTUAL) + 15000);
    }
    fprintf(stderr, "[nano7-mode] boot %d, state %s\n", mode, ui->state_dir);
    return true;
}
