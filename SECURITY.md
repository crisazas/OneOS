# Security & Threat Model (`linux` Stack)

> [!CAUTION]
> **The Linux guest is a trusted environment, not a sandbox.**
> Do **not** run untrusted software, unknown AppImages/Flatpaks, or arbitrary `.desktop` files inside OneOS Linux expecting containment from One UI or the phone's kernel.

## Architecture & Real Containment Boundaries

OneOS Linux runs a full GNU/Linux userspace (`chroot` + private mount namespace via `unshare -m`) directly on top of One UI's Android kernel. Because stock Android GKI kernels (including Samsung Galaxy S25 `SM-S931B` and Galaxy Tab S10 Lite `SM-X400`) disable `CONFIG_USER_NS` and `CONFIG_PID_NS`:

1. **SELinux domain:** The entire guest session runs under **`u:r:ksu:s0`** (KernelSU's permissive root domain). SELinux does **not** isolate guest processes from Android host resources.
2. **No PID or User namespaces:** Guest processes share the host PID namespace (visible in `/proc`), and root daemons inside the chroot hold real kernel UID `0`. Session teardown isolates guest processes by inspecting `/proc/<pid>/root` (convention, not kernel PID-namespace enforcement).
3. **Desktop user (`x400`, UID `12000`):** Interactive apps run as unprivileged UID `12000`, **but** the session grants:
   - Passwordless `sudo` (`/etc/sudoers.d/x400-user`)
   - Global PolicyKit authorization (`/etc/polkit-1/rules.d/49-x400.rules` returning `polkit.Result.YES` for `x400`) so Discover/PackageKit and hardware helpers operate without an interactive polkit agent.
   - Any process executing as `x400` should therefore be treated as equivalent to host root on the phone.

## Storage & Device Node Protections

- **One UI shared storage (`/mnt/oneui`) defaults to READ-ONLY (`ONEOS_SHARE=ro`, legacy `X400_SHARE=ro`).**
  - `linux/common/guest_start.sh` bind-mounts `/mnt/pass_through/0/emulated/0` at `/mnt/oneui` and remounts it `ro` by default (if `remount,bind,ro` fails, `/mnt/oneui` is immediately unmounted).
  - **Clarification:** `ONEOS_SHARE=ro` is an **accident guardrail** (protects against bugs or cleanup scripts deleting One UI photos), **not** a security boundary against a compromised root guest — root inside the chroot can remount read-write.
  - Pass `ONEOS_SHARE=rw` (or enable RW with confirmation in `app-linux`) only when you explicitly want write access to One UI storage, or `ONEOS_SHARE=0` to disable sharing completely.
- **Scoped device node permissions during a session:** `guest_start.sh` records the original `uid:gid` and mode of `/dev/fuse`, `/dev/uinput`, `/dev/video32`–`33` (VPU), panel backlight `brightness`, and DRM touchscreen nodes, then scopes them to `0:12000` (`0660`) so only root and the desktop UID (`12000`) can open them (falling back to `0666` only if `chown` is rejected by sysfs/kernel). Every touched node's exact original ownership and mode is restored on normal return (`oneos_rec_stop`) and on abnormal exit (`trap cleanup EXIT INT TERM`). `/tmp/.virgl_test*` and `/run/seatd.sock` are similarly scoped to `0:$UIDN` (`0660`).
- **Samsung Knox KDP (`CONFIG_KDP_CRED`) SUID/SGID handling & restored functionality:** On Samsung GKI kernels, executing any SUID/SGID binary as an unprivileged UID (`12000`) inside a chroot triggers a Knox KDP hypervisor panic (`WPON` reboot). On kernels lacking `CONFIG_USER_NS`/`CONFIG_PID_NS`, `linux/session/kdp-priv.sh` (sourced across all DEs with an O(1) stamp check against package DB mtime), `build-rootfs.sh`, and `/etc/pacman.d/hooks/99-oneos-kdp-nosuid.hook` strip SUID/SGID bits (`chmod a-s`) so no kernel `setuid`/`setgid` transition can panic the phone. To keep desktop functionality intact **without** SUID bits:

| Feature / Tool | Without broker (`chmod a-s` alone) | With `oneos-privd` / `pam_oneos.so` (default on KDP kernels) |
| --- | --- | --- |
| `sudo` & `pkexec` | Broken (`must be setuid root`) | **Working** — non-SUID `oneos-privc` bind-mounted in private mount ns talks to UID-0 `oneos-privd` over `/run/oneos-privd.sock` (`0:12000 0660`, `SO_PEERCRED`, `SCM_RIGHTS` TTY & signal forwarding) |
| `fusermount3` / `fusermount` (AppImages, `sshfs`, `gvfsd-fuse`, `xdg-document-portal`) | Broken (`mount` requires `CAP_SYS_ADMIN`) | **Working** — `oneos-privd` performs `MS_NOSUID\|MS_NODEV` FUSE mount as UID 0, sends `/dev/fuse` fd over `_FUSE_COMMFD`, supports `auto_unmount`, and verifies ownership in `/proc/mounts` on `-u` |
| `passwd` & PAM auth (KScreenLocker, KDE Settings) | Broken (`unix_chkpwd` needs SUID) | **Working** — `passwd` runs via `oneos-privd`, and `pam_oneos.so` (`pam_sm_authenticate` + `pam_sm_chauthtok`) delegates to `oneos-hwd` over system D-Bus |
| `utempter` (Konsole) | Works without SGID | **Working** (only optional `/var/run/utmp` session logging is skipped) |
| `chrome-sandbox` / `bwrap` user-ns sandboxes | Unavailable (kernel lacks `CONFIG_USER_NS`) | **Still unavailable** — Chromium/Electron/QtWebEngine run with `--no-sandbox` (`QTWEBENGINE_DISABLE_SANDBOX=1`, `ELECTRON_DISABLE_SANDBOX=1`) |

- **Default credentials:** Omarchy images ship with default PIN/password `147147` for user `x400`. Change it on first use (`passwd` or OneOS Settings -> Security). Do not expose `sshd` or network login services with the default password.

## Reporting Security Issues

If you discover an unintended boundary bypass (for example, `ONEOS_SHARE=ro` failing to protect `/mnt/oneui`, or a script leaking host credentials/paths), please open an issue or pull request against this fork with reproduction steps.
