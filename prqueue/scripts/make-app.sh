#!/bin/zsh
# Builds PR Queue.app into dist/ and installs it to ~/Applications (no password needed).
# --no-install: build only (used by release.sh).
set -euo pipefail
cd "${0:A:h}/.."
swift build -c release
app="dist/PR Queue.app"
rm -rf "$app" dist/AppIcon.iconset
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/PRQueue "$app/Contents/MacOS/PRQueue"
# swift build records the minimum OS (14) as the SDK version too, and macOS gives apps built "with SDK 14" the old
# look (small glossy window buttons). Record the real SDK; the app still runs on 14.
vtool -set-build-version macos 14.0 "$(xcrun --show-sdk-version)" -replace -output "$app/Contents/MacOS/PRQueue" "$app/Contents/MacOS/PRQueue"
cp App/Info.plist "$app/Contents/Info.plist"
swift scripts/make-icon.swift dist/AppIcon.iconset
iconutil -c icns dist/AppIcon.iconset -o "$app/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$app"   # ad-hoc: enough to run on this Mac
[[ "${1:-}" == --no-install ]] && exit 0
mkdir -p ~/Applications
pkill -x PRQueue || true
for _ in {1..50}; do pgrep -xq PRQueue || break; sleep 0.1; done   # let it quit; the one-copy guard would stop a fast relaunch
rm -rf ~/Applications/"PR Queue.app"
cp -R "$app" ~/Applications/
echo "Installed ~/Applications/PR Queue.app"
