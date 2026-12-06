#!/bin/sh
# Builds capture for the Debian image (x400-debian/display/capture.c: KWin 6.3's maxFramerate range) into out/debian-display/capture, which deploy.sh pushes.
# The protocol code comes from the Ubuntu rootfs's plasma-wayland-protocols (the same XML), the libraries from out/debian-rootfs.
set -eu
T=$(cd "$(dirname "$0")/../.." && pwd); R=$T/out/rootfs-plasma; D=$T/out/debian-rootfs; O=$T/out/debian-display; mkdir -p "$O"
WS="qemu-aarch64-static -L $R $R/usr/bin/wayland-scanner"; P=$R/usr/share/plasma-wayland-protocols
$WS client-header $P/zkde-screencast-unstable-v1.xml "$O/zkde-screencast-unstable-v1-client-protocol.h"; $WS private-code $P/zkde-screencast-unstable-v1.xml "$O/zkde-screencast-unstable-v1-protocol.c"
aarch64-linux-gnu-gcc -O2 -Wall --sysroot=$R -I"$O" -I$R/usr/include -I$R/usr/include/aarch64-linux-gnu -I$R/usr/include/pipewire-0.3 -I$R/usr/include/spa-0.2 -I"$T/x400/display" \
  "$T/x400-debian/display/capture.c" "$O/zkde-screencast-unstable-v1-protocol.c" -o "$O/capture" -L$D/usr/lib/aarch64-linux-gnu -Wl,-rpath-link,$D/usr/lib/aarch64-linux-gnu \
  -Wl,--unresolved-symbols=ignore-in-shared-libs -lpipewire-0.3 -lwayland-client
ls -l "$O/capture"
