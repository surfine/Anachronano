#!/bin/bash
# SPDX-License-Identifier: MIT
# Build iOS 15.0 arm64 dependencies and QEMU (JIT + TCTI) binaries & static
# libraries for iPhone SE 1st gen (iPhone8,4, A9) into build/se/.
# Clones sources via APFS cp -c from build/touch4-cross/; downloads nothing.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
if [ -n "${ANACHRONANO_SRC_CACHE:-}" ]; then
  SRC="$ANACHRONANO_SRC_CACHE"
elif [ -d "$ROOT/build/deps-src/qemu-8.2.7" ]; then
  SRC="$ROOT/build/deps-src"
else
  SRC="$ROOT/build/touch4-cross"
fi
W="$ROOT/build/se"
D="$W/deps"
P="$D/prefix"
TC="$D/tc"
Q="$W/qemu-src"
MIN=15.0
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"

mkdir -p "$D/src" "$P" "$TC" "$W/bin" "$W/lib"

# Enforce iOS 15.0 API availability so Xcode 27 SDK never emits weak post-iOS 15 calls.
cat > "$TC/cc" <<EOF
#!/bin/sh
exec $(xcrun -f clang) -target arm64-apple-ios$MIN -mcpu=apple-a9 -isysroot $SDK -Werror=unguarded-availability-new "\$@"
EOF
chmod +x "$TC/cc"
for t in gcc clang cc; do ln -sf "$TC/cc" "$TC/arm64-ios-$t"; done
ln -sf "$(xcrun -f ar)" "$TC/arm64-ios-ar"
ln -sf "$(xcrun -f ranlib)" "$TC/arm64-ios-ranlib"
ln -sf "$(xcrun -f nm)" "$TC/arm64-ios-nm"
ln -sf "$(xcrun -f strip)" "$TC/arm64-ios-strip"
cat > "$TC/arm64-ios-pkg-config" <<EOF
#!/bin/sh
PKG_CONFIG_LIBDIR=$P/lib/pkgconfig PKG_CONFIG_PATH= exec $(command -v pkg-config) --static "\$@"
EOF
chmod +x "$TC/arm64-ios-pkg-config"

export PKG_CONFIG_LIBDIR="$P/lib/pkgconfig" PKG_CONFIG_PATH=
cat > "$D/cross.ini" <<EOF
[binaries]
c = '$TC/cc'
objc = '$TC/cc'
ar = '$(xcrun -f ar)'
strip = '$(xcrun -f strip)'
pkg-config = '$(command -v pkg-config)'
[host_machine]
system = 'darwin'
subsystem = 'ios'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'
[properties]
needs_exe_wrapper = true
pkg_config_libdir = '$P/lib/pkgconfig'
EOF

fresh() { rm -rf "${D:?}/src/$1"; cp -c -R "$SRC/$1" "$D/src/$1"; }

if [ ! -f "$P/lib/libffi.a" ]; then
  fresh libffi-3.8.2; cd "$D/src/libffi-3.8.2"
  make distclean >/dev/null 2>&1 || true
  ./configure --host=aarch64-apple-darwin --prefix="$P" --disable-shared --enable-static \
    --disable-docs --disable-multi-os-directory CC="$TC/cc" CFLAGS=-O2 >"$D/libffi.log" 2>&1
  make -j8 >>"$D/libffi.log" 2>&1 && make install >>"$D/libffi.log" 2>&1
fi
if [ ! -f "$P/lib/libpcre2-8.a" ]; then
  fresh pcre2-10.44; cd "$D/src/pcre2-10.44"
  make distclean >/dev/null 2>&1 || true
  ./configure --host=aarch64-apple-darwin --prefix="$P" --disable-shared --enable-static \
    CC="$TC/cc" CFLAGS=-O2 >"$D/pcre2.log" 2>&1
  make -j8 >>"$D/pcre2.log" 2>&1 && make install >>"$D/pcre2.log" 2>&1
fi
if [ ! -f "$P/lib/libglib-2.0.a" ] || nm -A "$P/lib/libglib-2.0.a" | grep _pipe2 >/dev/null; then
  # iOS has no system libintl. Fetch the revision pinned by GLib's wrap
  # before cloning so subsequent builds can use the cached subproject.
  if [ ! -f "$SRC/glib-2.82.4/subprojects/proxy-libintl/meson.build" ]; then
    (cd "$SRC/glib-2.82.4" && meson subprojects download proxy-libintl)
  fi
  fresh glib-2.82.4; cd "$D/src/glib-2.82.4"
  rm -rf _b
  meson setup _b --cross-file "$D/cross.ini" --prefix="$P" --default-library=static \
    --buildtype=release -Dtests=false -Dintrospection=disabled -Dnls=disabled \
    -Dlibmount=disabled -Dselinux=disabled -Dxattr=false -Dsysprof=disabled \
    -Dman-pages=disabled -Ddocumentation=false -Dlibelf=disabled \
    --wrap-mode=nodownload >"$D/glib.log" 2>&1
  # pipe2 is iOS 27.0+ only; meson has_function() probes without unistd.h.
  sed -i '' 's/^#define HAVE_PIPE2.*/#undef HAVE_PIPE2/' _b/config.h
  meson compile -C _b >>"$D/glib.log" 2>&1 && meson install -C _b >>"$D/glib.log" 2>&1
