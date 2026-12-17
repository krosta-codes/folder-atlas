# Folder Atlas
Class: personal · Mac only · AI: yes · rung 1

Select Scan My Mac to measure accessible startup disk files, or use Choose Folder for a narrower scope. Open a colored segment to explore it or select Largest files to see the top 100 regular files recursively. Click a file to reveal it in Finder. Filter names applies to the current list. Totals and the map cover the full scan.

## Scan scope

The startup scan reads file metadata, respects macOS access controls and skips mounted drives, virtual device paths, virtual memory files and the alternate APFS data view. Unreadable entries are reported. The animation shows activity while the file count and byte total come from traversal. Stop cancels work without moving anything. Scans begin on demand.

Without a custom folder, Cleanup checks user caches, logs and Downloads. Duplicates compares eligible local files across Desktop, Documents, Downloads, Pictures, Movies and Music after explicit activation. Missing or inaccessible locations may be skipped.

## Smart Scan and tools

Smart Scan combines storage and cleanup. Duplicate comparison requires opting in for each run. Activity can retain up to 100 summaries without file paths. Space Map explores large folders. Similar Photos compares local images in a chosen folder and offers Finder review.

Applications lists apps and possible leftovers. Confirmed removal moves an eligible app bundle to Trash and leaves its data intact. Update checks cover selected publishers and link to the App Store. Performance includes a menu bar monitor, startup item review and optional Quick Look cache refresh. Protection checks signatures and can run a separately installed ClamAV scanner on demand.

Browser Privacy, Mail Attachments and AI Models provide inventory and limited single-file Trash actions. Review carefully. Cloud Storage can request removal of a downloaded iCloud copy after checking sync status. The cloud original stays in iCloud.

The assistant works offline by default. AI_PROVIDER optionally selects a model. See .env.example for variable names. Supply settings through the launch environment. A configured external provider receives your question and summary counts and sizes. Avoid including private details.

## Navigation

The sidebar includes Overview, Largest files, Cleanup and Duplicates. Your review results and ignored items stay available when switching tabs within the same scan. Choosing a different folder or rescanning starts a fresh review. The sidebar also offers direct access to Caches, Logs and Downloads. Tab animations switch off when Reduce Motion or Low Power Mode is active.

## Review tools

Cleanup starts with a metadata scan when you click Find Candidates. Shortcuts open Caches, Logs and Downloads. Review flags temporary files unchanged for 14 days in temporary or cache folders, cache files and logs unchanged for 30 days, and installers or disk images directly in Downloads unchanged for 60 days. Age alone cannot tell you whether a file is still needed. Reveal opens Finder. Ignore saves a hash of the path until reset. Review opens the path and reason for a single item. Only Move to Trash asks macOS to move it. Use Finder to put it back. A changed file should fail validation. A rename at the instant of the system move remains possible because the Trash API takes a path.

Duplicates runs when you choose Compare Files or explicitly include it in a Smart Scan. It groups eligible local files by size, uses streaming SHA-256 and compares matching files byte for byte. It offers Finder inspection only. Both reviews exclude known cloud locations, protected paths, empty files, symbolic links, hard-linked files and files owned by other users. Custom sync folders can escape name-based filtering. Avoid selecting synced folders. Review a specific local folder within your home directory. Selecting the entire home folder for review is unsupported. Counts reflect eligible entries and excluded paths, including entire skipped subtrees. Inaccessible or changing files may be omitted.

## Settings

Open Settings from the sidebar or press Command-comma. General saves the storage size mode and reduced animations. Privacy can hide folder names during scanning and opens macOS Privacy & Security. Restore Default Preferences resets these controls and automatic checks. It leaves files and system permissions alone.

## Account

On this Mac uses the current macOS user. No network account is required. Preferences are stored per user. Scan results are kept in memory.

## Updates

The local build reads VERSION from ~/Projects/apps/FolderAtlas and compares it with the installed version. Check for Updates is in the app menu and the Updates panel. Automatic checks start after 30 seconds, skip active scans and run daily. Turn them off in Settings or run `defaults write local.folderatlas updateCheck -bool false`. A manual check still works. A build with ATLAS_RELEASE_REPO set to a supported krosta-codes repository can also check GitHub for a newer stable release and open it for review. Installation and restart remain manual. To rebuild after reviewing newer local source, quit the app and run `./update.sh` from this checkout.

## Where it runs

Local macOS with Swift and the sibling app-icons renderer. No server, login, telemetry or persistent scan database. The build is ad hoc signed for local use.

## Run locally

Run `sh build.sh` from this folder to execute the temporary-fixture tests, render the icon, compile and verify the app. Launch with `open "Folder Atlas.app"`. No environment variables required.

## Reading the numbers

Logical sizes count regular file lengths. Allocated sizes estimate filesystem blocks. Shared APFS blocks can contribute to several files. Neither number predicts recoverable space. Each scan counts a hard-linked file once, attributed to the first path visited in sorted depth-first order. Opening a subfolder starts a new scan with a fresh count. Other volumes, repeated directories, symbolic links, special files and inaccessible entries are skipped. Directory metadata is excluded. Scan results can change while files are being written.

## Credit

Built by Jurek Krosta. See LICENSE, NOTICE and TRADEMARK.md.
