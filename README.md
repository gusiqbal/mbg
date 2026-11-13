# Mac Bin Gone (MBG)

Interactive CLI to find and clean junk on macOS (caches, logs, build artefacts, simulators, Docker leftovers).

```bash
npm i -g mac-bin-gone   # or: npx mac-bin-gone
mbg            # interactive menu:
               #  - clean known junk (caches, logs, Xcode, Docker, gradle, AVD)
               #  - largest folders in home, drill down into any folder
               #  - stale node_modules / build dirs (>30 days) under a project root
mbg scan       # read-only table
mbg clean all  # non-interactive, asks y/N per item
```

Keys: `↑/↓` (or `j/k`) move, `space` ticks an item, `a` ticks all, `enter` runs or opens, `b`/`←` goes back, `q` returns to the main menu. Bash 3.2 compatible, no dependencies. `test/tui.sh` drives the menus with `expect` against a throwaway HOME.

Every deletion asks for confirmation. On start it warns when OneDrive logs exceed 1GB. Items are listed in `ITEMS` inside the script: `key|path(s) for size|clean command`.

## Mac app

`app/` is a SwiftUI app over the same script. It reads items, sizes and commands from `mbg items`, and a test fails when its item names and the script disagree.

```bash
./app/build.sh                      # builds app/build/Mac Bin Gone.app
open "app/build/Mac Bin Gone.app"
cd app && swift test                # runs the model against a throwaway HOME
```

Tabs: Clean up (grouped, with a confirmation that can show the exact commands), Large folders, Old builds (moves to the Trash), and Activity (the heaviest apps, plus running dev servers, containers, simulators and emulators, each with a stop button). It also sits in the menu bar. Building needs macOS 13 or later and Xcode's Swift toolchain.
