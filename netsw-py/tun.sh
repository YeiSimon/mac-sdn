#!/bin/sh
# Invoked explicitly by the operator's launcher. stdin is a lifetime pipe.
set -eu
[ "$#" = 2 ] && [ -x "$1" ] && [ -f "$2" ] || exit 2
"$1" run -c "$2" </dev/null >/dev/null 2>&1 &
child=$!
stop() {
    trap '' INT TERM HUP
    kill -TERM "$child" 2>/dev/null || :
    wait "$child" || :
}
trap stop EXIT
trap 'exit 1' INT TERM HUP
read -r ignored || :
