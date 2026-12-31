# Mac Bin Gone (MBG)

Interactive CLI to find and clean junk on macOS (caches, logs, build artefacts, simulators, Docker leftovers).

```bash
npm i -g mac-bin-gone   # or: npx mac-bin-gone; needs Rust (https://rustup.rs), builds on first run
mbg            # interactive menu:
               #  - clean known junk (caches, logs, Xcode, Docker, gradle, AVD)
               #  - largest folders in home, drill down into any folder
               #  - stale node_modules / build dirs (>30 days) under a project root
mbg scan       # read-only table
mbg clean all  # non-interactive, asks y/N per item
mbg rm PATH    # deletes for good without asking, like rm -rf but on several cores
```

Keys: `↑/↓` (or `j/k`) move, `space` ticks an item, `a` ticks all, `enter` runs or opens, `b`/`←` goes back, `q` returns to the main menu.

Every deletion asks for confirmation. On start it warns when OneDrive logs exceed 1GB. Items are listed in `ITEMS` in `src/main.rs`: key, paths, and how to clean them.

## How it is built

A Rust binary with one dependency (`libc`). `./mbg` is a launcher that builds it when it is missing or older than the source. Folders are read with `getattrlistbulk` and deleted by 6 threads, or read by 16 for the whole home folder; sizes match `du -xsk`. The home folder is measured once with everything inside it, so opening a folder in the list does not read the disk again.

| 12-core Mac, busy with other work | bash + `du` / `rm` | Rust |
|---|---|---|
| Sizes of all items (about 900,000 files) | 38 s | 7 s |
| Largest folders in home (about 2.8 million items) | 115 s | 15 to 23 s, first rows at once |
| Opening a folder in that list | a new scan | at once |
| Stale build dirs | 38 s | 6 to 10 s |
| Deleting 75,000 files | 7 s | 2 s |

```bash
cargo test        # sizes against du, deletion in temporary folders
./test/tui.sh     # drives the menus with expect against a throwaway HOME
```

## Mac app

`app/` is a SwiftUI app over the same binary, which it carries inside. It reads items, sizes and commands from `mbg items`, folders from `mbg tree` and processes from `mbg procs`, and a test fails when its item names and the tool disagree.

```bash
./app/build.sh                      # builds app/build/Mac Bin Gone.app
open "app/build/Mac Bin Gone.app"
cargo build --release && cd app && swift test   # runs the model against a throwaway HOME
```

Tabs:

- Clean up: grouped, with a confirmation that can show the exact commands.
- Large folders: a folder tree with size on disk, file size, number of files and folders, and last change; the 1,000 largest files; file types; and a map of the home folder where the area of a block is its size. Items under 1 MB are added up in one line per folder. This tab only looks, it deletes nothing.
- Old builds: moves to the Trash.
- Activity: processes by app with CPU, memory, disk and network, and End task; graphs of the last 60 seconds for the whole Mac; and running dev servers, containers, simulators and emulators, each with a stop button. CPU is a share of all cores together. macOS does not give disk use for processes of other users.

It also sits in the menu bar. Building needs macOS 13 or later and Xcode's Swift toolchain.
