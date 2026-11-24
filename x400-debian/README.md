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

## What it took (measured on the tablet, 2026-11-24)
- **Zink refused KWin 6.3.6's dmabufs** ("display server doesn't support DRI3 modifiers and driver can't handle INVALID<->LINEAR"; plasmashell and `capture` died). `patch-zink-linear.py` nops the check in Debian's libgallium (checks the original bytes first); `deploy.sh` stages it, `guest_start.sh` binds it.
- **plasmashell still died with "importing the supplied dmabufs failed"**: Mesa's Wayland WSI sent 1x1 probe images with stride 0 (Mali answers rowPitch 0); `venus/guest-mesa/vtest-wsi-stride.patch`, built by `venus/guest-mesa/build.sh`.
- **`capture` got "no more input formats"**: KWin 6.3 offers maxFramerate as a range {max, 1/1, max}; `display/capture.c` (built by `display/build.sh`) offers a range instead of the fixed 0/1.
- **Frame rate**: 78/67/71 fps at first, because 6.3's `ScreenCastStream::scheduleRecord` defers each frame by 1000/max_framerate ms; `patch-kwin-screencast.py` zeroes that interval (bound over the plugin). Now `wl-client` 87.3/88.1, helper 87.1/88.4 (Ubuntu: 89/90).
- **Qt Quick garbage on Zink (System Monitor, Kamoso)**: gone with `X400_NO_EDS=1` (hides VK_EXT_extended_dynamic_state*), now the default in `phone/session-inner.sh` and `x400-glapp`. `X400_GLAPP=sw` brings back llvmpipe.
- **Camera**: 640x480 NV12 at 30.0 fps, both lenses, 0 dropped (`gst-launch pipewiresrc ! fpsdisplaysink`); Kamoso shows the picture.
- Plasma Mobile (`X400_PLASMA_MOBILE=1`) starts on Debian (home screen, status and navigation bars draw correctly with `X400_NO_EDS=1`), but the app drawer was NOT checked: a synthetic swipe (`x400/input/pentest touch`) did not open it, and it is unknown whether that is the test, Plasma Mobile 6.3's gesture, or the drawer itself.
- Not tested by a person: touch/S Pen/keyboard/audio on Debian, plasma-mobile (opt-in, Qt Quick still slow there), a fresh `persist.img`.
