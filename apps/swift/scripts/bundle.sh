#!/bin/sh
# Builds "T3 Code (Swift).app" from the release binary. A bundle gives the app a
# stable identity for notifications, the keychain and the Dock.
set -eu
cd "$(dirname "$0")/.."
swift build -c release --product T3App
APP=".build/T3 Code (Swift).app"
rm -r "$APP" 2>/dev/null || true
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/T3App "$APP/Contents/MacOS/T3App"
# The Dock icon, built from Resources/AppIcon-1024.png at every size macOS asks for.
ICONSET=.build/AppIcon.iconset
rm -r "$ICONSET" 2>/dev/null || true
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
  sips -z $size $size Resources/AppIcon-1024.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  sips -z $((size * 2)) $((size * 2)) Resources/AppIcon-1024.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>codes.t3.swift</string>
  <key>CFBundleName</key><string>T3 Code (Swift)</string>
  <key>CFBundleDisplayName</key><string>T3 Code (Swift)</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>CFBundleExecutable</key><string>T3App</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>T3 Code</string>
      <key>CFBundleURLSchemes</key><array><string>t3code</string></array>
    </dict>
  </array>
  <key>NSScreenCaptureUsageDescription</key><string>T3 Code captures the active window when you use the window capture shortcut.</string>
  <key>NSLocalNetworkUsageDescription</key><string>T3 Code connects to servers on your local network.</string>
</dict>
</plist>
PLIST
# The local server the app starts and supervises (LocalBackend.swift): the
# server bundle, the native packages it loads from beside it (as the desktop
# packaging does), and the Node that runs it. T3_BUNDLE_SERVER=0 skips this;
# the app then looks for Node on the login shell PATH and needs a server entry
# in Settings → Server.
if [ "${T3_BUNDLE_SERVER:-1}" = 1 ]; then
  (cd ../server && vp pack >/dev/null)
  RUNTIME=.build/server-runtime
  mkdir -p "$RUNTIME"
  node scripts/server-runtime-package.ts > "$RUNTIME/package.next.json"
  if ! cmp -s "$RUNTIME/package.next.json" "$RUNTIME/package.json" || [ ! -d "$RUNTIME/node_modules" ]; then
    mv "$RUNTIME/package.next.json" "$RUNTIME/package.json"
    rm -r "$RUNTIME/node_modules" 2>/dev/null || true
    (cd "$RUNTIME" && npm install --omit=dev --no-package-lock --no-audit --no-fund --loglevel=error)
  fi
  SERVER="$APP/Contents/Resources/server"
  mkdir -p "$SERVER"
  rsync -a --exclude '*.map' ../server/dist/ "$SERVER/dist/"
  # The web client, for browsers that reach this server over the network.
  if [ -d ../web/dist ]; then rsync -a ../web/dist/ "$SERVER/dist/client/"; fi
  cp -R "$RUNTIME/node_modules" "$SERVER/node_modules"
  cp "$(node -p process.execPath)" "$SERVER/node"
fi
codesign --force --sign - "$APP" >/dev/null 2>&1
echo "$APP"
