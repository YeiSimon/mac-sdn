#!/bin/sh
# Run the NetswKit unit tests (Swift Testing). With only the Command Line Tools installed (no Xcode),
# SwiftPM does not find Testing.framework on its own, so pass its location explicitly.
set -eu
cd "$(dirname "$0")/.."
DEV="$(xcode-select -p)"
F="$DEV/Library/Developer/Frameworks"
L="$DEV/Library/Developer/usr/lib"
if [ -d "$F/Testing.framework" ] && [ ! -d "$DEV/Platforms" ]; then
  exec swift test -Xswiftc -F"$F" -Xlinker -F"$F" -Xlinker -rpath -Xlinker "$F" -Xlinker -rpath -Xlinker "$L" "$@"
fi
exec swift test "$@"
