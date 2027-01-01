# Folder Atlas reference

Details on every tool. Start with the [README](../README.md).

Select Scan My Mac to measure accessible startup disk files, or use Choose Folder for a narrower scope. Open a colored segment to explore it or select Largest files to see the top 100 regular files recursively. Click a file to reveal it in Finder. Filter names applies to the current list. Totals and the map cover the full scan.

## Scan scope

The startup scan reads file metadata, respects macOS access controls and skips mounted drives, virtual device paths, virtual memory files and the alternate APFS data view. Unreadable entries are reported. The animation shows activity while the file count and byte total come from traversal. Stop cancels work without moving anything. Scans begin on demand.

Without a custom folder, Cleanup checks user caches, logs and Downloads. Duplicates compares eligible local files across Desktop, Documents, Downloads, Pictures, Movies and Music after explicit activation. Missing or inaccessible locations may be skipped.

## Smart Scan and tools

Smart Scan combines storage and cleanup. Duplicate comparison requires opting in for each run. Activity can retain up to 100 summaries without file paths. Space Map uses one scan for all levels: open circles, go back or jump along the path without scanning again. Folders under 10 MB are measured when opened. The map stays in memory until you rescan or quit. Similar Photos compares local images in a chosen folder. Select photos yourself or keep only the newest or oldest of each group, then confirm the move to Trash. Large files can be limited to those not opened or changed for a year.

Applications lists apps and possible leftovers. Confirmed removal moves the app to Trash. For eligible signed apps, you can separately choose exact bundle identifier matches in caches, logs, saved state and preferences. Removing preferences can reset settings. Documents and Application Support stay in place. The Updates tab has three lists: outdated Homebrew apps, apps with a supported publisher feed, and all others. Update checks ask before contacting eligible publisher feeds. Performance includes a menu bar monitor, login and background items and an optional Quick Look cache refresh. Protection checks signatures and can run a separately installed ClamAV scanner on demand.

Homebrew apps are updated one at a time after you confirm. Folder Atlas reads the list Homebrew already has. Refresh list runs `brew update`, which contacts GitHub and Homebrew's servers and also updates Homebrew itself. An update downloads from the app's vendor. Casks that need a password or run their own scripts are only shown, with the reason and the Terminal command. Afterwards the installed version is read again, and only that decides whether the update worked. An update keeps running if you quit Folder Atlas and is picked up at the next start. Logs are in `~/Library/Logs/Folder Atlas`, the note about a running update is `~/Library/Application Support/Folder Atlas/brew-job.json`.

Login & background items lists the launch agents of your account and of all users, and the system services. Switching one off uses `launchctl disable` and stops it. Its property list is never edited or deleted. System services ask for an administrator password. The last 20 changes are kept in the app's settings so that Undo works after a restart. Parts of macOS, Folder Atlas itself, unreadable files and duplicate names have no switch, and the reason is shown. Apps under Open at Login can only be changed in System Settings.

Performance also has three maintenance actions. Each explains its side effect and asks first. Flushing the DNS cache, rebuilding the Spotlight index and thinning local Time Machine snapshots need an administrator password, which macOS asks for and Folder Atlas never sees. Folder Atlas does not rebuild Mail's index; use Mailbox > Rebuild in Mail. If a dated index backup exists in `~/Library/Mail/FolderAtlas Index Backups`, Performance lists it with Restore, which works only while Mail is closed and keeps the index in use as a new backup. Backups stay until you remove them.

Protection lists which apps macOS has on record for Accessibility, Full Disk Access, Input Monitoring, Screen Recording, Camera, Microphone and Automation. Reading the lists needs Full Disk Access and never changes them. Reset runs `tccutil` for one app and one permission after you confirm, then reads the list again. Entries without a valid bundle identifier link to System Settings instead. An unknown list format is shown as not readable.

