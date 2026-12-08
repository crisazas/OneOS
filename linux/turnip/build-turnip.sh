#!/bin/sh
# OneOS Linux (Qualcomm Adreno): reproducible native x86_64->aarch64 cross-build of Mesa Turnip
# (freedreno Vulkan ICD with KGSL KMD) into out/turnip/install/opt/turnip against out/omarchy-rootfs.
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
R="${TURNIP_SYSROOT:-$ROOT/out/plasma-mobile-rootfs}"
[ -d "$R/usr/include" ] || R="$ROOT/out/omarchy-rootfs"
[ -d "$R/usr/include" ] || R="$ROOT/out/arch-rootfs"
CACHE="$ROOT/out/arch-cache"
OUT="$ROOT/out/turnip"
SRC="$OUT/src"
BLD="$OUT/build"
INST="$OUT/install"
MESA_VER="${TURNIP_MESA_VER:-26.3.1}"
MESA_SHA256="${TURNIP_MESA_SHA256:-4e4e438eac7b840a9383988cbb7c08dad8041da544b9319fc26d319fa7348961}"
MESA_TAR="$CACHE/mesa-${MESA_VER}.tar.xz"
MESA_URL="https://archive.mesa3d.org/mesa-${MESA_VER}.tar.xz"

[ -d "$R/usr/include" ] || { echo "ERROR: sysroot $R not found" >&2; exit 1; }
mkdir -p "$CACHE" "$OUT"

# Mesa 26.x requires meson >= 1.4.0 (Ubuntu 24.04 ships 1.3.2); prefer pinned /opt/oneos-venv or $OUT/venv
meson_ok() {
    command -v "$1" >/dev/null 2>&1 || return 1
    ver=$("$1" --version 2>/dev/null || echo 0.0.0)
    maj=$(printf '%s' "$ver" | cut -d. -f1)
    min=$(printf '%s' "$ver" | cut -d. -f2)
    [ "${maj:-0}" -gt 1 ] || { [ "${maj:-0}" -eq 1 ] && [ "${min:-0}" -ge 4 ]; }
}
MESON="${MESON:-}"
if [ -z "$MESON" ]; then
    for cand in /opt/oneos-venv/bin/meson "$OUT/venv/bin/meson" meson; do
        if meson_ok "$cand"; then MESON="$cand"; break; fi
    done
fi
if [ -z "$MESON" ]; then
    echo "== Creating pinned Python venv in $OUT/venv (meson==1.12.1 mako==1.3.10 pyyaml==6.0.2)"
    python3 -m venv "$OUT/venv"
    "$OUT/venv/bin/pip" install -q meson==1.12.1 mako==1.3.10 pyyaml==6.0.2
    MESON="$OUT/venv/bin/meson"
fi
for t in aarch64-linux-gnu-gcc aarch64-linux-gnu-g++ "$MESON" ninja pkg-config; do
    command -v "$t" >/dev/null || { echo "ERROR: missing host tool '$t'" >&2; exit 1; }
done

if [ ! -f "$MESA_TAR" ]; then
    echo "== Downloading Mesa ${MESA_VER} ..."
    curl -fL --retry 3 -o "$MESA_TAR.tmp" "$MESA_URL"
    mv -f "$MESA_TAR.tmp" "$MESA_TAR"
fi
if [ "$MESA_VER" = "26.3.1" ] && [ -n "$MESA_SHA256" ]; then
    got_sha=$(sha256sum "$MESA_TAR" | awk '{print $1}')
    if [ "$got_sha" != "$MESA_SHA256" ]; then
        echo "ERROR: $MESA_TAR SHA-256 mismatch (expected $MESA_SHA256, got $got_sha)" >&2
        exit 1
    fi
fi

if [ ! -f "$SRC/mesa-${MESA_VER}/meson.build" ]; then
    rm -rf "$SRC"
    mkdir -p "$SRC"
    echo "== Extracting Mesa ${MESA_VER} into $SRC ..."
    tar -C "$SRC" -xf "$MESA_TAR"
fi
# Allow KGSL to enumerate when built with kgsl,msm (HAVE_LIBDRM advertises KHR_display to vulkaninfo)
# and expose VK_EXT_physical_device_drm (/dev/dri/card0 + renderD128) so wlroots WLR_RENDERER=vulkan
# matches msm_drm KMS directly to Turnip KGSL without Zink in the compositor.
python3 - "$SRC/mesa-${MESA_VER}" <<'PY'
from pathlib import Path
import sys

def replace_or_verify(text: str, old: str, new: str, label: str) -> str:
    if new in text:
        return text
    if old not in text:
        raise SystemExit(f"ERROR: Turnip patch anchor missing for {label}: {old!r}")
    return text.replace(old, new, 1)

