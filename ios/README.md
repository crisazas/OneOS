# OneOS iOS — Native-EL1 iOS 27 on Qualcomm Gunyah (`SM-S931B`)

Hardware-virtualized **native-EL1/EL0 XNU (iOS 27.0.1, `24A446`, `iPhone18,2`, `arm64e` + PAC)** running on a **locked-bootloader Samsung Galaxy S25 (`SM-S931B`, `pa1q`, Snapdragon 8 Elite `SM8750`, Android 17 / One UI 9, GKI `6.6.127`)** over Qualcomm's Type-1 **Gunyah** hypervisor (`/dev/gunyah`) — without unlocking the bootloader or flashing any partition.

Unlike userspace `xnuhost`, XNU executes directly in **hardware EL1** and iOS apps execute in **hardware EL0**, eliminating seccomp syscall relays and userfaultfd page faults, paired with **zero-copy 120 Hz Qualcomm SDE KMS** and **Adreno 830 3D Metal**.

<p align="center">
  <img src="assets/lockscreen-s25-gunyah.jpg" alt="iOS 27 Lock Screen running in native EL1 on Galaxy S25 with Adreno 830 Metal 3D" width="270" />
  &nbsp;&nbsp;
  <img src="assets/homescreen-s25-gunyah.jpg" alt="iOS 27 Home Screen running in native EL1 on Galaxy S25 with Adreno 830 Metal 3D" width="270" />
</p>

---

## Live Measured Results on Galaxy S25 (`SM-S931B`)

