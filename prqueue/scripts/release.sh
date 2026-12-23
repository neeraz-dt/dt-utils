#!/bin/zsh
# Publishes the version in App/Info.plist: builds the app, uploads it as GitHub release prqueue-v<version>,
# plus a .dmg for people without Homebrew; then points Casks/prqueue.rb at it and pushes that, so `brew upgrade` and the app's Update item see it.
# Bump CFBundleShortVersionString (and CFBundleVersion) first. Usage: scripts/release.sh "what changed"
set -euo pipefail
cd "${0:A:h}/.."
plist() { /usr/libexec/PlistBuddy -c "Print $1" App/Info.plist }
v=$(plist CFBundleShortVersionString); repo=$(plist PRQReleasesRepo)
[[ $(git rev-parse --abbrev-ref HEAD) == main ]] || { echo "Release from main"; exit 1 }
git diff --quiet HEAD || { echo "Commit your changes first"; exit 1 }
git push origin main   # first: the tag below must point at this commit, and a rejected push should stop us before anything is public
scripts/make-app.sh --no-install
zip="dist/PRQueue-$v.zip"
rm -f "$zip"
ditto -c -k --keepParent "dist/PR Queue.app" "$zip"
dmg=$(scripts/make-dmg.sh)
gh release create "prqueue-v$v" "$dmg" "$zip" -R "$repo" --title "PR Queue $v" --notes "${1:-}" --target "$(git rev-parse HEAD)"
cask=../Casks/prqueue.rb
sed -i '' -e "s/^  version \".*\"/  version \"$v\"/" \
          -e "s/^  sha256 \".*\"/  sha256 \"$(shasum -a 256 "$zip" | cut -d' ' -f1)\"/" "$cask"
git commit -m "PR Queue: cask $v" -- "$cask"
git push origin main
echo "Released PR Queue $v"
