# OneOS Linux Stack (`linux/` + `devices/`)

This branch (`linux`) extends OneOS to boot a **full GNU/Linux desktop or mobile OS** (Arch Linux ARM, KDE Plasma Mobile + isolated KDE Plasma Desktop DeX, Omarchy A, COSMIC, Debian, Ubuntu) inside an in-place chroot container on One UI's kernel — using the phone/tablet's **real GPU** (native Mesa Turnip + KGSL on Qualcomm Adreno, `libhybris` on Mali, or VirGL/Venus fallback) and either **direct DRM/KMS** (`/dev/dri/card0`) or zero-copy `wlhost` → SurfaceFlinger.

> [!IMPORTANT]
> Read [SECURITY.md](../../SECURITY.md) before running OneOS Linux on a daily-driver device. One UI storage (`/mnt/oneui`) is mounted **read-only (`X400_SHARE=ro`) by default**; pass `X400_SHARE=rw` only when you explicitly need write access.

## Supported Devices (`devices/`)

| Device ID | Hardware | Display Backend | GPU Backend | Profile |
| --- | --- | --- | --- | --- |
| `s25` | Samsung Galaxy S25 (`SM-S931B`, Snapdragon 8 Elite / Adreno 830) | Direct DRM/KMS (`DSI-1` 120 Hz LTPO + USB-C `DP-1` DeX) | Native Mesa Turnip (KGSL) + Zink + hardware `msm_vidc` VPU | [devices/s25/HARDWARE.md](../../devices/s25/HARDWARE.md) |
| `x400` | Samsung Galaxy Tab S10 Lite (`SM-X400`, Exynos 1380 / Mali-G68) | Zero-copy `wlhost` → SurfaceFlinger (90 Hz + S Pen) | `libhybris` Mali GLES 3.2 / Vulkan (or Venus fallback) | [devices/x400/README.md](../../devices/x400/README.md) |

See [devices/README.md](../../devices/README.md) for the multi-device `device.env` contract and on-device staging layout.

## Repository Layout

```text
linux/
├── common/      # deploy.sh, guest_prepare.sh, guest_start.sh, session-inner.sh (entrypoint),
│                # build-guest-bins.sh, stamp-bins.sh, check-device.sh, user-setup.sh
├── session/     # Modular guest session launchers (common.sh, kde.sh, omarchy.sh, cosmic.sh)
│   └── patches/ # Versioned Plasma Mobile QML overrides & unified diffs + apply-qml-patches.sh
├── distros/     # Reproducible rootfs builders: plasma-mobile, omarchy, arch, debian, ubuntu
├── display/     # wlhost, X400Display (SurfaceFlinger bridge), capture, inputd
├── hw/          # S25/Android AIDL hardware daemon (oneos_hw, oneos-hwd, pam_oneos.so)
├── turnip/      # Native Mesa Turnip KGSL Vulkan driver build
├── vpu/         # Qualcomm msm_vidc V4L2-M2M shim + FFmpeg DRM_PRIME zero-copy patches
├── hybris/      # libhybris EGL/GLES/Vulkan stack for Mali/Adreno
├── venus/       # Droid-VM virglrenderer (pinned 7e17c8e) + Vulkan layer fallback
├── services/    # Shared hardware groups: audio, camera, input, radio, sensors, shortcuts, user
├── docker/      # Pinned Ubuntu 24.04 + Android NDK r28c reproducible build container
└── test/        # Integration & contract tests (check-switcher-contract.sh, probes)
```

## Quick Start (Galaxy S25 — KDE Plasma Mobile + DeX)

```sh
# 1. Validate device profiles
sh linux/common/check-device.sh --all

# 2. Build full Plasma Mobile stack (rootfs + guest bins + Turnip + VPU FFmpeg + NDK bridges)
sh linux/distros/plasma-mobile/build-all.sh

# 3. Deploy to S25 (in One UI with adb + root; verifies BUILD.stamp and system.raw SHA256)
sh linux/common/deploy.sh --device s25 --distro plasma-mobile

# 4. Launch Plasma Mobile (pass X400_SHARE=rw if you need write access to /mnt/oneui)
adb shell su -c 'ONEOS_RETURN_MODE=inplace sh /data/local/tmp/oneos/oneos_switch.sh'
```

To build in a clean, pinned container across machines, see [linux/docker/README.md](../../linux/docker/README.md).

## Additional Documents

- [app-linux/README.md](../../app-linux/README.md) — Standalone One UI (OneUIProject SESL) Android controller app (`com.oneos.linux`) for managing `user.env` (`ro`/`rw`/`0`), importing/downloading Linux images, viewing logs, and launching sessions.
- [SECURITY.md](../../SECURITY.md) — Explicit threat model, SELinux domain (`u:r:ksu:s0`), KDP SUID/SGID handling, and storage defaults.
- [PLAN-linux-x400.md](PLAN-linux-x400.md) — Original architectural design notes from the SM-X400 bring-up.
- [devices/README.md](../../devices/README.md) — Adding a new device profile and on-device staging contract.
