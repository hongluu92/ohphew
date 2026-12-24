#!/bin/sh
# Builds "dist/Agent Undo.app". Signed only for this Mac (ad hoc), so it is not ready to be handed out.
set -e
cd "$(dirname "$0")"; swift build -c release 2>&1 | grep -E "error|Complete|complete"
A="dist/Agent Undo.app"; rm -rf "$A"; mkdir -p "$A/Contents/MacOS" "$A/Contents/Resources"; cp AppIcon.icns "$A/Contents/Resources/"; cp .build/release/agent-undo "$A/Contents/MacOS/"
cat > "$A/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.agent-undo.prototype</string>
<key>CFBundleName</key><string>Agent Undo</string>
<key>CFBundleExecutable</key><string>agent-undo</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.2</string>
<key>CFBundleVersion</key><string>2</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>NSDesktopFolderUsageDescription</key><string>To remember how your Desktop looked, so that changes can be undone.</string>
<key>NSDocumentsFolderUsageDescription</key><string>To remember how your Documents looked, so that changes can be undone.</string>
<key>NSDownloadsFolderUsageDescription</key><string>To remember how your Downloads looked, so that changes can be undone.</string>
</dict></plist>
P
codesign --force --sign - "$A" 2>/dev/null; echo "Built $PWD/$A"
