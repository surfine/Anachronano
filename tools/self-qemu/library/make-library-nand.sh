#!/bin/zsh
# Shared library, step C1: a cold-boot NAND whose music volume holds the
# songs of a host folder and a library the nano's Music app reads.
#
#   make-library-nand.sh <music folder> <out.n7pg>
#
# The volume is the usual NanoApps disk (firmware/coldboot/data-disk) plus
# <music folder> as /Music. NanoSync's library builder (host build) then
# writes the five iTunes Library.itlp databases, signed with the emulated
# nano's FireWire GUID, and nandgen4.py lays the volume out as sftl pages.
# Put the result in the app's Documents/NanoQEMU/ as nand.n7pg (the guest
# then starts from first boot) or boot it on the Mac.
#
# Needs: the main checkout's cold-boot inputs (NANO_MAIN) and the NanoSync
# source (NANOSYNC_SRC). Nothing is written outside the output file.
set -euo pipefail
MUSIC=${1:?usage: make-library-nand.sh <music folder> <out.n7pg>}
OUT=${2:?usage: make-library-nand.sh <music folder> <out.n7pg>}
REPO=${0:A:h:h:h:h}
MAIN=${NANO_MAIN:-$REPO}
if [[ -n ${NANOSYNC_SRC:-} ]]; then
  NS=$NANOSYNC_SRC
elif [[ -d $MAIN/tools/music-sync ]]; then
  NS=$MAIN/tools/music-sync
else
  NS="$HOME/Documents/Make Studio Display Great Again/nano7-untether/nano7-untethered/music-sync"
fi
RAM=$MAIN/ram_snapshot/ram-full.bin
W=$(mktemp -d "${TMPDIR:-/tmp}/nanolib.XXXXXX")
trap 'rm -rf "${W:?}"' EXIT

# 1. NanoSync host build, in a scratch copy of its source
cp -cR "$NS/csrc" "$NS/third_party" "$NS/hashab" "$NS/schema" "$W/"
make -s -C "$W/csrc" -f Makefile.host build-host/nanosync >"$W/build.log" 2>&1 ||
  { cat "$W/build.log"; exit 1; }

# 2. The volume: NanoApps disk + Music/ + the GUID NanoSync signs with
cp -cR "$MAIN/firmware/coldboot/data-disk" "$W/disk"
mkdir -p "$W/disk/Music" "$W/disk/Apps/Data/NanoSync"
cp -cR "$MUSIC/" "$W/disk/Music/"
# The emulated nano reports the FireWire GUID of its SysInfoExtended, which
# comes from the RAM snapshot; a library signed with another GUID shows as
# "No music".
python3 - "$RAM" >"$W/disk/Apps/Data/NanoSync/guid.txt" <<'PY'
import re, sys
m = re.search(rb'<key>FireWireGUID</key>\s*<string>([0-9A-Fa-f]{16})</string>',
              open(sys.argv[1], 'rb').read())
sys.exit('FireWireGUID not found in the RAM snapshot') if not m else \
    sys.stdout.write(m.group(1).decode())
PY
(cd "$W" && ./csrc/build-host/nanosync "$W/disk" | tail -1)

# 3. The NAND
python3 "$REPO/tools/coldboot/nandgen4.py" "$RAM" \
  "$MAIN/firmware/coldboot/Firmware-NanoApps.MSE" "$OUT" "$W/disk"
