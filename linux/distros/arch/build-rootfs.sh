#!/bin/sh
# linux-x400: reproducible Arch Linux ARM (aarch64) + KDE Plasma 6 + native Mesa 25.0.7 (Zink/Venus) rootfs builder.
# Outputs a deterministic EROFS image: out/arch-rootfs.erofs (~1.5-2 GB, lz4hc) + package lockfile out/arch-packages.lock.
# Needs: sudo, qemu-user-static, curl, mkfs.erofs (erofs-utils), tar or bsdtar.
# Usage: sh linux/distros/arch/build-rootfs.sh [--de kde|cosmic|both] [--no-image] [--ext4] [--skip-mesa]
set -eu

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
ARCHDIR="$ROOT/linux/distros/arch"
. "$ARCHDIR/VERSIONS.env"

DE="${X400_DE_BUILD:-kde}"
NO_IMAGE=0
USE_EXT4=0
SKIP_MESA=0
while [ $# -gt 0 ]; do
    case "$1" in
        --de)        shift; DE="${1:-}" ;;
        --de=*)      DE="${1#--de=}" ;;
        --no-image)  NO_IMAGE=1 ;;
        --ext4)      USE_EXT4=1 ;;
        --skip-mesa) SKIP_MESA=1 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done
case "$DE" in kde|cosmic|both) ;; *) echo "ERROR: --de must be kde, cosmic, or both (got '$DE')" >&2; exit 2 ;; esac

OUT="$ROOT/out"
CACHE="$OUT/arch-cache"
TAG=""; [ "$DE" = cosmic ] && TAG="-cosmic"; [ "$DE" = both ] && TAG="-full"
R="$OUT/arch${TAG}-rootfs"
IMG_EROFS="$OUT/arch${TAG}-rootfs.erofs"
IMG_EXT4="$OUT/arch${TAG}-rootfs.ext4"
SIZE="${SIZE:-16G}"
mkdir -p "$OUT" "$CACHE"

command -v qemu-aarch64-static >/dev/null || { echo "ERROR: qemu-aarch64-static not found" >&2; exit 1; }
if [ "$NO_IMAGE" = 0 ] && [ "$USE_EXT4" = 0 ]; then
    command -v mkfs.erofs >/dev/null || { echo "ERROR: mkfs.erofs not found (install erofs-utils, or pass --ext4)" >&2; exit 1; }
fi

# 1. Fetch & verify pinned Mesa 25.0.7 tarball on host (reproducible SHA256)
MESA_TAR="$CACHE/mesa-${MESA_VERSION}.tar.xz"
if [ ! -f "$MESA_TAR" ]; then
    echo "== Downloading $MESA_URL"
    curl -fL --retry 3 -o "${MESA_TAR}.tmp" "$MESA_URL"
    mv "${MESA_TAR}.tmp" "$MESA_TAR"
fi
GOT_MESA_SHA=$(sha256sum "$MESA_TAR" | cut -d' ' -f1)
[ "$GOT_MESA_SHA" = "$MESA_SHA256" ] || {
    echo "ERROR: $MESA_TAR SHA256 mismatch (got $GOT_MESA_SHA, expected $MESA_SHA256)" >&2
    exit 1
}
echo "== Mesa ${MESA_VERSION} tarball verified ($GOT_MESA_SHA)"

# 2. Fetch Arch Linux ARM aarch64 base tarball (cached; optional ALARM_SHA256 verification)
ALARM_TAR="$CACHE/ArchLinuxARM-aarch64-latest.tar.gz"
if [ ! -f "$ALARM_TAR" ]; then
    echo "== Downloading $ALARM_URL"
    curl -fL --retry 3 -o "${ALARM_TAR}.tmp" "$ALARM_URL"
    mv "${ALARM_TAR}.tmp" "$ALARM_TAR"
