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
| **Execution** | Native hardware EL1/EL0 XNU (`24A446`) over `/dev/gunyah` (`--protected-vm-pseudo-unprotected`) |
| **CPU** | All **8 Oryon cores** in **`4E + 4P`** layout (`cpu0..3` `3.53 GHz` E-cluster + Prime `cpu6,7` `4.47 GHz` first + `cpu4,5` `3.53 GHz` P-cluster) with XNU CLPC (`--virt-cpufreq-upstream`, `droidvm-cpufreq-hold=12000`) and burst-gated `vCPU uclamp.min` (`768` during animations, `0` at idle) |
| **GPU (3D Metal)** | **Adreno 830 (`1200 MHz`)** via `NativeAdrenoMetal.bundle` (`metal2vulkan-rt` + Mesa Turnip + `drm2kgsl` with 84+ VA slices, lockless fence path, and burst-gated `95 ms` clock hold): **`1.5–4.2 ms/frame`**, `0` fence timeouts, GPU slumber at idle |
| **Display** | True **120 Hz hardware OLED TE (`8.33 ms` Vsync, `120/120 Hz`)**: `1179×2556 @3x` (`393×852 pt`, `subtype=2556`, `28 pt` S25 corners, `oneios-complete-on-post=1`) hardware-scaled zero-copy onto `1080×2340@120Hz` Qualcomm SDE KMS (`CRTC 203`, `PP_DONE` fence, `udmabuf msm_prime`, Samsung LTPO `60HS → 120HS` VRR unlock + `LFD fix=1`) |
| **Wi-Fi** | Native iOS **`en0`** (`IO80211Controller`, 60 channels `2412–6415 MHz` + AWDL `wonder`) via `oneos-wifi-bridge` (`AF_PACKET` + `nl80211` + vendor `wpa_supplicant` over `virtio-mmio-net` TAP `oneos0` ↔ `wlan0`) |
| **Touch** | Direct Samsung `sec_touchscreen` (`/dev/input/event7`) over `virtio-mmio-input` (`0` dropped HID reports) |
| **Storage** | APFS images over `virtio-mmio-block` with Linux **`io_uring`** (`async-executor=uring`), iPhone NAND SSD `/defaults` I/O throttle keys (`5/15/20 ms`), and conditional host page-cache retention (`MemAvailable >= 1200 MiB`) |
| **Memory** | **~7.7–7.8 GiB** after clean cold boot (`COALESCE_MB=1024`, `HOST_RESERVE_MB=1280` keeping `~1.3–2.5 GiB` non-CMA host RAM free, `0` `[kswapd0]` thrashing; **7,968 MiB** verified peak) + `oneios-malloc-reclaim=backboardd,SpringBoard` + `BOOTSTRAP_TABLE_SIZE=34` (up to 15 GiB). Works with Samsung **RAM Plus ON or OFF** |
| **Identity** | `iPhone 15 Pro` (`iPhone16,1` `product-id`, `Model Name`, `MTUX3LL/A` / `A2848`, synthetic serial/MLB, dev-fused native `mobileactivationd`) |
| **Idle CPU** | **~3–8%** of 800% inside iOS (~0.4–1.0% per core, 61 idle daemons disabled) / **~2–3%** total host CPU |
| **Stock iOS Apps** | Lock Screen, Home Screen, Settings, Safari, Camera, Photos, Notes, Calculator, Weather, App Store & widgets (`owner-staged-apps=1`) |
| **Stability & Return** | Clean `zygote` stop before `surfaceflinger` + `bootchecker` guard (prevents Samsung 9.5-minute `sysrq` watchdog reboot). Hold **Vol+ + Vol− (1.5 s)** → clean `crosvm stop`, restores `vrr_lfd fix=0`, caps One UI CMA reservoir (`pool_want=512` → `with_cma=2048`), restores original `zram0` & vendor HALs, and returns cleanly via **`ksud soft-reboot`** (`~20–25 s`, keeps DFroot/KernelSU root & cameras) or `RETURN_MODE=fast` |
| **Autonomous Boot** | On-device KernelSU module **`oneos-ios-boot`** — launch iOS 27 directly or via `ksud soft-reboot` from KernelSU ▶ Action with no PC (`Vol−` cancels auto-boot; crash-guard prevents boot loops) |

---

## Quick Launch (Galaxy S25 with Root)

```bash
# Default: full One UI shutdown, 8 Oryon cores (4E+4P) + CLPC, 120 Hz zero-copy KMS (1179x2556 -> 1080x2340),
# direct Wi-Fi bridge (en0), io_uring APFS I/O, self-protecting auto-RAM (COALESCE_MB=1024, HOST_RESERVE_MB=1280),
# RAM-Plus-agnostic zram harvest, and clean ksud soft-reboot return
./ios/scripts/oneos-ios-kms.sh --full --cpus 8 --thermal auto

# Optional: install autonomous KernelSU module (launch from phone without a PC via KernelSU ▶ Action)
./ios/scripts/install-ksu-module.sh --push-bins

# Return to One UI cleanly from device: hold Vol+ and Vol- together for 1.5 s
```

## Build from Scratch (100% Containerized)

Only **`git`**, **`docker`**, and **`adb`** are required on the Linux x86_64 host. All toolchains (Android NDK r28c, Rust `1.85.1` + `nightly-2026-11-03`, Clang/LLD 23, `gcc-aarch64-linux-gnu`, `dosfstools`, `mtools`, and pinned GKI `android15-6.6` DDK digest) run inside Docker.

```bash
# 1. Host VMM (Droid-VM/crosvm + virglrenderer drm2kgsl + v4l2r + minijail + droidvm-shim)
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

# 6. Push APFS disk images (os.img, systemos.img, app.img, data.seed) to S25 & launch
./ios/scripts/stage-images.sh
./ios/scripts/oneos-ios-kms.sh --full --cpus 8 --thermal auto
```

