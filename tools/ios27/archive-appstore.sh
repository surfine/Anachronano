#!/bin/bash
# Archive and export the App Store build of AnachronanoPhone.
#
# It is the same target as the sideload build, with one extra Swift condition,
# APP_STORE_BUILD, for the few things that only belong in the App Store and
# TestFlight copy (today: the embedded napps.store browser).
#
#   tools/ios27/archive-appstore.sh [archive path] [export path]
#
# Upload the exported IPA with altool (App Store Connect API key).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SHELL_DIR="$ROOT/shell"
ARCHIVE="${1:-$ROOT/build/ios27/AnachronanoPhone.xcarchive}"
EXPORT="${2:-$ROOT/build/ios27/appstore-export}"

# The App Store copy uses the self-made Replica artwork (Resources/OwnAssets7 and
# OwnAssets6). The firmware-extracted folders stay on disk for the sideload build but
# are moved aside here so xcodegen leaves them out of the App Store project.
STASH="$(mktemp -d "${TMPDIR:-/tmp}/anachronano-appstore-extracted.XXXXXX")"
restore_extracted() {
  for d in NanoAssets NanoAssets7; do
    [ -e "$STASH/$d" ] && mv "$STASH/$d" "$SHELL_DIR/Resources/$d"
  done
  rmdir "$STASH" 2>/dev/null || true
}
trap restore_extracted EXIT
for d in NanoAssets NanoAssets7; do
  if [ -e "$SHELL_DIR/Resources/$d" ]; then mv "$SHELL_DIR/Resources/$d" "$STASH/$d"; fi
done
# xcodegen keeps a folder reference even for a missing optional folder, so the App
# Store project is generated from a copy of project.yml without the two entries.
python3 - "$SHELL_DIR/project.yml" "$STASH/project-appstore.yml" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
out, skip = [], False
for ln in open(src).read().splitlines():
    if ln.strip() in ('- path: Resources/NanoAssets', '- path: Resources/NanoAssets7'):
        skip = True
        continue
    if skip and ln.startswith('        '):
        continue
    skip = False
    out.append(ln)
open(dst, 'w').write('\n'.join(out) + '\n')
PY
(cd "$SHELL_DIR" && xcodegen generate --spec "$STASH/project-appstore.yml" --project "$SHELL_DIR" --project-root "$SHELL_DIR")
xcodebuild -project "$SHELL_DIR/AnachronanoPhone.xcodeproj" -scheme AnachronanoPhone -configuration Release \
  -destination "generic/platform=iOS" -archivePath "$ARCHIVE" \
  -allowProvisioningUpdates DEVELOPMENT_TEAM=DQ45KFVHJ8 CODE_SIGN_STYLE=Automatic \
  SWIFT_ACTIVE_COMPILATION_CONDITIONS="SELF_EDITION NANO_QEMU PUBLIC_EDITION APP_STORE_BUILD" \
  archive
rm -rf "$EXPORT"
xcodebuild -exportArchive -archivePath "$ARCHIVE" \
  -exportOptionsPlist "$HERE/exportOptions-appstore.plist" -exportPath "$EXPORT" -allowProvisioningUpdates
echo "App Store export: $EXPORT/AnachronanoPhone.ipa"
