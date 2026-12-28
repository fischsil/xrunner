#!/bin/bash
# Usage: scripts/build-dmg.sh
# CODESIGN_IDENTITY signs with a Developer ID. NOTARY_PROFILE, a profile from
# `notarytool store-credentials`, also notarizes the app and the disk image.
# NOTARY_KEYCHAIN is the keychain of that profile, if it is not the default one.
set -euo pipefail
cd "$(dirname "$0")/.."

scripts/build-app.sh release
app=build/XRunner.app
version=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$app/Contents/Info.plist")
dmg="build/XRunner-$version-arm64.dmg"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

notarize() {
  xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" \
    ${NOTARY_KEYCHAIN:+--keychain "$NOTARY_KEYCHAIN"} --wait
  xcrun stapler staple "$2"
  xcrun stapler validate "$2"
}

if [ -n "${NOTARY_PROFILE:-}" ]; then
  ditto -c -k --keepParent "$app" "$work/app.zip"
  notarize "$work/app.zip" "$app"
  spctl --assess --type execute --verbose "$app"
fi

mkdir "$work/image"
ditto "$app" "$work/image/XRunner.app"
ln -s /Applications "$work/image/Applications"
rm -f "$dmg"
hdiutil create -volname XRunner -srcfolder "$work/image" -format UDZO "$dmg"

if [ -n "${CODESIGN_IDENTITY:-}" ]; then
  codesign --force --timestamp --sign "$CODESIGN_IDENTITY" "$dmg"
fi
if [ -n "${NOTARY_PROFILE:-}" ]; then
  notarize "$dmg" "$dmg"
  spctl --assess --type open --context context:primary-signature --verbose "$dmg"
fi
echo "$PWD/$dmg"