fi
GOT_ALARM_SHA=$(sha256sum "$ALARM_TAR" | cut -d' ' -f1)
if [ -n "$ALARM_SHA256" ] && [ "$GOT_ALARM_SHA" != "$ALARM_SHA256" ]; then
    echo "ERROR: $ALARM_TAR SHA256 mismatch (got $GOT_ALARM_SHA, expected $ALARM_SHA256)" >&2
    exit 1
fi
echo "== ArchLinuxARM base tarball SHA256: $GOT_ALARM_SHA"

umnt() {
    sudo chroot "$R" /usr/bin/env LC_ALL=C gpgconf --homedir /etc/pacman.d/gnupg --kill gpg-agent 2>/dev/null || true
    for m in dev/pts dev sys proc; do
        mountpoint -q "$R/$m" 2>/dev/null && { sudo umount -l "$R/$m" 2>/dev/null || true; }
    done
    return 0
}
trap umnt EXIT

# 3. Bootstrap rootfs tree
if [ ! -x "$R/usr/bin/pacman" ]; then
    echo "== Extracting Arch Linux ARM rootfs into $R"
    sudo rm -rf "$R"
    sudo mkdir -p "$R"
    if command -v bsdtar >/dev/null; then
        sudo bsdtar -xpf "$ALARM_TAR" -C "$R"
    else
        sudo tar --numeric-owner -xpf "$ALARM_TAR" -C "$R"
    fi
fi

sudo cp /usr/bin/qemu-aarch64-static "$R/usr/bin/"
sudo rm -f "$R/etc/resolv.conf"
sudo cp /etc/resolv.conf "$R/etc/resolv.conf"

for m in proc sys dev; do
    mountpoint -q "$R/$m" || sudo mount --bind "/$m" "$R/$m"
done
mountpoint -q "$R/dev/pts" || sudo mount --bind /dev/pts "$R/dev/pts"

# 4. Configure pacman for Android 5.15 kernel (DisableSandbox, IgnorePkg, optional snapshot mirror)
sudo python3 - "$R/etc/pacman.conf" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
# Disable Landlock/UserNS sandbox (Android 5.15 kernel lacks USER_NS and Landlock)
if re.search(r'^#?\s*DisableSandbox\b', s, re.M):
    s = re.sub(r'^#?\s*DisableSandbox\b.*', 'DisableSandbox', s, flags=re.M)
else:
    s = s.replace('[options]\n', '[options]\nDisableSandbox\n', 1)
# Disable CheckSpace inside chroot/overlayfs
s = re.sub(r'^\s*CheckSpace\b', '#CheckSpace', s, flags=re.M)
# Protect custom native mesa-x400 from accidental rolling upgrades
if re.search(r'^#?\s*IgnorePkg\s*=', s, re.M):
    s = re.sub(r'^#?\s*IgnorePkg\s*=.*', 'IgnorePkg = mesa-x400 mesa vulkan-virtio', s, count=1, flags=re.M)
else:
    s = s.replace('[options]\n', '[options]\nIgnorePkg = mesa-x400 mesa vulkan-virtio\n', 1)
p.write_text(s)
PY

if [ -n "$ARCH_SNAPSHOT_DATE" ]; then
    echo "== Pinning Arch Linux ARM mirror to snapshot $ARCH_SNAPSHOT_DATE"
    printf 'Server = %s/%s/$repo\n' "$ARCH_SNAPSHOT_BASE" "$ARCH_SNAPSHOT_DATE" | sudo tee "$R/etc/pacman.d/mirrorlist" >/dev/null
fi

