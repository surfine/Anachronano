#!/bin/bash
# SPDX-License-Identifier: MIT
# vnc-tunnel.sh [start|stop] -- forward Mac port 35900 to the VNC server of the
# QEMU running on the touch 4 (127.0.0.1:5900 there), for tools/native-run/vnc.py.
X="$(cd "$(dirname "$0")" && pwd)/../../build/touch4-cross"
pkill -f "35900:127.0.0.1:5900" 2>/dev/null
[ "$1" = stop ] && exit 0
cd "$X"
SSHPASS=alpine ~/Legacy-iOS-Kit/bin/macos/sshpass -e ssh -f -N -L 35900:127.0.0.1:5900 \
  -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$PWD/touch4-known-hosts" \
  -o HostKeyAlgorithms=+ssh-rsa -o KexAlgorithms=+diffie-hellman-group1-sha1 \
  -o MACs=+hmac-sha1 -o PubkeyAuthentication=no -o ConnectTimeout=5 \
  -o ExitOnForwardFailure=yes -p 35222 root@127.0.0.1 && echo "tunnel up on 127.0.0.1:35900"
