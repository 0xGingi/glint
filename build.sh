#!/bin/sh
# Builds Glint.app into ./build. Usage: ./build.sh [--install]  (--install copies it to /Applications)
set -eu
cd "$(dirname "$0")"
swift build -c release
app=build/Glint.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$(swift build -c release --show-bin-path)/Glint" "$app/Contents/MacOS/Glint"
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Glint</string>
  <key>CFBundleIdentifier</key><string>app.glint.Glint</string>
  <key>CFBundleExecutable</key><string>Glint</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION:-0.2.0}</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Glint records your microphone during screen recordings when you turn it on.</string>
  <key>NSCameraUsageDescription</key><string>Glint shows your webcam in screen recordings when you turn it on.</string>
</dict></plist>
EOF
# Ad-hoc signature. macOS ties the Screen Recording permission to it, so after a rebuild you may need to re-enable Glint there.
codesign --force --sign - "$app"
echo "Built $app"
if [ "${1:-}" = --install ]; then
  rm -rf /Applications/Glint.app && cp -R "$app" /Applications/ && echo "Installed to /Applications/Glint.app"
fi
