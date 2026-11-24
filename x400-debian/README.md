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
- **Plasma Mobile** (`X400_PLASMA_MOBILE=1`, still opt-in; the classic desktop stays the default): with `X400_NO_EDS=1` the home screen, status/navigation bars, quick settings (swipe from the top edge) and the app drawer (27 apps, search box) draw correctly on Zink; the triangles of Ubuntu's Folio are gone. Synthetic gestures with `x400/input/pentest touch` (natural portrait frame; the bottom edge of the landscape panel is fx~0.14): `0.14,0.5>0.65,0.5` opens the drawer, `0.99,0.5>0.5,0.5` the quick settings.
- **Input path on Debian** (synthetic, through `pentest` -> `inputd` -> KWin's fake_input): a touch tap pressed the "Volver a One UI" icon and its dialog appeared; the swipes above worked; a pen hover moved the cursor. A person still has to check real finger/S Pen accuracy (the S Pen offset 144 of the shim is from the binary, not measured on screen).
- **Persistent layer**: the first Debian launch moved the Ubuntu `persist.img` to `persist.img.old-ubuntu-<epoch>` and mounted a new one ("Debian GNU/Linux 13 (trixie); persistent overlay" in `x400_launch.log`); it has booted several sessions since.
- **Ubuntu side, same session (2026-11-24, `x400/`)**: the camera also runs 640x480 NV12 at 30.2-30.4 fps on both lenses there (0 dropped). System Monitor on Ubuntu drew garbage on Zink without `X400_NO_EDS` (screenshot) and is clean with it; Kamoso's viewfinder was black without it and shows the picture with it; both are now the default in `x400/` (commit c29f533). Found on the way: System Monitor opened an empty window because `TMPDIR=/data/local/tmp` (Android's) is inherited and absent from the image; `x400-glapp` drops it (also here). The Debian System Monitor header's "KDE Plasma Version: Unknown" is a start-order race of ksystemstats (it read 6.3.6 in another run); not fixed.
- **No fps regression from `X400_NO_EDS=1` inside KWin** (the shipped session, `f1.sh 90 2`): Debian `wl-client` 87.4 and 88.7, helper 87.3 and 88.8; Ubuntu 89.6 and 89.5, helper 89.9 and 89.7 (before: 89.3/89.0 and 89.9/90.0).
- **"KDE Plasma Version: Unknown"** in Debian's System Monitor was a start-order race: ksystemstats asks the bus for plasmashell's version once, at start, and it was started first. `session-inner.sh` (both builds) now starts it after plasmashell owns its D-Bus name; the header reads 6.3.6 (screenshot 15:29; the Overview page of the Ubuntu build has no such field).
- **Which distro is active on the tablet** is just which image is `system.raw` in `/data/local/tmp/oneos` (with its own `persist.img`, `rootfs.id`, `rootfs.distro`/`persist.distro` for Debian). Now parked: `system.raw.debian` + `persist.img.debian` (Debian), `persist.img` + `system.raw` (Ubuntu, active). To switch to Debian, with One UI up: `mv system.raw system.raw.ubuntu; mv system.raw.debian system.raw; mv persist.img persist.img.ubuntu; mv persist.img.debian persist.img; echo debian > rootfs.distro; echo debian > persist.distro; sha256sum system.raw | cut -d' ' -f1 > rootfs.id`, then `sh x400-debian/oneos/deploy.sh --scripts-only`. Back: the reverse, `rm rootfs.distro persist.distro`, `echo <sha256 of the Ubuntu image> > rootfs.id` and `sh x400/oneos/deploy.sh --scripts-only`. A layer over the wrong image is refused ("persistent layer off") rather than used.
- **Automated checks of the rest (Ubuntu build, 2026-11-24)**: `kstatsviewer os/plasma/plasmaVersion` returns `6.6.7` (plasmashell's own version over D-Bus is the same) and `ksystemstats.log` has no "Could not determine Plasma version". Audio: a 3 s 440 Hz stereo tone through `pw-play` ends with rc=0 and `x400-audiod` logs the stream (48000 Hz, 2 ch, 576000 bytes, rms 0.147, peak 0.366: not silence) before "client gone"; the default sink "Altavoces" is at 1.00 and STREAM_MUSIC at 5/15 on the speaker. That proves the path up to Android's audioserver, not that sound comes out of the speaker.
- Not tested by a person: real finger/S Pen/keyboard/audio on Debian. Not tested at all: `X400_NO_EDS=1` on the Ubuntu build (`x400/` untouched) and the camera's speed there in this session.
