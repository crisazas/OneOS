# OneOS Windows (Experimental — `windows` branch)

Hardware-accelerated **Windows 11 ARM64** bring-up for the **Samsung Galaxy S25 (`SM-S931B`, Snapdragon 8 Elite / `SM8750`)** using Qualcomm's Type-1 **Gunyah** hypervisor (`/dev/gunyah`) — without unlocking the bootloader, without flashing any partition, and cleanly isolated from OneOS Linux.

## Isolation Guarantees

- **Git isolation:** Lives exclusively on the `windows` branch under `windows/` (does not modify `linux/` or `app-linux/`).
- **Device isolation:** All runtime files on the S25 live under `/data/local/tmp/oneos-win/` and never touch `/data/local/tmp/oneos/` (your OneOS Linux Plasma Mobile installation and `persist.img`).
- **100% reproducible from source:** Every upstream dependency is pinned to an exact commit in [VERSIONS.env](VERSIONS.env) and produces `BUILD-*.stamp` manifests with SHA-256 checksums under `out/windows/`.

## Phase Roadmap & Status

- **Phase 0 (Verified live on `SM-S931B`, One UI Enforcing):**
  - Confirmed `/dev/gunyah` accepts unsigned ARM64 payloads via `/apex/com.android.virt/bin/crosvm --hypervisor gunyah --protected-vm-without-firmware` with `ulimit -l unlimited`.
  - Verified **8 Oryon vCPUs + 4096 MiB RAM** boot and clean `PSCI SYSTEM_OFF` (`EXIT=0`) in `< 1 s`.
- **Phase 1 (Completed — UEFI + Windows 11 Pro ARM64 Desktop):**
  - 100 % reproducible source builds of `edk2-gunyah` (PCIe ECAM), `Droid-VM/crosvm` (`wip/winvpu`), `gh_hugepage_reserve.ko` (`android15-6.6`), and all 11 signed ARM64 Gunyah guest drivers.
  - Booted Windows 11 Pro ARM64 (`Build 26100.9457`) to Desktop over `/dev/gunyah`.
- **Phase 2 (Completed — OneOS Native Display, Audio & Networking):**
  - Direct DRM/KMS native S25 OLED (`DSI-1`, landscape 90° CW) & USB-C DeX (`DP-1`) switcher ([display/oneos-win-drm.c](display/oneos-win-drm.c) + [s25/oneos-win-switch.sh](s25/oneos-win-switch.sh)) with `--mode fast | freeze | full` and **Vol+ + Vol- (1.5 s)** clean return to One UI (safe for Diabl0w RAM temp-root).
  - Live **AAudio** sound (`virtio-snd`, `uid=2000`) and live **Wi-Fi/5G internet** (`virtio-net` → `oneos_win_tap` NAT + `dnsmasq`).
- **Phase 3 (Verified Live — Real Adreno 830 3D GPU + Qualcomm 8K Hardware VPU):**
  - Host GKI 6.6 kernel modules built from source ([host-mods/build.sh](host-mods/build.sh)): `gunyah-host-share-gki-6.6.ko` (`/dev/gunyah_share` for `--protected-vm-pseudo-unprotected`), `gh-unmovable-gki-6.6.ko`, and `udmabuf-gki-6.6.ko`.
  - Unified `crosvm` (`wip/winvpu`) + `virglrenderer` (`drm2kgsl` over `/dev/kgsl-3d0`, Adreno 830 `chip_id=0x44050001`) + `virtio-media` (Qualcomm MediaCodec 8K H.264/HEVC/VP9/AV1 hardware decoder + H.264/HEVC encoder).
  - 100 % from-source signed Windows 11 ARM64 GPU+VPU driver suite ([.github/workflows/build-win-gpu-vpu-drivers.yml](../.github/workflows/build-win-gpu-vpu-drivers.yml)): `virtio_wddm_rs.sys` (WDDM 2.0), `virtio_media.sys` (KMDF VPU), `vulkan_freedreno.dll` (Turnip ICD), `droidvm_vulkan.dll` (Khronos Vulkan Loader), `dx11um_virtio.dll` (DXVK + D3D11 Video), `dx12um_virtio.dll` (`vkd3d-proton`), and 6 Media Foundation MFTs.

## Building `edk2-gunyah` from Source

Host dependencies on Ubuntu/Debian:
```sh
sudo apt-get install -y g++ acpica-tools uuid-dev gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu
```

Or build inside the pinned container (`windows/docker/Dockerfile`):
```sh
bash windows/edk2/build.sh --pci-mode cam --docker
```

Direct host build (for stock Android `/apex/com.android.virt/bin/crosvm`):
```sh
bash windows/edk2/build.sh --pci-mode cam
```

Run the isolated UEFI boot probe on the connected Galaxy S25:
```sh
bash windows/s25/probe-uefi.sh
```
