#!/bin/bash
# Builds 声轨.app (a native SwiftUI front end that starts the musicdl backend as a helper process).
#
#   ./build.sh              build dist/声轨.app
#   ./build.sh --install    … and copy it to ~/Applications
#   ./build.sh --icon       … and redraw the icon first
#
# Needs the Command Line Tools (swift, iconutil, codesign) and the musicdl checkout this folder
# lives in (its .venv is the Python the app runs the backend with).
set -euo pipefail
cd "$(dirname "$0")"
HERE="$(pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
APP_NAME="声轨"
BUNDLE_ID="local.soundtrack.mac"
VERSION="1.0"
CONFIGURATION="${CONFIGURATION:-release}"
BUILD_DIR=".build/$CONFIGURATION"
INSTALL=0
REDRAW_ICON=0
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
    --icon) REDRAW_ICON=1 ;;
  esac
done

echo "▸ swift build -c $CONFIGURATION"
swift build -c "$CONFIGURATION"

# The backend the app starts at runtime: absolute paths into this checkout.
VENV_PYTHON="$REPO/.venv/bin/python"
[ -x "$VENV_PYTHON" ] || VENV_PYTHON="$REPO/venv/bin/python"
[ -x "$VENV_PYTHON" ] || VENV_PYTHON="$(command -v python3)"
cat > "$BUILD_DIR/backend.json" <<EOF
{"python": "$VENV_PYTHON", "backend": "$REPO/examples/claudeai-modern-web-music-player/app.py", "library": "$REPO/musicdl_outputs", "downloads": "$REPO/examples/claudeai-modern-web-music-player/downloads"}
EOF

if [ "$REDRAW_ICON" = 1 ] || [ ! -f Resources/AppIcon.icns ]; then
  echo "▸ icon"
  ICONSET="$(mktemp -d)/AppIcon.iconset"
  mkdir -p "$ICONSET"
  swift tools/make-icon.swift "$ICONSET/icon_512x512@2x.png"
  for size in 16 32 128 256 512; do
    sips -z $size $size "$ICONSET/icon_512x512@2x.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z $double $double "$ICONSET/icon_512x512@2x.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o Resources/AppIcon.icns
fi

APP="dist/$APP_NAME.app"
echo "▸ bundle $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD_DIR/Soundtrack" "$APP/Contents/MacOS/Soundtrack"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp "$BUILD_DIR/backend.json" "$APP/Contents/Resources/backend.json"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleExecutable</key><string>Soundtrack</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.music</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSSupportsAutomaticTermination</key><true/>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key><true/>
  </dict>
</dict>
</plist>
EOF
codesign --force --sign - --timestamp=none "$APP"

if [ "$INSTALL" = 1 ]; then
  echo "▸ install to ~/Applications"
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/$APP_NAME.app"
  cp -R "$APP" "$HOME/Applications/$APP_NAME.app"
fi
echo "✓ $APP"
