#!/bin/zsh
# SPDX-License-Identifier: MIT
# Cold boot the nano7 QEMU from power-off with a synthesized NAND:
# real VROM (one patch: skip the DFU-upload wait) verifies + decrypts the
# signed N31.bootloader.rb3 (SHA1/PKE/GID table) -> iBoot (UEFI) -> PPN VFL
# -> sftl -> MBR -> Image1Fs over the NanoApps Firmware.MSE -> fv00.
#   coldboot-run.sh [seconds] [outdir]
# Needs: QEMU built from src/coldboot-machine-20261201 (see docs), python3.
set -eu
SECS=${1:-40}; OUT=${2:-$(mktemp -d /tmp/nano7-coldboot.XXXXXX)}
NT=$HOME/Documents/NanoOnTouch4; T=$NT/tools/coldboot; FW=$NT/firmware
Q=${QEMU:-/tmp/n31/build/qemu-9.1.2/build/qemu-system-arm}
mkdir -p "$OUT"
python3 "$T/nandgen4.py" "$NT/ram_snapshot/ram-full.bin" "$FW/coldboot/Firmware-NanoApps.MSE" "$OUT/nand.n7pg" "${NANO7_DATA:-$FW/coldboot/data-disk}"
GARGS=(--mse "$FW/coldboot/Firmware-NanoApps.MSE" --pair "$FW/coldboot/N31.bootloader.rb3:$FW/bootloader.dec" --pair "$FW/coldboot/osos.img1:$FW/coldboot/osos-provisional.dec")
if [[ -d $FW/coldboot/dec ]]; then
  for d in $FW/coldboot/dec/*.dec; do GARGS+=(--pair "${d%.dec}.img1:$d"); done
fi
python3 "$T/gidtab.py" "$OUT/gid.tab" "${GARGS[@]}"
NANO7_V7_MMUOFF_UNALIGNED=1 NANO7_OS_ALIGN_OFF=1 NANO7_PPN_GEOM=real NANO7_NAND_RTRACE=1 NANO7_AES_GID_TABLE="$OUT/gid.tab" \
NANO7_NANDC_FILE="$FW/coldboot/N31.bootloader.rb3" NANO7_TIMER_FAST=${NANO7_TIMER_FAST:-1} \
  timeout "$SECS" "$Q" -M "nano7,bootrom=$FW/roms/vrom_skip2.bin,nand-miss=${NANO7_MISS:-blank},nand-store=$OUT/nand.n7pg${NANO7_MARGS:-}" \
  -accel tcg -display none ${=NANO7_QARGS:-} -serial file:"$OUT/serial.log" > "$OUT/boot.log" 2>&1 || true
python3 "$T/reads.py" "$OUT/boot.log" > "$OUT/nand-reads.txt"
print "log: $OUT/boot.log"; grep -a "aes\]\|NAND store" "$OUT/boot.log" | tail -5
