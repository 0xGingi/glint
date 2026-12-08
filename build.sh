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
# Sign with a real identity when there is one: macOS keys Screen Recording/Camera/etc. permissions to the
# signature, and an ad-hoc signature changes on every build (so permissions "stop working" after a rebuild).
# Override with SIGN_IDENTITY="..." ; falls back to ad-hoc. SIGN_TIMESTAMP=1 adds the secure timestamp notarization needs.
identity="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | grep -oE '"Developer ID Application: [^"]+"' | head -1 | tr -d '"')}"
identity="${identity:-$(security find-identity -v -p codesigning 2>/dev/null | grep -oE '"Apple Development: [^"]+"' | head -1 | tr -d '"')}"
if [ -n "$identity" ]; then
  ents=$(mktemp)
  cat > "$ents" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.device.camera</key><true/>
  <key>com.apple.security.device.audio-input</key><true/>
</dict></plist>
EOF
  codesign --force --options runtime --entitlements "$ents" $( [ -n "${SIGN_TIMESTAMP:-}" ] && echo --timestamp || echo --timestamp=none ) --sign "$identity" "$app"
  rm -f "$ents"
  echo "Signed with: $identity"
else
  codesign --force --sign - "$app"
  echo "Ad-hoc signed (no signing identity found): macOS permissions reset on every rebuild"
fi
echo "Built $app"
if [ "${1:-}" = --install ]; then
  rm -rf /Applications/Glint.app && cp -R "$app" /Applications/ && echo "Installed to /Applications/Glint.app"
fi
