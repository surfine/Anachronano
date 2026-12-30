#!/bin/zsh
# SPDX-License-Identifier: MIT
# Rewrite MANIFEST-binaries.txt: the large inputs and builds kept out of git.
cd "$(dirname "$0")/.."
{ echo "# Binaries not in git: path, size, SHA-256 (regenerate with tools/manifest.sh)"
  find firmware ram_snapshot build/qemu-system-arm-macos-coldboot build/touch4-cross/qemu-system-arm-nrun build/touch4-cross/qemu-system-arm-ios51 -type f \
    \( -name "*.bin" -o -name "*.dec" -o -name "*.img1" -o -name "*.MSE" -o -name "*.rb3" -o -name "*.zip" -o -name "*.recovery" -o -name "wInd3x-patch" -o -name "qemu-system-arm*" \) \
    -not -path "*/state/*" 2>/dev/null | sort | while read f; do
      printf "%s  %s  %s\n" "$(shasum -a 256 "$f" | cut -c1-64)" "$(stat -f %z "$f")" "$f"; done
} > MANIFEST-binaries.txt
