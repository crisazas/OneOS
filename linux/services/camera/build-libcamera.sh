#!/bin/sh
# OneOS Linux: reproducible x86_64->aarch64 cross-build of libcamera v0.7.2 with our
# native OneOS camera pipeline handler (linux/services/camera/libcamera-oneos/).
# Outputs ABI-matching libcamera.so.0.7.2 + libcamera-base.so.0.7.2 into
# out/<distro>/libcamera/usr/lib/ for clean bind-mounting in guest_start.sh.
# Usage: sh linux/services/camera/build-libcamera.sh [plasma-mobile|arch|omarchy] [sysroot]
set -eu

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
DISTRO=${1:-plasma-mobile}
R=${2:-$ROOT/out/${DISTRO}-rootfs}
[ -d "$R/usr/include" ] || { echo "ERROR: sysroot $R not found" >&2; exit 1; }

VER="${LIBCAMERA_VER:-v0.7.2}"
SRC="$ROOT/out/libcamera-src"
BLD="$ROOT/out/${DISTRO}/libcamera-build"
STAGE="$ROOT/out/${DISTRO}/libcamera"
VENV="$ROOT/out/libcamera-venv"

# Prefer pinned /opt/oneos-venv, system python3 (with jinja2/pyyaml/ply), or create a pinned venv
PY_BIN=""
for cand in /opt/oneos-venv/bin "$ROOT/out/turnip/venv/bin" "$VENV/bin"; do
    if [ -x "$cand/python3" ] && "$cand/python3" -c "import jinja2, yaml, ply" 2>/dev/null; then
        PY_BIN="$cand"
        break
    fi
done
if [ -z "$PY_BIN" ] && python3 -c "import jinja2, yaml, ply" 2>/dev/null && command -v meson >/dev/null 2>&1; then
    PY_BIN=""
elif [ -z "$PY_BIN" ]; then
    echo "== Creating pinned Python build venv in $VENV (meson==1.12.1 ninja==1.11.1.4 jinja2==3.1.6 pyyaml==6.0.2 ply==3.11)"
    python3 -m venv "$VENV"
    "$VENV/bin/pip" install -q meson==1.12.1 ninja==1.11.1.4 jinja2==3.1.6 pyyaml==6.0.2 ply==3.11
    PY_BIN="$VENV/bin"
fi
[ -n "$PY_BIN" ] && export PATH="$PY_BIN:$PATH"

MESON=$(command -v meson)
NINJA=$(command -v ninja)
for t in aarch64-linux-gnu-gcc aarch64-linux-gnu-g++ "$MESON" "$NINJA" pkg-config; do
    command -v "$t" >/dev/null || { echo "ERROR: missing host tool '$t'" >&2; exit 1; }
done

if [ ! -d "$SRC/.git" ]; then
    echo "== Cloning libcamera $VER into $SRC"
    git clone --depth 1 --branch "$VER" https://git.libcamera.org/libcamera/libcamera.git "$SRC"
fi

# Inject our OneOS pipeline handler cleanly from repo source
mkdir -p "$SRC/src/libcamera/pipeline/oneos"
cp -f "$ROOT/linux/services/camera/libcamera-oneos/oneos.cpp" \
      "$ROOT/linux/services/camera/libcamera-oneos/meson.build" \
      "$SRC/src/libcamera/pipeline/oneos/"

python3 - "$SRC" <<'PY'
from pathlib import Path
import sys

src = Path(sys.argv[1])
mo = src / "meson_options.txt"
s = mo.read_text()
if "'oneos'" not in s:
    if "'virtual'\n" not in s:
        raise SystemExit("ERROR: libcamera meson_options.txt anchor missing ('virtual')")
    s = s.replace("'virtual'\n", "'oneos',\n            'virtual'\n", 1)
    mo.write_text(s)

mb = src / "meson.build"
b = mb.read_text()
if "'oneos':" not in b:
    if "'virtual':      ['any']," not in b:
        raise SystemExit("ERROR: libcamera meson.build anchor missing ('virtual')")
    b = b.replace("'virtual':      ['any'],", "'oneos':        ['any'],\n    'virtual':      ['any'],", 1)
    mb.write_text(b)
PY

mkdir -p "$BLD" "$STAGE"
PKGWRAP="$BLD/aarch64-pkg-config"
cat > "$PKGWRAP" <<EOF
#!/bin/sh
export PKG_CONFIG_DIR=
export PKG_CONFIG_SYSROOT_DIR="$R"
export PKG_CONFIG_LIBDIR="$R/usr/lib/pkgconfig:$R/usr/share/pkgconfig"
exec pkg-config "\$@"
EOF
chmod 755 "$PKGWRAP"

CROSS="$BLD/aarch64-cross.ini"
cat > "$CROSS" <<EOF
[binaries]
c = 'aarch64-linux-gnu-gcc'
cpp = 'aarch64-linux-gnu-g++'
ar = 'aarch64-linux-gnu-ar'
strip = 'aarch64-linux-gnu-strip'
pkg-config = '$PKGWRAP'

[built-in options]
c_args = ['--sysroot=$R', '-I$R/usr/include']
cpp_args = ['--sysroot=$R', '-I$R/usr/include']
c_link_args = ['--sysroot=$R', '-L$R/usr/lib', '-Wl,-rpath-link,$R/usr/lib']
cpp_link_args = ['--sysroot=$R', '-L$R/usr/lib', '-Wl,-rpath-link,$R/usr/lib']

[properties]
sys_root = '$R'
pkg_config_libdir = '$R/usr/lib/pkgconfig:$R/usr/share/pkgconfig'
needs_exe_wrapper = true

[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
EOF

if [ ! -f "$BLD/build.ninja" ] || [ "${RECONFIGURE:-0}" = 1 ]; then
    rm -rf "$BLD/meson-private" "$BLD/build.ninja"
    "$MESON" setup "$BLD" "$SRC" \
        --cross-file "$CROSS" \
        --prefix=/usr \
        --libdir=lib \
        --buildtype=release \
        -Dpipelines=oneos,uvcvideo \
        -Dipas= \
        -Dcam=disabled \
        -Dqcam=disabled \
        -Dgstreamer=disabled \
        -Dlc-compliance=disabled \
        -Dpycamera=disabled \
        -Ddocumentation=disabled \
        -Dtest=false \
        -Dv4l2=disabled \
        -Dwerror=false
fi

echo "== Building libcamera ($VER + oneos pipeline handler) with -j$(nproc)"
"$NINJA" -C "$BLD" -j"$(nproc)"
rm -rf "$STAGE"
DESTDIR="$STAGE" "$NINJA" -C "$BLD" install
echo "== Built libcamera:"
ls -lh "$STAGE/usr/lib"/libcamera*.so*
