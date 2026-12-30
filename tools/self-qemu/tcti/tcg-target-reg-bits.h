/* SPDX-License-Identifier: MIT */
/* TCTI (threaded interpreter) backend: AArch64 hosts only. */
#ifndef TCG_TARGET_REG_BITS_H
#define TCG_TARGET_REG_BITS_H

#if UINTPTR_MAX != UINT64_MAX
# error TCTI needs a 64-bit AArch64 host
#endif
#define TCG_TARGET_REG_BITS 64

#endif
