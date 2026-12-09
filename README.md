# OneOS Linux

<p align="center">
  <img alt="Status: Prerelease" src="https://img.shields.io/badge/status-prerelease-5B3FCB?style=flat-square&labelColor=2B3445">
  <img alt="Arch Linux ARM" src="https://img.shields.io/badge/Arch%20Linux%20ARM-aarch64-1793D1?style=flat-square&labelColor=2B3445">
  <img alt="KDE Plasma Mobile + DeX" src="https://img.shields.io/badge/KDE-Plasma%20Mobile%20%2B%20DeX-1D99F3?style=flat-square&labelColor=2B3445">
  <img alt="GPU: Turnip KGSL / libhybris" src="https://img.shields.io/badge/GPU-Turnip%20KGSL%20%2F%20libhybris-10B981?style=flat-square&labelColor=2B3445">
  <img alt="Root: KernelSU" src="https://img.shields.io/badge/root-KernelSU-1C5FD6?style=flat-square&labelColor=2B3445">
  <img alt="License: Apache-2.0" src="https://img.shields.io/badge/license-Apache--2.0-64748B?style=flat-square&labelColor=2B3445">
</p>

**OneOS Linux** runs a full, real **GNU/Linux operating system** (Arch Linux ARM with **KDE Plasma Mobile + isolated DeX Plasma Desktop**, Omarchy A, COSMIC, Debian, or Ubuntu) directly on One UI's kernel on rooted Samsung Galaxy phones and tablets — **without flashing any partition or modifying Android boot images**.

One UI stays completely intact. Linux lives inside an image under `/data/local/tmp/oneos/system.raw`, takes over the display and hardware in-place with native GPU acceleration, and returns cleanly to One UI on demand via **Volume Up + Volume Down (held for 3 seconds)**, the **Back to One UI** (`Volver a One UI`) app icon / OneOS Settings button inside Linux, or ADB.

> [!WARNING]
> **Experimental software.** OneOS Linux operates as root to perform an in-place container handoff on One UI's kernel. Always back up your important data before testing. By default, One UI internal storage (`/mnt/oneui`) is mounted **read-only (`ONEOS_SHARE=ro`)** — read [SECURITY.md](SECURITY.md) before enabling `ONEOS_SHARE=rw`. Nothing here is affiliated with or supported by Samsung, Google, or Qualcomm.

---

## Supported Devices

| Device ID | Hardware | Display Backend | GPU & Media | Distros / DEs | Profile |
| --- | --- | --- | --- | --- | --- |
| **`s25`** | **Samsung Galaxy S25** (`SM-S931B`, Snapdragon 8 Elite / Adreno 830) | Direct **DRM/KMS** (`DSI-1` 120 Hz LTPO + USB-C **`DP-1` DeX**) | Native **Mesa Turnip (KGSL)** Vulkan + Zink + `msm_vidc` hardware VPU | **KDE Plasma Mobile + DeX Desktop** (Arch Linux ARM) | [devices/s25/HARDWARE.md](devices/s25/HARDWARE.md) |
| **`x400`** | **Samsung Galaxy Tab S10 Lite** (`SM-X400`, Exynos 1380 / Mali-G68) | Zero-copy **`wlhost` → SurfaceFlinger** (90 Hz + S Pen) | **`libhybris`** Mali GLES 3.2 / Vulkan (or VirGL/Venus fallback) | Omarchy A, COSMIC, KDE Plasma, Debian, Ubuntu | [devices/x400/README.md](devices/x400/README.md) |

See [devices/README.md](devices/README.md) for the multi-device `device.env` contract and adding new devices.

---

## Galaxy S25 (`SM-S931B`) Feature Status

All features below are built reproducibly from source (`linux/distros/plasma-mobile/build-all.sh`) and verified live on One UI 9 + KernelSU:

