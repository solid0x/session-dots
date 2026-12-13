#!/bin/sh
# Builds SessionDots.app into the plugin data dir and (re)starts it.
# Usage: build-app.sh <plugin root> <data dir>   (holds <data dir>/build.lock)
set -eu
root=$1
data=$2
# On failure, leave a mark for ensure-app.sh to report at the next session.
trap 'status=$?
[ "$status" -eq 0 ] || : > "$data/build.failed"
rmdir "$data/build.lock" 2>/dev/null' EXIT
rm -f "$data/build.failed"

tmp="$data/build.tmp"
rm -rf "$tmp"
mkdir -p "$tmp/SessionDots.app/Contents/MacOS"
sum=$(md5 -q "$root/SessionDots.swift")
swiftc -O -swift-version 5 "$root/SessionDots.swift" -o "$tmp/SessionDots.app/Contents/MacOS/session-dots"
cat > "$tmp/SessionDots.app/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.session-dots</string>
  <key>CFBundleName</key><string>Session Dots</string>
  <key>CFBundleExecutable</key><string>session-dots</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF

pkill -x session-dots || true  # replace an older running build
rm -rf "$data/SessionDots.app"
mv "$tmp/SessionDots.app" "$data/SessionDots.app"
rmdir "$tmp"
echo "$sum" > "$data/source.md5"
open -g "$data/SessionDots.app"
echo "built and started $(date)"
