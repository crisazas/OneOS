#!/bin/sh
# OneOS Linux: reproducible Arch Linux ARM (aarch64) + KDE Plasma Mobile + stock Mesa (Zink/Turnip)
# rootfs builder for direct DRM/KMS phones (e.g. Galaxy S25 SM-S931B).
# Outputs a standalone direct-RW ext4 image: out/plasma-mobile-rootfs.ext4 + out/plasma-mobile-packages.lock.
# Usage: sh linux/distros/plasma-mobile/build-rootfs.sh [--no-image] [--erofs|--ext4] [--gzip]
set -eu

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
PMDIR="$ROOT/linux/distros/plasma-mobile"
# shellcheck disable=SC1091
. "$PMDIR/VERSIONS.env"

NO_IMAGE=0
USE_EROFS=0
DO_GZIP=0
while [ $# -gt 0 ]; do
    case "$1" in
        --no-image) NO_IMAGE=1 ;;
        --erofs)    USE_EROFS=1 ;;
        --ext4)     USE_EROFS=0 ;;
        --gzip)     DO_GZIP=1 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

OUT="$ROOT/out"
CACHE="$OUT/arch-cache"
R="$OUT/plasma-mobile-rootfs"
IMG_EXT4="$OUT/plasma-mobile-rootfs.ext4"
IMG_EROFS="$OUT/plasma-mobile-rootfs.erofs"
TAR="$CACHE/ArchLinuxARM-aarch64-latest.tar.gz"
mkdir -p "$OUT" "$CACHE"

command -v qemu-aarch64-static >/dev/null || { echo "ERROR: install qemu-user-static" >&2; exit 1; }
command -v mkfs.ext4 >/dev/null || { echo "ERROR: install e2fsprogs" >&2; exit 1; }

if [ ! -f "$TAR" ]; then
    echo "== Downloading Arch Linux ARM aarch64 tarball..."
    curl -fL --retry 3 -o "$TAR.tmp" "$ALARM_URL"
    mv "$TAR.tmp" "$TAR"
fi

umnt() {
    for m in dev/pts dev sys proc; do
        mountpoint -q "$R/$m" 2>/dev/null && { sudo umount -l "$R/$m" 2>/dev/null || true; }
    done
    return 0
}
trap umnt EXIT

echo "== Extracting fresh base into $R"
umnt
sudo rm -rf "$R"
sudo mkdir -p "$R"
if command -v bsdtar >/dev/null; then
    sudo bsdtar -xpf "$TAR" -C "$R"
else
    sudo tar --numeric-owner -xpf "$TAR" -C "$R"
fi

sudo cp /usr/bin/qemu-aarch64-static "$R/usr/bin/"
sudo rm -f "$R/etc/resolv.conf"
sudo cp /etc/resolv.conf "$R/etc/resolv.conf"
for m in proc sys dev; do sudo mount --bind "/$m" "$R/$m"; done
sudo mount --bind /dev/pts "$R/dev/pts"

# Remove kernel/firmware packages we don't use inside Android chroot
sudo chroot "$R" /usr/bin/env LC_ALL=C sh -c '
    set -eu
    pacman-key --init
    pacman-key --populate archlinuxarm
    sed -i "s/^CheckSpace/#CheckSpace/" /etc/pacman.conf
    grep -q "^DisableSandbox" /etc/pacman.conf || sed -i "/^\[options\]/a DisableSandbox" /etc/pacman.conf
    for p in $(pacman -Qq | grep -E "^(linux-aarch64|linux-firmware)" || true); do
        pacman -Rdd --noconfirm "$p" || true
    done
    pacman -Syu --noconfirm
'