| Subsystem | Implementation & Status |
| --- | --- |
| **Display & GPU** | Direct DRM/KMS (`1080×2340@120 Hz` LTPO), native **Mesa Turnip (KGSL)** Vulkan + Zink OpenGL on Adreno 830, automatic One UI SSRM CPU/GPU clock release (`3.53 / 4.47 GHz`) |
| **Hardware Video (VPU)** | Qualcomm `msm_vidc` V4L2-M2M zero-copy `DRM_PRIME` decode (H.264, HEVC, VP9, AV1) via `libv4l2_msm_vidc.so` + patched FFmpeg (`linux/vpu/`) |
| **External Monitor (DeX)** | Plug-and-play USB-C DisplayPort (`DP-1`) running an isolated **KDE Plasma Desktop** inside nested `kwin_wayland`, native DPI scaling (`1×–2×`), native libinput touchpad (`Touchpad DeX`) with 2-finger scroll & live 4-way orientation rotation, isolated EIS remote keyboard (`oneos-dex-kbd`), and working `plasma-keyboard` |
| **Audio & Dolby Atmos** | PipeWire bridge (`x400-audiod` + `x400-pwbridge`), native Samsung **Dolby Atmos DAX3** (`off`, `auto`, `movie`, `music`, `voice`), speakerphone, earpiece, mic, and Bluetooth audio |
| **Cellular, VoLTE & SMS** | Dual-SIM + eSIM AIDL V3 RIL bridge (`oneos_ril` + `oneos-mm`), native 3GPP **VoLTE & IMS SMS** (`oneos-volted`: IPv6 IMS PDN, ISIM-AKA auth, kernel IPsec ESP, AMR-NB / G.711 RTP) |
| **Wi-Fi & Bluetooth** | Native `NetworkManager` + `wpa_supplicant` on `wlan0` (`cnss_pci`, keeps connection alive across screen-off), `oneos_bthci` AIDL bridge + `bluez` (`hci0`) |
| **Camera** | Native `libcamera` pipeline handler (`linux/services/camera/libcamera-oneos/`) backed by Android Camera2 (`x400-camd`), working in `plasma-camera` and PipeWire/GStreamer apps |
| **Biometrics, Sensors & Security** | Ultrasonic fingerprint + PIN (`pam_oneos.so`, `oneos_hw`, `oneos-hwd`), auto-brightness, proximity sensor during calls, flashlight, NFC tag reader, haptics, GeoClue2 GNSS/WPS, and **Knox-KDP-safe UID-0 & FUSE3 privilege broker** (`oneos-privd`) with zero SUID/SGID binaries |

---

## Standalone Controller App (`app-linux/`)

OneOS Linux ships with a standalone One UI (OneUIProject SESL) Android controller app (`com.oneos.linux`) that coexists cleanly alongside upstream OneOS Android (`com.fahadali.oneos`):

- **Image import & GitHub Releases:** Import local `.ext4` / `.erofs` / `.gz` images via Android SAF, or browse & download directly from `crisazas/OneOS` GitHub Releases with streaming decompression and `SHA-256` verification.
- **Session controls (`user.env`):** Manage `/mnt/oneui` access (`ro` default, `rw` behind confirmation, or disabled), DE selection, refresh rate (`60`/`90`/`120 Hz`), GPU backend, CPU thermal cap, and lockscreen.
- **Diagnostics:** Built-in status checker (`device.env`, `BUILD.stamp`, image `SHA-256`) and One UI log viewer (`takeover.log`, `session-inner.log`, `kwin.log`, `oneos-dex-session.log`, `gpu-choice.txt`, `system.fsck.log`).

See [app-linux/README.md](app-linux/README.md) for build and usage details.

---

## Quick Start (Galaxy S25)

