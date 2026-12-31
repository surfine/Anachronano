#!/bin/zsh
# Build nanolib (NanoSync's library builder + the NAND rebuilder) for the app.
#   build-nanolib.sh sim|dev   -> watch/NanoOnWatch/Vendor/NanoQEMU/<plat>/libnanolib.a
#   build-nanolib.sh mac <out> -> a Mac command-line test tool (nanolib_main.c)
# NanoSync's source stays where it is (NANOSYNC_SRC); one relocatable object
# with only nanolib_* left global, so its SQLite cannot clash with the app's.
set -euo pipefail
PLAT=${1:?sim, dev or mac}
HERE=${0:A:h}
MAIN=${NANO_SHARED_ROOT:-$HERE/../../..}
if [[ -f "$MAIN/tools/sync-ecosystem.py" ]]; then
  python3 "$MAIN/tools/sync-ecosystem.py" --target clio_self --optional
fi
if [[ -n ${NANOSYNC_SRC:-} ]]; then
  NS=$NANOSYNC_SRC
elif [[ -d $MAIN/tools/music-sync ]]; then
  NS=$MAIN/tools/music-sync
else
  NS="$HOME/Documents/Make Studio Display Great Again/nano7-untether/nano7-untethered/music-sync"
fi
W=$(mktemp -d "${TMPDIR:-/tmp}/nanolib.XXXXXX")
trap 'rm -rf "${W:?}"' EXIT
case $PLAT in
  sim) SDK=iphonesimulator; TRIPLE=arm64-apple-ios26.0-simulator; PLATV=ios-simulator ;;
  dev) SDK=iphoneos;        TRIPLE=arm64-apple-ios26.0;           PLATV=ios ;;
  mac) SDK=macosx;          TRIPLE=arm64-apple-macos15.0 ;;
  *) echo "sim, dev or mac" >&2; exit 2 ;;
esac
CC=(xcrun --sdk $SDK clang -target $TRIPLE -O2 -w -fno-common)
C=$NS/csrc; TP=$NS/third_party; H=$NS/hashab
INC=(-I$C -I$TP -I$TP/sqlite -I$TP/miniz -I$H -I$HERE
     -DMINIZ_NO_STDIO -DMINIZ_NO_TIME -DMINIZ_NO_ARCHIVE_APIS -DMINIZ_NO_ZLIB_APIS -DMINIZ_NO_MALLOC)
# as music-sync/csrc/Makefile.host
SQL=(-DSQLITE_THREADSAFE=0 -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_DEFAULT_MEMSTATUS=1
     -DSQLITE_OMIT_DEPRECATED -DSQLITE_OMIT_SHARED_CACHE -DSQLITE_OMIT_WAL
     -DSQLITE_TEMP_STORE=3 -DSQLITE_ENABLE_DBPAGE_VTAB)
SRC=($C/ns_lib.c $C/ns_playlist.c $C/ns_cache.c $C/ns_manifest.c $C/ns_tags.c
     $C/ns_art.c $C/ns_jpeg.c $C/ns_png.c $TP/miniz/miniz.c $C/ns_util.c $C/ns_sha1.c
     $C/ns_schema.c $C/ns_fs_host.c $TP/sqlite/sqlite3.c
     $H/calcHashAB.c $H/cipher.c $H/cipher_tables.c $H/edonr.c $H/expand.c $H/hash.c $H/reduce.c
     $HERE/nanolib_nand.c $HERE/nanolib_sync.c)
objs=()
for s in $SRC; do
  o=$W/${${s:t}%.c}.o
  ${CC[@]} ${INC[@]} ${SQL[@]} -c -o $o $s
  objs+=($o)
done
if [ $PLAT = mac ]; then
  ${CC[@]} -DNANOLIB_WITH_SYNC -I$HERE -c -o $W/main.o $HERE/nanolib_main.c
  ${CC[@]} -o ${2:?output path} ${objs[@]} $W/main.o -lm
  echo "-> $2"; exit 0
fi
print -l _nanolib_nano6_export _nanolib_nano6_volume _nanolib_sign_cbk _nanolib_nand_check _nanolib_nand_guid _nanolib_nand_build \
  _nanolib_nand_extract _nanolib_nand_build_replace _nanolib_nand_estimate \
  _nanolib_make_library > $W/nanolib.exp
xcrun ld -r -arch arm64 -platform_version $PLATV 26.0 27.0 -o $W/nanolib.o ${objs[@]} \
  -exported_symbols_list $W/nanolib.exp
V=${NANO_VENDOR_DIR:-$HERE/../../../watch/NanoOnWatch/Vendor/NanoQEMU}/$PLAT
mkdir -p $V && rm -f $V/libnanolib.a && xcrun ar rcs $V/libnanolib.a $W/nanolib.o
ls -la $V/libnanolib.a
