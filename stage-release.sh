#!/bin/sh
# Use a clean build with the intended repository already embedded. Never publishes.
set -eu
cd "$(dirname "$0")"
: "${DEVELOPER_ID_APPLICATION:?Set DEVELOPER_ID_APPLICATION to a Keychain signing identity}"
app="Folder Atlas.app"
version=$(cat VERSION)
plist="$app/Contents/Info.plist"
test "$(plutil -extract CFBundleShortVersionString raw "$plist")" = "$version"
plutil -extract AtlasReleaseRepo raw "$plist" | grep -Eq '^krosta-codes/[A-Za-z0-9][A-Za-z0-9_.-]*$'
mkdir -p .build
stage=$(mktemp -d .build/release.XXXXXXXX)
ditto "$app" "$stage/$app"
cd "$stage"
codesign --force --timestamp --options runtime --identifier local.folderatlas.browsercare --sign "$DEVELOPER_ID_APPLICATION" "$app/Contents/Helpers/BrowserCareHost"
cat > app.entitlements <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>com.apple.security.automation.apple-events</key><true/></dict></plist>
PLIST
codesign --force --timestamp --options runtime --entitlements app.entitlements --sign "$DEVELOPER_ID_APPLICATION" "$app"
codesign --verify --deep --strict "$app"
ditto -c -k --keepParent "$app" "submission.zip"
printf '%s\n' "Staged locally at $stage/submission.zip. Not yet notarized. Submit separately and staple the ticket to the staged app before distribution."
