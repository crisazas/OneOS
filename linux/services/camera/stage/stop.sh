#!/bin/sh
# Stops the camera group's host side (host.sh and its daemons). Run as root on the device.
# Kill host.sh first so its watchdog loop cannot respawn daemons during One UI return.
for p in $(pgrep -f "groups/camera/+host\.sh" 2>/dev/null); do
    [ "$p" != "$$" ] && kill -TERM "$p" 2>/dev/null
done
sleep 0.2
for p in $(pgrep -f "groups/camera/+host\.sh" 2>/dev/null); do
    [ "$p" != "$$" ] && kill -KILL "$p" 2>/dev/null
done
for n in x400-camd sensormgr sensorservice fakesvc; do
    for p in $(pidof "$n" 2>/dev/null); do kill -TERM "$p" 2>/dev/null; done
done
sleep 0.3
for n in x400-camd sensormgr sensorservice fakesvc; do
    for p in $(pidof "$n" 2>/dev/null); do kill -KILL "$p" 2>/dev/null; done
done
rm -f /data/local/tmp/oneos/rootfs/tmp/x400-cam.sock
echo "camera group stopped"
