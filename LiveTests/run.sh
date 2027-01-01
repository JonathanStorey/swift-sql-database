#!/bin/sh
# Builds the probe, signed for the iCloud container, and runs it: `run.sh` in CloudKit's development environment, and
# `run.sh production` for the one question that only production answers, which saves nothing there.
set -e
cd "$(dirname "$0")"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
entitlements=SwiftRecordsLive.entitlements
if [ "$1" = production ]; then entitlements=Production.entitlements; fi
xcodebuild -project SwiftRecordsLive.xcodeproj -scheme SwiftRecordsLive -configuration Debug \
    -derivedDataPath .build/DerivedData -allowProvisioningUpdates CODE_SIGN_ENTITLEMENTS="$entitlements" build -quiet
exec .build/DerivedData/Build/Products/Debug/SwiftRecordsLive.app/Contents/MacOS/SwiftRecordsLive "$@"
