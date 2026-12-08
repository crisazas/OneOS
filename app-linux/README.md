# OneOS Linux Android App (`app-linux/`)

Standalone One UI (OneUIProject SESL, Maven Central — zero private tokens required) Android controller app for **OneOS Linux** (`applicationId = "com.oneos.linux"`). Designed to coexist cleanly beside the original OneOS Android-guest app (`com.fahadali.oneos`) with zero merge conflicts against upstream `app-android/`.

## Features (v1)

- **Device & staging inspection:** Reads active `device.env`, `distro.env`, `BUILD.stamp`, `system.raw` format (`ext4`/`erofs`) & SHA-256, and free storage via a strictly allowlisted root helper (`assets/root/oneos_linux_root.sh`).
- **Session options (`user.env`):** Controls `/mnt/oneui` access (`ro` default, `rw` behind an explicit warning dialog, or `0`), Desktop Environment (`KDE Plasma Mobile + DeX`, `KDE Plasma Desktop`, `Omarchy A`, `COSMIC`), refresh rate (`120`/`90`/`60 Hz`), GPU backend, CPU thermal cap, and Linux lockscreen.
- **Image import & remote download:**
  - Import local `.ext4` / `.erofs` / `.gz` images via Android SAF with streaming decompression and SHA-256 verification.
  - Browse GitHub Releases (`crisazas/OneOS`) or enter a direct HTTPS URL to download and install images into `/data/local/tmp/oneos/system.raw`.
- **Logs & maintenance:** Built-in One UI log viewer (`takeover.log`, `session-inner.log`, `kwin.log`, `oneos-dex-session.log`, `gpu-choice.txt`, `system.fsck.log`) and safe persistence reset (`persist-reset.sh`).

## Build & Test

```sh
cd app-linux
./gradlew testDebugUnitTest assembleDebug
```

Output APK: `app-linux/app/build/outputs/apk/debug/app-debug.apk`.
