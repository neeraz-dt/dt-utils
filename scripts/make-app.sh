#!/bin/zsh
# Builds PR Queue.app into dist/ and installs it to ~/Applications (no password needed).
set -euo pipefail
cd "${0:A:h}/.."
swift build -c release
app="dist/PR Queue.app"
rm -rf "$app" dist/AppIcon.iconset
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/PRQueue "$app/Contents/MacOS/PRQueue"
cp App/Info.plist "$app/Contents/Info.plist"
swift scripts/make-icon.swift dist/AppIcon.iconset
iconutil -c icns dist/AppIcon.iconset -o "$app/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$app"   # ad-hoc: enough to run on this Mac
mkdir -p ~/Applications
pkill -x PRQueue || true
for _ in {1..50}; do pgrep -xq PRQueue || break; sleep 0.1; done   # let it quit; the one-copy guard would stop a fast relaunch
rm -rf ~/Applications/"PR Queue.app"
cp -R "$app" ~/Applications/
echo "Installed ~/Applications/PR Queue.app"
