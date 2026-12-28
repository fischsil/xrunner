#!/bin/bash
# Usage: scripts/build-app.sh [debug|release]
set -euo pipefail
cd "$(dirname "$0")/.."

configuration=${1:-release}
version=$(sed -n 's/^public let version = "\(.*\)"$/\1/p' Sources/XRunnerCore/GitHub.swift)
swift build -c "$configuration"
products=$(swift build -c "$configuration" --show-bin-path)

app=build/XRunner.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
cp "$products/XRunnerApp" "$app/Contents/MacOS/XRunner"
cp "$products/xrunner" "$app/Contents/Helpers/xrunner"
cp assets/AppIcon.icns "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>XRunner</string>
  <key>CFBundleIdentifier</key><string>io.github.fischsil.xrunner</string>
  <key>CFBundleName</key><string>xrunner</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF

identity=${CODESIGN_IDENTITY:--}
timestamp=--timestamp
[ "$identity" != - ] || timestamp=--timestamp=none
codesign --force --options runtime "$timestamp" --sign "$identity" "$app/Contents/Helpers/xrunner"
codesign --force --options runtime "$timestamp" --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
echo "$PWD/$app"
