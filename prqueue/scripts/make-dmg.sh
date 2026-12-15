#!/bin/zsh
# Packs dist/PR Queue.app into dist/PRQueue-<version>.dmg: open it, drag the app onto Applications. Prints the path.
set -euo pipefail
cd "${0:A:h}/.."
v=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" App/Info.plist)
stage=$(mktemp -d)
ditto "dist/PR Queue.app" "$stage/PR Queue.app"
ln -s /Applications "$stage/Applications"
dmg="dist/PRQueue-$v.dmg"
rm -f "$dmg"
hdiutil create -quiet -volname "PR Queue" -srcfolder "$stage" -fs HFS+ -format UDZO "$dmg"
rm -rf "$stage"
echo "$dmg"