# 5. Initialize keys, drop unused kernel/firmware (tablet uses Samsung's 5.15 kernel), upgrade base
sudo chroot "$R" /usr/bin/env LC_ALL=C sh -c '
    set -eu
    if [ ! -f /etc/pacman.d/gnupg/trustdb.gpg ]; then
        pacman-key --init
        pacman-key --populate archlinuxarm
        gpgconf --homedir /etc/pacman.d/gnupg --kill gpg-agent 2>/dev/null || true
    fi
    pacman -Rdd --noconfirm linux-aarch64 linux-firmware 2>/dev/null || true
    # Ensure Android inet group (3003) exists and alpm belongs to it for pacman >= 7.0 downloads on tablet
    getent group 3003 >/dev/null || groupadd -g 3003 inet
    id alpm >/dev/null 2>&1 && usermod -aG 3003 alpm || true
    # Replace dbus-broker with dbus-daemon (no systemd PID 1 in chroot)
    pacman -Rdd --noconfirm dbus-broker-units dbus-broker 2>/dev/null || true
    pacman -Sy --noconfirm --needed --ask=4 dbus dbus-daemon-units
    pacman -Su --noconfirm --ask=4
    rm -rf /var/cache/pacman/pkg/*
'

# 6. Install curated desktop & hardware packages (cleaning pkg cache immediately to minimize peak disk usage)
case "$DE" in
    cosmic) PKG_FILES="$ARCHDIR/PACKAGES.cosmic" ;;
    both)   PKG_FILES="$ARCHDIR/PACKAGES $ARCHDIR/PACKAGES.cosmic" ;;
    *)      PKG_FILES="$ARCHDIR/PACKAGES" ;;
esac
PKGS=$(sed 's/#.*//' $PKG_FILES | tr -s ' \t\n' ' ' | sed 's/^ *//; s/ *$//')
echo "== Installing packages ($DE) into Arch rootfs"
sudo chroot "$R" /usr/bin/env LC_ALL=C sh -c "pacman -S --noconfirm --needed --ask=4 $PKGS && rm -rf /var/cache/pacman/pkg/*"

