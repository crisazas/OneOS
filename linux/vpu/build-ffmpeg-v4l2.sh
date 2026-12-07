#!/bin/bash
# Reproducibly cross-compiles FFmpeg n9.1 (libavcodec.so.63) for aarch64 against
# out/plasma-mobile-rootfs with:
#   1. V4L2-M2M AV_PIX_FMT_DRM_PRIME zero-copy output (VIDIOC_EXPBUF) for Firefox / mpv / Wayland
#   2. V4L2-M2M microsecond PTS passthrough when pkt_timebase/time_base are unset (Firefox)
#   3. av1_v4l2m2m hardware decoder (Qualcomm msm_vidc AV10 via libv4l2_msm_vidc.so)
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
SYSROOT=${1:-$ROOT/out/plasma-mobile-rootfs}
SRC="$ROOT/out/ffmpeg-src"
BLD="$ROOT/out/ffmpeg-build"
STAGE="$ROOT/out/plasma-mobile/ffmpeg-v4l2"
PATCH="$ROOT/linux/vpu/patches/0001-v4l2-m2m-drm-prime-pts-av1.patch"
FFMPEG_TAG=${FFMPEG_TAG:-n9.1}

[ -d "$SYSROOT/usr/include" ] || { echo "ERROR: sysroot $SYSROOT not found" >&2; exit 1; }
command -v aarch64-linux-gnu-gcc >/dev/null || { echo "ERROR: aarch64-linux-gnu-gcc not found" >&2; exit 1; }

if [ ! -d "$SRC/.git" ]; then
    echo "== Cloning FFmpeg $FFMPEG_TAG into $SRC"
    git clone --depth 1 --branch "$FFMPEG_TAG" https://github.com/FFmpeg/FFmpeg.git "$SRC"
fi

if ! grep -q "v4l2_buffer_buf_to_drmframe" "$SRC/libavcodec/v4l2_buffers.c"; then
    echo "== Applying $PATCH"
    git -C "$SRC" apply "$PATCH"
fi

# Create a sysroot-aware pkg-config wrapper so cross-configure finds every codec lib in $SYSROOT
PKGW="$BLD/aarch64-pkg-config"
mkdir -p "$BLD" "$STAGE"
cat > "$PKGW" <<EOF
#!/bin/sh
export PKG_CONFIG_DIR=""
export PKG_CONFIG_LIBDIR="$SYSROOT/usr/lib/pkgconfig:$SYSROOT/usr/share/pkgconfig"
export PKG_CONFIG_SYSROOT_DIR="$SYSROOT"
exec pkg-config "\$@"
EOF
chmod +x "$PKGW"

# Enable every optional external codec lib present in $SYSROOT so we never regress any app
OPT_FLAGS=""
has_pc() { "$PKGW" --exists "$1" 2>/dev/null; }
has_hdr() { [ -f "$SYSROOT/usr/include/$1" ]; }

has_pc libdrm          && OPT_FLAGS="$OPT_FLAGS --enable-libdrm"
has_pc dav1d           && OPT_FLAGS="$OPT_FLAGS --enable-libdav1d"
has_pc vpx             && OPT_FLAGS="$OPT_FLAGS --enable-libvpx"
has_pc opus            && OPT_FLAGS="$OPT_FLAGS --enable-libopus"
has_pc vorbis          && has_pc vorbisenc && OPT_FLAGS="$OPT_FLAGS --enable-libvorbis"
has_pc aom             && OPT_FLAGS="$OPT_FLAGS --enable-libaom"
has_pc x264            && OPT_FLAGS="$OPT_FLAGS --enable-libx264"
has_pc x265            && OPT_FLAGS="$OPT_FLAGS --enable-libx265"
has_pc libwebp         && OPT_FLAGS="$OPT_FLAGS --enable-libwebp"
has_pc libopenjp2      && OPT_FLAGS="$OPT_FLAGS --enable-libopenjpeg"
has_pc theora          && has_pc theoraenc && has_pc theoradec && OPT_FLAGS="$OPT_FLAGS --enable-libtheora"
has_pc speex           && OPT_FLAGS="$OPT_FLAGS --enable-libspeex"
has_pc libva           && OPT_FLAGS="$OPT_FLAGS --enable-vaapi"
has_pc gnutls          && OPT_FLAGS="$OPT_FLAGS --enable-gnutls"
has_pc fontconfig      && OPT_FLAGS="$OPT_FLAGS --enable-fontconfig"
has_pc freetype2       && OPT_FLAGS="$OPT_FLAGS --enable-libfreetype"
has_pc harfbuzz        && OPT_FLAGS="$OPT_FLAGS --enable-libharfbuzz"
has_pc fribidi         && OPT_FLAGS="$OPT_FLAGS --enable-libfribidi"
has_pc libass          && OPT_FLAGS="$OPT_FLAGS --enable-libass"
has_pc librsvg-2.0     && OPT_FLAGS="$OPT_FLAGS --enable-librsvg"
has_pc lcms2           && OPT_FLAGS="$OPT_FLAGS --enable-lcms2"
has_pc libjxl          && OPT_FLAGS="$OPT_FLAGS --enable-libjxl"
has_pc libpulse        && OPT_FLAGS="$OPT_FLAGS --enable-libpulse"
has_pc libv4l2         && OPT_FLAGS="$OPT_FLAGS --enable-libv4l2"
has_pc libxml-2.0      && OPT_FLAGS="$OPT_FLAGS --enable-libxml2"
has_pc libplacebo      && OPT_FLAGS="$OPT_FLAGS --enable-libplacebo"
has_pc vulkan          && OPT_FLAGS="$OPT_FLAGS --enable-vulkan"
has_pc libsoxr         && OPT_FLAGS="$OPT_FLAGS --enable-libsoxr"
has_pc zimg            && OPT_FLAGS="$OPT_FLAGS --enable-libzimg"
has_hdr lame/lame.h    && OPT_FLAGS="$OPT_FLAGS --enable-libmp3lame"
has_hdr gsm.h          && OPT_FLAGS="$OPT_FLAGS --enable-libgsm"
has_hdr xvid.h         && OPT_FLAGS="$OPT_FLAGS --enable-libxvid"

