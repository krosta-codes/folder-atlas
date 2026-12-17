#!/bin/sh
set -eu
cd "$(dirname "$0")"
swiftc Scan.swift Check.swift -o check
./check
app="Folder Atlas.app"
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>FolderAtlas</string>
<key>CFBundleIdentifier</key><string>local.folderatlas</string>
<key>CFBundleName</key><string>Folder Atlas</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>CFBundleVersion</key><string>1</string>
</dict></plist>
PLIST
swiftc -O Scan.swift App.swift -o "$app/Contents/MacOS/FolderAtlas"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