# 7. Build (or reuse cached) and install native mesa-x400 (Mesa 25.0.7 + Venus vtest dma-buf + Zink source fixes)
if [ "$SKIP_MESA" = 0 ]; then
    MESA_PKG="$CACHE/mesa-x400-${MESA_VERSION}-1-aarch64.pkg.tar"
    if [ ! -f "$MESA_PKG" ]; then
        echo "== Building native mesa-x400 (Mesa ${MESA_VERSION}, LLVM=${X400_MESA_LLVM})"
        sudo chroot "$R" /usr/bin/env LC_ALL=C sh -c '
            pacman -S --noconfirm --needed base-devel meson ninja bison flex glslang python-mako python-packaging python-yaml libxrandr xorgproto libglvnd && rm -rf /var/cache/pacman/pkg/*
        '
        MB="$R/tmp/mesa-x400-build"
        sudo rm -rf "$MB"
        sudo mkdir -p "$MB"
        sudo cp "$ARCHDIR/mesa-x400/PKGBUILD" "$ARCHDIR/mesa-x400/patch-zink-src.py" "$MESA_TAR" "$MB/"
        for vp in vtest-import-fd.patch vtest-sync-export.patch vtest-sync-pool.patch vtest-image-modifier.patch vtest-wsi-stride.patch; do
            sudo cp "$ROOT/linux/distros/debian/venus/guest-mesa/$vp" "$MB/"
        done
        sudo chroot "$R" /usr/bin/env LC_ALL=C X400_MESA_LLVM="$X400_MESA_LLVM" SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH" sh -c '
            set -eu
            id x400bld >/dev/null 2>&1 || useradd -m -G wheel x400bld
            chown -R x400bld:x400bld /tmp/mesa-x400-build
            su -s /bin/bash x400bld -c "cd /tmp/mesa-x400-build && PKGEXT=.pkg.tar X400_MESA_LLVM=$X400_MESA_LLVM SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH makepkg --noconfirm --skippgpcheck"
        '
        sudo cp "$MB"/mesa-x400-*.pkg.tar* "$MESA_PKG"
        sudo chown "$(id -u):$(id -g)" "$MESA_PKG"
    else
        echo "== Reusing cached $MESA_PKG"
    fi
    sudo cp "$MESA_PKG" "$R/tmp/mesa-x400.pkg.tar"
    sudo chroot "$R" /usr/bin/env LC_ALL=C sh -c '
        set -eu
        pacman -U --noconfirm --ask=4 --overwrite "*" /tmp/mesa-x400.pkg.tar
        userdel -r x400bld 2>/dev/null || true
        rm -rf /tmp/mesa-x400-build /tmp/mesa-x400.pkg.tar
    '
fi

# 8. Install pacman hooks, locale, WirePlumber config, keyboard config, resolv.conf symlink
sudo mkdir -p "$R/etc/pacman.d/hooks" "$R/etc/wireplumber/wireplumber.conf.d" "$R/etc/xdg" "$R/etc/sudoers.d"
sudo cp "$ARCHDIR/hooks/99-x400-kwin-caps.hook" "$R/etc/pacman.d/hooks/"
for d in "$ROOT"/linux/services/*/image-conf; do
    [ -d "$d" ] || continue
    sudo cp "$d"/*.conf "$R/etc/wireplumber/wireplumber.conf.d/"
done

# Strip CAP_SYS_NICE from kwin_wayland in the base image too
sudo chroot "$R" /usr/bin/env LC_ALL=C sh -c 'setcap -r /usr/bin/kwin_wayland 2>/dev/null || true'

# Locale
sudo sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' "$R/etc/locale.gen"
printf 'LANG=en_US.UTF-8\n' | sudo tee "$R/etc/locale.conf" >/dev/null
sudo chroot "$R" /usr/bin/env LC_ALL=C locale-gen

# On-screen keyboard config (prefer org.kde.plasma.keyboard.desktop, never kcm_* settings modules)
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

# Record exact installed package lockfile for reproducibility auditing
sudo chroot "$R" /usr/bin/env LC_ALL=C pacman -Q > "$OUT/arch${TAG}-packages.lock"
echo "== Recorded $(wc -l < "$OUT/arch${TAG}-packages.lock") packages in $OUT/arch${TAG}-packages.lock"

# Clean caches and restore NetworkManager resolv.conf symlink
sudo chroot "$R" /usr/bin/env LC_ALL=C sh -c 'rm -rf /var/cache/pacman/pkg/* /tmp/* /var/tmp/*'
umnt
sudo rm -f "$R/usr/bin/qemu-aarch64-static" "$R/etc/resolv.conf"
sudo ln -s /run/NetworkManager/resolv.conf "$R/etc/resolv.conf"

[ "$NO_IMAGE" = 1 ] && exit 0

if [ "$USE_EXT4" = 1 ]; then
    echo "== Packing ext4 image $IMG_EXT4 ($SIZE)"
    sudo rm -f "$IMG_EXT4"
    sudo truncate -s "$SIZE" "$IMG_EXT4"
    sudo mkfs.ext4 -q -F -L archroot -d "$R" "$IMG_EXT4"
    sudo chown "$(id -u):$(id -g)" "$IMG_EXT4"
    ls -lh "$IMG_EXT4"
else
    EROFS_COMP="${EROFS_COMP:-lz4hc,6}"
    echo "== Packing deterministic EROFS image $IMG_EROFS (${EROFS_COMP} -C65536 -b4096 -T${SOURCE_DATE_EPOCH})"
    sudo rm -f "$IMG_EROFS"
    sudo mkfs.erofs -z"${EROFS_COMP}" -C65536 -b4096 -T"${SOURCE_DATE_EPOCH}" -U 40000000-0000-4000-8000-000000000400 -L archroot "$IMG_EROFS" "$R"
    sudo chown "$(id -u):$(id -g)" "$IMG_EROFS"
    command -v fsck.erofs >/dev/null && fsck.erofs "$IMG_EROFS"
    ls -lh "$IMG_EROFS"
    sha256sum "$IMG_EROFS" | tee "$OUT/arch-rootfs.erofs.sha256"
fi
