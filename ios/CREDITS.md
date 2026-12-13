# Credits & Upstream Attribution — OneOS iOS (Native-EL1 Gunyah)

OneOS iOS on the `ios` branch builds on extraordinary open-source work from the OneiOS, Droid-VM, UniXNU, and OneOS communities. Every open-source component is compiled reproducibly from pinned commits recorded in [VERSIONS.env](VERSIONS.env).

> [!IMPORTANT]
> **No Apple binaries are committed or distributed in this repository.** Any Apple IPSW, kext, or userland image is fetched locally by the device owner directly from Apple's CDN at build/stage time.

---

## Upstream Projects

- **[akshaynexus/OneiOS](https://github.com/akshaynexus/OneiOS)** — Native-EL1 virtio XNU build system (`kernel/build-native-vm.sh`), `oneios-gunyah` runner, `oneios-tool`, kext prelinker, `metal2vulkan-rt`, and Project Treble host bridges (MIT).
- **[Droid-VM/UniXNU](https://github.com/Droid-VM)** — Open-source Apple XNU 12377 fork with virtio-mmio/virtio-gpu/Gunyah vCPU support (APSL-2.0).
- **[Droid-VM/crosvm](https://github.com/Droid-VM/crosvm)** & **[Droid-VM/virglrenderer](https://github.com/Droid-VM/virglrenderer)** (`drm2kgsl`) — Custom Gunyah VMM + Adreno 830 KGSL native-context 3D backend + MediaCodec `virtio-media` VPU (BSD-3-Clause / GPL-2.0-or-later / MIT).
- **[Droid-VM/gh-hugepage-reserve](https://github.com/Droid-VM/gh-hugepage-reserve)** & **[Droid-VM/gunyah_host_mod](https://github.com/Droid-VM/gunyah_host_mod)** — GKI 6.6 host kernel modules (`gh_hugepage_reserve.ko`, `gunyah_host_share.ko`, `gh_unmovable.ko`, `udmabuf.ko`) enabling unsigned `--protected-vm-pseudo-unprotected` Gunyah VMs on locked-bootloader Samsung Galaxy S25 (GPL-2.0).
- **[OneOS](https://github.com/fahadalijaved/OneOS)** (Fahad Ali Javed) and **[OneLineage](https://github.com/WeWaffles/OneLineage)** (WeWaffles) — In-place One UI handoff & return architecture.
