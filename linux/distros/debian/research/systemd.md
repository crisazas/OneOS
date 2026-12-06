# systemd / logind in the chroot (read-only survey, 2026-11-24)

**Verdict: no systemd as PID 1 (nor nspawn); yes to a loose journald and elogind.**

Measured on the tablet (One UI, SELinux Enforcing, ksu domain):
- `/proc/self/ns`: `cgroup mnt net time uts` only. No `pid`, `user`, `ipc`. `CONFIG_PID_NS`, `USER_NS`, `FHANDLE`, `DEVTMPFS`, `AUTOFS`, `TMPFS_XATTR`, `SYSVIPC` are not set; `CGROUPS`, `MEMCG`, `NAMESPACES`, `UTS_NS`, `NET_NS`, `SECCOMP_FILTER`, `SIGNALFD`, `TIMERFD`, `EPOLL`, `INOTIFY_USER`, `IPV6`, `BPF_SYSCALL` are `=y`.
- Android mounts cgroup2 at `/sys/fs/cgroup` with only the `memory` controller; cpu/cpuacct/blkio/cpuset/freezer are v1.
- So: no PID 1 of our own (`unshare --pid` fails), systemd 257 would also want cpu/pids controllers and devtmpfs.

What can work without PID 1 (not tried: writes were forbidden):
- `systemd-journald` loose (reads /dev/kmsg; KSystemLog gets data).
- `elogind` (Debian: `elogind`, `libpam-elogind`): `org.freedesktop.login1` with sessions, seats, inhibitors, so kscreenlocker and powerdevil stop complaining. Needs a system bus (x400/sensors/guest.sh already starts one) and a session made from root without PAM or a VT (to check). cgroup: `cgroup-mode=unified` or a named v1 hierarchy.
- `systemd --user` without PID 1: the only way to `org.freedesktop.systemd1`, units and scopes (`KDE_APPLICATIONS_AS_SCOPE=1`, System Monitor's Applications table). Unsupported, highest value and uncertainty. Needs XDG_RUNTIME_DIR, a session bus and a writable delegated cgroup2.
- A home-made `login1` shim is the fallback if elogind misbehaves.

OneOS's watcher kills by `readlink /proc/PID/root` (guest_start.sh), so anything started inside the chroot is covered; the PID namespace is the host's.

Safe test plan (no reboot): journald loose (`journalctl | head`), elogind loose (`busctl --system call org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager ListSessions`), `systemd --user` with its own XDG_RUNTIME_DIR; on EPERM read `dmesg | grep avc`. Create our own cgroup subtree (`/sys/fs/cgroup/x400`); never touch `apps/` or `system/`.
