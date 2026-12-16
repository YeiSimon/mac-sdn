#!/bin/sh
# Build MacSDN.app with only the Command Line Tools (no Xcode project needed).
# NETSW_SRC=<dir> picks where tun.sh and the example rules are copied from (default: the netsw checkout).
#   scripts/build.sh            -> dist/MacSDN.app (release, ad-hoc signed)
set -eu
cd "$(dirname "$0")/.."
swift build -c release
BIN="$(swift build -c release --show-bin-path)/MacSDN"
APP=dist/MacSDN.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/MacSDN"

# App icon, drawn by the app itself, then converted with iconutil.
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
"$BIN" --render-icon "$ICONSET/base.png"
for s in 16 32 128 256 512; do
  sips -z $s $s "$ICONSET/base.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) "$ICONSET/base.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
rm "$ICONSET/base.png"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# The Rust netsw backend (built from ../netsw-rs) with tun.sh and example rules.
scripts/bundle-netsw.sh "$APP/Contents/Resources"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>MacSDN</string>
  <key>CFBundleDisplayName</key><string>mac-sdn</string>
  <key>CFBundleIdentifier</key><string>local.mac-sdn.app</string>
  <key>CFBundleExecutable</key><string>MacSDN</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>NSHumanReadableCopyright</key><string>Operator console for netsw</string>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP" >/dev/null
echo "built $PWD/$APP"
