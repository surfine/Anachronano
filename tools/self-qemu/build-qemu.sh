#!/bin/zsh
# Cross-build the nano 7 QEMU (8.2.7 tree with the touch 4 fixes) for the
# self-use iPhone app.
#   build-qemu.sh sim|dev tcg|tci|tcti
# Needs build-deps.sh for the same platform first. Output:
#   $TMPDIR/selfq/<plat>/qemu-<variant>/  (build tree with qemu-system-arm)
set -euo pipefail
HERE=${0:A:h}
PLAT=${1:?sim or dev} VAR=${2:?tcg, tci or tcti}
W=$TMPDIR/selfq/$PLAT
P=$W/prefix
if [[ "$VAR" != tci ]]; then
  MAIN=${NANO_SHARED_ROOT:-$HERE/../..}
  MAIN=${MAIN:A}
  if [[ -f "$MAIN/tools/sync-ecosystem.py" ]]; then
    python3 "$MAIN/tools/sync-ecosystem.py" --target clio_self --optional
  fi
  Q=$MAIN/build/se/qemu-src
  [[ -f $Q/hw/arm/nano6.c ]] || { echo "Build tools/se/build-qemu.sh in $MAIN first"; exit 1; }
  if [[ $PLAT == dev ]]; then
    python3 $HERE/build-live-apps.py dev tcg
    exec python3 $HERE/build-live-apps.py dev tcti
  fi
else
  Q=$TMPDIR/selfq/qemu-src
fi
B=$W/qemu-$VAR
[[ $VAR == tci ]] || B=$W/qemu-panel-$VAR
TC=$W/tc
PLATV=$([ $PLAT = sim ] && echo ios-simulator || echo ios)
[ -x $TC/cc ] || { echo "run build-deps.sh $PLAT first"; exit 1; }
# configure takes a cross prefix; give it the tool names it looks for.
for t in gcc clang cc; do ln -sf $TC/cc $TC/arm64-ios-$t; done
ln -sf $(xcrun -f ar) $TC/arm64-ios-ar
ln -sf $(xcrun -f ranlib) $TC/arm64-ios-ranlib
ln -sf $(xcrun -f nm) $TC/arm64-ios-nm
ln -sf $(xcrun -f strip) $TC/arm64-ios-strip
cat > $TC/arm64-ios-pkg-config <<EOF
#!/bin/sh
PKG_CONFIG_LIBDIR=$P/lib/pkgconfig PKG_CONFIG_PATH= exec $(command -v pkg-config) --static "\$@"
EOF
chmod +x $TC/arm64-ios-pkg-config
extra=()
renames=""
if [ $VAR = tci ]; then
  extra+=(--enable-tcg-interpreter)
  # same names as NANO_TCI_RENAMES in nano7_iosapp.h
fi
if [ $VAR = tcti ]; then
  # threaded interpreter (tools/self-qemu/tcti, after UTM's TCTI)
  extra+=(--enable-tcg-threaded-interpreter)
fi
if [ $VAR != tcg ]; then
  # same names as in nano7_iosapp.h: nano_ -> nanotci_ / nanotcti_
  renames=""
  for n in qemu_main ios_set_frame_cb ios_set_surface_cb ios_touch ios_multitouch ios_button ios_control ios_set_paused ios_save_state ios_save_and_pause ios_quit jit_rx_alloc; do
    renames+=" -Dnano_$n=nano${VAR}_$n"
  done
fi
[[ $VAR != tci ]] || python3 $HERE/apply-ios.py $Q
mkdir -p $B; cd $B
if [ ! -f build.ninja ]; then
  $Q/configure --target-list=arm-softmmu --cross-prefix=$TC/arm64-ios- \
    --host-cc=cc --cpu=aarch64 \
    --without-default-devices --enable-fdt=internal --disable-tools --disable-docs \
    --disable-werror --disable-guest-agent --disable-hvf --disable-cocoa --disable-sdl \
    --disable-gtk --disable-vnc --disable-opengl --disable-slirp --disable-capstone \
    --disable-curl --disable-gnutls --disable-nettle --disable-gcrypt --disable-libusb \
    --disable-usb-redir --disable-dbus-display --disable-virtfs --disable-vmnet \
    --disable-coreaudio --audio-drv-list= --disable-plugins --disable-linux-user \
    --disable-bsd-user --disable-vhost-user --disable-pie \
    --extra-cflags="-I$P/include -DNANO_SELF_IOS -DG_INTL_STATIC_COMPILATION -DPCRE2_STATIC $renames" --extra-ldflags="-L$P/lib -framework OpenGLES -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreFoundation -framework AudioToolbox -lobjc" \
    ${extra[@]} > configure.out 2>&1 || { tail -30 configure.out; exit 1; }
fi
if ! ninja qemu-system-arm > ninja.out 2>&1; then
  # Device TCI supplies nano7_apps_live and the arm64 tick clock from the
  # live-apps glue. The standalone qemu link can miss those symbols.
  if [[ $VAR != tci || ! -f libqemu-arm-softmmu.fa.p/hw_arm_nano7_iosapp.c.o ]]; then
    /usr/bin/grep -m3 -A12 FAILED ninja.out
    exit 1
  fi
else
  ls -la qemu-system-arm
fi
exec python3 $HERE/build-live-apps.py $PLAT $VAR

# One relocatable object for the app: every QEMU object except main(), the
# static deps, and only the nano_* API left global (glib etc. stay private).
LINK=$(ninja -t commands qemu-system-arm | /usr/bin/grep -- "-o qemu-system-arm-unsigned")
objs=() ; for tok in ${(z)LINK}; do
  case $tok in
    *system_main.c.o) ;;
    *.o) objs+=($tok) ;;
    *.fa) objs+=(-force_load $tok) ;;
    *.a|-L*) objs+=($tok) ;;
    -l*) case $tok in -lobjc|-lz|-lresolv|-liconv|-lbz2|-lm|-lpthread|-lutil|-ldl) ;; *) objs+=($tok) ;; esac ;;
  esac
done
pre=_nano_; LIB=libnanoqemu.a
[ $VAR != tcg ] && { pre=_nano${VAR}_; LIB=libnanoqemu_$VAR.a; }
print -l ${pre}qemu_main ${pre}ios_set_frame_cb ${pre}ios_set_surface_cb ${pre}ios_touch ${pre}ios_button \
  ${pre}ios_quit ${pre}ios_set_paused ${pre}ios_save_state ${pre}ios_save_and_pause ${pre}jit_rx_alloc > nano.exp
[[ $VAR == tci ]] || print -l ${pre}ios_control ${pre}ios_multitouch >> nano.exp
xcrun ld -r -arch arm64 -platform_version $PLATV 26.0 27.0 -o nanoqemu.o ${objs[@]} -exported_symbols_list nano.exp
rm -f $LIB; xcrun ar rcs $LIB nanoqemu.o
ls -la $LIB

# Hand the library to the self-use app (git-ignored; see project.yml).
V=${NANO_VENDOR_DIR:-$HERE/../../watch/NanoOnWatch/Vendor/NanoQEMU}/$PLAT
mkdir -p $V && cp -c $LIB $V/$LIB && echo "-> $V"
