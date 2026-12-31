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

(cd "$SHELL_DIR" && xcodegen generate)
xcodebuild -project "$SHELL_DIR/AnachronanoPhone.xcodeproj" -scheme AnachronanoPhone -configuration Release \
  -destination "generic/platform=iOS" -archivePath "$ARCHIVE" \
  -allowProvisioningUpdates DEVELOPMENT_TEAM=DQ45KFVHJ8 CODE_SIGN_STYLE=Automatic \
  SWIFT_ACTIVE_COMPILATION_CONDITIONS="SELF_EDITION NANO_QEMU PUBLIC_EDITION APP_STORE_BUILD" \
  archive
rm -rf "$EXPORT"
xcodebuild -exportArchive -archivePath "$ARCHIVE" \
  -exportOptionsPlist "$HERE/exportOptions-appstore.plist" -exportPath "$EXPORT" -allowProvisioningUpdates
echo "App Store export: $EXPORT/AnachronanoPhone.ipa"
