#!/bin/zsh
# Cross-build QEMU's dependencies (libffi, pcre2, glib, pixman) as static
# arm64 libraries for the self-use iPhone app.
#   build-deps.sh sim|dev
# Sources are cloned (cp -c) from the touch 4 cross tree; nothing is
# downloaded. Output: $TMPDIR/selfq/<plat>/prefix
set -euo pipefail
PLAT=${1:?sim or dev}
ROOT=${NANO_SHARED_ROOT:-${0:A:h:h:h}}
if [[ -n ${NANO_DEPS_SRC:-} ]]; then
  SRC=$NANO_DEPS_SRC
elif [[ -d $ROOT/build/deps-src/libffi-3.8.2 ]]; then
  SRC=$ROOT/build/deps-src
else
  SRC=$ROOT/build/touch4-cross
fi
W=$TMPDIR/selfq/$PLAT
P=$W/prefix
MIN=27.0
case $PLAT in
  sim) SDKN=iphonesimulator; TRIPLE=arm64-apple-ios$MIN-simulator; SUB=ios-simulator ;;
  dev) SDKN=iphoneos;        TRIPLE=arm64-apple-ios$MIN;           SUB=ios ;;
  *) echo "sim or dev"; exit 2 ;;
esac
SDK=$(xcrun --sdk $SDKN --show-sdk-path)
mkdir -p $W/src $P $W/tc
CC="$(xcrun -f clang) -target $TRIPLE -isysroot $SDK"
cat > $W/tc/cc <<EOF
#!/bin/sh
exec $CC "\$@"
EOF
chmod +x $W/tc/cc
export PKG_CONFIG_LIBDIR=$P/lib/pkgconfig PKG_CONFIG_PATH=
cat > $W/cross.ini <<EOF
[binaries]
c = '$W/tc/cc'
objc = '$W/tc/cc'
ar = '$(xcrun -f ar)'
strip = '$(xcrun -f strip)'
pkg-config = '$(command -v pkg-config)'
[host_machine]
system = 'darwin'
subsystem = '$SUB'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'
[properties]
needs_exe_wrapper = true
pkg_config_libdir = '$P/lib/pkgconfig'
EOF

fresh() { rm -rf "${W:?}/src/$1"; cp -c -R "$SRC/$1" "$W/src/$1"; }

if [ ! -f $P/lib/libffi.a ]; then
  fresh libffi-3.8.2; cd $W/src/libffi-3.8.2
  make distclean >/dev/null 2>&1 || true
  ./configure --host=aarch64-apple-darwin --prefix=$P --disable-shared --enable-static \
    --disable-docs --disable-multi-os-directory CC=$W/tc/cc CFLAGS=-O2 >$W/libffi.log 2>&1
  make -j8 >>$W/libffi.log 2>&1 && make install >>$W/libffi.log 2>&1
fi
if [ ! -f $P/lib/libpcre2-8.a ]; then
  fresh pcre2-10.44; cd $W/src/pcre2-10.44
  make distclean >/dev/null 2>&1 || true
  ./configure --host=aarch64-apple-darwin --prefix=$P --disable-shared --enable-static \
    CC=$W/tc/cc CFLAGS=-O2 >$W/pcre2.log 2>&1
  make -j8 >>$W/pcre2.log 2>&1 && make install >>$W/pcre2.log 2>&1
fi
if [ ! -f $P/lib/libglib-2.0.a ]; then
  fresh glib-2.82.4; cd $W/src/glib-2.82.4
  rm -rf _b
  meson setup _b --cross-file $W/cross.ini --prefix=$P --default-library=static \
    --buildtype=release -Dtests=false -Dintrospection=disabled -Dnls=disabled \
    -Dlibmount=disabled -Dselinux=disabled -Dxattr=false -Dsysprof=disabled \
    -Dman-pages=disabled -Ddocumentation=false -Dlibelf=disabled \
    --wrap-mode=nodownload >$W/glib.log 2>&1
  meson compile -C _b >>$W/glib.log 2>&1 && meson install -C _b >>$W/glib.log 2>&1
fi
if [ ! -f $P/lib/libpixman-1.a ]; then
  fresh pixman-0.46.4; cd $W/src/pixman-0.46.4
  rm -rf _b
  meson setup _b --cross-file $W/cross.ini --prefix=$P --default-library=static \
    --buildtype=release -Dtests=disabled -Ddemos=disabled -Dgtk=disabled -Dlibpng=disabled \
    -Da64-neon=disabled >$W/pixman.log 2>&1
  meson compile -C _b >>$W/pixman.log 2>&1 && meson install -C _b >>$W/pixman.log 2>&1
fi
ls -la $P/lib/*.a
