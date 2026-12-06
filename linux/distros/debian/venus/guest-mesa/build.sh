#!/bin/sh
# linux-x400 (Debian 13): builds the guest's libvulkan_virtio.so from Debian trixie's own Mesa 25.0.7-2+deb13u1 (the one Zink runs on there)
# with the dma-buf import added. The x400/venus/guest-mesa patches are for Mesa 26.0.8; these are rebased on 25.0.7 (see README).
# Needs sudo, debootstrap, qemu-user-static and the PC's network. Work dir: out/debian-mesabuild (a Debian trixie arm64 chroot under qemu).
# Output: out/debian-mesa-guest/libvulkan_virtio.so, which the session binds over the rootfs's one.
set -eu
cd "$(dirname "$0")/../../.."; ROOT=$PWD; W=$ROOT/out/debian-mesabuild; PD=$ROOT/x400-debian/venus/guest-mesa; V=25.0.7; DV=25.0.7-2+deb13u1
if [ ! -d "$W/usr/bin" ]; then
  sudo debootstrap --arch=arm64 --variant=minbase trixie "$W" http://deb.debian.org/debian
fi
[ -x "$W/usr/bin/qemu-aarch64-static" ] || sudo cp /usr/bin/qemu-aarch64-static "$W/usr/bin/"
sudo cp /etc/resolv.conf "$W/etc/resolv.conf"
sudo sh -c "cat > $W/etc/apt/sources.list" <<'S'
deb http://deb.debian.org/debian trixie main
deb-src http://deb.debian.org/debian trixie main
deb http://deb.debian.org/debian trixie-updates main
deb-src http://deb.debian.org/debian trixie-updates main
deb http://security.debian.org/debian-security trixie-security main
deb-src http://security.debian.org/debian-security trixie-security main
S
for m in proc sys dev; do mountpoint -q "$W/$m" || sudo mount --bind /$m "$W/$m"; done
sudo chroot "$W" /bin/bash -c 'export DEBIAN_FRONTEND=noninteractive; apt-get update -qq; apt-get install -y -qq --no-install-recommends ca-certificates dpkg-dev meson ninja-build gcc g++ pkg-config python3-mako python3-yaml python3-packaging python3-ply flex bison glslang-tools libdrm-dev libwayland-dev wayland-protocols libwayland-bin libexpat1-dev zlib1g-dev libzstd-dev libx11-dev libxcb1-dev libvulkan-dev libffi-dev libelf-dev libx11-xcb-dev libxcb-dri3-dev libxcb-present-dev libxcb-sync-dev libxshmfence-dev libxcb-xfixes0-dev libxcb-randr0-dev libxcb-shm0-dev'
# tar inside qemu fails on a syscall it lacks: the source is unpacked here, on the host. Debian's own patches touch nothing under src/virtio, so only the orig tarball is used.
sudo sh -c "cd $W/root && [ -d mesa-$V ] || { chroot $W /bin/bash -c 'cd /root && apt-get source --download-only mesa=$DV'; tar -xf mesa_$V.orig.tar.xz; for p in vtest-import-fd vtest-sync-export vtest-sync-pool; do patch -d mesa-$V -p1 < $PD/\$p.patch; done; }"
sudo chroot "$W" /bin/bash -c "cd /root/mesa-$V && { [ -d /root/b ] || meson setup /root/b -Dvulkan-drivers=virtio -Dgallium-drivers= -Dglx=disabled -Degl=disabled -Dgles1=disabled -Dgles2=disabled -Dopengl=false -Dgbm=disabled -Dplatforms=wayland -Dllvm=disabled -Dvideo-codecs= -Dbuildtype=release -Dvulkan-layers= -Dtools= -Dlmsensors=disabled; } && ninja -C /root/b src/virtio/vulkan/libvulkan_virtio.so"
# vtest-image-modifier.patch (vn_image.c): exportable OPTIMAL images are made with the LINEAR DRM modifier, the only way Samsung's Mali takes them. Applied to an
# already unpacked tree too, once (the dry run with -R tells if it is in).
sudo sh -c "cd $W/root/mesa-$V && { patch -p1 -R --dry-run -s < $PD/vtest-image-modifier.patch > /dev/null 2>&1 && echo 'vtest-image-modifier.patch: already applied' || patch -p1 < $PD/vtest-image-modifier.patch; }"
# vtest-wsi-stride.patch (wsi_common_wayland.c): a zero stride in zwp_linux_buffer_params_v1.add (the 1x1 probe images) makes KWin 6.3 kill the client with "importing the supplied dmabufs failed"
sudo sh -c "cd $W/root/mesa-$V && { patch -p1 -R --dry-run -s < $PD/vtest-wsi-stride.patch > /dev/null 2>&1 && echo 'vtest-wsi-stride.patch: already applied' || patch -p1 < $PD/vtest-wsi-stride.patch; }"
sudo chroot "$W" /bin/bash -c 'ninja -C /root/b src/virtio/vulkan/libvulkan_virtio.so'
mkdir -p "$ROOT/out/debian-mesa-guest"; sudo cp "$W/root/b/src/virtio/vulkan/libvulkan_virtio.so" "$ROOT/out/debian-mesa-guest/"; sudo chown "$(id -u):$(id -g)" "$ROOT/out/debian-mesa-guest/libvulkan_virtio.so"
ls -l "$ROOT/out/debian-mesa-guest/libvulkan_virtio.so"
