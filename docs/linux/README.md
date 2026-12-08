# OneOS Linux Stack (`linux/` + `devices/`)

This branch (`linux`) extends OneOS to boot a **full GNU/Linux desktop or mobile OS** (Arch Linux ARM, KDE Plasma Mobile + isolated KDE Plasma Desktop DeX, Omarchy A, COSMIC, Debian, Ubuntu) inside an in-place chroot container on One UI's kernel — using the phone/tablet's **real GPU** (native Mesa Turnip + KGSL on Qualcomm Adreno, `libhybris` on Mali, or VirGL/Venus fallback) and either **direct DRM/KMS** (`/dev/dri/card0`) or zero-copy `wlhost` → SurfaceFlinger.

> [!IMPORTANT]
> Read [SECURITY.md](../../SECURITY.md) before running OneOS Linux on a daily-driver device. One UI storage (`/mnt/oneui`) is mounted **read-only (`ONEOS_SHARE=ro`) by default**; pass `ONEOS_SHARE=rw` (or toggle it with confirmation in [app-linux](../../app-linux/README.md)) only when you explicitly need write access. Legacy `X400_*` env names remain accepted as backward-compatible fallbacks.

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
│                # build-host-bins.sh, build-guest-bins.sh, stamp-bins.sh, check-device.sh,
│                # oneos-privd.c / oneos-privc.c (Knox-KDP-safe sudo/pkexec/passwd/fusermount3 broker)
├── session/     # Modular guest session launchers (common.sh, kdp-priv.sh, kde.sh, omarchy.sh, cosmic.sh)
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

# 2. Build Android host daemons & guest binaries (writes verified BUILD.stamp files)
sh linux/common/build-host-bins.sh
sh linux/distros/plasma-mobile/build-all.sh

# 3. Deploy to S25 (pure deploy: verifies BUILD.stamp and system.raw SHA-256, no hidden builds)
sh linux/common/deploy.sh --device s25 --distro plasma-mobile

# 4. Launch Plasma Mobile (pass ONEOS_SHARE=rw if you need write access to /mnt/oneui)
adb shell su -c 'ONEOS_RETURN_MODE=inplace sh /data/local/tmp/oneos/oneos_switch.sh'
```

## Runtime Environment Variables (`ONEOS_*`)

All runtime configuration uses canonical `ONEOS_*` names (with automatic fallback to legacy `X400_*` names for compatibility). Priority order: **caller env > `/data/local/tmp/oneos/linux/user.env` > `distro.env` > `device.env` > safe defaults**.

| Variable | Legacy Alias | Values / Meaning |
| --- | --- | --- |
| `ONEOS_SHARE` | `X400_SHARE` | `ro` (default, unmounts if RO remount fails), `rw` (explicit read-write `/mnt/oneui`), `0` (disabled) |
| `ONEOS_DE` | `X400_DE` | `kde`, `omarchy`, `cosmic` |
| `ONEOS_PLASMA_MOBILE` | `X400_PLASMA_MOBILE` | `1` (Plasma Mobile shell + DeX) or `0` (Plasma Desktop) |
| `ONEOS_HZ` | `X400_HZ` | Refresh rate (`60`, `90`, `120`; defaults to `DISPLAY_HZ` from `device.env`) |
| `ONEOS_GPU` | `X400_GPU` | `auto`, `turnip`, `hybris`, `zink`, `sw` |
| `ONEOS_THERMAL_CAP` | `X400_THERMAL_CAP` | Big-cluster thermal cap in °C (`0` disables; defaults to `THERMAL_CAP_C` from `device.env`) |
| `ONEOS_LOCKSCREEN` | — | `1` (enable KWin lockscreen on DRM) or `0` (disable) |
| `ONEOS_MAXFR` | `X400_MAXFR` | PipeWire `capture.c` `maxFramerate` offer (used on `wlhost`/virtual backend, ignored on DRM): `zero` (`0/1`, disables KWin 6.6+ deferral), `range` (`1/1..1000/1`, KWin 6.3), `omit`, or `<N>` (fps cap, e.g. `90`, `120`) |

To build in a clean, pinned container across machines, see [linux/docker/README.md](../../linux/docker/README.md).

## Additional Documents

- [app-linux/README.md](../../app-linux/README.md) — Standalone One UI (OneUIProject SESL) Android controller app (`com.oneos.linux`) for managing `user.env` (`ro`/`rw`/`0`), importing/downloading Linux images, viewing logs, and launching sessions.
- [SECURITY.md](../../SECURITY.md) — Explicit threat model, SELinux domain (`u:r:ksu:s0`), KDP SUID/SGID handling, and storage defaults.
- [PLAN-linux-x400.md](PLAN-linux-x400.md) — Original architectural design notes from the SM-X400 bring-up.
- [devices/README.md](../../devices/README.md) — Adding a new device profile and on-device staging contract.
