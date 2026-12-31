# Mac Bin Gone (MBG)

Finds what fills up a developer's Mac and removes it: build caches, simulators, Docker leftovers, old `node_modules` and large files. It also shows what is running and slowing the Mac down. There is a Mac app and a command-line tool, and both use the same Rust binary.

![Clean up tab: caches in groups with size and share, and details of the selected line](docs/clean-up.png)

The screenshots use sample data.

## Features

| | Mac app | Command line |
|---|---|---|
| Clean known junk | Clean up tab | `mbg`, `mbg clean` |
| See what takes up the home folder | Large folders tab | `mbg`, `mbg top`, `mbg tree` |
| Remove old build folders | Old builds tab | `mbg`, `mbg old` |
| See and stop what is running | Activity tab, menu bar | `mbg procs`, `mbg stack`, `mbg stop` |

### Clean up

Lists the caches and leftovers MBG knows about, with their size on disk:

- Build caches: Go build cache and modules, Xcode build data, Gradle, npm, Yarn, Homebrew
- Simulators and emulators: iOS simulators Xcode can no longer use, iOS device support, Android emulators, Claude simulator builds
- Docker: build cache and images that no container is using
- App caches and logs: Chrome and Edge, Codex, Claude virtual machines, OneDrive logs, and what else is in `~/Library/Caches`

Tick a line or a whole group. The bar at the bottom shows the ticked space against the whole disk. Select a line to see where it is, the command that removes it and the largest things inside. "Check first" marks what does not come back by itself, such as Android emulators you set up.

Nothing is removed before you confirm, and the confirmation can show every command. What is cleaned here is deleted for good and does not go to the Trash. A result page lists what was freed and what failed. MBG warns when the OneDrive logs pass 1 GB.

### Large folders

![Large folders tab: folder tree, file types and a map of the home folder](docs/large-folders.png)

- A folder tree of your home folder with size on disk, file size, number of files and folders, and last change. Every column sorts.
- A map in which the area of a block is its size and the colour is the kind of file. Point at a block to see what it is, click it to find it in the list.
- File types by total size. Select one to make its files stand out on the map.
- The 1,000 largest files.

Rows appear while the scan is still running. Items under 1 MB are added up in one line per folder. This tab only looks, it deletes nothing.

### Old builds

![Old builds tab: build folders grouped by when they last changed](docs/old-builds.png)

Finds `node_modules`, `.next`, `dist`, `build` and `target` folders of 10 MB or more under a folder you choose, and groups them by when they last changed: more than 90 days ago, 30 to 90, 7 to 30, and the last 7 days. The ticked ones move to the Trash, so you can put them back until you empty it.

### Activity

![Activity tab: processes by app with CPU, memory, disk and network](docs/activity.png)

- Processes: every app with its processes, and its CPU, memory, disk and network use. Darker cells use more. Search by name or process ID, and end an app or a process that is yours. The line under the title says whether the Mac is out of memory, overloaded, low on disk space or fine.
- Performance: graphs of the last 60 seconds for CPU, memory, disk, network and GPU.
- Local stack: running dev servers with their port and folder, containers, iOS simulators and Android emulators, each with a Stop button, and one to stop all.

CPU is a share of all cores together. macOS does not give disk use for processes of other users.

### Menu bar

The menu bar icon shows how much can be freed and how much space is left, and opens each tab.

### Keyboard

`↑/↓` selects a line, `←/→` closes and opens a group or folder, and `space` ticks a line (macOS 14 or later). Right-click a line to show it in Finder or copy its path.

## Install the Mac app

Needs macOS 13 or later, [Rust](https://rustup.rs) and Xcode's Swift toolchain.

```bash
git clone https://github.com/gusiqbal/mbg.git && cd mbg
./app/build.sh                      # builds app/build/Mac Bin Gone.app
open "app/build/Mac Bin Gone.app"
```

## Command line

```bash
npm i -g mac-bin-gone   # or: npx mac-bin-gone; needs Rust (https://rustup.rs), builds on first run
```

`mbg` opens a menu with three tools: clean known junk, browse the largest folders in your home folder, and remove build folders that have not changed for 30 days. `↑/↓` (or `j/k`) move, `space` ticks an item, `a` ticks all, `enter` runs or opens, `b`/`←` goes back, `q` returns to the main menu.

| Command | What it does |
|---|---|
| `mbg scan` | Table of known junk, its size and how it is cleaned |
| `mbg clean KEY` or `mbg clean all` | Cleans one or every item, asking for each |
| `mbg top [DIR]` | The 20 largest things in a folder |
| `mbg tree [DIR]` | Everything in a folder, and what is 1 MB or more deeper down |
| `mbg old [ROOT [DAYS]]` | Build folders not changed for `DAYS` (30) |
| `mbg procs [SECONDS]` | Processes with memory, CPU, disk and network use |
| `mbg stack` | Running dev servers, containers, simulators and emulators |
| `mbg stop KIND REF` | Ends one thing that `stack` or `procs` listed |
| `mbg sys` | Swap, memory, load and cores |
| `mbg rm PATH...` | Deletes for good **without asking**, like `rm -rf` but on several cores |

The menu and `mbg clean` ask before each deletion and delete for good. `mbg rm` and `mbg stop` do not ask.

## How it is built

A Rust binary with one dependency (`libc`). `./mbg` is a launcher that builds it when it is missing or older than the source. Folders are read with `getattrlistbulk` and deleted by 6 threads, or read by 16 for the whole home folder; sizes match `du -xsk`. The home folder is measured once with everything inside it, so opening a folder in the list does not read the disk again.

| 12-core Mac, busy with other work | bash + `du` / `rm` | Rust |
|---|---|---|
| Sizes of all items (about 900,000 files) | 38 s | 7 s |
| Largest folders in home (about 2.8 million items) | 115 s | 15 to 23 s, first rows at once |
| Opening a folder in that list | a new scan | at once |
| Stale build dirs | 38 s | 6 to 10 s |
| Deleting 75,000 files | 7 s | 2 s |

The items to clean are listed in `ITEMS` in `src/main.rs`: key, paths, and how to clean them.

`app/` is a SwiftUI app that carries the binary inside. It reads items, sizes and commands from `mbg items`, folders from `mbg tree` and processes from `mbg procs`, and a test fails when its item names and the tool disagree.

```bash
cargo test                                      # sizes against du, deletion in temporary folders
./test/tui.sh                                   # drives the menus with expect against a throwaway HOME
cargo build --release && cd app && swift test   # runs the app's model against a throwaway HOME
./app/icon.sh                                   # only after changing app/AppIcon.svg
```
