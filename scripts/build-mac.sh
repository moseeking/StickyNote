#!/bin/bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

APP_NAME="StickyNote.app"
APP_PATH="./.derivedData/Build/Products/Debug/${APP_NAME}"
DIST="./.app-dist"

build_args=(
    -project "StickyNote.xcodeproj"
    -scheme "StickyNote"
    -destination "platform=macOS"
    -configuration Debug
    -derivedDataPath "./.derivedData"
)
if [[ "$(uname -m)" == arm64 || "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" == 1 ]]; then
    build_args+=(ARCHS=arm64 ONLY_ACTIVE_ARCH=YES)
fi

# Use the project's Debug signing settings unless this host explicitly opts in.
if [[ -f .build-mac.local.xcconfig ]]; then
    build_args+=(-xcconfig "$PWD/.build-mac.local.xcconfig")
fi

xcodebuild "${build_args[@]}" build

# Read the effective identifier from the product, including any Debug overrides.
BUNDLE_ID="$(plutil -extract CFBundleIdentifier raw "$APP_PATH/Contents/Info.plist")"
mkdir -p "$DIST/$APP_NAME"
rsync -a --delete "$APP_PATH/" "$DIST/$APP_NAME/"

cat > "$DIST/meta.env" <<EOF
PLATFORM="macos"
APP_NAME="$APP_NAME"
BUNDLE_ID="$BUNDLE_ID"
EOF

# Publish the marker only after the entire app and its metadata are ready.
date +%s > "$DIST/.build-timestamp.tmp"
mv -f "$DIST/.build-timestamp.tmp" "$DIST/.build-timestamp"
printf '构建完成 %s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$(cd "$DIST" && pwd -P)"
