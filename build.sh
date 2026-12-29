#!/bin/sh
set -eu
cd "$(dirname "$0")"
swiftc Scan.swift tests/Check.swift -o check
./check
mkdir -p .build
swiftc -O -parse-as-library -module-name InterfaceStudio -emit-library -static -emit-module \
    -emit-module-path .build/InterfaceStudio.swiftmodule Packages/InterfaceStudio/Sources/InterfaceStudio/*.swift \
    -o .build/libInterfaceStudio.a
swiftc Packages/InterfaceStudio/Sources/InterfaceStudio/*.swift tests/StudioCheck.swift -o .build/StudioCheck
.build/StudioCheck
for unit in Presence Discovery Developer Platform NativeAccount Version Rule Duplicate Trash Review Records Health Monitor Visual Applications Protection Cloud Targeted Guide Releases Library; do
    case "$unit" in
      Discovery) sources="Scan.swift Rules.swift FileRequest.swift" ;;
      Presence) sources=Presence.swift ;;
      Developer) sources="Scan.swift Developer.swift" ;;
      Platform) sources="Version.swift PlatformKit.swift" ;;
      NativeAccount) sources=NativeAccount.swift ;;
      Records) sources="Scan.swift Rules.swift SafeTrash.swift Duplicates.swift Review.swift Records.swift" ;;
      Health|Monitor) sources="Health.swift Monitor.swift" ;;
      Visual) sources="Scan.swift Rules.swift Visual.swift" ;;
      Applications) sources=Applications.swift ;;
      Protection) sources=Protection.swift ;;
      Cloud) sources=Cloud.swift ;;
      Targeted) sources="Scan.swift Targeted.swift" ;;
      Guide) sources=Guide.swift ;;
      Releases) sources="Version.swift Releases.swift" ;;
      Library) sources="Scan.swift Cloud.swift Targeted.swift LibraryReview.swift" ;;
      Version) sources=Version.swift ;;
      Rule) sources=Rules.swift ;;
      Duplicate) sources=Duplicates.swift ;;
      Trash) sources="Rules.swift SafeTrash.swift" ;;
      Review) sources="Scan.swift Rules.swift SafeTrash.swift Duplicates.swift Review.swift" ;;
    esac
    swiftc -I .build -L .build -lInterfaceStudio -D HEALTH_TEST $sources "tests/${unit}Check.swift" -o ".build/${unit}Check"
    ".build/${unit}Check"
done
version=$(cat VERSION)
printf '%s\n' "$version" | grep -Eq '^(0|[1-9][0-9]*)[.](0|[1-9][0-9]*)[.](0|[1-9][0-9]*)$' || exit 1
[ "$(printf '%s' "$version" | wc -l)" -eq 0 ] || exit 1
app="Folder Atlas.app"
# Spotlight skips folders ending in .noindex, so the build copy does not show up next to the installed app.
if [ ! -e "$app" ] && [ ! -L "$app" ]; then ln -s "app.noindex/$app" "$app"; fi
[ ! -L "$app" ] || mkdir -p "app.noindex/$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" .build
# Glyph.swift is drawn by the app-icons kit. Without that sibling folder the committed icon is used.
if [ -f ../app-icons/main.swift ]; then
    swiftc -O ../app-icons/main.swift Glyph.swift -o .build/render
    .build/render .build/AppIcon.iconset
    iconutil -c icns .build/AppIcon.iconset -o AppIcon.icns
fi
cp AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>CFBundleIconFile</key><string>AppIcon.icns</string>
<key>CFBundleExecutable</key><string>FolderAtlas</string>
<key>CFBundleIdentifier</key><string>local.folderatlas</string>
<key>CFBundleName</key><string>Folder Atlas</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$version</string>
</dict></plist>
PLIST
cat prompts/storage.md > "$app/Contents/Resources/storage.md"
if [ -n "${ATLAS_RELEASE_REPO:-}" ]; then
    printf '%s' "$ATLAS_RELEASE_REPO" | grep -Eq '^krosta-codes/[A-Za-z0-9][A-Za-z0-9_.-]*$' || exit 1
    plutil -insert AtlasReleaseRepo -string "$ATLAS_RELEASE_REPO" "$app/Contents/Info.plist"
fi
if [ -n "${ATLAS_KROSTA_PUBLIC_CLIENT_ID:-}" ]; then
    plutil -insert KrostaPublicClientID -string "$ATLAS_KROSTA_PUBLIC_CLIENT_ID" "$app/Contents/Info.plist"
fi
swiftc -I .build -L .build -lInterfaceStudio -O Presence.swift LocalUpdate.swift FileRequest.swift Automation.swift Discovery.swift Developer.swift PlatformKit.swift NativeAccount.swift Scan.swift Rules.swift SafeTrash.swift Duplicates.swift Review.swift ReviewPane.swift StorageMap.swift AtlasStyle.swift ScanView.swift Preferences.swift Version.swift Tools.swift Applications.swift Records.swift Visual.swift SpaceMap.swift Health.swift Monitor.swift LibraryReview.swift Protection.swift Guide.swift Targeted.swift Releases.swift Cloud.swift App.swift -o "$app/Contents/MacOS/FolderAtlas"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
