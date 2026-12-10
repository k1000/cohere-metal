#!/bin/bash
# Builds cohere-dictate and wraps it in ~/Applications/CohereDictate.app, so macOS can give it its own
# Microphone and Accessibility permissions. Open it with: open ~/Applications/CohereDictate.app
set -euo pipefail
cd "$(dirname "$0")/.."

# Keep build products on APFS; exFAT's ._* metadata can break SwiftPM resource signing.
build="$HOME/Library/Caches/cohere-metal-build"
swift build --scratch-path "$build" -c release --product cohere-dictate
bin="$(swift build --scratch-path "$build" -c release --show-bin-path)"

app="$HOME/Applications/CohereDictate.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/cohere-dictate" "$app/Contents/MacOS/"
# The Metal kernels; skip the ._* files exFAT leaves next to every file, or codesign rejects the bundle.
rsync -a --exclude '._*' "$bin/cohere-metal_CohereMetal.bundle" "$app/Contents/Resources/"

cat > "$app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>local.cohere-dictate</string>
    <key>CFBundleName</key><string>CohereDictate</string>
    <key>CFBundleExecutable</key><string>cohere-dictate</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>LSUIElement</key><true/>
    <key>NSMicrophoneUsageDescription</key><string>Records your voice while you hold the dictation key.</string>
</dict>
</plist>
EOF

codesign --force --deep --sign - "$app"
echo "Built $app"
