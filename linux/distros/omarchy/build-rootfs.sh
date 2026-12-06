#!/bin/sh
# linux-x400: reproducible clean Arch Linux ARM (aarch64) + Omarchy A (labwc + wlroots 0.20 + Quickshell)
# rootfs builder for Samsung Galaxy Tab S10 Lite (SM-X400).
# Outputs a standalone direct-RW ext4 image: out/omarchy-rootfs.ext4 + out/omarchy-packages.lock.
# Zero KDE, zero COSMIC, zero Apple-GPU Mesa fork (uses native Mali-G68 libhybris from /opt/hybris).
# Needs: sudo, qemu-user-static, curl, mkfs.ext4 (e2fsprogs), tar or bsdtar, python3.
# Usage: sh linux/distros/omarchy/build-rootfs.sh [--no-image] [--erofs]
set -eu

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
OMDIR="$ROOT/linux/distros/omarchy"
. "$OMDIR/VERSIONS.env"

NO_IMAGE=0
USE_EROFS=0
while [ $# -gt 0 ]; do
    case "$1" in
        --no-image) NO_IMAGE=1 ;;
        --erofs)    USE_EROFS=1 ;;
        --ext4)     USE_EROFS=0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

OUT="$ROOT/out"
CACHE="$OUT/arch-cache"
R="$OUT/omarchy-rootfs"
IMG_EXT4="$OUT/omarchy-rootfs.ext4"
IMG_EROFS="$OUT/omarchy-rootfs.erofs"
mkdir -p "$OUT" "$CACHE"

command -v qemu-aarch64-static >/dev/null || { echo "ERROR: qemu-aarch64-static not found" >&2; exit 1; }
if [ "$NO_IMAGE" = 0 ] && [ "$USE_EROFS" = 1 ]; then
    command -v mkfs.erofs >/dev/null || { echo "ERROR: mkfs.erofs not found (install erofs-utils, or omit --erofs)" >&2; exit 1; }
fi

# 1. Fetch Arch Linux ARM aarch64 base tarball (shared cache with x400-arch)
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

# 2. Bootstrap clean Arch Linux ARM rootfs tree
if [ ! -x "$R/usr/bin/pacman" ]; then
    echo "== Extracting clean Arch Linux ARM rootfs into $R"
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

# 3. Configure pacman for Android 5.15 kernel (DisableSandbox, #CheckSpace, IgnorePkg = mesa)
sudo python3 - "$R/etc/pacman.conf" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
if re.search(r'^#?\s*DisableSandbox\b', s, re.M):
    s = re.sub(r'^#?\s*DisableSandbox\b.*', 'DisableSandbox', s, flags=re.M)
else:
    s = s.replace('[options]\n', '[options]\nDisableSandbox\n', 1)
s = re.sub(r'^\s*CheckSpace\b', '#CheckSpace', s, flags=re.M)
if re.search(r'^#?\s*IgnorePkg\s*=', s, re.M):
    s = re.sub(r'^#?\s*IgnorePkg\s*=.*', 'IgnorePkg = mesa', s, count=1, flags=re.M)
else:
    s = s.replace('[options]\n', '[options]\nIgnorePkg = mesa\n', 1)
p.write_text(s)
PY

