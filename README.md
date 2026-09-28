# Mac Bin Gone (MBG)

Interactive CLI to find and clean junk on macOS (caches, logs, build artefacts, simulators, Docker leftovers).

```bash
ln -s "$PWD/mbg" ~/bin/mbg
mbg            # interactive menu
mbg scan       # read-only table
mbg clean all  # non-interactive, asks y/N per item
```

Every deletion asks for confirmation. Items are listed in `ITEMS` inside the script: `key|path(s) for size|clean command`.
