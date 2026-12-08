# Multi-Device Profiles (`devices/`)

Each supported Android device lives in `devices/<device_id>/` and declares its hardware-specific parameters in `device.env` plus any SoC/device-specific groups (such as `radio/`, `sensors/`, or `overlays/`).

All distro-agnostic runtime scripts, modular session launchers, display bridge, Turnip/VPU/libhybris stacks, shared hardware services, and distro rootfs builders live under `linux/`.

## Layout

```text
linux/
├── common/      # deploy.sh, guest_prepare.sh, guest_start.sh, session-inner.sh (entrypoint),
│                # build-host-bins.sh, build-guest-bins.sh, stamp-bins.sh, check-device.sh
├── session/     # Modular guest session launchers (common.sh, kde.sh, omarchy.sh, cosmic.sh)
│   └── patches/ # Versioned QML overrides & unified diffs + apply-qml-patches.sh
├── display/     # wlhost, jni, X400Display, capture, inputd
├── hw/          # Android AIDL hardware bridge (oneos_hw, oneos-hwd, pam_oneos.so)
├── turnip/      # Native Mesa Turnip KGSL Vulkan driver build (Qualcomm Adreno)
├── vpu/         # Qualcomm msm_vidc V4L2-M2M shim & FFmpeg DRM_PRIME patches
├── hybris/      # libhybris build & patches (shared, configured per GPU backend)
├── services/    # audio, camera, input, sensors, shortcuts, user, apps
├── venus/       # VirGL/Venus host & Vulkan layer (optional fallback)
├── docker/      # Pinned Ubuntu 24.04 + Android NDK r28c reproducible build container
└── distros/     # plasma-mobile, omarchy, arch, debian, ubuntu

devices/
└── <device_id>/
    ├── device.env   # Hardware profile validated by linux/common/check-device.sh
    ├── overlays/    # Optional device-specific OneOS framework overlays (see note below)
    ├── radio/       # Device/SoC-specific Wi-Fi / Bluetooth scripts (e.g. Exynos SCSC vs Qualcomm WCN)
    ├── sensors/     # Optional device-specific QML/DeX/hardware stage overrides
    └── HARDWARE.md  # Device bring-up notes & verification
```

> [!NOTE]
> **Overlay placeholders (`devices/<id>/overlays/`):** This repository never hosts proprietary Samsung/Android firmware or patched framework JARs. Any `services_patched.jar` or `guards.txt` checked into `devices/<id>/overlays/` is a small SHA-256 placeholder/manifest only — generate the real overlay from your own device's firmware with `scripts/make-overlays.sh` before deploying.

## On-Device Staging Contract (App-Ready)

`linux/common/deploy.sh` and the standalone Android app (`app-linux/`, `com.oneos.linux`) stage the active profile into `/data/local/tmp/oneos/`:

- `/data/local/tmp/oneos/guest_prepare.sh`
- `/data/local/tmp/oneos/guest_start.sh`
- `/data/local/tmp/oneos/linux/device.env` — active device profile (validated by `linux/common/check-device.sh`)
- `/data/local/tmp/oneos/linux/distro.env` — active distro profile (canonical `ONEOS_*` keys)
- `/data/local/tmp/oneos/linux/user.env` — optional user overrides written by `app-linux` (`ONEOS_SHARE=ro/rw/0`, DE, Hz, GPU, thermal cap, lockscreen)
- `/data/local/tmp/oneos/linux/BUILD.stamp` — SHA-256 + git rev stamp verified before deploy
- `/data/local/tmp/oneos/linux/session/` — modular guest session scripts & versioned QML patches
- `/data/local/tmp/oneos/linux/groups/<group>/` — merged shared (`linux/services/<group>/stage`) + device overrides (`devices/<id>/<group>/stage`)

## Usage

```sh
# Validate all device profiles
sh linux/common/check-device.sh --all

# Build Android host daemons (writes out/host-bins/BUILD.stamp)
sh linux/common/build-host-bins.sh

# Build guest binaries for a distro (writes out/<distro>/bins/BUILD.stamp)
sh linux/common/build-guest-bins.sh plasma-mobile

# Deploy to Galaxy S25 (Plasma Mobile + DeX; pure deploy, pass --build-host to rebuild host daemons)
sh linux/common/deploy.sh --device s25 --distro plasma-mobile

# Deploy to Galaxy Tab S10 Lite (Omarchy A)
sh linux/common/deploy.sh --device x400 --distro omarchy
```