Browser Privacy has a second tab, Cookies and history. Show sites reads site names and counts from Chrome, Dia, Edge, Brave, Arc, Vivaldi, Chromium and Firefox. Pick cookies or history per site, then confirm. The browser must be closed. The file is backed up before the change and checked afterwards, and the backup goes back if a check fails. A file with an unknown layout is left alone. The downloads list, bookmarks, passwords, caches and site storage stay. Synced history is not removed from your account. Backups stay for 7 days and are deleted when you next open the tab after that. Restore puts the whole file back. Safari manages its data itself.

Browser Care shows the open tabs of Google Chrome or Dia. It starts with your default browser, and you can switch at the top of the page. Connect writes one file, `local.folderatlas.browsercare.json`, to the `NativeMessagingHosts` folder of that browser. Then load the extension: open `chrome://extensions`, turn on Developer mode, press Load unpacked and choose the folder that Show extension folder opens. A click on its toolbar button connects, but only while the Browser Care page is open. Leaving the page, hiding the app or quitting ends the connection and drops the list. Nothing polls in the background.

The extension can read tab titles, addresses and states and can close or suspend tabs. It has no access to page content, and private windows never appear. Close and Suspend ask first. Right before each action the extension checks that the tab still shows the listed address, otherwise it leaves the tab alone. Unknown dates never count as unused. Chrome offers memory and CPU per tab only in its Dev channel, so the page shows the browser's total. If you set up both browsers, click the button in the one chosen on the page. The app and its helper check each other's user and code signature. A program that already runs as your user could start the helper and pose as the extension. It would get only list requests and could show a false list. Disconnect removes the file, and you remove the extension in the browser.

Email Cleanup lists the senders of the mail that Apple Mail has downloaded to this Mac. List senders reads only header lines and needs Full Disk Access. Your own mail and mails that are only in Trash are left out. The size counts mail files, not attachments that Mail stores separately.

Unsubscribe uses the address the sender put into the mail. One request is sent only when the mail offers one-click unsubscribe over https and its header reports a valid signature for it. Your Mac cannot verify that signature itself. Otherwise the page opens in your browser, or a mail is prepared for you to send. Redirects are not followed, and senders seen only in Junk are never contacted. An accepted request is no proof that the mail stops.

Move to Trash asks Apple Mail to move every copy of the chosen senders' mails, also from Archive and other folders. macOS asks once whether Folder Atlas may control Mail. Each mail is checked by its Message-ID right before the move. Accounts that do not move deleted mail to Trash, or that empty it when Mail quits, are refused. Your provider may erase old Trash by itself. Only mails that Mail shows in Trash afterwards count as moved.

Browser Privacy, Mail Attachments and AI Models provide inventory and limited single-file Trash actions. Review carefully. Cloud Storage can request removal of a downloaded iCloud copy after checking sync status. The cloud original stays in iCloud.

The assistant works offline by default. AI_PROVIDER optionally selects a model. See [.env.example](../.env.example) for variable names. Supply settings through the launch environment. A configured external provider receives your question and summary counts and sizes. Avoid including private details.

## Dock and menu bar

Open Folder Atlas from Applications. The folder and gear icon opens a dashboard. The storage ring shows used capacity. CPU history, active memory, battery, network traffic, available protection checks and recent activity have their own cards. Click the disk, CPU, memory, battery or network card for a detail panel inside the dashboard. The panels list the apps that use the most memory or processor time, measured only while the panel is open, and can quit one after you confirm. The network panel has a speed test. It runs macOS `networkQuality` against Apple's servers for about 30 seconds, only when you start it, and ends when the panel closes. Protection and Activity open their page in the main window. Clean screen opens Screen Cleaning. The shield describes available checks and makes no live malware assessment. The Smart Scan shortcut opens the scan page. Use the bell for storage alerts and the gear for settings. The Dock icon shows only while a window is open. Closing the window, Command-Q and Quit in the Dock keep the menu bar icon running. To exit, use the power button in the dashboard or Option-Command-Q. To hide the menu bar icon, turn off Show resource monitor in menu bar under Settings, General. This preference is on by default. The disk, battery and CPU panels show a temperature when macOS provides one. The chip temperature is the hottest sensor on the chip, which also holds the graphics cores. The battery panel lists connected devices that report a level. Both are read once when a panel opens or refreshes. A missing value hides its row. The dashboard opens at the right edge of the screen.

