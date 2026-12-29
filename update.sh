#!/bin/sh
# Local builds only. Rebuild reviewed source without fetching or executing a remote branch.
set -eu
cd "$(dirname "$0")"
if pgrep -x FolderAtlas >/dev/null; then
    echo "Quit Folder Atlas after your scans finish, then run this script again." >&2
    exit 1
fi
sh build.sh
if [ "${1:-}" = --installed ]; then
    target="/Applications/Folder Atlas.app"
    test ! -L "$target"
    test -O "$target"
    test "$(plutil -extract CFBundleIdentifier raw "$target/Contents/Info.plist")" = local.folderatlas
    stage=$(mktemp -d /Applications/.atlas-update.XXXXXXXX)
    ditto "Folder Atlas.app" "$stage/Folder Atlas.app"
    codesign --verify --strict "$stage/Folder Atlas.app"
    mv "$target" "$stage/previous.app"
    if ! mv "$stage/Folder Atlas.app" "$target"; then
        mv "$stage/previous.app" "$target"
        exit 1
    fi
    echo "Previous build saved at $stage/previous.app"
    # Keep only the backup just made. Remove a folder only if it is ours and holds nothing but an old Folder Atlas.
    for old in /Applications/.atlas-update.????????; do
        [ "$old" != "$stage" ] && [ -d "$old" ] && [ ! -L "$old" ] && [ -O "$old" ] || continue
        [ "$(ls -A "$old")" = previous.app ] && [ ! -L "$old/previous.app" ] || continue
        [ "$(plutil -extract CFBundleIdentifier raw "$old/previous.app/Contents/Info.plist" 2>/dev/null)" = local.folderatlas ] || continue
        rm -rf "$old" || echo "Could not remove old backup $old" >&2
    done
    open "$target"
else
    open "Folder Atlas.app"
fi
