# OneOS Linux Reproducible Build Container

Pinned Ubuntu 24.04 + `aarch64-linux-gnu-gcc` + Android NDK `r28c` (`28.2.13676358`) + `qemu-user-static` + `meson`/`ninja`/`shellcheck` environment so `linux/` binaries and rootfs images build identically across machines.

## Build the image

```sh
docker build -t oneos-linux-builder linux/docker
```

## Run checks or builds inside the container

```sh
# Shell hygiene, device profile checks, and switcher contract tests (no privileges required)
docker run --rm -v "$PWD:/workspace" oneos-linux-builder \
  sh -c 'sh linux/common/check-device.sh --all && sh linux/test/check-switcher-contract.sh'

# Cross-compile guest binaries (writes out/<distro>/bins/BUILD.stamp)
docker run --rm -v "$PWD:/workspace" oneos-linux-builder \
  sh linux/common/build-guest-bins.sh plasma-mobile

# Build Android NDK host bridges (oneos_hw, oneos_bthci, oneos_ril, x400-audiod, x400-camd)
docker run --rm -v "$PWD:/workspace" oneos-linux-builder \
  sh -c 'sh linux/hw/build.sh && sh linux/bluetooth/build.sh && sh linux/cellular/build.sh'
```

Building full rootfs images (`build-rootfs.sh`) requires `--privileged` (for `chroot` and bind-mounting `/proc`, `/sys`, `/dev`).
