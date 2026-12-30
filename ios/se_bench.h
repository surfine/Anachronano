// SPDX-License-Identifier: MIT
#ifndef NANO_SE_BENCH_H
#define NANO_SE_BENCH_H
#import <Foundation/Foundation.h>
void se_bench_start(NSString *dir, NSString *backend, double start);
void se_bench_frame(const uint32_t *bgra);
void se_bench_cancel(void);
#endif
