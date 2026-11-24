#!/bin/sh
# Builds the two LD_PRELOAD shims KWin 6.3.6 (Debian 13) needs, on the PC: x400_kwin_input.so (the S Pen as a tablet: only Application::m_session's offset, 144, differs from
# x400/input/kwin-input-shim.c) and x400_kwin_hz.so (the 90 Hz mode: KWin 6.3 cannot add a mode to the virtual output). Output: out/debian-shims/, which deploy.sh pushes.
set -eu
T=$(cd "$(dirname "$0")/../.." && pwd); O=$T/out/debian-shims; mkdir -p "$O"
aarch64-linux-gnu-gcc -shared -fPIC -O2 -Wall "$T/x400-debian/input/kwin-input-shim.c" -o "$O/x400_kwin_input.so" -ldl
aarch64-linux-gnu-gcc -shared -fPIC -O2 -Wall "$T/x400-debian/display/kwin-hz-shim.c" -o "$O/x400_kwin_hz.so" -ldl
ls -l "$O"
