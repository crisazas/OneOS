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
| **Memory** | **6,528 MiB (~6.5 GB)** in 100% pure 2 MiB hugepages (7 × 1 GiB parcels via `DROIDVM_SHIM_PARCEL_MB=1024`, CMA-preserved across One UI returns) |
| **Idle CPU** | **~4–13%** of 800% inside iOS (~0.5–1.6% per core) / **~1.8%** total host CPU |
| **Stock iOS Apps** | Lock Screen, Home Screen, Settings, Safari, Camera, Photos, Notes, Calculator, Weather, App Store & widgets (`owner-staged-apps=1`) |
| **Return to One UI** | Hold **Vol+ + Vol− (1.5 s)** → clean `crosvm stop`, preserves 2 MiB blocks in `pool_cma`, restores One UI in place (~1 s, zero reboot) |

---

## Upstream Contributions

Every fix discovered during this S25 bring-up has been contributed back upstream:

- **[`akshaynexus/OneiOS#293`](https://github.com/akshaynexus/OneiOS/pull/293)** — Live `SM-S931B` (`S931BXXUCDZIF`) hardware facts, first phone-verified `/dev/gunyah` 120 Hz native-EL1 boot report, and S25 SSRM/thermal/CMA findings.
- **[`Droid-VM/crosvm#28`](https://github.com/Droid-VM/crosvm/pull/28)** — Accept Samsung `...xcmdHS` command-mode DRM names (`1080x2340x120xcmdHS`) in `--kms-display` and define `SYS_PIDFD_OPEN=434` on Android NDK.
- **[`Droid-VM/gunyah_host_mod#1`](https://github.com/Droid-VM/gunyah_host_mod/pull/1)** — Runtime ARM64 kCFI prologue hash guard (`ukv_same_cfi()`) for Qualcomm `mem_buf_*` symbols in `udmabuf msm_prime`.

---

## Quick Launch (Galaxy S25 with Root)

```bash
# Default: full One UI shutdown, 8 Oryon cores + CLPC, 120 Hz zero-copy KMS, up to 8 GB auto-fit, reversible 100% SIOP thermal guard
./ios/scripts/oneos-ios-kms.sh --full --cpus 8 --thermal auto --max-mem 8192

# Return to One UI cleanly from device: hold Vol+ and Vol- together for 1.5 s
```

## Architecture & Reproducible Source Layout

Everything in this repository is built reproducibly from pinned upstream commits ([VERSIONS.env](VERSIONS.env)) — **zero Apple binaries are stored or distributed here**.

| Path | Role |
|---|---|
| [VERSIONS.env](VERSIONS.env) | Pinned upstream commits (`OneiOS`, `Droid-VM/crosvm`, `virglrenderer`, `edk2-gunyah`, `gunyah_host_mod`) |
| [crosvm/build.sh](crosvm/build.sh) + [crosvm/patches/](crosvm/patches/) | Android ARM64 `crosvm` build with `--kms-display`, Samsung `cmdHS` mode support, and `SYS_PIDFD_OPEN=434` |
| [scripts/build-host-mods.sh](scripts/build-host-mods.sh) + [patches/host-mods/](patches/host-mods/) | GKI 6.6 Gunyah host modules (`gunyah-host-share`, `gh-unmovable`, kCFI-checked `udmabuf msm_prime`) |
| [display/oneos-ios-drm.c](display/oneos-ios-drm.c) | `--kms-sentinel` (pre-lights `CRTC 203`, releases DRM master for `crosvm`, watches `Vol+ + Vol−`) |
| [scripts/oneos-ios-kms.sh](scripts/oneos-ios-kms.sh) | End-to-end 120 Hz launcher, full One UI handoff/return, CMA hugepage preservation, CLPC, and reversible 3-level SIOP guard |
| [efi/unixnu.toml](efi/unixnu.toml) + [scripts/build-efi-disk.sh](scripts/build-efi-disk.sh) | UEFI boot config (`owner-staged-apps=1`, `sheng-vsync=120`, `sheng-vsync-grid=1`) and FAT32 boot disk packer |
| [patches/oneios/](patches/oneios/) & [drivers/GunyahDataBlock.cpp](drivers/GunyahDataBlock.cpp) | Native-EL1 Gunyah XNU patches (GPU addon, `FlushPoU_Dcache()` skip + daemon policy, storage, PL011, 8 GB shared region) |
| [CREDITS.md](CREDITS.md) | Full upstream attribution and licenses |

## Credits & Isolation
- Built on top of the incredible work by **[OneiOS](https://github.com/akshaynexus/OneiOS)**, **[Droid-VM](https://github.com/Droid-VM)**, **[UniXNU](https://github.com/UniXNU)**, **[metal2vulkan](https://github.com/steelbrain/metal2vulkan)**, **Mesa Turnip**, **[OneOS](https://github.com/fahadalijaved/OneOS)**, and **Diabl0w** — see [CREDITS.md](CREDITS.md) for full attribution.
- **Git & device isolation:** Strictly confined to branch `ios` under `ios/` and `/data/local/tmp/oneos-ios/` on device.
- **No Apple files in git:** IPSW assets, kernelcaches, kexts, trustcaches, and disk images are fetched/built locally under gitignored `out/ios/`.
