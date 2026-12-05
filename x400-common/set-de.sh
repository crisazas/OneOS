#!/bin/sh
# linux-x400: selects the desktop environment for the next Linux session on SM-X400.
# Usage: sh x400-common/set-de.sh <kde|cosmic>
set -eu
DE=${1:-}
case "$DE" in
    kde|cosmic) ;;
    *) echo "usage: $0 <kde|cosmic>" >&2; exit 2 ;;
esac
SERIAL="${ANDROID_SERIAL:-$(adb get-serialno 2>/dev/null)}"
adb -s "$SERIAL" shell "su -c 'mkdir -p /data/local/tmp/oneos/x400 && printf \"%s\n\" $DE > /data/local/tmp/oneos/x400/de && chmod 644 /data/local/tmp/oneos/x400/de'"
echo "x400: desktop environment set to '$DE' for next session"
