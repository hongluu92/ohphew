#!/bin/sh
# Builds "dist/OhPhew.app". Signed only for this Mac (ad hoc). SWIFT_FLAGS adds options for "swift build".
set -e
cd "$(dirname "$0")/.."
swift build -c release $SWIFT_FLAGS
A="dist/OhPhew.app"; rm -rf "$A"; mkdir -p "$A/Contents/MacOS" "$A/Contents/Resources"
cp Resources/AppIcon.icns "$A/Contents/Resources/"; cp Resources/Info.plist "$A/Contents/"; cp .build/release/ohphew "$A/Contents/MacOS/"
codesign --force --sign - "$A" 2>/dev/null; echo "Built $PWD/$A"
