// JIT for the in-process emulator on a device (iOS 26+ with TXM).
#ifndef NANO_JIT_H
#define NANO_JIT_H
#include <stdbool.h>
#include <stddef.h>

/// true when a debugger is attached (StikDebug's "Enable JIT").
bool nano_jit_debugger_attached(void);
/// This install may be debugged (get-task-allow).
bool nano_jit_allowed(void);
/// 1: the chip has TXM, 0: it has not, -1: unknown.
int nano_jit_txm(void);

enum {
    NANO_JIT_OK = 0,
    NANO_JIT_NO_DEBUGGER = 1,
    NANO_JIT_NO_ANSWER = 2,   // the debugger does not speak universal.js
    NANO_JIT_NO_MEMORY = 3,
    NANO_JIT_REFUSED = 4,     // pages were left unprepared
    NANO_JIT_NO_RUN = 5,      // the prepared memory does not run code
};
/// Prepares `size` bytes of executable memory through the attached debugger,
/// checks that it runs code, detaches the debugger and hands the memory to
/// QEMU. Blocks; call off the main thread. Once per process is enough.
int nano_jit_prepare(size_t size);
bool nano_jit_ready(void);

/// LocalDevVPN (or a similar loopback tunnel) is up.
bool nano_jit_vpn_up(void);
/// A TCP connection to host:port opens within `ms`. Blocks.
bool nano_jit_reachable(const char *host, int port, int ms);

/// Starts this run's log in `dir` (run.log, the one before is run.prev.log)
/// and copies stderr into it. Returns the step the last run died in, or NULL.
const char *nano_log_open(const char *dir);
void nano_log(const char *line);
/// Marks a risky step; NULL when it is over.
void nano_log_stage(const char *stage);

#ifdef __OBJC__
#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
/// Main thread. Runs one request in the helper extension.
void nano_jit_helper(NSString *identifier, NSString *action, NSData * _Nullable pairing,
                     void (^done)(BOOL ok, NSString *message, NSString *log));
void nano_jit_helper_abandon(void);
NS_ASSUME_NONNULL_END
#endif

/// Physical screen PPI for the current iPhone / iPod touch model.
double nano_qemu_device_ppi(int nativeW, int nativeH, double nativeScale);
#endif
