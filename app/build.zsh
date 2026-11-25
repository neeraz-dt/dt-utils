#!/bin/zsh
# Build On-call Critical.app (SwiftPM + a hand-made bundle, ad-hoc signed; no Xcode needed).
#   ./build.zsh            build into app/build/
#   ./build.zsh --install  also copy to ~/Applications and relaunch
set -e
cd ${0:A:h}
swift build -c release

NAME="On-call Critical"
APP="build/$NAME.app"
VERSION=1.0
BUILD=$(git rev-list --count HEAD 2>/dev/null || print 1)

rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/OncallCritical "$APP/Contents/MacOS/"

# Icon: Icon/icon-1024.png (from Icon/make-icon.swift) → AppIcon.icns.
ICONSET=build/AppIcon.iconset
mkdir -p $ICONSET
for s in 16 32 128 256 512; do
  sips -z $s $s Icon/icon-1024.png --out $ICONSET/icon_${s}x${s}.png >/dev/null
  sips -z $((s*2)) $((s*2)) Icon/icon-1024.png --out $ICONSET/icon_${s}x${s}@2x.png >/dev/null
done
iconutil -c icns $ICONSET -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf $ICONSET

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>ai.drivetrain.oncall-critical</string>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>CFBundleExecutable</key><string>OncallCritical</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>LSUIElement</key><true/>
  <key>NSHumanReadableCopyright</key><string>Drivetrain · on-call tooling</string>
  <key>NSAppleEventsUsageDescription</key><string>Opens a Ghostty tab for a ticket's Claude session.</string>
</dict>
</plist>
EOF
codesign --force --sign - "$APP"
print "built $APP ($VERSION, build $BUILD)"

if [[ $1 == --install ]]; then
  pkill -x OncallCritical || true
  mkdir -p ~/Applications
  rm -rf ~/Applications/OncallCritical.app "$HOME/Applications/$NAME.app"   # old name too
  cp -R "$APP" ~/Applications/
  touch "$HOME/Applications/$NAME.app"   # nudge Finder/Dock to pick up the icon
  open "$HOME/Applications/$NAME.app"
  print "installed ~/Applications/$NAME.app"
fi
