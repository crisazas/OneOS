# OneOS iOS — Native-EL1 XNU on Qualcomm Gunyah (`ios` branch)

Experimental bring-up of **native-EL1 virtio XNU (iOS 27)** on **Samsung Galaxy S25 (`SM-S931B`, Snapdragon 8 Elite `SM8750`, GKI 6.6)** using Qualcomm's Type-1 **Gunyah** hypervisor (`/dev/gunyah`) — without unlocking the bootloader or flashing any partition.

## Why Gunyah instead of userspace `xnuhost`?
- `akshaynexus/OneiOS` defaults to `xnuhost` (XNU as a Linux userspace process) because locked Galaxy S24 Ultra (`SM8650`, GKI 6.1) firmware rejects unsigned Gunyah VMs (`VM_AUTH_IMAGE` error 6), paying ~70 µs per syscall (`seccomp`) and ~30 µs per page fault (`userfaultfd`).
- On the **Galaxy S25 (`SM8750`, GKI 6.6)** with Diabl0w RAM temp-root, `/dev/gunyah` **permits unsigned VMs** (`--protected-vm-pseudo-unprotected` via `gunyah-host-share-gki-6.6.ko` + `gh_hugepage_reserve.ko`), already live-verified with Windows 11 ARM64 + Adreno 830 3D GPU + Qualcomm 8K VPU.
- Running OneiOS's `vm-backend=gunyah` (`kernel/build-native-vm.sh` + `oneios-gunyah` + our `crosvm`) executes XNU in **hardware EL1** and iOS tasks in **hardware EL0** (~20–30× faster syscalls/faults, near-native iPhone speed).

## Isolation Guarantees
- **Git isolation:** Lives exclusively on branch `ios` under `ios/` (never modifies `linux/`, `windows/`, `app-linux/`, `devices/`, or `switcher/`).
- **Device isolation:** Stages exclusively under `/data/local/tmp/oneos-ios/` (never touches `/data/local/tmp/oneos/` or `/data/local/tmp/oneos-win/`).
- **No Apple binaries in git:** IPSW assets are fetched locally from Apple's CDN via `oneios-tool`.
