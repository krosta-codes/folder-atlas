#!/bin/sh
set -eu
cd "$(dirname "$0")"
swiftc Scan.swift tests/Check.swift -o check
./check
app="Folder Atlas.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" .build
swiftc -O ../app-icons/main.swift Glyph.swift -o .build/render
.build/render .build/AppIcon.iconset
iconutil -c icns .build/AppIcon.iconset -o "$app/Contents/Resources/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIconFile</key><string>AppIcon.icns</string>
<key>CFBundleExecutable</key><string>FolderAtlas</string>
<key>CFBundleIdentifier</key><string>local.folderatlas</string>
<key>CFBundleName</key><string>Folder Atlas</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.2</string>
<key>CFBundleVersion</key><string>2</string>
</dict></plist>
PLIST
swiftc -O Scan.swift StorageMap.swift App.swift -o "$app/Contents/MacOS/FolderAtlas"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
