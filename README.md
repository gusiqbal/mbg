# Mac Bin Gone (MBG)

Interactive CLI to find and clean junk on macOS (caches, logs, build artefacts, simulators, Docker leftovers).

```bash
ln -s "$PWD/mbg" ~/bin/mbg
mbg            # interactive menu:
               #  1) clean known junk (caches, logs, Xcode, Docker, gradle, AVD)
               #  2) largest folders in home, drill down by number
               #  3) stale node_modules / build dirs (>30 days) under a project root
mbg scan       # read-only table
mbg clean all  # non-interactive, asks y/N per item
```

Every deletion asks for confirmation. On start it warns when OneDrive logs exceed 1GB. Items are listed in `ITEMS` inside the script: `key|path(s) for size|clean command`.
