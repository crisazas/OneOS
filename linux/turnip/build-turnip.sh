#!/bin/sh
# OneOS Linux (Qualcomm Adreno): reproducible native x86_64->aarch64 cross-build of Mesa Turnip
# (freedreno Vulkan ICD with KGSL KMD) into out/turnip/install/opt/turnip against out/omarchy-rootfs.
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
R="${TURNIP_SYSROOT:-$ROOT/out/omarchy-rootfs}"
[ -d "$R/usr/include" ] || R="$ROOT/out/arch-rootfs"
CACHE="$ROOT/out/arch-cache"
OUT="$ROOT/out/turnip"
SRC="$OUT/src"
BLD="$OUT/build"
INST="$OUT/install"
MESA_VER="${TURNIP_MESA_VER:-26.3.1}"
MESA_TAR="$CACHE/mesa-${MESA_VER}.tar.xz"
MESA_URL="https://archive.mesa3d.org/mesa-${MESA_VER}.tar.xz"

MESON="${MESON:-$([ -x "$OUT/venv/bin/meson" ] && echo "$OUT/venv/bin/meson" || echo meson)}"
[ -d "$R/usr/include" ] || { echo "ERROR: sysroot $R not found" >&2; exit 1; }
for t in aarch64-linux-gnu-gcc aarch64-linux-gnu-g++ "$MESON" ninja pkg-config; do
    command -v "$t" >/dev/null || { echo "ERROR: missing host tool '$t'" >&2; exit 1; }
done
mkdir -p "$CACHE" "$OUT"

if [ ! -f "$MESA_TAR" ]; then
    echo "== Downloading Mesa ${MESA_VER} ..."
    curl -fL --retry 3 -o "$MESA_TAR.tmp" "$MESA_URL"
    mv -f "$MESA_TAR.tmp" "$MESA_TAR"
fi

if [ ! -f "$SRC/mesa-${MESA_VER}/meson.build" ]; then
    rm -rf "$SRC"
    mkdir -p "$SRC"
    echo "== Extracting Mesa ${MESA_VER} into $SRC ..."
    tar -C "$SRC" -xf "$MESA_TAR"
fi
# Allow KGSL to enumerate when built with kgsl,msm (HAVE_LIBDRM advertises KHR_display to vulkaninfo)
sed -i 's/if (instance->vk.enabled_extensions.KHR_display)/if (0 \&\& instance->vk.enabled_extensions.KHR_display)/' \
    "$SRC/mesa-${MESA_VER}/src/freedreno/vulkan/tu_knl_kgsl.cc"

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
