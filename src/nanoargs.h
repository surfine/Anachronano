// SPDX-License-Identifier: MIT
/* Builds the QEMU argv for the nano7 machine.  Foundation only, so the exact
 * same code can be compiled and exercised on macOS (tools/nanoargs_test.m). */
#ifndef NANO_ARGS_H
#define NANO_ARGS_H

#import <Foundation/Foundation.h>

/* exePath      path to qemu-system-arm(-tci)
 * nanoDir      <Documents>/nano
 * binaryName   @"qemu-system-arm" or @"qemu-system-arm-tci" (tb-size only for TCG)
 * argsText     contents of args.txt, or nil to use the built-in resume command
 * vncPortOut   5900 + *vncPortOut is the port to connect to
 */
NSArray *nano_qemu_argv(NSString *exePath, NSString *nanoDir, NSString *binaryName,
                        NSString *argsText, int *vncPortOut);

#endif
