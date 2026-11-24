# x400-debian: the same desktop on Debian 13 (trixie)

KDE Plasma 6.3.6, Qt 6.8 and Mesa 25.0.7 (native: no /tmp/mesa25) instead of Ubuntu 26.04. `x400/` is not touched: binaries (display, input, sensors,
camera, audio, venus server) are built there and only the scripts live here. Plan: `PLAN.md`; what trixie lacks: `MISSING.md`.

## Layout
- `build-rootfs.sh` builds `out/debian-rootfs.ext4`; `oneos/`, `phone/`, `user/stage/` are the ported session scripts; `<group>/stage/` the ported
  group scripts (sensors, camera, audio, radio, shortcuts, input); `venus/guest-mesa/` builds the guest's `libvulkan_virtio.so` for Mesa 25.0.7.
- `oneos/deploy.sh` stages everything in the same `/data/local/tmp/oneos` as the Ubuntu build, with `x400/<group>/stage/` (binaries) under
  `x400-debian/<group>/stage/` (scripts) per group. It writes `$STAGE/rootfs.distro=debian`; `guest_prepare.sh` moves a `persist.img` of another
  distro to `persist.img.old-<distro>-<epoch>` (an unmarked layer counts as Ubuntu), so layers are never shared between distros.

## Use
1. `x400-debian/wait-oneui-ready.sh [T0] [max_s]` — wait until One UI has settled after a return or reboot (T0 = epoch taken before the
   `setprop oneos.guest.powerctl app:x400` that asked for the return). Launching earlier made the failsafe reboot the tablet.
2. `x400-debian/oneos/deploy.sh [--scripts-only]` — pushes (adb + root). It does **not** start a session.
3. `adb shell su -c 'ONEOS_RETURN_MODE=inplace sh /data/local/tmp/oneos/oneos_switch.sh'`; go back with Vol+ and Vol- for 3 s or the "Volver a One UI" icon,
   then run step 1 again before the next launch.

Same knobs as Ubuntu (`X400_PLASMA_MOBILE=1`, `X400_GPU=sw|zink`, `X400_PEN_TABLET=0`, `X400_HZ`, `X400_SHARE`...); the classic desktop is the default.
