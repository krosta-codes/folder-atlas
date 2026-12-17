# Folder Atlas
Class: personal · Mac only · AI: no · rung 1

Explore a folder in a native, read-only Mac window. Choose a folder, open a colored segment to explore it, or select Largest files to see the top 100 regular files recursively. Click a file to reveal it in Finder. Filter names applies to the current list. Totals and the map cover the full scan.

## Where it runs

Local macOS with Swift and the sibling app-icons renderer. No server, login, telemetry or persistent scan database. The build is ad hoc signed for local use.

## Run locally

Run `sh build.sh` from this folder to execute the temporary-fixture tests, render the icon, compile and verify the app. Launch with `open "Folder Atlas.app"`. No environment variables required.

## Reading the numbers

Logical sizes count regular file lengths. Allocated sizes estimate filesystem blocks. Shared APFS blocks can contribute to several files. Neither number predicts recoverable space. Each scan counts a hard-linked file once, attributed to the first path visited in sorted depth-first order. Opening a subfolder starts a new scan with a fresh count. Other volumes, repeated directories, symbolic links, special files and inaccessible entries are skipped. Directory metadata is excluded. Scan results can change while files are being written.

## Credit

Built by Jurek Krosta. See LICENSE, NOTICE and TRADEMARK.md.