### Option A: Zero-PC Install via `app-linux` + GitHub Releases
1. Install `oneos-linux-app-*.apk` from [GitHub Releases](https://github.com/crisazas/OneOS/releases) on your rooted Galaxy S25 (KernelSU / Magisk / APatch).
2. Open **OneOS Linux** (`com.oneos.linux`), grant root access, and tap **Descargar imagen desde Releases / URL** → **Buscar en GitHub Releases (`crisazas/OneOS`)**.
3. Pick `oneos-s25-plasma-mobile-*.ext4.gz`: the app **automatically** downloads, SHA-256 verifies, and installs both the **S25 runtime (`oneos-s25-stage-*.tar.gz`, ~20 MB)** and the **Plasma Mobile rootfs image** in-place — **zero PC, zero ADB**.
4. Tap **Iniciar Linux**! (Default user/PIN: `x400` / `0000`. Return to One UI anytime by holding **Volume Up + Volume Down for 3 seconds** or tapping **Volver a One UI**.)

### Option B: 100% Reproducible Build from Source
Requirements on an Ubuntu/Debian x86_64 host: `qemu-user-static`, `e2fsprogs`, `gcc-aarch64-linux-gnu`, `meson`, `ninja-build`, Android NDK r28c (or use the pinned build container in [linux/docker/README.md](linux/docker/README.md)).

```sh
# 1. Validate device profiles
sh linux/common/check-device.sh --all

# 2. Build rootfs image (.ext4 + .ext4.gz), guest binaries, Turnip, VPU FFmpeg,
#    Android NDK host daemons, and native libcamera (writes verified BUILD.stamp files)
sh linux/distros/plasma-mobile/build-all.sh --gzip

# 3. Deploy to Galaxy S25 (in One UI, ADB + root)
sh linux/common/deploy.sh --device s25 --distro plasma-mobile

# 4. Launch Plasma Mobile (or launch directly from the OneOS Linux app)
adb shell su -c 'ONEOS_RETURN_MODE=inplace sh /data/local/tmp/oneos/oneos_switch.sh'
```

To return to One UI at any time, hold **Volume Up + Volume Down for 3 seconds**, tap the **Volver a One UI** app icon / OneOS Settings button inside Linux (calls `oneos-hwd --return-oneui`), or run over ADB:
```sh
adb shell su -c 'ONEOS_RETURN_MODE=inplace sh /data/local/tmp/oneos/return_to_oneui.sh'
```

---

## Repository Layout

```text
.
├── app-linux/     # Standalone One UI Android controller app (com.oneos.linux)
├── devices/       # Per-device hardware profiles (s25/, x400/) & stage overrides
├── linux/
│   ├── common/    # deploy.sh, guest_prepare.sh, guest_start.sh, session-inner.sh,
│   │              # build-host-bins.sh, build-guest-bins.sh, stamp-bins.sh, oneos-privd
│   ├── distros/   # Reproducible rootfs builders (plasma-mobile, omarchy, arch, debian, ubuntu)
│   ├── session/   # Modular DE launchers (kde.sh, omarchy.sh, cosmic.sh) & QML patches
│   ├── hw/        # Android AIDL hardware daemon (oneos_hw, oneos-hwd, pam_oneos.so)
│   ├── cellular/  # Dual-SIM + eSIM AIDL V3 RIL bridge (oneos_ril, oneos-mm)
│   ├── bluetooth/ # Android AIDL Bluetooth HCI bridge (oneos_bthci, bthci-pty)
│   ├── turnip/    # Native Mesa Turnip (KGSL) Vulkan driver build
│   ├── vpu/       # Qualcomm msm_vidc V4L2-M2M shim & FFmpeg DRM_PRIME patches
│   ├── services/  # Shared audio, camera (libcamera), input, radio, sensors, user groups
│   ├── display/   # wlhost, X400Display (SurfaceFlinger bridge), capture, inputd
│   ├── hybris/    # Native libhybris EGL/GLES/Vulkan stack for Mali/Adreno
│   ├── docker/    # Pinned reproducible Ubuntu 24.04 + NDK r28c build container
│   └── test/      # Switcher contract checks, priv broker tests & hardware probes
├── switcher/      # Upstream OneOS in-place container handoff & One UI return engine
├── docs/          # Architecture, Linux stack guide & archived upstream Android README
├── SECURITY.md    # Threat model, SELinux domain, Knox KDP handling & storage defaults
└── CREDITS.md     # Full upstream and third-party attribution
```

---

## Documentation

- [docs/linux/README.md](docs/linux/README.md) — Linux stack architecture, `ONEOS_*` runtime variables, and build workflow
- [devices/s25/HARDWARE.md](devices/s25/HARDWARE.md) — Galaxy S25 hardware notes, DRM/KGSL/VPU/IMS/audio details
- [devices/README.md](devices/README.md) — Device profile contract and adding new hardware
- [app-linux/README.md](app-linux/README.md) — OneOS Linux Android controller app
- [SECURITY.md](SECURITY.md) — Security model, Knox KDP mitigation, and storage isolation (`ONEOS_SHARE=ro`)

---

## Upstream Base & Credits

OneOS Linux is forked from **[OneOS](https://github.com/fahadalijaved/OneOS)** by Fahad Ali Javed (which itself builds on **[OneLineage](https://github.com/WeWaffles/OneLineage)** by WeWaffles) and reuses OneOS's in-place container switch & One UI return engine (`switcher/`).

- The original upstream Android-on-Android OneOS documentation is preserved at [docs/UPSTREAM_ANDROID_README.md](docs/UPSTREAM_ANDROID_README.md).
- Full project credits, third-party licenses, and copyright notices are in [CREDITS.md](CREDITS.md), [NOTICE](NOTICE), and [LICENSE](LICENSE).