# 4. Initialize pacman keyring, drop unused kernel/firmware, install dbus-daemon, upgrade base
sudo chroot "$R" /usr/bin/env LC_ALL=C sh -c '
    set -eu
    if [ ! -f /etc/pacman.d/gnupg/trustdb.gpg ]; then
        pacman-key --init
        pacman-key --populate archlinuxarm
        gpgconf --homedir /etc/pacman.d/gnupg --kill gpg-agent 2>/dev/null || true
    fi
    pacman -Rdd --noconfirm linux-aarch64 linux-firmware 2>/dev/null || true
    # Android kernel inet group (3003) so pacman >= 7.0 DownloadUser (alpm) can open sockets on tablet
    getent group 3003 >/dev/null || groupadd -g 3003 inet
    id alpm >/dev/null 2>&1 && usermod -aG 3003 alpm || true
    # Use dbus-daemon instead of dbus-broker (no systemd PID 1 in chroot)
    pacman -Rdd --noconfirm dbus-broker-units dbus-broker 2>/dev/null || true
    pacman -Sy --noconfirm --needed --ask=4 dbus dbus-daemon-units
    pacman -Su --noconfirm --ask=4
    rm -rf /var/cache/pacman/pkg/*
'

# 5. Install Arch Linux ARM base packages + stock Arch `mesa` BEFORE enabling [orchard]
BASE_PKGS=$(sed 's/#.*//' "$OMDIR/PACKAGES.base" | tr -s ' \t\n' ' ' | sed 's/^ *//; s/ *$//')
echo "== Installing Arch Linux ARM base + stock mesa into $R"
sudo chroot "$R" /usr/bin/env LC_ALL=C sh -c "pacman -S --noconfirm --needed --ask=4 $BASE_PKGS && rm -rf /var/cache/pacman/pkg/*"

# 6. Enable [orchard] and [omarchy] repositories and import Omarchy GPG signing key
sudo cp "$OMDIR/omarchy-pkgs.asc" "$R/tmp/omarchy-pkgs.asc"
sudo chroot "$R" /usr/bin/env LC_ALL=C OMARCHY_GPG_FPR="$OMARCHY_GPG_FPR" sh -c '
    set -eu
    pacman-key --add /tmp/omarchy-pkgs.asc
    pacman-key --lsign-key "$OMARCHY_GPG_FPR"
    gpgconf --homedir /etc/pacman.d/gnupg --kill gpg-agent 2>/dev/null || true
    rm -f /tmp/omarchy-pkgs.asc
'
sudo python3 - "$R/etc/pacman.conf" "$ORCHARD_REPO_URL" "$OMARCHY_REPO_URL" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
orchard_url, omarchy_url = sys.argv[2], sys.argv[3]
s = p.read_text()
if '[orchard]' not in s:
    block = (
        "[orchard]\n"
        "SigLevel = Optional TrustAll\n"
        f"Server = {orchard_url}\n\n"
        "[omarchy]\n"
        f"Server = {omarchy_url}\n\n"
    )
    assert '[core]' in s, "Expected [core] in pacman.conf"
    s = s.replace('[core]', block + '[core]', 1)
    p.write_text(s)
PY

# 7. Install Omarchy A + tablet-patched labwc/wlroots0.20 + Omafox + Omactivity + Folio-touch + Omacalc
# Stock Arch `mesa` is already installed & protected by IgnorePkg, so [orchard]'s Apple Mesa is NOT pulled.
OM_PKGS=$(sed 's/#.*//' "$OMDIR/PACKAGES.omarchy" | tr -s ' \t\n' ' ' | sed 's/^ *//; s/ *$//')
echo "== Installing Omarchy A desktop packages from [orchard] and [omarchy]"
sudo chroot "$R" /usr/bin/env LC_ALL=C sh -c "pacman -Sy --noconfirm --needed --ask=4 $OM_PKGS && rm -rf /var/cache/pacman/pkg/*"

# Verify stock Arch Mesa was preserved (no Apple PowerVR driver installed)
if [ -e "$R/usr/lib/libvulkan_powervr_mesa.so" ]; then
    echo "ERROR: [orchard] Apple Mesa was pulled unexpectedly!" >&2
    exit 1
fi
echo "== Verified stock Arch mesa preserved (SM-X400 uses native Mali-G68 libhybris)"

# 8. Remove Apple-specific WirePlumber speaker/mic profiles and install SM-X400 WirePlumber configs
sudo rm -f "$R"/etc/wireplumber/wireplumber.conf.d/61-omarchy-a-*.conf \
           "$R"/etc/wireplumber/wireplumber.conf.d/63-omarchy-a-ipad-pro2-*.conf
