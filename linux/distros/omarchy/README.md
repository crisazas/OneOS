# Omarchy A (Arch Linux ARM) for OneOS Linux

Clean, standalone Arch Linux ARM (`aarch64`) image porting [OrchardLinux/omarchy-a](https://github.com/OrchardLinux/omarchy-a) to OneOS Linux devices (such as Samsung Galaxy Tab S10 Lite `SM-X400` on Mali-G68 via `libhybris`, or direct DRM/KMS devices).

## Highlights
- **Compositor**: Orchard's tablet-patched `labwc` + `wlroots 0.20` (event-driven rendering, native `wl_touch` gestures, bottom-edge swipe for Exposé/Overview & App Launcher, automatic `wvkbd` on-screen keyboard, software cursor over zero-copy `wlhost` or direct DRM/KMS).
- **Shell**: GPU-accelerated Quickshell (Qt Quick / QML) with top bar, Control Center, Notification Center, App Launcher, Themes (Jade Horse default), and startup PIN/password lock screen (`147147` default for user `x400` — change after first boot; see [SECURITY.md](../../../SECURITY.md)).
- **Apps**: `folio-touch` (Files), `omactivity`, `omacalc`, `foot`, Firefox + `@omafox.xpi` + low-RAM tablet policies.
- **Clean separation**: Zero KDE, zero COSMIC, zero Apple-GPU Mesa fork. Rotates cleanly alongside `arch`, `debian`, `ubuntu`, and `plasma-mobile` via `sh linux/common/switch-distro.sh omarchy`.

## Build & Deploy

```sh
sh linux/distros/omarchy/build-rootfs.sh
sh linux/common/build-guest-bins.sh omarchy
sh linux/common/deploy.sh --device x400 --distro omarchy
```
