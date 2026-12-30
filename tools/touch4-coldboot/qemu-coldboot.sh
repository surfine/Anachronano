#!/bin/sh
# SPDX-License-Identifier: MIT
# NanoOnTouch4.app runs this in place of the snapshot QEMU (cold-boot mode):
# the cold-boot machine reads its fidelity switches from the environment.
D=/var/mobile/nanoontouch4/pixo-coldboot
export NANO7_OS_ALIGN_OFF=1 NANO7_PPN_GEOM=real NANO7_SKIP_BOOT_STATE=1
export NANO7_AES_GID_TABLE="$D/gid.tab" NANO7_NANDC_FILE="$D/N31.bootloader.rb3"
exec "$D/qemu-system-arm-coldboot" "$@"
