#!/bin/sh
# Builds "dist/Agent Undo.app". Signed only for this Mac (ad hoc), so it is not ready to be handed out.
set -e
cd "$(dirname "$0")/.."
swift build -c release 2>&1 | grep -E "error|Complete|complete"
A="dist/Agent Undo.app"; rm -rf "$A"; mkdir -p "$A/Contents/MacOS" "$A/Contents/Resources"; cp Resources/AppIcon.icns "$A/Contents/Resources/"; cp .build/release/agent-undo "$A/Contents/MacOS/"
cp Resources/Info.plist "$A/Contents/"
codesign --force --sign - "$A" 2>/dev/null; echo "Built $PWD/$A"
