#!/bin/sh
# Build a universal Switchboard.app (Apple Silicon + Intel) and zip it for a
# GitHub release.
#   macos/release.sh [out-dir]      default out dir: macos/dist
# Needs only the Xcode Command Line Tools. The app is ad-hoc signed (not
# notarized): on first open macOS asks you to allow it, see macos/README.md.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${1:-"$here/dist"}
case $out in /*) ;; *) out="$PWD/$out" ;; esac   # relative to where you ran it
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$here/Switchboard/Info.plist")

cd "$here/Switchboard"
swift build -c release --triple arm64-apple-macosx15.0
swift build -c release --triple x86_64-apple-macosx15.0

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
stage="$tmp/Switchboard.app"
mkdir -p "$stage/Contents/MacOS" "$stage/Contents/Resources"
lipo -create -output "$stage/Contents/MacOS/Switchboard" \
    .build/arm64-apple-macosx/release/Switchboard .build/x86_64-apple-macosx/release/Switchboard
cp Info.plist "$stage/Contents/Info.plist"
cp Resources/AppIcon.icns "$stage/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$stage"

mkdir -p "$out"
zip="$out/Switchboard-$version.zip"
rm -f "$zip"
ditto -c -k --keepParent "$stage" "$zip"
lipo -info "$stage/Contents/MacOS/Switchboard"
shasum -a 256 "$zip"
