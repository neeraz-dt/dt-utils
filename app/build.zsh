#!/bin/zsh
# Build OncallCritical.app (SwiftPM + a hand-made bundle, ad-hoc signed; no Xcode needed).
#   ./build.zsh            build into app/build/
#   ./build.zsh --install  also copy to ~/Applications and relaunch
set -e
cd ${0:A:h}
swift build -c release
APP=build/OncallCritical.app
rm -rf $APP
mkdir -p $APP/Contents/MacOS
cp .build/release/OncallCritical $APP/Contents/MacOS/
cat > $APP/Contents/Info.plist <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>ai.drivetrain.oncall-critical</string>
  <key>CFBundleName</key><string>On-call Critical</string>
  <key>CFBundleExecutable</key><string>OncallCritical</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Opens a Ghostty tab for a ticket's Claude session.</string>
</dict>
</plist>
EOF
codesign --force --sign - $APP
print "built $APP"
if [[ $1 == --install ]]; then
  pkill -x OncallCritical || true
  mkdir -p ~/Applications
  rm -rf ~/Applications/OncallCritical.app
  cp -R $APP ~/Applications/
  open ~/Applications/OncallCritical.app
  print "installed ~/Applications/OncallCritical.app"
fi
