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
| **CPU** | All **8 Oryon cores** (`6× Performance 3.53 GHz` + `2× Prime 4.47 GHz`, `EEEEEEPP`) with XNU CLPC (`--virt-cpufreq-upstream` / `DroidVMCpufreq`) |
| **GPU (3D Metal)** | **Adreno 830 (`160–1200 MHz`)** via `NativeAdrenoMetal.bundle` (`metal2vulkan-rt` v0.2 + Mesa Turnip `libvulkan_freedreno.dylib` + `drm2kgsl`), **`2.5–4.5 ms/frame`**, `0` fence timeouts |
| **Display** | **120 Hz ProMotion (`1080×2340@120Hz`, `refresh range 120..120 Hz (fixed)`)** direct zero-copy Qualcomm SDE KMS (`CRTC 203`, `PP_DONE` fence, `686/686` `mem_buf` DMA-BUFs via kCFI-checked `udmabuf msm_prime`, `v_gpu` ~2% host CPU) |
| **Touch** | Direct Samsung `sec_touchscreen` (`/dev/input/event7`) over `virtio-mmio-input` (`0` dropped HID reports) |
| **Memory** | **7,968 MiB (`7.78 GiB` / `8.36 GB`)** verified live on 12 GB S25 (`6,442 MiB` in 2 MiB folios + `1,502 MiB` non-CMA coalesced tail across `16 × 512 MiB` parcels accepted in **`598 ms`**, `GH-FB 10/10 MB pool-served`, `1.25 GiB` `MemAvailable` left on host, `AnonPages = 40 MiB`; up to **`~8.1–8.2 GiB`** when settled after cold boot). Broke the 7.0 GiB 4 KiB XNU bootstrap cap up to **15 GiB** (`BOOTSTRAP_TABLE_SIZE=34`). Works with Samsung **RAM Plus ON or OFF** |
| **Idle CPU** | **~4–13%** of 800% inside iOS (~0.5–1.6% per core) / **~1.8%** total host CPU |
| **Stock iOS Apps** | Lock Screen, Home Screen, Settings, Safari, Camera, Photos, Notes, Calculator, Weather, App Store & widgets (`owner-staged-apps=1`) |
| **Return to One UI** | Hold **Vol+ + Vol− (1.5 s)** → clean `crosvm stop`, caps One UI CMA reservoir (`pool_want=512` → `with_cma=2048`, leaving `~6.5 GiB` non-CMA, 0 OOM), restores original `zram0` & vendor HALs (`vendor.health-samsung`, camera, audio, biometrics), and returns cleanly via **`ksud soft-reboot`** (`~25 s`, keeps DFroot/KernelSU root, all 4 cameras & HALs intact, `/tmp` anti-loop guard) or optional `RETURN_MODE=fast` |
| **Autonomous Boot** | On-device KernelSU module **`oneos-ios-boot`** — launch iOS 27 directly or via `ksud soft-reboot` from KernelSU ▶ Action with no PC (`Vol−` cancels auto-boot; crash-guard prevents boot loops) |

---

## Quick Launch (Galaxy S25 with Root)

