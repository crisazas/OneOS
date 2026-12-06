# Multi-Device Profiles (`devices/`)

Each supported Android device lives in `devices/<device_id>/` and declares its hardware-specific parameters in `device.env` plus any SoC/device-specific groups (such as `radio/` or `overlays/`).

All distro-agnostic runtime scripts, display bridge, libhybris stack, shared hardware services, and distro rootfs builders live under `linux/`.

## Layout

```text
linux/
├── common/      # deploy.sh, guest_prepare.sh, guest_start.sh, session-inner.sh, build-guest-bins.sh
├── display/     # wlhost, jni, X400Display, capture, inputd
├── hybris/      # libhybris build & patches (shared, configured per GPU backend)
├── services/    # audio, camera, input, sensors, shortcuts, user, apps
├── venus/       # VirGL/Venus host & Vulkan layer (optional fallback)
└── distros/     # arch, debian, omarchy, ubuntu

devices/
└── <device_id>/
    ├── device.env   # Hardware profile consumed by deploy.sh, guest_start.sh, session-inner.sh & app
    ├── overlays/    # Optional device-specific OneOS framework overlays (services_patched.jar, guards.txt)
    ├── radio/       # Device/SoC-specific Wi-Fi / Bluetooth scripts (e.g. Exynos SCSC vs Qualcomm WCN)
    └── HARDWARE.md  # Device bring-up notes & verification
```

## On-Device Staging Contract (App-Ready)

`linux/common/deploy.sh` (and a future on-device Android app) stages the active profile into `/data/local/tmp/oneos/`:

- `/data/local/tmp/oneos/guest_prepare.sh`
- `/data/local/tmp/oneos/guest_start.sh`
- `/data/local/tmp/oneos/linux/device.env` — active device profile
- `/data/local/tmp/oneos/linux/distro.env` — active distro profile
- `/data/local/tmp/oneos/linux/groups/<group>/` — merged shared (`linux/services/<group>/stage`) + device overrides (`devices/<id>/<group>/stage`)

## Usage

```sh
# Build guest binaries for a distro
sh linux/common/build-guest-bins.sh omarchy

# Deploy to a device (defaults to --device x400 if omitted)
sh linux/common/deploy.sh --device x400 --distro omarchy

# Or shorthand (backward-compatible)
sh linux/common/deploy.sh omarchy
```
