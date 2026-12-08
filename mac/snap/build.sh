#!/bin/sh
# Copyright (c) 2026 The syndactyl authors
# SPDX-License-Identifier: Apache-2.0
#
# Build syndactyl-snap.app next to this script (macOS 14 or later, Xcode or its command-line tools). Signed ad hoc
# unless SIGN_IDENTITY names a code-signing identity: with an ad-hoc signature macOS asks for Accessibility permission
# again after every rebuild; with a stable identity it does not.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
app="$here/syndactyl-snap.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
swiftc -O -o "$app/Contents/MacOS/syndactyl-snap" "$here/main.swift" "$here/inventory.swift" "$here/index.swift" "$here/ocr.swift" "$here/hid.swift"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key><string>org.syndactyl.snap</string>
	<key>CFBundleName</key><string>syndactyl snap</string>
	<key>CFBundleExecutable</key><string>syndactyl-snap</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>0.1</string>
	<key>LSUIElement</key><true/>
	<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict>
</plist>
PLIST
codesign --force --sign "${SIGN_IDENTITY:--}" --identifier org.syndactyl.snap "$app"
echo "built $app"
