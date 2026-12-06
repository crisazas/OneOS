#!/bin/sh
# Waits until One UI has settled after a return (or a failsafe reboot): launching a session while return_to_oneui.sh is still in its Gate C kills the
# system_server it watches, and the failsafe reboots the tablet (04:37 on 2026-11-24, three times). Usage: wait-oneui-ready.sh [T0] [max_seconds]
# T0 = epoch taken just before the `setprop oneos.guest.powerctl app:x400` that asked for the return (omit it after a reboot).
T0=${1:-0}; MAX=${2:-420}; n=0
sh_() { adb shell "su -c '$1'" 2>/dev/null | tr -d '\r'; }
while [ $n -lt $MAX ]; do
  r=$(sh_ 'd=/data/local/tmp/oneos/return_inplace.done; boot=$(getprop sys.boot_completed); id=$(cat /proc/sys/kernel/random/boot_id); st=$(am get-started-user-state 0 2>&1 | grep -c RUNNING_UNLOCKED); sys=$(pidof system_server | wc -w); set -- $(cat $d 2>/dev/null); echo "$boot $st $sys ${1:-none} $id ${2:-0}"')
  set -- $r
  if [ "$1" = 1 ] && [ "$2" = 1 ] && [ "$3" -ge 1 ] 2>/dev/null; then
    if [ "$4" = "$5" ] && [ "${6:-0}" -ge "$T0" ]; then sleep 20; echo "ready (return finished, $n s)"; exit 0; fi
    if [ "$4" != "$5" ] && [ "$n" -ge 60 ]; then sleep 60; echo "ready (after a reboot, $n s)"; exit 0; fi
  fi
  sleep 5; n=$((n + 5))
done
echo "timeout after $MAX s" >&2; exit 1