| Subsystem | Verified Live Result |
|---|---|
| **Execution** | Native hardware EL1/EL0 XNU (`24A446`) over `/dev/gunyah` (`--protected-vm-pseudo-unprotected`), 24 MHz virtual timebase (`droidvm-timebase-hz=24000000`, exact `5/4` scaling over SM8750's 19.2 MHz `CNTFRQ_EL0`), and **real GICv3 edge-triggered SPI interrupts** (`armcpu-spi-edge=1` + `DarwinBoot` `droidvm,intid` propagation + serialized `armcpu_spi_attach` with 32 slots) across `virtio-gpu` (SPI 50), `virtio-media` (SPI 52), `virtio-input`, `virtio-net`, `oneios-bridge`, and `NativeVirtioBlock` |
| **CPU & Thermal** | All **8 Oryon cores** in **`4E + 4P`** layout (`cpu0..3` `3.53 GHz` E-cluster + Prime `cpu6,7` `4.47 GHz` first + `cpu4,5` `3.53 GHz` P-cluster) with XNU CLPC (`--virt-cpufreq-upstream`, `droidvm-cpufreq-hold=8000`, drop to `fmin` on `PERFCONTROL_CLASS_IDLE`), `policy0` on **`schedutil` (`500 µs`)** (`780–940 MHz` / `87–91%` under-half at idle vs WALT stuck at `2.74 GHz`), `policy6` on `walt` (`95%` under-half at idle), burst-gated `vCPU uclamp.min`, and unused Samsung perf/boost HALs stopped |
| **GPU (3D Metal)** | **Adreno 830** via `NativeAdrenoMetal.bundle` (`metal2vulkan-rt` + Mesa Turnip + `drm2kgsl` with 84+ VA slices, lockless fence path, `DRM2KGSL_PWR_MIN_RATE=12`, and burst-gated `95 ms` clock hold): **`1.5–4.2 ms/frame`**, `0` fence timeouts, GPU slumber at idle |
| **Display** | True **120 Hz hardware OLED TE (`8.33 ms` Vsync, `120/120 Hz`)**: `1179×2556 @3x` (`393×852 pt`, `subtype=2556`, `28 pt` S25 corners) hardware-scaled zero-copy onto `1080×2340@120Hz` Qualcomm SDE KMS (`CRTC 203`, `PP_DONE` release fence, `udmabuf msm_prime`, Samsung LTPO `60HS → 120HS` VRR unlock + `LFD fix=1`, tear-free) + **Qualcomm SDE hardware digital dimming** (`plane 94` 16-bit `alpha` + `blend_op=coverage` below Samsung's `1CD` floor, sRGB `t^(1/2.2)` curve via `ONEOS_KMS_DIM_SOCK`) for smooth iOS lock-off/wake-on fades all the way to `0.000 nits` (`#000000`) |
| **Wi-Fi & AirDrop** | Native iOS **`en0`** (`IO80211Controller`, 60 channels `2412–6415 MHz`) + **working AirDrop (`awdl0`, MTU 1560)** via Qualcomm **Wonder 1.6+** (`wonder0` on 5 GHz `5220 MHz`, `owner-hide-vmm=wifip2pd,airplayd`) and `oneos-wifi-bridge` (`AF_PACKET` + `nl80211` + vendor `wpa_supplicant` over `virtio-mmio-net` TAP `oneos0` MTU `1650` ↔ `wlan0`) — live-verified real image transfer over AWDL (`4,115` unicast frames, `data_bad=0`, `drop=0`, `err=0`) |
| **Audio & Haptics (HAL-Free)** | Stereo speaker playback (`48 kHz` 2 ch S16 → `TDM-LPAIF-RX-PRIMARY` / dual TI `TAS25XX` smart amps), built-in mic capture (`48 kHz` mono → `CODEC_DMA-LPAIF_RXTX-TX-3` DMIC1), hardware `Vol+`/`Vol−` control, and **native 48 kHz PCM CoreHaptics (`Actuator` → `MI2S-LPAIF-RX-SECONDARY` / Cirrus Logic `CS40L26A` ASP/I2S, `Haptics Source = PCM`, `SVC Algo Enable = 1`, auto-hibernate on idle)** via `DroidVMAudio` → multi-stream `virtio-mmio-snd` (`backend=socket,num_output_streams=2`) → `oneos-hw-bridge` talking directly in-process to `/vendor/lib64/libagm.so` + `/vendor/lib64/libaudioroute.so` with **zero Android audio HALs** (`audioserver`, `vendor.audio-hal-aidl`, `vendor.secaudiohal-aidl` all `stopped`; verified `0` partial HAL writes, `0` drops, `0` underruns/overruns) |
| **Video VPU (HAL-Free)** | Hardware VideoToolbox paravirt (`droidvm-vt-paravirt=1`, `liboneioscodec.a`) → `virtio-mmio-media` (`media-host-mb=96`) → in-process `crosvm` direct V4L2 `msm_vidc` backend (`/dev/video32` decoder: **H.264, HEVC, VP9, AV1**, up to `12` concurrent hardware sessions with `BOUNCE_OUTPUT_BUFFERS=2` and live non-CMA RAM guard preventing host `qcom_dma_heaps` OOM during multi-stream HEVC-with-alpha AirPods 3D cards; `/dev/video33` encoder: **H.264, HEVC**) with **zero Android media HALs** (`media`, `media.swcodec`, `vendor-qti-media-c2-hal-1-0`, `samsung-software-media-c2-hal-1-0` all `stopped`). Live-verified **5,014/5,014 Full-HD VP9 frames** (`4.83–4.97 ms` avg `dfrm→Demt`, `0` dropped, `0` errors, `0` timeouts, `1,440/1,440` frame events woken directly by **SPI 52**) + **36 HEVC encode sessions** (`9.8 ms/frame`, `0` errors) |
| **Bluetooth & AirPods** | Native Qualcomm WCN7851 Bluetooth controller via raw `/dev/binder` AIDL v1 (`android.hardware.bluetooth.IBluetoothHci/default`, zero Android libraries) over `OB_CH_HCI` + XNU `BT_HCI_TRANSPORT=H4:POSIX` (`oneos-gunyah-bluetoothd-env.patch`), `BleContinuityFilter` (`Filter_Duplicates=0` for live Apple `0x004C` Continuity packets with 1.5 s non-Apple dedup), `Sharing/ni_estimator=off` (pure-BLE `rssiFloor` proximity trigger without UWB), and early pre-`launchd` WCN7851 `BD_ADDR` propagation (`0012-native-vm-bt-early-mac.patch` → `/bluetooth/local-mac-address` + `/chosen/mac-address-bluetooth0`) — live-verified Bluetooth gamepads, **AirPods 4 (ANC) lid-open 3D Proximity Pairing card, genuine Apple GAPA ECDSA verification, AACP telemetry, and wireless audio** |
| **Touch & Hardware (HAL-Free)** | Direct Samsung `sec_touchscreen` (`/dev/input/event7`) + `oneos-hw-bridge` (`Backend::Samsung`, zero Android HALs/Binder) over `/arm-io/bridge` (`0x4f42`) & `virtio-mmio-input`: verified manual brightness, auto-brightness (`TMD4914 Light` over Qualcomm SSC QRTR), **proximity sensor** (Samsung `TMD4914 Proximity` over Qualcomm SSC QRTR with post-`HELLO` deferred subscription and native Samsung state-code decoder → `OB_BRIGHT_PROXIMITY` → `ONEIOS PROX` `{0xff00, 0x08}` matched by `backboardd` `BKHIDUIDiscreteProximityServiceWrapper`, `0` ADSP SSRs), **auto-rotation** (`BKForceMirroredOrientation=portrait` keeping CoreAnimation's `1179×2556` portrait framebuffer with full native landscape animations), **real Compass (`Compass.app`) & 9-axis/6-axis SPU DeviceMotion** (`{0xff0c, 4/5/8}` via `PrimaryVendorUsages` + Apple SPU v2/v3 binary packets, fed by a 9-axis gyro-assisted complementary filter + live Qualcomm SSC `mag_cal` QRTR hard-iron/soft-iron calibration `status=3`), **barometer** (Bosch `bmp5` over Qualcomm SSC QRTR → `OB_BRIGHT_PRESSURE` → `ONEIOS BARO`, streaming `~1017 hPa`), real battery percentage, and physical `Vol+` / `Vol−` / `Power` buttons (non-grabbing, preserving the `Vol+ + Vol−` exit chord) |
| **Storage** | APFS images over `virtio-mmio-block` with Linux **`io_uring`** (`async-executor=uring`), iPhone NAND SSD `/defaults` I/O throttle keys (`5/15/20 ms`), and conditional host page-cache retention (`MemAvailable >= 1200 MiB`) |
| **Memory** | **~7.1–7.4 GiB** after clean cold boot (`COALESCE_MB=1024`, `HOST_RESERVE_MB=1792` keeping `~1.6–2.0 GiB` non-CMA host RAM free for concurrent `msm_vidc` `qcom_dma_heaps` buffers, `0` `[kswapd0]` thrashing) + `oneios-malloc-reclaim=backboardd,SpringBoard` + `BOOTSTRAP_TABLE_SIZE=34` (up to 15 GiB). Works with Samsung **RAM Plus ON or OFF** |
| **Identity** | `iPhone 15 Pro` (`iPhone16,1` `product-id`, `Model Name`, `MTUX3LL/A` / `A2848`, synthetic serial/MLB, dev-fused native `mobileactivationd`) |
| **Idle CPU** | **~3–8%** of 800% inside iOS (~0.4–1.0% per core, 61 idle daemons disabled) / **~2–3%** total host CPU |
| **Stock iOS Apps** | Lock Screen, Home Screen, Settings, Safari, Camera, Photos, Notes, Calculator, Weather, App Store & widgets (`owner-staged-apps=1`) |
| **Stability & Return** | Clean `zygote` stop before `surfaceflinger` + `bootchecker` guard (prevents Samsung 9.5-minute `sysrq` watchdog reboot). Hold **Vol+ + Vol− (1.5 s)** → clean `crosvm stop` + `sync`, restores `vrr_lfd fix=0` & `softdog`, and returns cleanly to One UI via **`RETURN_MODE=reboot`** (cleanest full kernel/HAL reset; `soft-reboot` and `fast` remain available via `--return-mode`). Fast in-place iOS relaunch via **`--restart-ios`** stops `crosvm` + bridges and relaunches iOS in ~11 s while keeping One UI stopped, temp-root active, and the hugepage pool warm (`active_vms=0`) |
| **Autonomous Boot** | On-device KernelSU module **`oneos-ios-boot`** — launch iOS 27 directly or via `ksud soft-reboot` from KernelSU ▶ Action with no PC (`Vol−` cancels auto-boot; crash-guard prevents boot loops) |

---

## Quick Launch (Galaxy S25 with Root)

```bash
# Default: full One UI shutdown, 8 Oryon cores (4E+4P) + CLPC + schedutil on policy0, 120 Hz zero-copy KMS,
# direct Wi-Fi (en0) & HAL-free hw-bridge, io_uring APFS I/O, self-protecting auto-RAM (COALESCE_MB=1024,
# HOST_RESERVE_MB=1792), RAM-Plus-agnostic zram harvest, and clean full-reboot return to One UI
./ios/scripts/oneos-ios-kms.sh --full --cpus 8 --thermal auto

# Fast in-place iOS restart after updating binaries/kernel (keeps One UI stopped & hugepage pool warm)
./ios/scripts/oneos-ios-kms.sh --restart-ios

# Optional: install autonomous KernelSU module (launch from phone without a PC via KernelSU ▶ Action)
./ios/scripts/install-ksu-module.sh --push-bins

# Return to One UI cleanly from device: hold Vol+ and Vol- together for 1.5 s
```

## Build from Scratch (100% Containerized)

Only **`git`**, **`docker`**, and **`adb`** are required on the Linux x86_64 host. All toolchains (Android NDK r28c, Rust `1.100.1` + `1.85.1` + `nightly-2026-11-03`, Clang/LLD 23, `gcc-aarch64-linux-gnu`, `dosfstools`, `mtools`, and pinned GKI `android15-6.6` DDK digest) run inside Docker.

```bash
# 1. Host VMM (Droid-VM/crosvm + virglrenderer drm2kgsl + virtio-mmio-bridge + v4l2r + minijail + droidvm-shim)
./ios/crosvm/build.sh --docker

# 2. Direct-KMS sentinel binary (oneos-ios-drm) & direct Wi-Fi TAP bridge (oneos-wifi-bridge)
./ios/display/build.sh --docker
./ios/net/build.sh --docker

# 3. UEFI firmware (edk2-gunyah) & UEFI XNU loaders (UniXNU.efi + DarwinBoot.efi)
./ios/scripts/build-edk2-gunyah.sh --docker
./ios/scripts/build-uefi-loaders.sh --docker

# 4. GKI 6.6 host kernel modules (gunyah-host-share, gh-unmovable, udmabuf kCFI) & hugepage pool module
./ios/scripts/build-host-mods.sh
./ios/scripts/build-gh-hugepage.sh --install

# 5. Native-EL1 OneiOS XNU, local Apple 24A446 IPSW images, VerifiedRoot, Adreno 830 Metal/Turnip gpuaddon,
#    ADT + TrustCache v2, and 320 MiB FAT32 droidvm-disk.img (Apple assets stay strictly under gitignored out/ios/)
./ios/scripts/build-oneios.sh --stage all

# 6. HAL-free hardware bridge (oneos-hw-bridge; uses pinned OneiOS runtime/bridges fetched in step 5)
./ios/hw/build.sh --docker

# 7. Push APFS disk images (os.img, systemos.img, app.img, data.seed) to S25 & launch
./ios/scripts/stage-images.sh
./ios/scripts/oneos-ios-kms.sh --full --cpus 8 --thermal auto
```

## Architecture & Reproducible Source Layout

Everything in this repository is built reproducibly from pinned upstream commits ([VERSIONS.env](VERSIONS.env)) — **zero Apple binaries are stored or distributed here**.

| Path | Role |
|---|---|
| [VERSIONS.env](VERSIONS.env) | Pinned upstream commits & DDK digest (`OneiOS`, `Droid-VM/crosvm`, `virglrenderer`, `edk2-gunyah`, `Mu_Basecore`, `DarwinBoot`, `gh-hugepage-reserve`, `gunyah_host_mod`, `iOS-SDKs`) |
| [docker/Dockerfile](docker/Dockerfile) | Reproducible Ubuntu 24.04 builder image (`oneos-ios-builder:24.04`) with NDK r28c, Rust `1.85.1` + `nightly-2026-11-03`, Clang 23, `aarch64-linux-gnu-gcc`, `dosfstools`, `mtools` |
| [crosvm/build.sh](crosvm/build.sh) + [crosvm/patches/](crosvm/patches/) | Android ARM64 `crosvm` build (`--docker`) with `--kms-display`, Samsung `cmdHS`, Qualcomm SDE hardware digital dimming (`crosvm-kms-oled-dimming.patch`), `SYS_PIDFD_OPEN=434`, FB/GPU region ordering, `pool_avail` collapse cap, `virtio-snd` Unix-socket backend (`crosvm-virtio-snd-socket.patch`), in-process HAL-free `msm_vidc` `virtio-media` decoder/encoder (`crosvm-virtio-media-direct-inproc.patch`), and `virglrenderer` patches (84+ VA slices, lockless fences, burst-gated GPU hold + dynamic `vCPU uclamp.min`) |
| [scripts/build-edk2-gunyah.sh](scripts/build-edk2-gunyah.sh) + [scripts/build-uefi-loaders.sh](scripts/build-uefi-loaders.sh) | Containerized `edk2-gunyah`, `UniXNU.efi`, and `DarwinBoot.efi` UEFI builders |
| [scripts/build-host-mods.sh](scripts/build-host-mods.sh) + [scripts/build-gh-hugepage.sh](scripts/build-gh-hugepage.sh) | Pinned GKI 6.6 Gunyah host modules (`gunyah-host-share`, `gh-unmovable`, kCFI-checked `udmabuf msm_prime`) and `gh-hugepage-reserve` module builder/installer |
| [scripts/build-oneios.sh](scripts/build-oneios.sh) + [scripts/stage-images.sh](scripts/stage-images.sh) | End-to-end OneiOS native-EL1 XNU, IPSW APFS images, VerifiedRoot, Adreno 830 Metal/Turnip `gpuaddon`, `iPhone 15 Pro` ADT/TrustCache (`28 pt` S25 corners, SSD I/O throttle), FAT32 boot disk, and SHA-256 verified image stager |
| [display/oneos-ios-drm.c](display/oneos-ios-drm.c) + [display/build.sh](display/build.sh) | `--kms-sentinel` (`--docker` buildable; pre-lights `CRTC 203`, bounces Samsung LTPO VRR `60HS → 120HS` + `LFD fix=1`, releases DRM master for `crosvm`, watches `Vol+ + Vol−`) |
| [net/](net/) | `oneos-wifi-bridge` (`--docker` buildable; bridges Linux TAP `oneos0` ↔ `wlan0` via `AF_PACKET` + `nl80211` + `wpa_supplicant` for native iOS `en0` Wi-Fi) |
| [hw/](hw/) | `oneos-hw-bridge` (`--docker` buildable; HAL-free `Backend::Samsung` bridge for brightness/ALS, battery, thermal, non-grabbing physical buttons, Qualcomm SSC QRTR sensors with `20 Hz` / `2 Hz` idle deadband + `mag_cal` calibration + 9-axis attitude/heading fusion + Bosch `bmp5` barometer + Samsung `TMD4914` proximity, direct raw `/dev/binder` AIDL v1 Bluetooth HCI bridge, and direct in-process `libagm.so`/`libaudioroute.so` stereo speaker + mic + `CS40L26A` 48 kHz PCM haptics) |
| [scripts/oneos-ios-kms.sh](scripts/oneos-ios-kms.sh) | End-to-end 120 Hz launcher (`4E+4P`, `schedutil` on `policy0`, `io_uring`, `COALESCE_MB=1024`, `HOST_RESERVE_MB=1792`, RAM-Plus-agnostic `zram0`, `bootchecker` guard, 4-level thermal guard, `--restart-ios` fast in-place relaunch, and `reboot`/`soft-reboot`/`fast` One UI return) |
| [ksu-module/oneos-ios-boot/](ksu-module/oneos-ios-boot/) + [scripts/install-ksu-module.sh](scripts/install-ksu-module.sh) | Autonomous KernelSU module (`action.sh` direct launch + `ksud soft-reboot`, `service.sh`/`boot-completed.sh` with `/tmp` anti-loop guard & crash-guard, `settings.conf`) |
| [efi/unixnu.toml](efi/unixnu.toml) + [scripts/build-efi-disk.sh](scripts/build-efi-disk.sh) | UEFI boot config (`owner-staged-apps=1`, `sheng-vsync=120`, `armcpu-spi-edge=1`, `droidvm-timebase-hz=24000000`, `droidvm-cpufreq-hold=8000`, `droidvm-vt-paravirt=1`, `oneios-button-haptics=1`, `oneios-motion=15`, `oneios-als-spu=1`, `oneios-baro=1`, `oneios-prox=1`, `owner-hide-vmm=wifip2pd,airplayd`, `oneios-feature-off=CoreLocation/CLAutoCohort,Sharing/ni_estimator`, `oneios-malloc-reclaim`, `oneios-disable-jobs-add=com.apple.analyticsd`) and containerized FAT32 boot disk packer |
| [patches/oneios/](patches/oneios/), [patches/unixnu-droidvm/](patches/unixnu-droidvm/), [patches/droid-vm-unixnu/](patches/droid-vm-unixnu/), [patches/darwinboot/](patches/darwinboot/) & [drivers/GunyahDataBlock.cpp](drivers/GunyahDataBlock.cpp) | Native-EL1 Gunyah XNU, `DroidVMCpufreq` idle drop, multi-stream `DroidVMVirtioSnd` + native `Actuator` PCM haptics (`0002`, `0009`), `liboneioscodec.a` VideoToolbox paravirt (`0005`, `0006`), `ArmCpu` edge SPI + attach lock (`0001-armcpu-spi-edge.patch`, `0010`), auto-rotation (`oneos-gunyah-rotation-pref.patch`, `0011`), AOP SPU 9-axis/6-axis/compass fusion (`0003-spu-fusion-compass.patch`, `0011`), Bluetooth `BT_HCI_TRANSPORT=H4:POSIX` (`oneos-gunyah-bluetoothd-env.patch`) + early pre-`launchd` `BD_ADDR` ADT/chosen sync (`0012-native-vm-bt-early-mac.patch`), and `DarwinBoot` `/arm-io/bridge` + `droidvm,intid` SPI propagation (`0001`, `0002`) |
| [CREDITS.md](CREDITS.md) | Full upstream attribution and licenses |

## Known Limitations & Pending Work
- **Heavy modal/blur animations (e.g. `Shortcuts` `+` / opening a shortcut, `Photos` transitions):** stutter due to synchronous small-blob GPU allocation/teardown bursts (`< 1 MiB`, ~450+ blobs/10 s) crossing `XNU → Gunyah → crosvm v_gpu → KGSL`, compounded by double-buffered `PP_DONE` fence waits. Tracked as a future `metal2vulkan`/`OneiOSAdreno` optimization (small-blob pooling / triple buffering).
- **UWB (`nearbyd` / Precision Finding):** Galaxy S25 base (`SM-S931B`, `pa1q`) has no UWB hardware (only S25+/Ultra include UWB), and iOS `nearbyd` requires Apple's proprietary U1/U2 (`AppleRose`). Pure-BLE AirPods Proximity Pairing and BLE AirTag discovery work without UWB.

## Credits & Isolation
- Built on top of the incredible work by **[OneiOS](https://github.com/akshaynexus/OneiOS)**, **[Droid-VM](https://github.com/Droid-VM)**, **[UniXNU](https://github.com/UniXNU)**, **[metal2vulkan](https://github.com/steelbrain/metal2vulkan)**, **Mesa Turnip**, **[OneOS](https://github.com/fahadalijaved/OneOS)**, and **Diabl0w** — see [CREDITS.md](CREDITS.md) for full attribution.
- **Git & device isolation:** Strictly confined to branch `ios` under `ios/` and `/data/local/tmp/oneos-ios/` on device.
- **No Apple files in git:** IPSW assets, kernelcaches, kexts, trustcaches, and disk images are fetched/built locally under gitignored `out/ios/`.
