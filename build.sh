#!/bin/sh
# Builds the legionctl command and "Legion Control.app".
set -e
cd "$(dirname "$0")"
lib=ThirdParty/mac-dynamic-lighting
tmp=$(mktemp -d) && trap 'rm -rf "$tmp"' EXIT
clang -O2 -target arm64-apple-macos15.0 -c $lib/usb_control.c -o "$tmp/usb.o"
shared="DDC.swift Settings.swift RearLight.swift $lib/LampArrayReports.swift -import-objc-header $lib/usb_control.h $tmp/usb.o"
swiftc -O -target arm64-apple-macos15.0 $shared main.swift -o .legionctl.new &
cli=$!
app=".build/Legion Control.app"
rm -rf .build && mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp AppIcon.icns "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Legion Control</string>
<key>CFBundleIdentifier</key><string>local.legion-control</string>
<key>CFBundleExecutable</key><string>LegionControl</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
P
swiftc -O -parse-as-library -target arm64-apple-macos15.0 $shared Ambilight.swift Models.swift Keys.swift App.swift -o "$app/Contents/MacOS/LegionControl"
wait $cli
codesign --force -s - "$app"
mv -f .legionctl.new legionctl
rm -rf "Legion Control.app" && mv "$app" . && rmdir .build
