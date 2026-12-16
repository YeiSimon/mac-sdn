#!/bin/sh
# Removes MacSDN.pkg: the app, the root helper and its sudoers rule. Your rules and netsw state are kept.
# Stop netsw first (MacSDN: Off). Usage: sudo /Library/PrivilegedHelperTools/mac-sdn/uninstall.sh
set -eu
[ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }
rm -f /etc/sudoers.d/mac-sdn
rm -rf /Applications/MacSDN.app /var/run/mac-sdn
for id in local.mac-sdn.app local.mac-sdn.helper; do /usr/sbin/pkgutil --forget "$id" >/dev/null 2>&1 || :; done
rm -rf /Library/PrivilegedHelperTools/mac-sdn
echo "MacSDN removed."