PKGS=$(grep -v -E '^\s*(#|$)' "$PMDIR/PACKAGES" | tr '\n' ' ')
echo "== Installing Plasma Mobile packages..."
sudo chroot "$R" /usr/bin/env LC_ALL=C sh -c "
    set -eu
    pacman -S --noconfirm --needed $PKGS
    setcap -r /usr/bin/kwin_wayland 2>/dev/null || true
    # Strip SUID/SGID from helper binaries (Samsung Knox KDP panics the hypervisor with WPON
    # if an unprivileged UID executes any SUID/SGID binary such as utempter or chrome-sandbox)
    # and write the O(1) runtime stamp so first boot does not walk the filesystem again.
    find /usr/bin /usr/lib /opt -xdev -type f \( -perm -4000 -o -perm -2000 \) -exec chmod a-s {} + 2>/dev/null || true
    : > /var/lib/oneos-kdp-nosuid.stamp
"

# WirePlumber & on-screen keyboard config
sudo mkdir -p "$R/etc/wireplumber/wireplumber.conf.d" "$R/etc/xdg" "$R/etc/pacman.d/hooks"
for d in "$ROOT"/linux/services/*/image-conf; do
    [ -d "$d" ] || continue
    sudo cp "$d"/*.conf "$R/etc/wireplumber/wireplumber.conf.d/"
done
for hk in "$ROOT"/linux/distros/arch/hooks/*.hook; do
    [ -f "$hk" ] && sudo cp "$hk" "$R/etc/pacman.d/hooks/"
done
if [ -f "$ROOT/linux/services/input/kwinrc-keyboard" ]; then
    KD=""
    for cand in "$R/usr/share/applications/org.kde.plasma.keyboard.desktop" \
                "$R/usr/share/applications/com.github.maliit.keyboard.desktop"; do
        [ -f "$cand" ] && { KD=$cand; break; }
    done
    if [ -n "$KD" ]; then
        grep -v '^#' "$ROOT/linux/services/input/kwinrc-keyboard" | sed "s|^InputMethod=.*|InputMethod=${KD#$R}|" | sudo tee "$R/etc/xdg/kwinrc" >/dev/null
    fi
fi

# Mobile Firefox UI (postmarketOS mobile-config-firefox, pinned to $MCF_COMMIT)
if [ -d "$R/usr/lib/firefox" ] && [ -n "${MCF_URL:-}" ]; then
    MCF_DIR="$CACHE/mobile-config-firefox"
    if [ ! -d "$MCF_DIR/.git" ]; then
        echo "== Cloning mobile-config-firefox..."
        git clone "$MCF_URL" "$MCF_DIR"
    fi
    if [ -n "${MCF_COMMIT:-}" ]; then
        if ! git -C "$MCF_DIR" cat-file -e "${MCF_COMMIT}^{commit}" 2>/dev/null; then
            git -C "$MCF_DIR" fetch --no-tags origin "$MCF_COMMIT"
        fi
        git -C "$MCF_DIR" checkout -q --force "$MCF_COMMIT"
    fi
    echo "== Installing mobile-config-firefox ($(git -C "$MCF_DIR" rev-parse --short HEAD)) into $R/usr/lib/firefox"
    sudo make -C "$MCF_DIR" DESTDIR="$R" FIREFOX_DIR=/usr/lib/firefox install
    printf '%s\n' \
        'pref("media.hardware-video-decoding.enabled", true);' \
        'pref("media.hardware-video-decoding.force-enabled", true);' \
        'pref("media.ffmpeg.vaapi.enabled", false);' \
        'pref("media.rdd-ffmpeg.enabled", true);' \
        'pref("widget.dmabuf.force-enabled", true);' \
        'pref("gfx.webrender.all", true);' | sudo tee "$R/usr/lib/firefox/defaults/pref/oneos-video.js" >/dev/null
fi

# Disable PipeWire module.rt so xdg-desktop-portal RTTimeUSecMax=0 never sets RLIMIT_RTTIME=0
# (which causes Android GKI kernels to SIGKILL PipeWire clients like plasma-camera via posix_cpu_timers_work).
for _pw_dir in client.conf.d client-rt.conf.d pipewire.conf.d pipewire-pulse.conf.d minimal.conf.d filter-chain.conf.d; do
    sudo mkdir -p "$R/etc/pipewire/$_pw_dir"
    printf '%s\n' \
        '# OneOS Linux: disable module.rt so xdg-desktop-portal RTTimeUSecMax=0 never sets RLIMIT_RTTIME=0' \
        'context.properties = {' \
        '    module.rt = false' \
        '}' | sudo tee "$R/etc/pipewire/$_pw_dir/99-oneos-no-rt-rlimit.conf" >/dev/null
    sudo chmod 644 "$R/etc/pipewire/$_pw_dir/99-oneos-no-rt-rlimit.conf"
done

# Apply versioned Plasma Mobile QML fixes (Qt 6.12 mobiletaskswitcher annotations,
# QuickSettings minimized-row startup race, KScreenOSDProvider) with explicit context verification.
sudo sh "$ROOT/linux/session/apply-qml-patches.sh" --root "$R" --sensors-dir ""

# Locale & hostname
sudo sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' "$R/etc/locale.gen"
printf 'LANG=en_US.UTF-8\n' | sudo tee "$R/etc/locale.conf" >/dev/null
printf 'plasma-mobile\n' | sudo tee "$R/etc/hostname" >/dev/null
sudo chroot "$R" /usr/bin/env LC_ALL=C locale-gen

# Lockfile
sudo chroot "$R" /usr/bin/env LC_ALL=C pacman -Q | tee "$OUT/plasma-mobile-packages.lock" >/dev/null
echo "== Recorded $(wc -l < "$OUT/plasma-mobile-packages.lock") packages in $OUT/plasma-mobile-packages.lock"

# Clean caches
sudo chroot "$R" /usr/bin/env LC_ALL=C sh -c 'rm -rf /var/cache/pacman/pkg/* /tmp/* /var/tmp/*'
umnt
sudo rm -f "$R/usr/bin/qemu-aarch64-static" "$R/etc/resolv.conf"
sudo ln -s /run/NetworkManager/resolv.conf "$R/etc/resolv.conf"

[ "$NO_IMAGE" = 1 ] && exit 0

if [ "$USE_EROFS" = 1 ]; then
    echo "== Packing EROFS image $IMG_EROFS"
    sudo rm -f "$IMG_EROFS"
    sudo mkfs.erofs -zlz4hc,6 -C65536 -b4096 -T"${SOURCE_DATE_EPOCH}" -L pmroot "$IMG_EROFS" "$R"
    sudo chown "$(id -u):$(id -g)" "$IMG_EROFS"
    IMG_OUT="$IMG_EROFS"
else
    echo "== Packing direct-RW ext4 image $IMG_EXT4 ($SIZE)"
    sudo rm -f "$IMG_EXT4"
    sudo truncate -s "$SIZE" "$IMG_EXT4"
    sudo E2FSPROGS_FAKE_TIME="${SOURCE_DATE_EPOCH}" mkfs.ext4 -q -F -L pmroot -U "${EXT4_UUID:-6f6e656f-7370-4d00-8000-000000000001}" -d "$R" "$IMG_EXT4"
    sudo chown "$(id -u):$(id -g)" "$IMG_EXT4"
    IMG_OUT="$IMG_EXT4"
fi
(cd "$OUT" && sha256sum "$(basename "$IMG_OUT")") > "${IMG_OUT}.sha256"
ls -lh "$IMG_OUT" "${IMG_OUT}.sha256"
if [ "$DO_GZIP" = 1 ]; then
    echo "== Compressing release image ${IMG_OUT}.gz (deterministic gzip -n) ..."
    gzip -n -c "$IMG_OUT" > "${IMG_OUT}.gz.tmp"
    mv -f "${IMG_OUT}.gz.tmp" "${IMG_OUT}.gz"
    (cd "$OUT" && sha256sum "$(basename "$IMG_OUT").gz") > "${IMG_OUT}.gz.sha256"
    ls -lh "${IMG_OUT}.gz" "${IMG_OUT}.gz.sha256"
fi
