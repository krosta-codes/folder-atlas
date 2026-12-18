#!/bin/sh
# Usage after notarization: sh finish-release.sh .build/release.XXXXXXXX
set -eu
cd "$(dirname "$0")"
case "${1:-}" in
  .build/release.????????) ;;
  *) exit 1 ;;
esac
version=$(cat VERSION)
cd "$1"
app="Folder Atlas.app"
test "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = "$version"
xcrun stapler staple "$app"
xcrun stapler validate "$app"
codesign --verify --deep --strict "$app"
spctl --assess --type execute "$app"
asset="FolderAtlas-$version.zip"
test ! -e "$asset"
ditto -c -k --keepParent "$app" "$asset"
shasum -a 256 "$asset"