## Architecture & Reproducible Source Layout

Everything in this repository is built reproducibly from pinned upstream commits ([VERSIONS.env](VERSIONS.env)) — **zero Apple binaries are stored or distributed here**.

| Path | Role |
|---|---|
| [VERSIONS.env](VERSIONS.env) | Pinned upstream commits & DDK digest (`OneiOS`, `Droid-VM/crosvm`, `virglrenderer`, `edk2-gunyah`, `Mu_Basecore`, `DarwinBoot`, `gh-hugepage-reserve`, `gunyah_host_mod`, `iOS-SDKs`) |
| [docker/Dockerfile](docker/Dockerfile) | Reproducible Ubuntu 24.04 builder image (`oneos-ios-builder:24.04`) with NDK r28c, Rust `1.85.1` + `nightly-2026-11-03`, Clang 23, `aarch64-linux-gnu-gcc`, `dosfstools`, `mtools` |
| [crosvm/build.sh](crosvm/build.sh) + [crosvm/patches/](crosvm/patches/) | Android ARM64 `crosvm` build (`--docker`) with `--kms-display`, Samsung `cmdHS`, `SYS_PIDFD_OPEN=434`, FB/GPU region ordering, `pool_avail` collapse cap, and `virglrenderer` patches (84+ VA slices, lockless fences, burst-gated GPU hold + dynamic `vCPU uclamp.min`) |
| [scripts/build-edk2-gunyah.sh](scripts/build-edk2-gunyah.sh) + [scripts/build-uefi-loaders.sh](scripts/build-uefi-loaders.sh) | Containerized `edk2-gunyah`, `UniXNU.efi`, and `DarwinBoot.efi` UEFI builders |
| [scripts/build-host-mods.sh](scripts/build-host-mods.sh) + [scripts/build-gh-hugepage.sh](scripts/build-gh-hugepage.sh) | Pinned GKI 6.6 Gunyah host modules (`gunyah-host-share`, `gh-unmovable`, kCFI-checked `udmabuf msm_prime`) and `gh-hugepage-reserve` module builder/installer |
| [scripts/build-oneios.sh](scripts/build-oneios.sh) + [scripts/stage-images.sh](scripts/stage-images.sh) | End-to-end OneiOS native-EL1 XNU, IPSW APFS images, VerifiedRoot, Adreno 830 Metal/Turnip `gpuaddon`, `iPhone 15 Pro` ADT/TrustCache (`28 pt` S25 corners, SSD I/O throttle), FAT32 boot disk, and SHA-256 verified image stager |
| [display/oneos-ios-drm.c](display/oneos-ios-drm.c) + [display/build.sh](display/build.sh) | `--kms-sentinel` (`--docker` buildable; pre-lights `CRTC 203`, bounces Samsung LTPO VRR `60HS → 120HS` + `LFD fix=1`, releases DRM master for `crosvm`, watches `Vol+ + Vol−`) |
| [net/](net/) | `oneos-wifi-bridge` (`--docker` buildable; bridges Linux TAP `oneos0` ↔ `wlan0` via `AF_PACKET` + `nl80211` + `wpa_supplicant` for native iOS `en0` Wi-Fi) |
| [scripts/oneos-ios-kms.sh](scripts/oneos-ios-kms.sh) | End-to-end 120 Hz launcher (`4E+4P`, `io_uring`, `COALESCE_MB=1024`, `HOST_RESERVE_MB=1280`, RAM-Plus-agnostic `zram0`, `bootchecker` guard, 4-level thermal guard, and `soft-reboot`/`fast` One UI return) |
| [ksu-module/oneos-ios-boot/](ksu-module/oneos-ios-boot/) + [scripts/install-ksu-module.sh](scripts/install-ksu-module.sh) | Autonomous KernelSU module (`action.sh` direct launch + `ksud soft-reboot`, `service.sh`/`boot-completed.sh` with `/tmp` anti-loop guard & crash-guard, `settings.conf`) |
| [efi/unixnu.toml](efi/unixnu.toml) + [scripts/build-efi-disk.sh](scripts/build-efi-disk.sh) | UEFI boot config (`owner-staged-apps=1`, `sheng-vsync=120`, `droidvm-cpufreq-hold=12000`, `oneios-complete-on-post=1`, `oneios-malloc-reclaim`, 19 extra disabled background jobs) and containerized FAT32 boot disk packer |
| [patches/oneios/](patches/oneios/) & [drivers/GunyahDataBlock.cpp](drivers/GunyahDataBlock.cpp) | Native-EL1 Gunyah XNU patches (GPU addon, `BOOTSTRAP_TABLE_SIZE=34` up to 15 GiB, `FlushPoU_Dcache()` skip + daemon policy, `oneios-malloc-reclaim`, storage, PL011) |
| [CREDITS.md](CREDITS.md) | Full upstream attribution and licenses |

## Credits & Isolation
- Built on top of the incredible work by **[OneiOS](https://github.com/akshaynexus/OneiOS)**, **[Droid-VM](https://github.com/Droid-VM)**, **[UniXNU](https://github.com/UniXNU)**, **[metal2vulkan](https://github.com/steelbrain/metal2vulkan)**, **Mesa Turnip**, **[OneOS](https://github.com/fahadalijaved/OneOS)**, and **Diabl0w** — see [CREDITS.md](CREDITS.md) for full attribution.
- **Git & device isolation:** Strictly confined to branch `ios` under `ios/` and `/data/local/tmp/oneos-ios/` on device.
- **No Apple files in git:** IPSW assets, kernelcaches, kexts, trustcaches, and disk images are fetched/built locally under gitignored `out/ios/`.
