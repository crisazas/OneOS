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
- **Phase 1 (In Progress — UEFI + Windows 11 ARM64 Boot):**
  - **Milestone 1A — Verified live on `SM-S931B` (2026-12-09):**
    - 100 % reproducible source build of `edk2-gunyah` (`90c4d52c` / `edk2` `b7a715f7`) inside pinned `windows/docker/Dockerfile` (`1m18s`, `BUILD-release-cam.stamp`).
    - Booted source-built `Shell.efi` from a GPT FAT32 ESP over `virtio-blk` (`1AF4:1042`) on **8 Oryon vCPUs + 4096 MiB RAM + 64 MiB `swiotlb`** in ~2 s (excluding Shell countdown).
    - Verified 14 ACPI tables (`RSDP`, `XSDT`, `FACP`, `DSDT`, `GTDT`, `APIC`, `SPCR`, `DBG2`, 6× `SSDT`), VirtIO-blk DMA read+write (`ONEOS_GUNYAH_VIRTIO_RW_OK`), and clean `reset -s` PSCI shutdown (`EXIT=0`).
    - **Key finding:** Stock Android `/apex/com.android.virt/bin/crosvm` uses PCI CAM (no `MCFG` ACPI table) and lacks `virglrenderer`/Wayland display backends. Windows 11 ARM64 requires PCIe ECAM (`MCFG`), so **Milestone 1B** is building pinned `Droid-VM/crosvm` (ECAM + Gunyah + display/GPU) + `edk2-gunyah --pci-mode ecam` from source.
  - **Milestone 1B — Verified live on `SM-S931B` (2026-12-09):**
    - 100 % reproducible source build of pinned `Droid-VM/crosvm` (`849e05f1`) + `droidvm-shim` (`aarch64-unknown-none-softfloat`) + static `libcap-2.75` + static `google/minijail` (`93470368`) targeting `aarch64-linux-android30` via NDK r28c ([crosvm/build.sh](crosvm/build.sh), `9.6 MiB`, `BUILD-android-arm64.stamp`).
    - Reproducible source build of `edk2-gunyah` in **PCIe ECAM** mode (`edk2-gunyah-release-ecam.fd`, `BUILD-release-ecam.stamp`).
    - Verified live on S25 via `bash windows/s25/probe-uefi.sh --custom`:
      - **8 Oryon vCPUs + 4096 MiB RAM + 64 MiB `swiotlb`** (`--protected-vm-without-firmware`).
      - **17 ACPI tables** including **`MCFG`** (PCIe ECAM) and **`IORT`** required by Windows 11 ARM64 `pci.sys`.
      - PCIe ECAM enumeration: Host bridge (`8086:1237`), `virtio-blk` (`1AF4:1042`), `virtio-gunyah-accept` (`1AF4:107C`), USB `xHCI` (`1B36:000D`).
      - VirtIO-blk DMA read+write (`ONEOS_GUNYAH_VIRTIO_RW_OK`) and clean `reset -s` PSCI shutdown (`EXIT=0`).
    - Note: `--protected-vm-pseudo-unprotected` achieved 100 % 1 MiB mTHP coverage (`4026/4026 MiB`) but failed `GH_VM_START` with `ENOENT (-2)` on the stock S25 kernel/RM; standard `--protected-vm-without-firmware` + `virtio-gunyah-accept` + `rdmapool` is the verified working path.
  - **Milestone 1C (In Progress — Display + Drivers + Linux Image Builder):**
    - **Verified live on `SM-S931B` (2026-12-09):** Rebuilt `crosvm-android-arm64` (`11 MiB`) from source with `gpu,vnc` + static `Droid-VM/libvncserver` (`082e869d`). Verified live `simplefb` `1280×720@60 Hz`, VNC server (`127.0.0.1:5900` + Open H.264 RFB 50), dual `virtio-input` (`1AF4:1052` tablet + keyboard), and **`BGRT`** (UEFI GOP framebuffer) alongside `MCFG` + `IORT` (18 ACPI tables total).
    - Added 100 % reproducible GitHub Actions WDK build workflow ([.github/workflows/build-win-drivers.yml](../.github/workflows/build-win-drivers.yml)) for pinned `Droid-VM/gunyah-guest-drivers-windows` (`9922545e`).
    - Added Linux-native Windows 11 ARM64 unattended installer & offline ESP BCD patcher ([image/build-installer.sh](image/build-installer.sh), [image/patch-esp-bcd.sh](image/patch-esp-bcd.sh)) and S25 launcher ([s25/run-win11.sh](s25/run-win11.sh)).
    - Full upstream attribution and licenses documented in [CREDITS.md](CREDITS.md).
- **Phase 2 (Planned — OneOS Switcher + DeX + Peripherals):**
  - In-place One UI handoff (`DSI-1` + USB-C `DP-1` DeX, `virtio-input`, `virtio-snd` → host audio, `virtio-net`, **Vol+ + Vol-** return).
- **Phase 3 (Planned — Adreno 830 3D Acceleration):**
  - `virglrenderer` (Venus) / `gfxstream` over native Mesa Turnip (`Adreno 830`) ↔ experimental Windows ARM64 WDDM 3D (`viogpu3d` + Venus ICD / Triton) with Gunyah `rdmapool`.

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
