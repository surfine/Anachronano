// SPDX-License-Identifier: MIT
/*
 * se_jit.h -- NanoOnSE JIT bring-up: TrollStore self-JIT, StikDebug /
 * universal.js, CS_DEBUGGED checks, and crash-safe start.
 */
#ifndef NANO_SE_JIT_H
#define NANO_SE_JIT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Call from main() before UIApplicationMain. 1 = this process is the ptrace helper. */
int nano_se_jit_helper_main(int argc, char **argv);

/* Early constructor already ran; safe to query. */
int nano_se_jit_safe_start(void);
int nano_se_jit_ios_major(void);
int nano_se_jit_needs_txm(void);
int nano_se_jit_cs_debugged(void);
int nano_se_jit_traced(void);
int nano_se_jit_has_dynamic_codesigning(void);
int nano_se_jit_has_get_task_allow(void);
int nano_se_jit_livecontainer(void);

/* 1 if this launch should not attempt JIT (previous start died, or user asked). */
int nano_se_jit_skip_jit(void);

/* After StikDebug attaches on iOS 26+, prepare / verify / detach. 1 = RX ready. */
int nano_se_jit_prepare_txm(size_t bytes);

/* Used by QEMU's rx hook on iOS 26+. */
void *nano_se_jit_rx_region(size_t size);

void nano_se_jit_log(const char *fmt, ...);
const char *nano_se_jit_status_line(void);
/* Call after the JIT vs interpreter decision so a later crash is not a safe start. */
void nano_se_jit_mark_launch_ok(void);
void nano_se_jit_mark_trying(void);

/* UI helpers (UIKit). Return 1 if the URL open was accepted by iOS. */
int nano_se_jit_open_stikdebug(void);
int nano_se_jit_open_localdevvpn(void);
int nano_se_jit_stikdebug_available(void);

#ifdef __cplusplus
}
#endif
#endif