Open at login in Settings, General is off by default. When macOS starts the app at login, only the menu bar icon appears, without a window or Dock icon.

## Developer mode

Press Option-Command-I or use Settings, General, Inspect Interface. Point at an outlined element and click to inspect it. Option-Command-P selects another element. Use the crosshair to switch between picking and normal navigation. Move the panel to the other side if it covers a target. To pick a menu card, enable picking first, then open the menu bar dashboard. The main window hosts the inspector.

Style previews text on editable labels, scale, position, padding, opacity, backdrop and corner radius. Save style keeps an override on this Mac. Revert cancels the draft. Reset removes the selected override. Use Note to add comments or AI instructions. Copy AI brief in Review includes unresolved feedback and saved visual changes with their Swift source locations. No content is sent automatically. Developer storage remains a separate disk tool.

The menu dashboard slides in from the right as one finished panel. Reduce Motion, the app's animation preference and Low Power Mode disable the entrance.

See [Interface Studio](../Packages/InterfaceStudio/README.md) for SwiftUI and AppKit integration.

## Automation and discovery

Automation is off by default. Opt in to daily or weekly startup disk metadata scans, completion notifications and low storage warnings. Checks run while the app runs, including with the menu bar enabled. Scheduled scans respect Low Power Mode. Activity plots logical disk totals. Session caches reuse sorted directory listings and hashes. Each child is checked again. Matching hashes still require byte comparison.

Find Files accepts requests such as “videos over 500 MB older than 90 days” or “files named mix”. Results cover the top 100 accessible local matches across the six personal folders listed above. Use Find files locally in Assistant to reuse text without contacting a model. Ask can send text to a configured provider.

Developer measures common tool stores. Review old Xcode caches, preview Homebrew cleanup, inspect Docker usage or confirm offline npm cache verification. Verification can remove unreferenced cache data. Docker volumes and derived data have no automatic removal. Cloud Storage ranks downloaded files per provider and opens Finder for provider controls. Protection supports opt-in daily definition updates with installed and configured FreshClam.

## Screen Cleaning

Screen Cleaning turns every display black for 30 seconds, one minute or two minutes. With Accessibility access it also blocks keys, clicks and scrolling. Without it, or while another app uses secure keyboard entry, only the displays go black and the page says so. Cmd+Esc stops it. It also ends when the time is up, the Mac sleeps, the screen locks, a display changes or Folder Atlas quits. If another app turns on secure keyboard entry during a session, for example a browser loading a page with a password field, the screen stays black for up to about two seconds of it and then the session ends. Clicks stay blocked in that time, keys may not. The lock belongs to the running app, so it is gone if the app crashes or is force quit. Some trackpad gestures, the power button and Touch ID are not blocked. The menu bar entry opens the page and starts nothing. An optional weekly or monthly reminder is delivered by macOS.

## Navigation

The sidebar includes Overview, Largest files, Cleanup and Duplicates. Your review results and ignored items stay available when switching tabs within the same scan. Choosing a different folder or rescanning starts a fresh review. The sidebar also offers direct access to Caches, Logs and Downloads. Pages build up from top to bottom, numbers roll, rings fill and finished jobs throw a few sparks. Every animation ends by itself, only a running scan keeps its circle turning. Reduce Motion, the animation switch in Settings and Low Power Mode turn movement off.

## Review tools

Cleanup starts with a metadata scan when you click Find Candidates. Shortcuts open Caches, Logs and Downloads. Review flags temporary files unchanged for 14 days in temporary or cache folders, cache files and logs unchanged for 30 days, and installers or disk images directly in Downloads unchanged for 60 days. Age alone cannot tell you whether a file is still needed. Reveal opens Finder. Ignore saves a hash of the path until reset. Review opens the path and reason for a single item. You may also explicitly select up to 100 files, review the list and confirm the batch. Stopping does not undo completed moves. Check the receipt for partial failures. Activity learns category preferences from completed moves and ignores while enabled. Clear history resets these preferences. Use Finder to put it back. A changed file should fail validation. A rename at the instant of the system move remains possible because the Trash API takes a path.

