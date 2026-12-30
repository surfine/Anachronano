#!/bin/bash
# SPDX-License-Identifier: MIT
# fixcfg.sh BUILD_DIR -- after meson reconfigures, config-host.h claims
# functions iOS 5.1 does not have (the link probe always succeeds with
# -undefined dynamic_lookup). Turn them back off. Run before ninja.
set -e
h="$1/config-host.h"
for k in CONFIG_ACCEPT4 CONFIG_ALIGNED_MALLOC CONFIG_CLOCK_ADJTIME CONFIG_CLOSE_RANGE \
         CONFIG_DUP3 CONFIG_FALLOCATE CONFIG_GETCPU CONFIG_GETTID CONFIG_MEMALIGN \
         CONFIG_POSIX_FALLOCATE CONFIG_POSIX_MADVISE CONFIG_PPOLL CONFIG_PTHREAD_FCHDIR_NP \
         CONFIG_SENDFILE CONFIG_SETNS CONFIG_SYNCFS CONFIG_SYNC_FILE_RANGE CONFIG_TIMERFD \
         HAVE_COPY_FILE_RANGE HAVE_STRCHRNUL; do
    if grep -q "^#define $k\$" "$h"; then
        sed -i '' "s/^#define $k\$/#undef $k/" "$h"
    fi
done
