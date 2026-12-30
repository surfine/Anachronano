#!/bin/bash
# SPDX-License-Identifier: MIT
# Install NanoOnTouch4.app onto a jailbroken device over SSH (usbmuxd).
#   ./tools/install-device.sh [port]        default port 2222 (iproxy 2222 22)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${1:-2222}"
APP="$ROOT/build/NanoOnTouch4.app"
# iOS 5.1's OpenSSH only offers ssh-rsa / group1-sha1, so relax the client.
LEGACY="-o HostKeyAlgorithms=+ssh-rsa -o KexAlgorithms=+diffie-hellman-group1-sha1 -o MACs=+hmac-sha1 -o PubkeyAuthentication=no"
SSHPASS="${SSHPASS:-$HOME/Legacy-iOS-Kit/bin/macos/sshpass}"
SSH="$SSHPASS -p alpine ssh $LEGACY -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -p $PORT"
SCP="$SSHPASS -p alpine scp -O $LEGACY -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -P $PORT"

[ -d "$APP" ] || { echo "build the app first (./ios/build.sh)"; exit 1; }

echo "== ad-hoc signing =="
# installd/amfid reject unsigned binaries. iOS 5.1 loads only the old SHA-1
# code directory (v=20001); codesign and recent ldid releases write v=20400,
# which dyld rejects with SIGKILL. NanoOnTouch4 is signed on the device with
# its own /usr/bin/ldid below; that is the signature iOS 5.1 accepts.
for f in NanoOnTouch4 qemu-system-arm qemu-system-arm-tci; do
    [ -f "$APP/$f" ] || continue
    xattr -c "$APP/$f" 2>/dev/null || true
    if command -v ldid >/dev/null 2>&1 && [ "$f" = NanoOnTouch4 ]; then
        ldid -S"$ROOT/ios/NanoOnTouch4.entitlements" "$APP/$f" && echo "  signed $f with ldid (host)"
    else
        codesign --force --sign - "$APP/$f" >/dev/null 2>&1 \
            && echo "  signed $f ($(codesign -dv "$APP/$f" 2>&1 | grep -o 'adhoc' | head -1))" \
            || echo "  WARN: could not sign $f"
    fi
done

echo "== pushing $APP =="
$SSH root@127.0.0.1 "rm -rf /Applications/NanoOnTouch4.app"
$SCP -r "$APP" root@127.0.0.1:/Applications/
$SCP "$ROOT/ios/NanoOnTouch4.entitlements" root@127.0.0.1:/tmp/NanoOnTouch4.entitlements
$SSH root@127.0.0.1 "chown -R root:wheel /Applications/NanoOnTouch4.app
  chmod 755 /Applications/NanoOnTouch4.app/NanoOnTouch4 \
            /Applications/NanoOnTouch4.app/qemu-system-arm \
            /Applications/NanoOnTouch4.app/qemu-system-arm-tci
  if [ -x /usr/bin/ldid ]; then
    /usr/bin/ldid -S/tmp/NanoOnTouch4.entitlements /Applications/NanoOnTouch4.app/NanoOnTouch4 \
      && echo 'signed NanoOnTouch4 on the device (ldid)'
  else
    echo 'WARN: /usr/bin/ldid not found; the app may not launch on iOS 5.1' >&2
  fi
  rm -f /tmp/NanoOnTouch4.entitlements
  uicache >/dev/null 2>&1 || true
  echo INSTALLED"

# the app's data container: put a smoke-test command line there so the first
# launch needs no nano capture
CONTAINER=$($SSH root@127.0.0.1 "ls -d /var/mobile/Applications/*/NanoOnTouch4.app 2>/dev/null | head -1 | xargs -I{} dirname {}" 2>/dev/null || true)
if [ -n "$CONTAINER" ]; then
    echo "== data container: $CONTAINER =="
    $SSH root@127.0.0.1 "mkdir -p '$CONTAINER/Documents/nano'"
    $SCP "$ROOT/tools/smoke-args.txt" "root@127.0.0.1:$CONTAINER/Documents/nano/args.txt"
    echo "smoke args installed"
fi
