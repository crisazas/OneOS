# Credits & Upstream Attribution — OneOS Windows

OneOS Windows on the `windows` branch stands on the shoulders of extraordinary open-source virtualization, firmware, and Windows-on-ARM engineering. Every binary is compiled reproducibly from pinned upstream source commits recorded in [VERSIONS.env](VERSIONS.env).

---

## Core Virtualization, UEFI & Windows-on-Gunyah Stack

### [Droid-VM](https://github.com/Droid-VM) Ecosystem (HuJK, lateautumn233, MollySophia, Leehe-byte, KusakabeShi, and contributors)
The Qualcomm Gunyah (`--protected-vm-without-firmware`, `rdmapool`, PCIe ECAM, `droidvm-shim`, and Windows ARM64 GPU/VPU) bring-up is made possible by the Droid-VM organization's open-source repositories:

- **[Droid-VM/edk2-gunyah](https://github.com/Droid-VM/edk2-gunyah)** — Custom ARM64 UEFI firmware (`GunyahPkg`) adapting TianoCore EDK2 to `crosvm` + Qualcomm Gunyah (0 KiB text offset, `0x80000000` RAM base, NS16550A/SBSA UART, PCIe ECAM/`MCFG`, `ACPI\RDMA0000` restricted DMA pool, ACPI S5 poweroff/reset).
  - License: BSD-2-Clause-Patent / upstream EDK2 licenses (see repository `LICENSE`).
- **[Droid-VM/crosvm](https://github.com/Droid-VM/crosvm)** — Modified fork of AOSP/ChromiumOS `crosvm` adding PCIe ECAM, `virtio-gunyah-accept`, `droidvm-shim`, `simplefb` 60 Hz display, built-in VNC server bridge, and (on `wingpu`/`winvpu`) KGSL native-context GPU & Android MediaCodec `virtio-media` VPU.
  - License: BSD-3-Clause (ChromiumOS Authors) + GPL-2.0-or-later with `ADDITIONAL-PERMISSIONS` for Droid-VM additions.
- **[Droid-VM/gunyah-guest-drivers-windows](https://github.com/Droid-VM/gunyah-guest-drivers-windows)** — Port of upstream `virtio-win` Windows ARM64 guest drivers to Gunyah protected VMs, adding `rdmapool.sys` (`ACPI\RDMA0000`), `pvmpower.sys`, `viostor`/`vioscsi`/`NetKVM`/`vioinput`/`viofs` restricted-DMA bounce paths, and `viosnd.sys`.
  - License: BSD-3-Clause / upstream `virtio-win` licenses (`viosnd` ported from [317764920/viosnd](https://github.com/317764920/viosnd), BSD-3-Clause).
- **[Droid-VM/win11-arm64-image-builder](https://github.com/Droid-VM/win11-arm64-image-builder)** — Unattended Windows 11 ARM64 image preparation, `hivex` offline `testsigning` BCD patcher (`bcd-testsigning.py`), `autounattend.xml` / `gunyah-oobe.xml`, and `debloat.ps1` / `setup-ssh.ps1`.
- **[Droid-VM/libvncserver](https://github.com/Droid-VM/libvncserver)** — Android-targeted LibVNCServer fork used by `crosvm`'s `gpu_display_vnc` backend.
  - License: GPL-2.0-or-later.
- **[Droid-VM/gh-hugepage-reserve](https://github.com/Droid-VM/gh-hugepage-reserve)** (BigfootACA, lateautumn, wasdwasd0105, HuJK) — 2 MiB hugepage pool kernel module (`gh_hugepage_reserve.ko` + `kapi_check` BTF ABI verifier) guaranteeing 2 MiB order-9 folios for Gunyah demand-paging VMs (preventing Stage-2 page-table exhaustion) and GPU/framebuffer pools on GKI 6.1–6.12 kernels.
  - License: GPL-2.0.
- **[Droid-VM/gunyah_host_mod](https://github.com/Droid-VM/gunyah_host_mod)** — Host-side GKI kernel modules (`gunyah_host_share.ko` providing `/dev/gunyah_share` for runtime RM memparcel sharing / `--protected-vm-pseudo-unprotected`, `gh_unmovable.ko`, and `udmabuf` repair) built via `ddk-min` for `android15-6.6`.
  - License: GPL-2.0 with `ADDITIONAL-PERMISSIONS`.
- **Phase 2 & 3 Adreno 830 3D GPU & Hardware VPU stack (Droid-VM & contributors):**
  - **[Droid-VM/virglrenderer](https://github.com/Droid-VM/virglrenderer)** (`wip/winvpu`) — KGSL native-context backend (`drm2kgsl` over `/dev/kgsl-3d0` with Adreno 830 inline IB chunking + WDDM layout) & Venus renderer (MIT).
  - **[Droid-VM/virtio-media](https://github.com/Droid-VM/virtio-media)** (`wip/vpu`, fork of ChromeOS `virtio-media`) & **[Droid-VM/v4l2r](https://github.com/Droid-VM/v4l2r)** (`android16-qpr2-release`, Alexandre Courbot / Gnurou) — VirtIO-Media V4L2 device exposing Qualcomm Android MediaCodec hardware decoders (`c2.qti.{avc,hevc,vp9,av1}.decoder`) and encoders (`c2.qti.{avc,hevc}.encoder`) plus Camera2 (BSD-3-Clause / MIT).
  - **[Droid-VM/virtio-drivers-windows-rs](https://github.com/Droid-VM/virtio-drivers-windows-rs)** (`wip/winvpu`, fork of [anonymix007/virtio-drivers-windows-rs](https://github.com/anonymix007/virtio-drivers-windows-rs)) — Rust WDDM 2.0 3D + Display Kernel-Mode Driver (`virtio_wddm_rs.sys`) and ARM64 KMDF VirtIO-Media driver (`virtio_media.sys`) (AGPL-3.0-or-later).
  - **[Droid-VM/virtio-d3d11](https://github.com/Droid-VM/virtio-d3d11)** (`wip/winvpu`, fork of [anonymix007/virtio-d3d11](https://github.com/anonymix007/virtio-d3d11)) & **[Droid-VM/dxvk](https://github.com/Droid-VM/dxvk)** — Direct3D 11 WDDM UMD (`dx11um_virtio.dll`) with D3D11 Video hardware decode & Media Foundation Transform (MFT) H.264/HEVC encoder/decoder DLLs (AGPL-3.0-or-later / zlib).
  - **[Droid-VM/virtio-d3d12](https://github.com/Droid-VM/virtio-d3d12)** (`wingpu`), **[Droid-VM/vkd3d-proton](https://github.com/Droid-VM/vkd3d-proton)**, & **[HansKristian-Work/dxil-spirv](https://github.com/HansKristian-Work/dxil-spirv)** — Direct3D 12 WDDM UMD (`dx12um_virtio.dll`) & DXIL→SPIR-V compiler over Turnip/`vdrm` (LGPL-2.1-or-later / MIT).
  - **[Droid-VM/mesa](https://github.com/Droid-VM/mesa)** (`wip/winvpu`) / Mesa Turnip contributors — Freedreno/Turnip Adreno 8xx Windows ARM64 Vulkan ICD (`vulkan_freedreno.dll`) over `vdrm_wddm` (MIT).
  - **[KhronosGroup/Vulkan-Loader](https://github.com/KhronosGroup/Vulkan-Loader)** & **[KhronosGroup/Vulkan-Headers](https://github.com/KhronosGroup/Vulkan-Headers)** — Official Khronos Vulkan Loader packaged alongside the driver as `droidvm_vulkan.dll` for `VK_LUNARG_direct_driver_loading` (Apache-2.0).

---

## Upstream Foundations & Host Libraries

- **[TianoCore EDK II](https://github.com/tianocore/edk2)** — Open-source UEFI firmware reference implementation (BSD-2-Clause-Patent).
- **[ChromiumOS crosvm](https://github.com/google/crosvm)** & **AOSP Virtualization** — Rust Virtual Machine Monitor (BSD-3-Clause).
- **[virtio-win / kvm-guest-drivers-windows](https://github.com/virtio-win/kvm-guest-drivers-windows)** (Red Hat, Inc. and contributors) — Windows VirtIO guest drivers (BSD-3-Clause).
- **[google/minijail](https://github.com/google/minijail)** — Sandboxing library required by `crosvm` (`jail` crate) (BSD-3-Clause).
- **[libcap](https://git.kernel.org/pub/scm/libs/libcap/libcap.git)** (Andrew G. Morgan and contributors) — POSIX.1e capabilities library linked statically into `libminijail` (BSD-3-Clause / GPL-2.0).
- **[anholt/libepoxy](https://github.com/anholt/libepoxy)** (Eric Anholt and contributors) — EGL/GLES dynamic dispatch library compiled statically for `virglrenderer` (MIT).
- **[mstorsjo/llvm-mingw](https://github.com/mstorsjo/llvm-mingw)** (Martin Storsjö and contributors) — LLVM/Clang MinGW-w64 ARM64 cross-compilation toolchain used in GitHub Actions to build Turnip, DX11/DX12 UMDs, and Media Foundation MFTs (ISC).
- **[WinFsp](https://github.com/winfsp/winfsp)** (Bill Zissimopoulos) — Windows File System Proxy SDK used by `viofs` (`virtiofs.exe`) (GPL-3.0 with FLOSS exception).
- **[wimlib](https://wimlib.net/)** & **[hivex](https://libguestfs.org/)** (Eric Biggers / Richard W.M. Jones & Red Hat) — Open-source WIM image tools and Windows Registry hive editor enabling Linux-native Windows image & BCD preparation.

---

## OneOS Base & Switcher Engine

- **[OneOS](https://github.com/fahadalijaved/OneOS)** (Fahad Ali Javed) and **[OneLineage](https://github.com/WeWaffles/OneLineage)** (WeWaffles) — In-place One UI handoff & return engine (`switcher/`). See the repository root [CREDITS.md](../CREDITS.md) for full OneOS and OneOS Linux attribution.

---

> [!IMPORTANT]
> **License compliance note:** Some optional components in the `windows` stack carry copyleft licenses (e.g., `libvncserver` and Droid-VM `crosvm` additions under GPL-2.0-or-later, and `virtio-drivers-windows-rs` under AGPL-3.0-or-later). We keep all source origins, commits, patches, and license terms explicit and reproducible from source.