root = Path(sys.argv[1])
p1 = root / "src/freedreno/vulkan/tu_device.cc"
s1 = p1.read_text()
s1 = replace_or_verify(s1, ".EXT_physical_device_drm = !is_kgsl(device->instance),", ".EXT_physical_device_drm = true,", "EXT_physical_device_drm")
# Samsung KGSL kernels reject IOCTL_KGSL_READ_CALIBRATED_TIMESTAMPS (VK_ERROR_OUT_OF_HOST_MEMORY every frame in Zink/KWin)
s1 = replace_or_verify(s1, ".KHR_calibrated_timestamps = device->info->props.has_persistent_counter,", ".KHR_calibrated_timestamps = device->info->props.has_persistent_counter && !is_kgsl(device->instance),", "KHR_calibrated_timestamps")
s1 = replace_or_verify(s1, ".EXT_calibrated_timestamps = device->info->props.has_persistent_counter,", ".EXT_calibrated_timestamps = device->info->props.has_persistent_counter && !is_kgsl(device->instance),", "EXT_calibrated_timestamps")
p1.write_text(s1)

p2 = root / "src/freedreno/vulkan/tu_knl_kgsl.cc"
s2 = p2.read_text()
s2 = replace_or_verify(s2, "#include <sys/mman.h>", "#include <sys/mman.h>\n#include <sys/stat.h>\n#include <sys/sysmacros.h>", "kgsl sysmacros includes")
s2 = replace_or_verify(s2, "if (instance->vk.enabled_extensions.KHR_display)", "if (0 && instance->vk.enabled_extensions.KHR_display)", "kgsl KHR_display bypass")
s2 = replace_or_verify(
    s2,
    "VkResult result = VK_ERROR_INITIALIZATION_FAILED;",
    'VkResult result = VK_ERROR_INITIALIZATION_FAILED;\n   { struct stat st; if (stat("/dev/dri/card0", &st) == 0) { device->has_master = true; device->master_major = major(st.st_rdev); device->master_minor = minor(st.st_rdev); } if (stat("/dev/dri/renderD128", &st) == 0) { device->has_local = true; device->local_major = major(st.st_rdev); device->local_minor = minor(st.st_rdev); } }',
    "kgsl drm master/render node probe",
)
p2.write_text(s2)
PY

# Wrapper around host pkg-config so Meson resolves all target .pc files strictly inside $R
PKGWRAP="$OUT/aarch64-pkg-config"
cat > "$PKGWRAP" <<EOF
#!/bin/sh
export PKG_CONFIG_DIR=
export PKG_CONFIG_SYSROOT_DIR="$R"
export PKG_CONFIG_LIBDIR="$R/usr/lib/pkgconfig:$R/usr/share/pkgconfig"
exec pkg-config "\$@"
EOF
chmod 755 "$PKGWRAP"

# Prefer host wayland-scanner if available; otherwise fall back to rootfs via qemu-aarch64-static
WSCANNER=$(command -v wayland-scanner || true)
if [ -z "$WSCANNER" ]; then
    WSCANNER="$OUT/wayland-scanner-wrap"
    cat > "$WSCANNER" <<EOF
#!/bin/sh
exec qemu-aarch64-static -L "$R" "$R/usr/bin/wayland-scanner" "\$@"
EOF
    chmod 755 "$WSCANNER"
fi

CROSS="$OUT/aarch64-cross.ini"
cat > "$CROSS" <<EOF
[binaries]
c = 'aarch64-linux-gnu-gcc'
cpp = 'aarch64-linux-gnu-g++'
ar = 'aarch64-linux-gnu-ar'
strip = 'aarch64-linux-gnu-strip'
pkg-config = '$PKGWRAP'
wayland-scanner = '$WSCANNER'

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

rm -rf "$BLD" "$INST"
"$MESON" setup "$BLD" "$SRC/mesa-${MESA_VER}" \
    --cross-file "$CROSS" \
    --prefix=/opt/turnip \
    --libdir=lib \
    --buildtype=release \
    -Dplatforms=wayland \
    -Dgallium-drivers= \
    -Dvulkan-drivers=freedreno \
    -Dfreedreno-kmds=kgsl,msm \
    -Dglx=disabled \
    -Degl=disabled \
    -Dgles1=disabled \
    -Dgles2=disabled \
    -Dopengl=false \
    -Dllvm=disabled \
    -Dvalgrind=disabled \
    -Dlibunwind=disabled \
    -Dlmsensors=disabled \
    -Dzstd=enabled \
    -Dxmlconfig=disabled

ninja -C "$BLD" -j"$(nproc)"
DESTDIR="$INST" ninja -C "$BLD" install

for j in "$INST"/opt/turnip/share/vulkan/icd.d/freedreno_icd*.json; do
    [ -f "$j" ] || continue
    sed -i 's|"libvulkan_freedreno.so"|"/opt/turnip/lib/libvulkan_freedreno.so"|' "$j"
done

echo "== Turnip KGSL cross-build complete:"
ls -lh "$INST/opt/turnip/lib/libvulkan_freedreno.so" "$INST/opt/turnip/share/vulkan/icd.d/"
