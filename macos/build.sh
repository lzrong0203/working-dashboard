#!/bin/sh
# Build Switchboard.app (menu-bar front end for `wd`) and install it.
#   macos/build.sh [install-dir]      default install dir: ~/Applications
# Needs only the Xcode Command Line Tools. The app is ad-hoc signed, which is
# enough to run it on the machine that built it.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
dest=${1:-"$HOME/Applications"}

cd "$here/Switchboard"
swift build -c release

stage=$(mktemp -d)/Switchboard.app
mkdir -p "$stage/Contents/MacOS"
cp .build/release/Switchboard "$stage/Contents/MacOS/Switchboard"
cp Info.plist "$stage/Contents/Info.plist"
mkdir -p "$stage/Contents/Resources"
cp Resources/AppIcon.icns "$stage/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$stage"

mkdir -p "$dest"
rm -rf "$dest/Switchboard.app"
mv "$stage" "$dest/Switchboard.app"
echo "installed: $dest/Switchboard.app"
