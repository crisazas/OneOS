#!/bin/sh
# Builds out/debian-rootfs.ext4 (Debian 13 trixie arm64 + KDE Plasma 6.3 + Mesa 25.0 native, no /opt/mesa25) from out/debian-rootfs.
# Same package logic as x400/rootfs-extras.sh (x400/PACKAGES, x400/*/PACKAGES minus x400/NOT-IN-IMAGE), names translated for trixie (see MISSING.md).
# Needs sudo, debootstrap and qemu-user-static. Usage: x400-debian/build-rootfs.sh [--no-image]
set -eu
cd "$(dirname "$0")/.."
OUT=$PWD/out; R=$OUT/debian-rootfs; IMG=$OUT/debian-rootfs.ext4; SIZE=${SIZE:-6G}
BASE="plasma-desktop kwin-wayland dbus-x11 dbus-user-session mesa-vulkan-drivers libgl1-mesa-dri libegl1 libgles2 libgbm1 vulkan-tools mesa-utils libinput-tools xwayland konsole dolphin kate fonts-noto-core pipewire wireplumber libpipewire-0.3-dev libwayland-dev plasma-wayland-protocols libwayland-bin kscreen iproute2 iputils-ping ca-certificates locales sudo vkmark pipewire-pulse qt6-wayland"
# trixie has no plasma-keyboard: Maliit and Qt Virtual Keyboard instead (MISSING.md)
KBD="maliit-keyboard qt6-virtualkeyboard-plugin qml6-module-qtquick-virtualkeyboard"
PKGS=$( { echo $BASE; cat x400/PACKAGES x400/*/PACKAGES 2>/dev/null | sed 's/#.*//' | tr -s ' \t\n' '\n' | grep -v '^$' | sort -u | grep -v -x -F -f x400/NOT-IN-IMAGE 2>/dev/null | sed "s/^plasma-keyboard\$/$KBD/"; } | tr -s ' \t\n' '\n' | grep -v '^$' | sort -u | tr '\n' ' ')
umnt() { for m in dev sys proc; do mountpoint -q "$R/$m" && { sudo mount --make-rslave "$R/$m"; sudo umount -R "$R/$m"; }; done; return 0; }
trap umnt EXIT
if [ ! -x "$R/usr/bin/dpkg" ]; then
  sudo rm -rf "$R"; sudo debootstrap --arch=arm64 --variant=minbase trixie "$R" http://deb.debian.org/debian
fi
sudo cp /usr/bin/qemu-aarch64-static "$R/usr/bin/"; sudo cp /etc/resolv.conf "$R/etc/resolv.conf"
for m in proc sys dev; do mountpoint -q "$R/$m" || sudo mount --rbind /$m "$R/$m"; done
# nothing may start a daemon inside the chroot while installing (it shares the host's /proc, /sys and network)
printf '#!/bin/sh\nexit 101\n' | sudo tee "$R/usr/sbin/policy-rc.d" >/dev/null; sudo chmod 755 "$R/usr/sbin/policy-rc.d"
# falkon's postinst may link into /usr/share/qt5 (a Qt5 leftover)
sudo mkdir -p "$R/usr/share/qt5"
sudo chroot "$R" /usr/bin/env DEBIAN_FRONTEND=noninteractive LC_ALL=C sh -c "apt-get update -qq && apt-get install -y --no-install-recommends $PKGS && apt-get clean && rm -rf /var/lib/apt/lists/*"
sudo rm -f "$R/usr/sbin/policy-rc.d"
sudo sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' "$R/etc/locale.gen"
sudo chroot "$R" /usr/bin/env LC_ALL=C sh -c "locale-gen && update-locale LANG=en_US.UTF-8"
sudo mkdir -p "$R/etc/sudoers.d"
# config files the groups want inside the (read-only) image: x400/<group>/image-conf/*.conf for WirePlumber, and the keyboard's kwinrc
for d in x400/*/image-conf; do [ -d "$d" ] || continue
  sudo mkdir -p "$R/etc/wireplumber/wireplumber.conf.d"; sudo cp "$d"/*.conf "$R/etc/wireplumber/wireplumber.conf.d/"
done
if [ -f x400/input/kwinrc-keyboard ]; then
  sudo mkdir -p "$R/etc/xdg"
  # KWin starts the input method named by this key; point it at the one trixie ships
  KD=$(ls "$R"/usr/share/applications/*maliit*keyboard*.desktop 2>/dev/null | head -n1 || true)
  if [ -n "$KD" ]; then
    grep -v '^#' x400/input/kwinrc-keyboard | sed "s|^InputMethod=.*|InputMethod=${KD#$R}|" | sudo tee "$R/etc/xdg/kwinrc" >/dev/null
  else
    echo "WARNING: no Maliit keyboard .desktop found, /etc/xdg/kwinrc not written"
  fi
fi
# Zink refuses dmabufs with the INVALID modifier on this driver; KWin 6.3.6's clients send them (see patch-zink-linear.py). The image keeps the patched library too: deploy.sh
# also binds it over the image's own, so an image built before this step still works
LG=$(ls "$R"/usr/lib/aarch64-linux-gnu/libgallium-25.0.7-*.so 2>/dev/null | head -n1 || true)
[ -n "$LG" ] && sudo python3 "$(dirname "$0")/patch-zink-linear.py" "$LG" || echo "WARNING: libgallium 25.0.7 not found or not the expected build: not patched"
sudo chroot "$R" apt-get clean; sudo rm -rf "$R/var/lib/apt/lists/"* "$R/var/cache/apt/"*.bin
umnt
sudo rm -f "$R/usr/bin/qemu-aarch64-static" "$R/etc/resolv.conf"
echo "installed: $PKGS"
[ "${1:-}" = --no-image ] && exit 0
sudo rm -f "$IMG"; sudo truncate -s "$SIZE" "$IMG"
sudo mkfs.ext4 -q -F -L linuxroot -d "$R" "$IMG"
sudo chown "$(id -u):$(id -g)" "$IMG"
ls -ls "$IMG"