sudo mkdir -p "$R/etc/wireplumber/wireplumber.conf.d"
for d in "$ROOT"/linux/services/*/image-conf; do
    [ -d "$d" ] || continue
    sudo cp "$d"/*.conf "$R/etc/wireplumber/wireplumber.conf.d/"
done

# 9. Apply Omarchy overlay (PAM lock service, scale helper, audio/backlight helpers, labwc autostart)
echo "== Applying linux/distros/omarchy/overlay"
sudo cp -a "$OMDIR/overlay/." "$R/"
sudo chmod 644 "$R/etc/pam.d/omarchy-lock-password"
sudo chmod 755 "$R/usr/local/bin/omarchy-panel-scale" \
               "$R/usr/local/bin/x400-omarchy-scale" \
               "$R/usr/local/bin/omarchy-system" \
               "$R/usr/local/bin/omarchy-audio-output-sink" \
               "$R/usr/local/bin/omarchy-hw-display" \
               "$R/usr/local/bin/xdg-terminal-exec" \
               "$R/etc/skel/.config/labwc/autostart"
# Patch Omarchy shell QML for SM-X400 (fix launcher follow/close deadlock & defer open probes)
sudo python3 "$OMDIR/patch-omarchy-shell.py" "$R"
# Ensure PAM unix_chkpwd keeps setuid bit so user x400 can authenticate lock screen via /etc/shadow
[ -f "$R/usr/bin/unix_chkpwd" ] && sudo chmod 4755 "$R/usr/bin/unix_chkpwd"

# 10. Locale (en_US.UTF-8) & hostname
sudo sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' "$R/etc/locale.gen"
printf 'LANG=en_US.UTF-8\n' | sudo tee "$R/etc/locale.conf" >/dev/null
printf 'omarchy-x400\n' | sudo tee "$R/etc/hostname" >/dev/null
sudo chroot "$R" /usr/bin/env LC_ALL=C locale-gen

# Mask archlinux-keyring-wkd-sync.timer (same optimization as Omarchy A: avoids CPU churn for x86 keys)
sudo mkdir -p "$R/etc/systemd/system"
sudo ln -sf /dev/null "$R/etc/systemd/system/archlinux-keyring-wkd-sync.timer"

# 11. Record exact package lockfile for reproducibility
sudo chroot "$R" /usr/bin/env LC_ALL=C pacman -Q > "$OUT/omarchy-packages.lock"
echo "== Recorded $(wc -l < "$OUT/omarchy-packages.lock") packages in $OUT/omarchy-packages.lock"

# 12. Clean caches and restore NetworkManager resolv.conf symlink
sudo chroot "$R" /usr/bin/env LC_ALL=C sh -c 'rm -rf /var/cache/pacman/pkg/* /tmp/* /var/tmp/*'
umnt
sudo rm -f "$R/usr/bin/qemu-aarch64-static" "$R/etc/resolv.conf"
sudo ln -s /run/NetworkManager/resolv.conf "$R/etc/resolv.conf"

[ "$NO_IMAGE" = 1 ] && exit 0

if [ "$USE_EROFS" = 1 ]; then
    EROFS_COMP="${EROFS_COMP:-lz4hc,6}"
    echo "== Packing EROFS image $IMG_EROFS"
    sudo rm -f "$IMG_EROFS"
    sudo mkfs.erofs -z"${EROFS_COMP}" -C65536 -b4096 -T"${SOURCE_DATE_EPOCH}" -U 40000000-0000-4000-8000-000000000401 -L omarchyroot "$IMG_EROFS" "$R"
    sudo chown "$(id -u):$(id -g)" "$IMG_EROFS"
    ls -lh "$IMG_EROFS"
else
    echo "== Packing direct-RW ext4 image $IMG_EXT4 ($SIZE)"
    sudo rm -f "$IMG_EXT4"
    sudo truncate -s "$SIZE" "$IMG_EXT4"
    sudo mkfs.ext4 -q -F -L omarchyroot -d "$R" "$IMG_EXT4"
    sudo chown "$(id -u):$(id -g)" "$IMG_EXT4"
    ls -lh "$IMG_EXT4"
fi