```bash
# Default: full One UI shutdown, 8 Oryon cores + CLPC, 120 Hz zero-copy KMS,
# self-protecting auto-RAM (COALESCE_MB=1536 + HOST_RESERVE_MB=768 -> up to ~8.0-8.2 GiB on cold boot),
# RAM-Plus-agnostic zram harvest, post-boot APFS page-cache trim, and clean ksud soft-reboot return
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
| [crosvm/build.sh](crosvm/build.sh) + [crosvm/patches/](crosvm/patches/) | Android ARM64 `crosvm` build (`--docker`) with `--kms-display`, Samsung `cmdHS`, `SYS_PIDFD_OPEN=434`, FB/GPU region ordering, and `pool_avail` collapse cap |
| [scripts/build-edk2-gunyah.sh](scripts/build-edk2-gunyah.sh) + [scripts/build-uefi-loaders.sh](scripts/build-uefi-loaders.sh) | Containerized `edk2-gunyah`, `UniXNU.efi`, and `DarwinBoot.efi` UEFI builders |
| [scripts/build-host-mods.sh](scripts/build-host-mods.sh) + [scripts/build-gh-hugepage.sh](scripts/build-gh-hugepage.sh) | Pinned GKI 6.6 Gunyah host modules (`gunyah-host-share`, `gh-unmovable`, kCFI-checked `udmabuf msm_prime`) and `gh-hugepage-reserve` module builder/installer |
| [scripts/build-oneios.sh](scripts/build-oneios.sh) + [scripts/stage-images.sh](scripts/stage-images.sh) | End-to-end OneiOS native-EL1 XNU, IPSW APFS images, VerifiedRoot, Adreno 830 Metal/Turnip `gpuaddon`, ADT/TrustCache, FAT32 boot disk, and SHA-256 verified image stager |
| [display/oneos-ios-drm.c](display/oneos-ios-drm.c) + [display/build.sh](display/build.sh) | `--kms-sentinel` (`--docker` buildable; pre-lights `CRTC 203`, releases DRM master for `crosvm`, watches `Vol+ + Vol−`) |
| [net/](net/) | `oneos-wifi-bridge` (`--docker` buildable; bridges Linux TAP `oneos0` ↔ `wlan0` via `AF_PACKET` + `nl80211` + `wpa_supplicant` for native iOS `en0` Wi-Fi) |
| [scripts/oneos-ios-kms.sh](scripts/oneos-ios-kms.sh) | End-to-end 120 Hz launcher, two-stage RAM harvest (`COALESCE_MB=1536`, `HOST_RESERVE_MB=768`), RAM-Plus-agnostic `zram0`, 4-level reversible thermal guard, post-boot page-cache trim, and `soft-reboot`/`fast` One UI return |
| [ksu-module/oneos-ios-boot/](ksu-module/oneos-ios-boot/) + [scripts/install-ksu-module.sh](scripts/install-ksu-module.sh) | Autonomous KernelSU module (`action.sh` direct launch + `ksud soft-reboot`, `service.sh`/`boot-completed.sh` with `/tmp` anti-loop guard & crash-guard, `settings.conf`) |
| [efi/unixnu.toml](efi/unixnu.toml) + [scripts/build-efi-disk.sh](scripts/build-efi-disk.sh) | UEFI boot config (`owner-staged-apps=1`, `sheng-vsync=120`, `sheng-vsync-grid=1`) and containerized FAT32 boot disk packer |
| [patches/oneios/](patches/oneios/) & [drivers/GunyahDataBlock.cpp](drivers/GunyahDataBlock.cpp) | Native-EL1 Gunyah XNU patches (GPU addon, `BOOTSTRAP_TABLE_SIZE=34` up to 15 GiB, `FlushPoU_Dcache()` skip + daemon policy, storage, PL011) |
| [CREDITS.md](CREDITS.md) | Full upstream attribution and licenses |

## Credits & Isolation
- Built on top of the incredible work by **[OneiOS](https://github.com/akshaynexus/OneiOS)**, **[Droid-VM](https://github.com/Droid-VM)**, **[UniXNU](https://github.com/UniXNU)**, **[metal2vulkan](https://github.com/steelbrain/metal2vulkan)**, **Mesa Turnip**, **[OneOS](https://github.com/fahadalijaved/OneOS)**, and **Diabl0w** — see [CREDITS.md](CREDITS.md) for full attribution.
- **Git & device isolation:** Strictly confined to branch `ios` under `ios/` and `/data/local/tmp/oneos-ios/` on device.
- **No Apple files in git:** IPSW assets, kernelcaches, kexts, trustcaches, and disk images are fetched/built locally under gitignored `out/ios/`.
