# Samsung Galaxy S25 (`SM-S931B` / `pa1q` / `SM8750`) — Hardware Inventory

Collected read-only under temporary KernelSU root (DF root) on 2026-12-06.

## Core Platform
- **Model / Codename:** `SM-S931B` / `pa1q`
- **SoC:** Qualcomm Snapdragon 8 Elite (`SM8750` / `sun`)
- **Android:** Android 17 (SDK 37), build `CP2A.260605.016.S931BXXUCDZIF`
- **Kernel:** `6.6.127-android15-8-p33f4ffe-abogkiS931BXXUCDZIF-4k`
- **RAM:** 12 GB (11,113 MB usable + 12 GB zram)
- **Root:** KernelSU (`/data/adb/ksu/bin/busybox`, `/data/adb/ksud`)
- **Kernel FS / Features:** `CONFIG_EROFS_FS=y`, `CONFIG_OVERLAY_FS=y`, `CONFIG_FUSE_FS=y`, `CONFIG_INPUT_UINPUT=y`, `CONFIG_CGROUPS=y`

## Virtualization / Hypervisor
- **`/dev/kvm`:** Not present (Qualcomm runs Gunyah in EL2; Linux boots in EL1)
- **`/dev/gunyah` & `/dev/vhost-vsock`:** Present (`crw-rw-rw-`)
- **AVF:** `ro.boot.hypervisor.protected_vm.supported=true`; `ro.boot.hypervisor.vm.supported` is not enabled. `/apex/com.android.virt/bin/{crosvm,vm,virtmgr}` present, `virtmgr` blocked by memlock rlimit/SELinux.

## GPU
- **Model:** `Adreno830v2` (up to `1200 MHz`, 160–1200 MHz range)
- **Kernel Node:** `/dev/kgsl-3d0` (`crw-rw-rw-`)
- **DRM Display Nodes:** `/dev/dri/card0`, `/dev/dri/renderD128` (`msm_drm` / `qcom,sde-kms`)
- **DMA-Heap:** `/dev/dma_heap/{system,qcom,system,qcom,display,...}`
- **Android HALs:** `/vendor/lib64/hw/vulkan.adreno.so`, `/vendor/lib64/egl/{libEGL_adreno.so,libGLESv2_adreno.so}`
- **Target Linux GPU Stack:** **Option A — Native Mesa Turnip (`freedreno` + `kgsl` KMD) + Zink (OpenGL 4.6)**
- **Phase 0 Verification (2026-12-06, headless `vulkaninfo --summary` over `/dev/kgsl-3d0`):**
  - `deviceName = Adreno (TM) 830v1`, `deviceID = 0x44050001`, `vendorID = 0x5143`
  - `driverName = turnip Mesa driver`, `driverInfo = Mesa 26.3.1`
  - `apiVersion = 1.4.363`, `conformanceVersion = 1.4.6.1` (zero libhybris, zero Bionic)

## Display & Input
- **Panel:** `1080x2340` portrait native (`480 dpi`), LTPO modes: `10, 24, 30, 48, 60, 80, 120 Hz`
- **DRM/KMS (`/dev/dri/card0`):** `msm_drm 1.4.0` (`qcom,sde-kms`)
  - Connectors: `card0-DSI-1` (`connected`, 7 `cmdHS` modes `1080x2340@10..120Hz`), `card0-DP-1` (USB-C DP Alt Mode), `card0-Virtual-1/2` (writeback encoders `enc32`/`enc64` reject atomic commits; hidden from KWin 6 via `drm_filter_virtual.so`)
  - LTPO VRR quirk: if One UI idled at 24 Hz (`/sys/class/lcd/panel/vrr = 24 1`), the DDIC stays at 24 Hz across DRM takeover until a mode transition (`60 Hz -> 120 Hz`) runs; bouncing mode wakes hardware scanout to `119.9 fps` (`vrr = 120 1`, `LFD 10..120 Hz`)
  - Capabilities: `DUMB_BUFFER=1`, `PRIME=0x3` (import+export dma-buf), `ADDFB2_MODIFIERS=1`, `CRTC_IN_VBLANK=1`, `ATOMIC=OK`
  - Resources: `8 CRTCs`, `20 planes`, `max=20480x8640`, primary planes accept `AR24`/`XR24`/`AB24`/`XB24` + `DRM_FORMAT_MOD_LINEAR` (`0x0`)
- **Composer:** `vendor.qti.hardware.display.composer`
- **Backlight:** `/sys/class/backlight/panel0-backlight` (and `panel`; detected natively by KWin 6 DRM backend)
- **Touchscreen:** `sec_touchscreen` (`stm_ts_spi`) -> `/dev/input/event7` (no S Pen); drops to AOT mode (`enabled=0`) when Android HWC stops — woken by `echo 2,1 > /sys/class/sec/tsp/enabled`, requires `/run/udev/data/c13:71` with `I:1` for `libinput`
- **Keys:** `gpio-keys` (`event0`), `pmic_pwrkey` (`event2`), `pmic_resin` (`event3`)
- **Verified Desktop (2026-12-06):** KDE Plasma Mobile (`plasma-mobile` 6.8.3 + `kwin_wayland` 6.8.3 `KWin::NoopSession` direct DRM/KMS + `plasmashell` on native Qt6 `QRhi Vulkan` Turnip Adreno 830 + zero-copy `/dmabuf` swapchain, measured `119.9 fps` on `card0-sde-crtc-0`)

## CPU & Thermal
- `policy0`: CPUs 0–5 (`384 MHz` – `3.53 GHz`)
- `policy6`: CPUs 6–7 Prime (`1.02 GHz` – `4.47 GHz`)
- `cpufreq_limit`: `/sys/devices/system/cpu/cpufreq_limit/cpufreq_max_limit`
- Thermal zones: `cpu-0-*`, `cpuss-0-*`, `cpu-1-*`, `cpuss-1-*`, `gpuss-0..7`

## Audio / Camera / Radio
- **Audio:** `vendor.audio-hal-aidl` + `vendor.secaudiohal-aidl` + `audioserver` (AAudio bridge reusable)
- **Camera:** `sec-camera-provider`, `vendor.camera.provider-ext`, `/dev/video{0,1,32,33}`
- **Wi-Fi:** PCIe (`phy1`, `vendor.wifi_hal_ext` / `vendor.wifi_hal_legacy`)
- **Bluetooth:** Qualcomm `bt_kiwi`, `/dev/ttyHS0`, `/dev/btpower`, `vendor.bluetooth-aidl-qti`
