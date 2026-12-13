# Credits & Upstream Attribution — OneOS iOS (Native-EL1 Gunyah)

OneOS iOS on the `ios` branch builds on extraordinary open-source work from the OneiOS, Droid-VM, UniXNU, and OneOS communities. Every open-source component is compiled reproducibly from pinned commits recorded in [VERSIONS.env](VERSIONS.env) and `out/ios/src/OneiOS/kernel/pins.sh`.

> [!IMPORTANT]
> **No Apple binaries are committed or distributed in this repository.** Any Apple IPSW, kext, trustcache, or userland image is fetched locally by the device owner directly from Apple's CDN at build/stage time and stays strictly under gitignored `out/ios/`.

---

## Upstream Projects

- **[akshaynexus/OneiOS](https://github.com/akshaynexus/OneiOS)** — XNU `xnu-12377.121.6` iOS 27.0.1 (`iPhone18,2` / `V54AP` / `24A446`) class bindings, `oneios-tool`, kext prelinker (`kernel/prelink/`), in-kernel `newfs_apfs` + `data.seed` unpacker (`oneios_hosted_root.c`), `OneiOSHostedDisk`, `OneiOSDisplay`, `OneiOSAdreno`, `OneiOSHidInput`, `OneiOSKeyStore`, `OneiOSSoftwareAES`, and `metal2vulkan-rt` Adreno 830 patches (MIT / BSD-2-Clause-Patent).
- **[Droid-VM/UniXNU](https://github.com/Droid-VM/UniXNU)** & **[Droid-VM/UniXNU-droidvm](https://github.com/Droid-VM/UniXNU-droidvm)** — Open-source Apple XNU 12377 `arm64e` (PAC, 4 KiB pages) fork with Gunyah vCPU/AMP support, `VerifiedRoot`, `DarwinBoot` (`FdtAdt.c` dynamic FDT-to-ADT), `DroidVMVirtioGpu`, `DroidVMVirtioInput`, `DroidVMSourceStorage`, and `SoftwareAES` / `AppleKeyStoreState` (APSL-2.0 / BSD-2-Clause-Patent).
- **[UniXNU](https://github.com/UniXNU)** — `XnuPrelink` (`9b950f2e`, retargeted `.original` stubs), `VirtioMmioBlock`, `ShengHidInput` (`NativeHidInput`), `AdrenoPM4`, `ArmSmmu4K`, `ArmCpu`, `ArmDTPlatform` (BSD-2-Clause-Patent).
- **[Droid-VM/NativeMobileDisplay](https://github.com/Droid-VM/NativeMobileDisplay)**, **[Droid-VM/NativeAdreno](https://github.com/Droid-VM/NativeAdreno)**, & **[Droid-VM/NativeMetal](https://github.com/Droid-VM/NativeMetal)** — `IOMobileFramebufferLegacy` backend (`NativeLegacyDisplay`), `AGXAccelerator` / `AGXDeviceUserClient` Metal kernel face, and Metal-to-Vulkan Turnip bridge (MIT / BSD-2-Clause-Patent).
- **[Droid-VM/crosvm](https://github.com/Droid-VM/crosvm)** (`wip/virtio-mmio`), **[Droid-VM/virglrenderer](https://github.com/Droid-VM/virglrenderer)** (`drm2kgsl`), & **[Droid-VM/virtio-media](https://github.com/Droid-VM/virtio-media)** (`wip/hackintosh`) — Custom Gunyah VMM with `virtio-mmio` block/GPU/input/net/audio/media, Adreno 830 KGSL native-context 3D backend, AAudio, and MediaCodec VPU (BSD-3-Clause / GPL-2.0-or-later / MIT).
- **[Droid-VM/edk2-gunyah](https://github.com/Droid-VM/edk2-gunyah)** & **[microsoft/mu_basecore](https://github.com/microsoft/mu_basecore)** — UEFI firmware for Qualcomm Gunyah (`edk2-gunyah-release-ecam.fd`) and `UniXNU.efi` / `DarwinBoot.efi` build base (BSD-2-Clause-Patent).
- **[Allenwdk/xnu-linux-toolchain](https://github.com/Allenwdk/xnu-linux-toolchain)** & **[tpoechtrager/cctools-port](https://github.com/tpoechtrager/cctools-port)** (`ld64-956.6`) — Linux cross-compilation toolchain for XNU `arm64e` without macOS or Xcode.
- **[Droid-VM/gh-hugepage-reserve](https://github.com/Droid-VM/gh-hugepage-reserve)** & **[Droid-VM/gunyah_host_mod](https://github.com/Droid-VM/gunyah_host_mod)** — GKI 6.6 host kernel modules (`gh_hugepage_reserve.ko`, `gunyah_host_share.ko`, `gh_unmovable.ko`, `udmabuf.ko`) enabling unsigned `--protected-vm-pseudo-unprotected` Gunyah VMs on locked-bootloader Samsung Galaxy S25 (GPL-2.0).
- **[OneOS](https://github.com/fahadalijaved/OneOS)** (Fahad Ali Javed) and **[OneLineage](https://github.com/WeWaffles/OneLineage)** (WeWaffles) — In-place One UI handoff & return architecture.
