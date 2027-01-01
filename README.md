<p align="center"><img src="docs/icon.png" width="128" alt=""></p>

# Folder Atlas

Class: personal · Mac only · AI: yes · rung 2

**Shows what is eating your Mac's disk as circles you can fly into, and never deletes anything behind your back.**

![Space Map with sample folders](docs/space-map.png)

[![License](https://img.shields.io/badge/license-Apache--2.0-black)](LICENSE) ![Platform](https://img.shields.io/badge/platform-macOS%2015%2B-black) [![Release](https://img.shields.io/github/v/release/krosta-codes/folder-atlas)](https://github.com/krosta-codes/folder-atlas/releases)

## Why this exists

I wanted to click through my disk without waiting. My own first version started a new scan on every single click, which got old fast. Now one scan covers everything, and moving between folders is just a zoom.

## What it does

- Draws your largest folders as circles. One scan, then you zoom in and out without loading.
- Lists the 100 largest files, wherever they hide.
- Suggests old caches, logs and installers. You review each one, and confirmed files go to the Trash.
- Finds exact duplicates and similar photos. You pick what goes to the Trash, and at least one file of every group always stays.
- Shows which apps have sensitive permissions and resets a single one after you confirm.
- Flushes DNS, rebuilds the Spotlight or Mail index and thins local snapshots, each only when you ask.
- Updates one Homebrew app at a time, and opens the right updater for every other app.
- Switches login and background programs off and on again. Their files stay where they are.
- Removes cookies and history for the sites you pick in Chrome, Dia, Edge, Brave, Arc, Vivaldi, Chromium and Firefox, with a backup for 7 days.
- Shows your open tabs in Chrome or Dia through a small extension, finds duplicates and long unused ones, and closes or suspends the ones you pick.
- Lists who sends you the most mail in Apple Mail, helps you unsubscribe and moves the mails of chosen senders to Trash.
- Turns the displays black and can lock keys and clicks for up to two minutes while you clean. Cmd+Esc stops it.
- Sits in the menu bar with free space, CPU, memory, battery and network. A click on a card shows details and the apps that use the most.
- Moves smoothly and then rests: no animation runs while the window is idle, and one switch turns them off.
- Tests your connection speed when you ask.
- Shows chip, disk and battery temperatures and the battery of connected devices, where macOS provides them.
- Runs without an account, telemetry or AI. A model for the assistant is optional.

## Install

| You need | Why |
|---|---|
| macOS 15 or newer | the interface uses newer SwiftUI features |
| Xcode or its Command Line Tools (`xcode-select --install`) | compiles the app on your Mac |

There is no ready-made download, you build it yourself:

```
git clone https://github.com/krosta-codes/folder-atlas.git "$HOME/Projects/apps/FolderAtlas"
cd "$HOME/Projects/apps/FolderAtlas" && ATLAS_RELEASE_REPO=krosta-codes/folder-atlas sh build.sh
ditto "Folder Atlas.app" "/Applications/Folder Atlas.app" && open "/Applications/Folder Atlas.app"
```

The build runs the test suite on temporary files first. macOS may ask for access to folders such as Documents or Downloads during a scan. If you decline, those folders are counted as unreadable.

## Use it

1. Open **Space Map** and click **Scan My Mac**. Click a circle to open the folder, Back or Command-[ to return.
2. Click the folder icon in the menu bar for the dashboard. Closing the window or pressing Command-Q keeps the icon there.
3. Quit completely with the power button in the dashboard or Option-Command-Q.

<img src="docs/menu-bar.png" width="320" alt="Menu bar dashboard with sample values">

Every tool is described in the [reference](docs/reference.md).

## Updates

Built with the command above, the app asks GitHub once a day whether there is a newer release and links to it. To update, quit the app, run `git pull` in the folder and repeat the build and copy steps. Turn the check off under Settings, Updates, or with `defaults write local.folderatlas updateCheck -bool false`.

## Settings

Open them from the sidebar or with Command-comma.

| Setting | Default | What it does |
|---|---|---|
| Show sizes as | File sizes | File sizes, or the space they take on disk |
| Show resource monitor in menu bar | on | Keeps the app running in the menu bar |
| Open at login | off | Starts with only the menu bar icon |
| Automation | off | Scheduled scans, low storage warnings and a reminder to clean the screen |
| `AI_PROVIDER` | `none` | Optional model for the assistant, see [.env.example](.env.example) |

## Account

None needed. Settings shows "On this Mac", and the app keeps its settings for your macOS user.

## Privacy

| What | Where it goes | Turn it off |
|---|---|---|
| Scan results and file names | stay in memory on your Mac | quit the app |
| App permissions | read from macOS on your Mac when you open Protection, never sent | remove Full Disk Access |
| Activity history (dates, counts, sizes) | stays on your Mac | Activity, Keep summaries |
| Update check | a request to GitHub | Settings, Updates |
| Speed test | data to and from Apple's servers for about 30 seconds, only when you start it | do not run it |
| App update lookups | the app's own publisher, only when you ask | do not run it |
| Browser cookies and history | site names and counts are read on your Mac when you press Show sites, never cookie names, values, addresses or titles. Backups stay in `~/Library/Application Support/Folder Atlas/Browser Backups` for 7 days | do not press it; delete the folder |
| Browser tabs | titles and addresses go from the extension to the app on your Mac while the Browser Care page is open and you clicked the button in the browser. They stay in memory | do not add the extension |
| Mail senders | sender names, addresses, dates and sizes are read from the header lines of downloaded mail on your Mac when you press List senders, along with the names of your mail accounts and which mails Apple Mail still lists. They stay in memory | do not press it |
| Unsubscribe requests | one request to the server named in the question, or a page or mail that you open yourself. It tells the sender that your address is in use | do not press it |
| Homebrew app list | read on your Mac; Refresh list contacts GitHub and Homebrew's servers, an update downloads from the app's vendor | do not press them |
| Update logs and startup changes | stay on your Mac, in `~/Library/Logs/Folder Atlas` and the app's settings | delete the logs |
| Assistant questions and summary sizes | your chosen provider, only if you set one | `AI_PROVIDER=none` |

## Known quirks

- The sizes will not add up to what macOS says. APFS shares blocks between files, and some folders are off limits.
- The Space Map draws the 14 largest items per folder. The rest is counted below the map.
- The map lives in memory, so quitting the app means one new scan.
- The app is signed only for your own Mac. After a rebuild, macOS may ask for folder access again.
- Menu bar managers can hide the icon, especially when the app is not in `/Applications`.
- Temperatures come from an undocumented macOS interface and may disappear after a system update. The sensor names are known from Apple M4. On other Macs the rows can be missing.
- Battery levels of Bluetooth devices appear only if macOS reports them, and many headphones do not.
- Removing browser history here does not remove synced history from your account, and it can come back.
- Firefox support is built from its published source and has been tested with generated files only.
- The Protection page checks signatures and can run ClamAV if you installed it. It is not an antivirus.

---

Built by [Jurek Krosta](https://jurekkrosta.com) ("AI Slop - aber richtig").
Licensed under Apache-2.0, see [LICENSE](LICENSE) and [NOTICE](NOTICE).
The name "Folder Atlas" and the Krosta brand are not covered by the license, see [TRADEMARK.md](TRADEMARK.md).
Need this built for your shop or team? [Contact](https://jurekkrosta.com).
