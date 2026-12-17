#!/bin/sh
# Local builds only. Rebuild reviewed source without fetching or executing a remote branch.
set -eu
cd "$(dirname "$0")"
if pgrep -x FolderAtlas >/dev/null; then
    echo "Quit Folder Atlas after your scans finish, then run this script again." >&2
    exit 1
fi
sh build.sh
open "Folder Atlas.app"
