#!/bin/sh
# Builds inputd (x400/display/bin/inputd, where deploy.sh picks it up) and keys, pentest (out/input/) on the PC against out/rootfs-plasma.
set -eu
T=$(cd "$(dirname "$0")/../../.." && pwd); R=$T/out/rootfs-plasma; O=$T/out/input; mkdir -p "$O" "$T/linux/display/bin"
WS="qemu-aarch64-static -L $R $R/usr/bin/wayland-scanner"; P=$R/usr/share/plasma-wayland-protocols
$WS client-header $P/fake-input.xml "$O/fake-input-client-protocol.h"; $WS private-code $P/fake-input.xml "$O/fake-input-protocol.c"
XO=$R/usr/share/wayland-protocols/unstable/xdg-output/xdg-output-unstable-v1.xml; [ -f "$XO" ] || XO=$T/out/mesabuild/usr/share/wayland-protocols/unstable/xdg-output/xdg-output-unstable-v1.xml
$WS client-header $XO "$O/xdg-output-unstable-v1-client-protocol.h"; $WS private-code $XO "$O/xdg-output-unstable-v1-protocol.c"
aarch64-linux-gnu-gcc -O2 -Wall --sysroot=$R -I"$O" -I$R/usr/include -I$R/usr/include/aarch64-linux-gnu "$T/linux/display/inputd.c" "$O/fake-input-protocol.c" "$O/xdg-output-unstable-v1-protocol.c" \
  -o "$T/linux/display/bin/inputd" -L$R/usr/lib/aarch64-linux-gnu -Wl,-rpath-link,$R/usr/lib/aarch64-linux-gnu -lwayland-client -lm
for x in keys pentest; do aarch64-linux-gnu-gcc -O2 -Wall --sysroot=$R "$T/linux/services/input/$x.c" -o "$O/$x"; done
mkdir -p "$T/linux/services/input/stage"; cp "$O/keys" "$T/linux/services/input/stage/keys"   # what deploy.sh pushes (stage/keys is not tracked)
ls -l "$T/linux/display/bin/inputd" "$O/keys" "$O/pentest"
aarch64-linux-gnu-gcc -O2 -Wall --sysroot="$R" "$T/linux/services/input/pend.c" -o "$O/pend"
aarch64-linux-gnu-gcc -shared -fPIC -O2 -Wall "$T/linux/services/input/kwin-input-shim.c" -o "$O/x400_kwin_input.so" -ldl
ls -l "$O/pend" "$O/x400_kwin_input.so"
