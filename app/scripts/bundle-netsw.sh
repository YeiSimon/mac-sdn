#!/bin/sh
# Build the Rust netsw (../netsw-rs) and put it in the app bundle:  bundle-netsw.sh <Resources dir>
#
# Bundled: the netsw binary, plus tun.sh, rules.yaml and rules.dual.yaml from $NETSW_SRC (default: ../netsw-py
# in this repository), which seed a standalone state root when no checkout exists. Never copied: rules.local.yaml,
# generated/, secrets/. The bundle lives in the gitignored dist/ only.
set -eu
HERE="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$1/netsw-rs"
SRC="${NETSW_SRC:-$HERE/../netsw-py}"

(cd "$HERE/../netsw-rs" && cargo build --release --quiet)
rm -rf "$DEST"
mkdir -p "$DEST"
cp "$HERE/../netsw-rs/target/release/netsw" "$DEST/netsw"
for f in tun.sh rules.yaml rules.dual.yaml; do
  if [ -f "$SRC/$f" ]; then cp -p "$SRC/$f" "$DEST/$f"; else echo "bundle-netsw: $SRC/$f missing" >&2; fi
done

VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' "$HERE/../netsw-rs/Cargo.toml" | head -1)"
COMMIT="$(git -C "$HERE" rev-parse --short HEAD 2>/dev/null || echo unknown)"
cat > "$DEST/BUNDLE_INFO" <<INFO
version=$VERSION
commit=$COMMIT
seed_source=$SRC
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
INFO
echo "bundled Rust netsw $VERSION ($COMMIT), $(wc -c < "$DEST/netsw" | tr -d ' ') bytes"
