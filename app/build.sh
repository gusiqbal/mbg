#!/bin/bash
# Builds "Mac Bin Gone.app" into app/build/, with the mbg tool inside it.
set -eu
cd "$(dirname "$0")"
cargo build --release --manifest-path ../Cargo.toml
swift build -c release
APP="build/Mac Bin Gone.app/Contents"
rm -rf build
mkdir -p "$APP/MacOS" "$APP/Resources"
cp .build/release/MBG "$APP/MacOS/MBG"
cp ../target/release/mbg AppIcon.icns "$APP/Resources/"
cat > "$APP/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Mac Bin Gone</string>
  <key>CFBundleIdentifier</key><string>io.github.gusiqbal.mbg</string>
  <key>CFBundleExecutable</key><string>MBG</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.2.0</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
EOF
codesign --force --sign - "build/Mac Bin Gone.app"
echo "built: $PWD/build/Mac Bin Gone.app"
