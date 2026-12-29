#!/bin/bash
# Drives the menus with expect against a throwaway HOME, so nothing real is scanned or deleted.
set -eu
R=$(cd "$(dirname "$0")/.." && pwd)
cargo build --release --quiet --manifest-path "$R/Cargo.toml"   # with the real HOME: cargo keeps its files there
MBG=$R/mbg
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
H=$T/home
mkdir -p "$H/Library/Logs/OneDrive" "$H/Library/Application Support/Claude/vm_bundles" \
  "$H/proj/app/node_modules" "$H/proj/app2/dist" "$H/big/inner"
echo log > "$H/Library/Logs/OneDrive/x.log"
echo img > "$H/Library/Application Support/Claude/vm_bundles/keep.img"
mkfile 12m "$H/proj/app/node_modules/f"; mkfile 11m "$H/proj/app2/dist/f"; mkfile 20m "$H/big/inner/f"
touch -t 202001010000 "$H/proj/app/node_modules" "$H/proj/app2/dist"

run() {  # run ROWS : one expect session at that terminal height
expect -f - -- "$H" "$MBG" "$1" <<'EOF'
set timeout 20
lassign $argv H MBG rows
set stty_init "rows $rows cols 120"
proc fail {m} { puts "\nFAIL: $m"; exit 1 }
set down "\033\[B"; set right "\033\[C"
spawn env HOME=$H TERM=xterm-256color $MBG
expect "Mac Bin Gone" {} timeout {fail banner}
if {$rows < 20} {
  send "\r"; expect "1-7 of 18" {} timeout {fail list}
  for {set i 0} {$i < 7} {incr i} { send $down }
  expect "2-8 of 18" {} timeout {fail scroll}
  send "b"; expect "Mac Bin Gone" {} timeout {fail back}
  send "q"; expect eof; exit 0
}
# clean list: right arrow must not run; tick onedrive-logs (index 7) only
send "\r"; expect "<- largest" {} timeout {fail list}
send $right; sleep 0.3
for {set i 0} {$i < 7} {incr i} { send $down }
send " "; sleep 0.2; send "\r"
expect "jalankan?" {} timeout {fail confirm}
send "y\r"; expect "done" {} timeout {fail done}
expect "lanjut"; send "\r"
expect "<- largest" {} timeout {fail relist}
send "q"; expect "Mac Bin Gone" {} timeout {fail q-to-main}
# largest: open, drill into the first folder, back up, q to main
send $down; send "\r"; expect "largest in $H" {} timeout {fail largest}
send "\r"; expect -re "largest in $H/\[a-z]+" {} timeout {fail drill}
send "b"; expect -ex "largest in $H\033\[0m" {} timeout {fail up}
send "q"; expect "Mac Bin Gone" {} timeout {fail largest-q}
# stale: tick only the first (node_modules), confirm y; dist must not be asked
send $down; send $down; send "\r"; expect "project root" {} timeout {fail root}
send "$H/proj\r"; expect "app2/dist" {} timeout {fail stale-list}
expect -ex "\033\[2m" {} timeout {fail "stale footer lost its dim colour (a local shadows D)"}
send " "; sleep 0.2; send "\r"
expect "rm -rf" {} timeout {fail stale-confirm}
send "y\r"; expect "done" {} timeout {fail stale-done}
expect "rm -rf" {fail "asked for an unticked dir"} "kembali" {} timeout {fail stale-end}
send "\r"; expect "Mac Bin Gone" {} timeout {fail back-main}
send "q"; expect eof
EOF
}

for r in 40 12; do run $r > "$T/out" || { tail -1 "$T/out"; exit 1; }; done
gone() { [ ! -e "$H/$1" ] || { echo "FAIL: $1 should be deleted"; exit 1; }; }
kept() { [ -e "$H/$1" ] || { echo "FAIL: $1 should be kept"; exit 1; }; }
gone "Library/Logs/OneDrive/x.log"; kept "Library/Application Support/Claude/vm_bundles/keep.img"
gone "proj/app/node_modules"; kept "proj/app2/dist"; kept "big/inner/f"
HOME=$H "$MBG" scan | grep -q $'\e' && { echo "FAIL: escape codes in scan output"; exit 1; }
echo PASS
