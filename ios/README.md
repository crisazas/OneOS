# OneOS iOS — Native-EL1 iOS 27 on Qualcomm Gunyah (`ios` branch)

Hardware-virtualized **native-EL1/EL0 XNU (iOS 27.0.1, `24A446`, `iPhone18,2`, `arm64e` + PAC)** running on a **locked-bootloader Samsung Galaxy S25 (`SM-S931B`, `pa1q`, Snapdragon 8 Elite `SM8750`, GKI `android15-6.6`)** over Qualcomm's Type-1 **Gunyah** hypervisor (`/dev/gunyah`) — without unlocking the bootloader or flashing any partition.

## Verified Live Capabilities on Galaxy S25 (`SM-S931B`)

- **Native Hardware EL1/EL0 XNU:** Full 8-core Snapdragon 8 Elite topology (`6× Oryon Performance 3.53 GHz` + `2× Oryon Prime 4.47 GHz`, `EEEEEEPP`) with XNU CLPC dynamic frequency control via `crosvm --virt-cpufreq-upstream` (`DroidVMCpufreq`, `384–3532.8 MHz` / `1017.6–4473.6 MHz`).
- **Adreno 830 3D Metal Acceleration:** `NativeAdrenoMetal.bundle` (`metal2vulkan-rt` v0.2 + Mesa Turnip `libvulkan_freedreno.dylib`) over `virtio-mmio-gpu` + `drm2kgsl` (`160–1200 MHz`, `2.5–4.5 ms/frame`, `0` fence timeouts).
- **Zero-Copy 120 Hz ProMotion Display:** Direct Qualcomm SDE command-mode DRM/KMS scanout (`1080x2340@120Hz`, `CRTC 203`, `PP_DONE` fence) using `Droid-VM/crosvm --kms-display` + kCFI-verified `udmabuf-gki-6.6.ko` (`msm_prime=1`, 100% zero-copy `mem_buf` DMA-BUFs) + `sheng-vsync=120 sheng-vsync-grid=1` (`refresh range 120..120 Hz (fixed)`).
- **Direct Native Multitouch:** Samsung `sec_touchscreen` (`/dev/input/event7`) wired straight to `crosvm --virtio-mmio-input` (`0` dropped HID reports).
- **Up to 6.5+ GB Pure 2 MiB Hugepage RAM (CMA-Preserved):** Full One UI framework shutdown (`zygote`, `system_server`, `u0_*`/`u10_*` apps, optional native services) with Samsung softdog disarm + RescueParty guard drops host `AnonPages` from ~2.8 GB to ~15–115 MB, harvesting **6,528 MiB** in 100% 2 MiB hugepages (shared across 1 GiB Gunyah SHIM parcels via `DROIDVM_SHIM_PARCEL_MB=1024`). On return, `gh_hugepage_reserve` flips excess blocks back into the CMA reservoir (`pool_want_with_cma=4588` + `moveable_to_cma_gfp_cma_hook=1`) so One UI uses the memory without fragmenting 2 MiB blocks.
- **Stock iOS 27 Apps & Low Idle CPU:** `owner-staged-apps=1` mounts all stock iOS apps (`Safari`, `Camera`, `Photos`, `Calculator`, `Notes`, `Weather`, `App Store`, widgets); `oneos-gunyah-cpu-opt.patch` (`FlushPoU_Dcache()` skip + jetsam/daemon policy) drops guest idle CPU to ~4–13% of 800% (~1.8% total host CPU).
- **Reversible 3-Level SIOP Thermal Guard & In-Place Return:** Clears stuck Samsung SSRM/SIOP votes (`cpufreq_max_limit=-1`, `thermal_pwrlevel=0`, `gpu_max_clock=1200`), disables global `NCTX_PWR_CONSTRAINT=0` while keeping deadline-queue 120 Hz GPU boost, and holds **Vol+ + Vol− (1.5 s)** via `oneos-ios-drm --kms-sentinel` to stop `crosvm` cleanly and restore One UI in place (~1 s).

## Quick Launch (Galaxy S25 with Root)

```bash
# Default: full One UI shutdown, 8 cores + CLPC, 120 Hz zero-copy KMS, up to 8 GB auto-fit, reversible 100% thermal guard
./ios/scripts/oneos-ios-kms.sh --full --cpus 8 --thermal auto --max-mem 8192

# Return to One UI cleanly from device: hold Vol+ and Vol- together for 1.5 s
```

## Key Components (100% Reproducible from Source)

| Path | Role |
|---|---|
| [VERSIONS.env](VERSIONS.env) | Pinned upstream commits (`OneiOS`, `Droid-VM/crosvm`, `virglrenderer`, `edk2-gunyah`, `gunyah_host_mod`) |
| [crosvm/build.sh](crosvm/build.sh) + [crosvm/patches/](crosvm/patches/) | Android ARM64 `crosvm` build with `--kms-display`, Samsung `1080x2340x120xcmdHS` mode support, and `SYS_PIDFD_OPEN=434` |
| [scripts/build-host-mods.sh](scripts/build-host-mods.sh) + [patches/host-mods/](patches/host-mods/) | GKI 6.6 Gunyah host modules (`gunyah-host-share`, `gh-unmovable`, kCFI-checked `udmabuf msm_prime`) |
| [display/oneos-ios-drm.c](display/oneos-ios-drm.c) | `--kms-sentinel` (pre-lights `CRTC 203`, releases DRM master for `crosvm`, watches `Vol+ + Vol−`) |
| [scripts/oneos-ios-kms.sh](scripts/oneos-ios-kms.sh) | End-to-end zero-copy 120 Hz launcher, full One UI handoff/return, CMA hugepage harvest, and thermal guard |
| [efi/unixnu.toml](efi/unixnu.toml) + [scripts/build-efi-disk.sh](scripts/build-efi-disk.sh) | UEFI boot config (`owner-staged-apps=1`, `sheng-vsync=120`, `sheng-vsync-grid=1`) and FAT32 boot disk packer |
| [patches/oneios/](patches/oneios/) & [drivers/GunyahDataBlock.cpp](drivers/GunyahDataBlock.cpp) | Native-EL1 Gunyah XNU patches (GPU addon, `FlushPoU_Dcache()` skip + daemon opt, storage, PL011, 8 GB shared region) |
| [CREDITS.md](CREDITS.md) | Full upstream attribution and licenses |

## Isolation & Cleanliness Guarantees
- **Git isolation:** Lives exclusively on branch `ios` under `ios/` (never modifies `linux/`, `windows/`, `app-linux/`, `devices/`, or `switcher/`).
- **Device isolation:** Stages exclusively under `/data/local/tmp/oneos-ios/` (never touches `/data/local/tmp/oneos/` or `/data/local/tmp/oneos-win/`).
- **Zero Apple binaries in git:** IPSW assets, kernelcaches, kexts, trustcaches, and iOS disk images are fetched/built locally under gitignored `out/ios/`.
