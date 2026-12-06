# x400-omarchy — Omarchy A (Arch Linux ARM) for Samsung Galaxy Tab S10 Lite (SM-X400)

Clean, standalone Arch Linux ARM (`aarch64`) image porting [OrchardLinux/omarchy-a](https://github.com/OrchardLinux/omarchy-a) to SM-X400 on top of the OneOS in-place container and native Mali-G68 GPU (`libhybris` EGL/GLES 3.2 + Vulkan 1.3.219).

## Highlights
- **Compositor**: Orchard's tablet-patched `labwc` + `wlroots 0.20` (event-driven rendering, native `wl_touch` gestures, bottom-edge swipe for Exposé/Overview & App Launcher, automatic `wvkbd` on-screen keyboard, software cursor over zero-copy `wlhost`).
- **Shell**: GPU-accelerated Quickshell (Qt Quick / QML) with top bar, Control Center, Notification Center, App Launcher, Themes (Jade Horse default), and startup PIN/password lock screen (`147147` default for user `x400`).
- **Apps**: `folio-touch` (Files), `omactivity`, `omacalc`, `foot`, Firefox + `@omafox.xpi` + low-RAM tablet policies.
- **Clean separation**: Zero KDE, zero COSMIC, zero Apple-GPU Mesa fork. Rotates cleanly alongside `arch`, `debian`, and `ubuntu` via `x400-common/switch-distro.sh omarchy`.

## Build & Deploy
```sh
sh x400-omarchy/build-rootfs.sh
sh x400-common/build-guest-bins.sh omarchy
sh x400-common/deploy.sh omarchy
```