fi
if [ ! -f "$P/lib/libpixman-1.a" ]; then
  fresh pixman-0.46.4; cd "$D/src/pixman-0.46.4"
  rm -rf _b
  meson setup _b --cross-file "$D/cross.ini" --prefix="$P" --default-library=static \
    --buildtype=release -Dtests=disabled -Ddemos=disabled -Dgtk=disabled -Dlibpng=disabled \
    -Da64-neon=disabled >"$D/pixman.log" 2>&1
  meson compile -C _b >>"$D/pixman.log" 2>&1 && meson install -C _b >>"$D/pixman.log" 2>&1
fi

if [ ! -d "$Q/hw/arm" ]; then
  mkdir -p "$Q"
  for item in "$SRC/qemu-8.2.7"/*; do
    base="$(basename "$item")"
    case "$base" in build-*) continue ;; *) cp -c -R "$item" "$Q/$base" ;; esac
  done
fi
python3 "$ROOT/tools/patch-qemu-base.py" "$Q" --ios

for VAR in tcg tcti; do
  B="$W/qemu-$VAR"
  extra=""
  renames=""
  if [ "$VAR" = "tcti" ]; then
    extra="--enable-tcg-threaded-interpreter"
    for n in qemu_main ios_set_frame_cb ios_set_surface_cb ios_touch ios_multitouch ios_button ios_set_paused ios_save_state ios_save_and_pause ios_quit jit_rx_alloc; do
      renames+=" -Dnano_$n=nanotcti_$n"
    done
  fi
  mkdir -p "$B"
  cd "$B"
  if [ ! -f build.ninja ] || ! grep -q flto=thin build.ninja; then
    rm -rf "$B"/*
    "$Q/configure" --target-list=arm-softmmu --cross-prefix="$TC/arm64-ios-" \
      --host-cc=cc --cpu=aarch64 \
      --without-default-devices --enable-fdt=internal --disable-tools --disable-docs \
      --disable-werror --disable-guest-agent --disable-hvf --disable-cocoa --disable-sdl \
      --disable-gtk --enable-vnc --disable-opengl --disable-slirp --disable-capstone \
      --disable-curl --disable-gnutls --disable-nettle --disable-gcrypt --disable-libusb \
      --disable-usb-redir --disable-dbus-display --disable-virtfs --disable-vmnet \
      --disable-coreaudio --audio-drv-list= --disable-plugins --disable-linux-user \
      --disable-bsd-user --disable-vhost-user --disable-pie \
      --extra-cflags="-O3 -mcpu=apple-a9 -flto=thin -I$P/include -DNANO_SELF_IOS $renames" \
      --extra-ldflags="-flto=thin -L$P/lib -framework OpenGLES -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreFoundation -framework AudioToolbox -lobjc" \
      $extra > configure.out 2>&1 || { tail -30 configure.out; exit 1; }
  fi
  # strchrnul is iOS 18.4+ only.
  if grep -q "^#define HAVE_STRCHRNUL" config-host.h; then
    sed -i '' 's/^#define HAVE_STRCHRNUL/#undef HAVE_STRCHRNUL/' config-host.h
  fi
  ninja qemu-system-arm > ninja.out 2>&1 || { /usr/bin/grep -m5 -A12 FAILED ninja.out; exit 1; }
  cp -c qemu-system-arm "$W/bin/qemu-system-arm-$VAR"
  python3 - "$B" "$W/lib" "$VAR" <<'PY2'
import shlex, subprocess, sys
from pathlib import Path
b = Path(sys.argv[1]); libdir = Path(sys.argv[2]); var = sys.argv[3]
cmds = subprocess.check_output(['ninja', '-t', 'commands', 'qemu-system-arm'], cwd=b, text=True)
link = [l for l in cmds.splitlines() if '-o qemu-system-arm-unsigned' in l or '-o qemu-system-arm ' in l][-1]
toks = shlex.split(link)
objs = []
for tok in toks:
    if 'system_main.c.o' in tok:
        continue
    elif tok.endswith('.o'):
        objs.append(tok)
    elif tok.endswith('.fa'):
        objs += ['-force_load', tok]
    elif tok.endswith('.a') or tok.startswith('-L'):
        objs.append(tok)
    elif tok.startswith('-l') and tok not in ('-lz','-lresolv','-liconv','-lbz2','-lm','-lpthread','-lutil','-ldl','-lobjc'):
        objs.append(tok)
pre = '_nano_' if var == 'tcg' else f'_nano{var}_'
libname = 'libnanoqemu.a' if var == 'tcg' else f'libnanoqemu_{var}.a'
exp = b / 'nano.exp'
exp.write_text('\n'.join(pre + s for s in [
    'qemu_main', 'ios_set_frame_cb', 'ios_set_surface_cb', 'ios_touch', 'ios_multitouch',
    'ios_button', 'ios_control', 'ios_quit', 'ios_set_paused', 'ios_save_state', 'ios_save_and_pause',
    'jit_rx_alloc'
]) + '\n')
subprocess.run(['xcrun', 'ld', '-r', '-arch', 'arm64', '-platform_version', 'ios', '15.0', '15.0',
                '-o', str(b / 'nanoqemu.o')] + objs + ['-exported_symbols_list', str(exp)],
               cwd=b, check=True)
outlib = libdir / libname
outlib.unlink(missing_ok=True)
subprocess.run(['xcrun', 'ar', 'rcs', str(outlib), str(b / 'nanoqemu.o')], cwd=b, check=True)
PY2
  # Check for unreviewed weak imports
  if nm -m "$W/bin/qemu-system-arm-$VAR" | grep "undefined.*weak external" >/dev/null; then
    echo "ERROR: $VAR still has weak external symbols:" >&2
    nm -m "$W/bin/qemu-system-arm-$VAR" | grep "undefined.*weak external" >&2
    exit 1
  fi
done
ls -lh "$W/bin" "$W/lib"