echo "== Configuring FFmpeg $FFMPEG_TAG for aarch64 (sysroot=$SYSROOT)"
echo "   Detected optional libs:$OPT_FLAGS"
cd "$BLD"
if [ ! -f "$BLD/ffbuild/config.mak" ] || [ "${RECONFIGURE:-0}" = "1" ]; then
"$SRC/configure" \
    --prefix=/usr \
    --arch=aarch64 \
    --target-os=linux \
    --enable-cross-compile \
    --cross-prefix=aarch64-linux-gnu- \
    --sysroot="$SYSROOT" \
    --pkg-config="$PKGW" \
    --extra-cflags="-O2 -I$SYSROOT/usr/include -I$SYSROOT/usr/include/libdrm" \
    --extra-ldflags="-L$SYSROOT/usr/lib -Wl,-rpath-link,$SYSROOT/usr/lib" \
    --enable-gpl \
    --enable-version3 \
    --enable-shared \
    --disable-static \
    --disable-debug \
    --disable-doc \
    --enable-v4l2-m2m \
    --disable-decoder=magicyuv \
    $OPT_FLAGS
fi

# Fallback host compiler via aarch64 cross-compiler + qemu-aarch64-static if host gcc cannot link
MAKE_EXTRA=()
if ! printf 'int main(void){return 0;}\n' | gcc -x c - -o "$BLD/ffbuild/.host_test" 2>/dev/null; then
    HOSTW="$BLD/aarch64-hostcc"
    cat > "$HOSTW" <<EOF
#!/bin/sh
set -e
IS_COMPILE=0
OUT=""
PREV=""
ARGS=""
for a in "\$@"; do
    if [ "\$PREV" = "-o" ]; then
        OUT="\$a"
        PREV=""
        continue
    fi
    case "\$a" in
        -c|-E|-S) IS_COMPILE=1 ;;
        -o) PREV="-o"; continue ;;
    esac
done
if [ "\$IS_COMPILE" = 1 ] || [ -z "\$OUT" ]; then
    exec aarch64-linux-gnu-gcc --sysroot="$SYSROOT" "\$@"
fi
# Rewrite -o <out> to -o <out>.aarch64 and wrap with qemu-aarch64-static
set -- \$(
    PREV=""
    for a in "\$@"; do
        if [ "\$PREV" = "-o" ]; then
            printf '%s\n' "\${a}.aarch64"
            PREV=""
        else
            [ "\$a" = "-o" ] && PREV="-o"
            printf '%s\n' "\$a"
        fi
    done
)
aarch64-linux-gnu-gcc --sysroot="$SYSROOT" "\$@"
case "\$OUT" in /*) AB="\${OUT}.aarch64" ;; *) AB="$BLD/\${OUT}.aarch64" ;; esac
cat > "\$OUT" <<QEOF
#!/bin/sh
exec qemu-aarch64-static -L "$SYSROOT" "\$AB" "\\\$@"
QEOF
chmod +x "\$OUT"
EOF
    chmod +x "$HOSTW"
    rm -f "$BLD/libswscale/aarch64/ops_static" "$BLD/libswscale/aarch64/ops_static.o" "$BLD/ffbuild/bin2c" "$BLD/ffbuild/bin2c_host.o"
    MAKE_EXTRA=(HOSTCC="$HOSTW" HOSTLD="$HOSTW")
else
    rm -f "$BLD/ffbuild/.host_test"
fi

echo "== Building FFmpeg libraries (libavcodec/libavutil/libswresample/libavformat/libavfilter/libswscale/libavdevice) with -j$(nproc)"
make -j"$(nproc)" "${MAKE_EXTRA[@]}"

echo "== Staging into $STAGE"
rm -rf "$STAGE"
make "${MAKE_EXTRA[@]}" DESTDIR="$STAGE" install-libs install-progs
echo "== Built libraries:"
ls -lh "$STAGE/usr/lib"/libavcodec.so* "$STAGE/usr/lib"/libavutil.so* "$STAGE/usr/bin/ffmpeg"
