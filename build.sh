#!/bin/bash
# Builds "WARP 猫猫.app" (Apple Silicon + Intel), then runs its unit tests.
set -euo pipefail
cd "$(dirname "$0")"
VERSION=$(sed -n 's/.*static let version = "\(.*\)".*/\1/p' Sources/Core.swift)
NAME="WARP 猫猫"
APP="build/$NAME.app"
bash fetch-deps.sh
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources" build/module-cache
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -module-cache-path "$PWD/build/module-cache" -target "$arch-apple-macos13" \
    Sources/*.swift -o "build/WarpCat-$arch"
done
lipo -create build/WarpCat-arm64 build/WarpCat-x86_64 -output "$APP/Contents/MacOS/WarpCat"
cp build/helpers/usque build/helpers/sing-box "$APP/Contents/Helpers/"
cp LICENSE USQUE-LICENSE.txt build/helpers/SING-BOX-LICENSE.txt THIRD-PARTY.txt README.md AppIcon.png "$APP/Contents/Resources/"

# App icon from AppIcon.png
rm -rf build/AppIcon.iconset; mkdir -p build/AppIcon.iconset
for s in 16 32 128 256 512; do
  sips -z "$s" "$s" AppIcon.png --out "build/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) AppIcon.png --out "build/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.github.warp-cat</string>
<key>CFBundleName</key><string>$NAME</string>
<key>CFBundleDisplayName</key><string>$NAME</string>
<key>CFBundleExecutable</key><string>WarpCat</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force -s - "$APP/Contents/Helpers/usque"
codesign --force -s - "$APP/Contents/Helpers/sing-box"
codesign --force -s - "$APP"
codesign --verify --deep --strict "$APP"
echo "Built $APP ($VERSION)"
"$APP/Contents/MacOS/WarpCat" --self-test
