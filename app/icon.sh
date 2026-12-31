#!/bin/bash
# Renders AppIcon.svg into AppIcon.icns. Run it after changing the SVG; build.sh only copies the result.
set -eu
cd "$(dirname "$0")"
SET="$(mktemp -d)/AppIcon.iconset"
mkdir "$SET"
for s in 16 32 128 256 512; do
  sips -s format png -z $s $s AppIcon.svg --out "$SET/icon_${s}x$s.png" >/dev/null
  sips -s format png -z $((s * 2)) $((s * 2)) AppIcon.svg --out "$SET/icon_${s}x$s@2x.png" >/dev/null
done
iconutil -c icns "$SET" -o AppIcon.icns
