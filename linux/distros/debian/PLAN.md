# Plan de la version Debian (2026-11-24, noche)

Objetivo: lo que ya funciona en Ubuntu (x400/) + mejoras, sobre Debian 13 trixie (KDE Plasma 6.3.6, Qt 6.8, Mesa 25.0.7 nativa). x400/ no se toca.

## Carril PC (sin riesgo para la tablet)
- [ ] out/debian-rootfs.ext4 (x400-debian/build-rootfs.sh, MISSING.md)
- [ ] scripts de sesion y despliegue portados (x400-debian/{oneos,phone,user,sensors,camera,audio,radio,shortcuts,input})
- [ ] libvulkan_virtio de Mesa 25.0.7 con los tres parches (x400-debian/venus/guest-mesa)
- [ ] shim del S Pen y capture.c contra KWin 6.3.6 (informe kw63)
- [ ] camara: cambios de camsrc/camd (informe camlag)
- [ ] investigaciones: cpu (hecha), systemd, almacenamiento, bloqueo, Qt/Zink

## Carril tablet (UN lanzamiento cada vez, root a salvo)
1. Esperar One UI lista: x400-debian/wait-oneui-ready.sh [T0]
2. deploy.sh de Debian (imagen completa por adb: ~6 GB)
3. Lanzar, comprobar kwin/plasmashell/GPU/errores GL, fps (f1.sh), camara, S Pen
4. Volver a One UI y esperar ANTES de otro lanzamiento
Regla: si la tablet pierde el root (su: not found), parar y dejarlo escrito en PROGRESS.md.