Duplicates runs when you choose Compare Files or explicitly include it in a Smart Scan. It groups eligible local files by size, uses streaming SHA-256 and compares matching files byte for byte. Nothing is selected for you. Select single files, or all but the newest or oldest of each group, then confirm the move to Trash. At least one copy of each group always stays, and every file is compared with that copy again right before it moves. APFS clones share storage, so the space you get back can be smaller than shown. Both reviews exclude known cloud locations, protected paths, empty files, symbolic links and files owned by other users. Cleanup also excludes hard-linked files; Duplicates lists them, but they cannot be selected. Custom sync folders can escape name-based filtering. Avoid selecting synced folders. Review a specific local folder within your home directory. Selecting the entire home folder for review is unsupported. Counts reflect eligible entries and excluded paths, including entire skipped subtrees. Inaccessible or changing files may be omitted.

## Settings

Open Settings from the sidebar or press Command-comma. General saves the storage size mode and reduced animations. Privacy can hide folder names during scanning and opens macOS Privacy & Security. Restore Default Preferences resets these controls and automatic checks. It leaves files and system permissions alone.

## Account

On this Mac, a page in Settings, uses the current macOS user. No network account is required. Preferences are stored per user. Scan results are kept in memory. An optional build with ATLAS_KROSTA_PUBLIC_CLIENT_ID requires a registered native public client, local.folderatlas:/oauth/callback and the folder-atlas or folder-atlas-admin group. Sign-in uses the system browser and PKCE. The identity session lasts at most one hour in memory. No account sync.

## Updates

The local build reads VERSION from ~/Projects/apps/FolderAtlas and compares it with the installed version. Check for Updates is in the app menu and the Updates panel. Automatic checks start after 30 seconds, skip active scans and run daily. Turn them off in Settings or run `defaults write local.folderatlas updateCheck -bool false`. A manual check still works. A build with ATLAS_RELEASE_REPO set to a supported krosta-codes repository can also check GitHub for a newer stable release and open it for review. A newer local checkout offers a confirmed rebuild and restart. Distributed builds can verify and install a manually downloaded newer notarized app from the same developer, keeping a backup. Reopen after installing. To rebuild after reviewing newer local source, quit the app and run `./update.sh` from this checkout. `./update.sh --installed` replaces the copy in /Applications and keeps only the newest previous version, in a hidden `/Applications/.atlas-update.*` folder.

## Distribution

A release build requires an explicit ATLAS_RELEASE_REPO. Set DEVELOPER_ID_APPLICATION to a Keychain signing identity and run sh stage-release.sh. Submit submission.zip for notarization separately. After approval run sh finish-release.sh with the printed staging directory. Review the ZIP and SHA-256 before publication. Neither script publishes.

## Where it runs

Local macOS with Swift. The icon is redrawn when the sibling app-icons renderer exists, otherwise the committed AppIcon.icns is used. No server, login, telemetry or persistent scan database. The build is ad hoc signed for local use.

## Run locally

Run `sh build.sh` from this folder to execute the temporary-fixture tests, render the icon, compile and verify the app. Launch with `open "Folder Atlas.app"`. No environment variables required.

## Reading the numbers

Logical sizes count regular file lengths. Allocated sizes estimate filesystem blocks. Shared APFS blocks can contribute to several files. Neither number predicts recoverable space. Each scan counts a hard-linked file once, attributed to the first path visited in sorted depth-first order. Opening a subfolder in the Overview starts a new scan with a fresh count. The Space Map keeps the counts of its one scan. Other volumes, repeated directories, symbolic links, special files and inaccessible entries are skipped. Directory metadata is excluded. Scan results can change while files are being written.

## Credit

Built by Jurek Krosta. See [LICENSE](../LICENSE), [NOTICE](../NOTICE) and [TRADEMARK.md](../TRADEMARK.md).
