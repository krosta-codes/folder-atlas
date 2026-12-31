#!/bin/sh
set -eu
cd "$(dirname "$0")"
fail() { echo "build.sh: $*" >&2; exit 1; }
jobs=${ATLAS_JOBS:-3}
case $jobs in *[!0-9]*|0*) fail "ATLAS_JOBS must be a positive integer" ;; esac
# Every tests/*.swift is a test and names its sources on line 1: // sources: A.swift B.swift
names=
for test in tests/*.swift; do
    name=${test#tests/}
    name=${name%.swift}
    case $name in *[!A-Za-z0-9_]*) fail "unsafe test file name: $test" ;; esac
    sources=$(sed -n '1s|^// sources: ||p' "$test")
    case $sources in *[!A-Za-z0-9_./*\ -]*) fail "unsafe sources line in $test" ;; esac
    set -- $sources
    [ $# -gt 0 ] || fail "$test has no '// sources:' line"
    for source; do
        [ -f "$source" ] || fail "$test names a missing file: $source"
    done
    names="$names $name"
done
mkdir -p .build
swiftc -O -parse-as-library -module-name InterfaceStudio -emit-library -static -emit-module \
    -emit-module-path .build/InterfaceStudio.swiftmodule Packages/InterfaceStudio/Sources/InterfaceStudio/*.swift \
    -o .build/libInterfaceStudio.a
for name in $names; do rm -f ".build/$name.log" ".build/$name.ok"; done
# Up to $jobs tests compile and run at once. Each writes its own log, printed afterwards in order.
# Check builds without the library, StudioCheck compiles the package sources itself.
printf '%s\n' $names | xargs -n 1 -P "$jobs" sh -c '
    exec > ".build/$1.log" 2>&1
    case $1 in
      Check|StudioCheck) flags= ;;
      *) flags="-I .build -L .build -lInterfaceStudio -D HEALTH_TEST" ;;
    esac
    sources=$(sed -n "1s|^// sources: ||p" "tests/$1.swift")
    swiftc $flags $sources "tests/$1.swift" -o ".build/$1" && ".build/$1" && : > ".build/$1.ok"
    exit 0
' sh || :
failed=
for name in $names; do
    [ ! -f ".build/$name.log" ] || cat ".build/$name.log"
    [ -f ".build/$name.ok" ] || failed="$failed tests/$name.swift"
done
[ -z "$failed" ] || fail "failed tests:$failed"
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
<key>NSAppleEventsUsageDescription</key><string>Folder Atlas asks Apple Mail to move the mails you selected to Trash.</string>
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
# The app is every root Swift file except the icon glyph. Subfolders are never included.
set --
for source in *.swift; do
    [ "$source" = Glyph.swift ] || set -- "$@" "$source"
done
swiftc -I .build -L .build -lInterfaceStudio -O "$@" -o "$app/Contents/MacOS/FolderAtlas"
# The helper Chrome starts for Browser Care, and the extension to load. Its tests stay out of the app.
mkdir -p "$app/Contents/Helpers" "$app/Contents/Resources/browser-care"
swiftc -O BrowserCareLink.swift host/main.swift -o "$app/Contents/Helpers/BrowserCareHost"
cp -R browser-care/manifest.json browser-care/protocol.js browser-care/service-worker.js browser-care/icons "$app/Contents/Resources/browser-care/"
# Signing identity: ATLAS_SIGN_IDENTITY, else the first line of the ignored .sign-identity, else ad hoc.
identity=${ATLAS_SIGN_IDENTITY-}
if [ -z "${ATLAS_SIGN_IDENTITY+set}" ] && [ -f .sign-identity ]; then
    read -r identity < .sign-identity || :
fi
# codesign repeats the identity in its errors, so its output is not shown.
codesign --force --sign "${identity:--}" --identifier local.folderatlas.browsercare "$app/Contents/Helpers/BrowserCareHost" >/dev/null 2>&1 || fail "signing the helper failed, check ATLAS_SIGN_IDENTITY or .sign-identity"
codesign --force --sign "${identity:--}" "$app" >/dev/null 2>&1 || fail "signing failed, check ATLAS_SIGN_IDENTITY or .sign-identity"
codesign --verify --strict "$app"
