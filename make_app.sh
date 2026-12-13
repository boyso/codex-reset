#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
mkdir -p dist
output="$(mktemp -d "$PWD/dist/build.XXXXXXXX")/CodexReset RDZ.app"
mkdir -p "$output/Contents/MacOS" "$output/Contents/Resources"
cp .build/release/CodexReset "$output/Contents/MacOS/"
cp Resources/Info.plist "$output/Contents/"
cp Resources/AppIcon.icns "$output/Contents/Resources/"
cp LICENSE "$output/Contents/Resources/"
plutil -lint "$output/Contents/Info.plist"
codesign --sign - --options runtime "$output"
codesign --verify --strict --verbose "$output"
printf '%s\n' "$output"
