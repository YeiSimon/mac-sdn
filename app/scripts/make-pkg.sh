#!/bin/sh
# Build dist/MacSDN-<version>.pkg (unsigned, for your own Macs):
#   /Applications/MacSDN.app
#   /Library/PrivilegedHelperTools/mac-sdn/{netsw, sing-box, uninstall.sh}   root-owned
#   /etc/sudoers.d/mac-sdn  (postinstall: the console user may run `netsw plane` as root without a password)
# SING_BOX=<path> picks the sing-box to ship (default: the one on PATH, e.g. Homebrew).
set -eu
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE"
scripts/build.sh
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' dist/MacSDN.app/Contents/Info.plist)"
SING_BOX="$(/usr/bin/readlink -f "${SING_BOX:-$(command -v sing-box)}")"
[ -x "$SING_BOX" ] || { echo "make-pkg: sing-box not found (set SING_BOX=)" >&2; exit 1; }
if /usr/bin/otool -L "$SING_BOX" | tail -n +2 | grep -Ev '^\s+/(System/Library|usr/lib)/' | grep -q .; then
  echo "make-pkg: $SING_BOX links non-system libraries; refusing to run it as root" >&2; exit 1
fi

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
# Two components, each owning only its own folder, so no system directory's permissions are touched.
APPROOT="$STAGE/app"
H="$STAGE/helper"
mkdir -p "$APPROOT" "$H" "$STAGE/scripts"
/usr/bin/ditto --norsrc --noextattr dist/MacSDN.app "$APPROOT/MacSDN.app"
cp -X ../netsw-rs/target/release/netsw "$H/netsw"
cp -X "$SING_BOX" "$H/sing-box"
cp -X scripts/pkg/uninstall.sh "$H/uninstall.sh"
chmod 755 "$H" "$H"/*
cp -X scripts/pkg/postinstall "$STAGE/scripts/postinstall"
chmod 755 "$STAGE/scripts/postinstall"
/usr/bin/xattr -cr "$APPROOT" "$H" "$STAGE/scripts" 2>/dev/null || :
export COPYFILE_DISABLE=1

# Not relocatable, so the app always lands in /Applications (never "updates" a copy elsewhere, e.g. dist/).
/usr/bin/pkgbuild --analyze --root "$APPROOT" "$STAGE/components.plist" >/dev/null
/usr/bin/plutil -replace 0.BundleIsRelocatable -bool NO "$STAGE/components.plist"
/usr/bin/pkgbuild --root "$APPROOT" --component-plist "$STAGE/components.plist" \
  --identifier local.mac-sdn.app --version "$VERSION" --install-location /Applications --ownership recommended \
  "$STAGE/app.pkg" >/dev/null
/usr/bin/pkgbuild --root "$H" --scripts "$STAGE/scripts" \
  --identifier local.mac-sdn.helper --version "$VERSION" \
  --install-location /Library/PrivilegedHelperTools/mac-sdn --ownership recommended \
  "$STAGE/helper.pkg" >/dev/null
/usr/bin/productbuild --identifier local.mac-sdn.pkg --version "$VERSION" \
  --package "$STAGE/app.pkg" --package "$STAGE/helper.pkg" "dist/MacSDN-$VERSION.pkg" >/dev/null
echo "built $HERE/dist/MacSDN-$VERSION.pkg (sing-box $("$SING_BOX" version 2>/dev/null | head -1 | awk '{print $3}'))"
