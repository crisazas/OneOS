# Paquetes de x400/ sin equivalente directo en Debian 13 trixie (arm64)

Comprobado contra Packages.xz de trixie/main (68195 paquetes). Todos los demas nombres de x400/PACKAGES y x400/*/PACKAGES existen tal cual.

| Ubuntu 26.04 | trixie | Alternativa elegida |
|---|---|---|
| `plasma-keyboard` (x400/input/PACKAGES) | no existe | `maliit-keyboard` + `qt6-virtualkeyboard-plugin` + `qml6-module-qtquick-virtualkeyboard`; `/etc/xdg/kwinrc` apunta `InputMethod=` a `com.github.maliit.keyboard.desktop`. SIN PROBAR en tablet: plasma-keyboard habla input-method-v1 con KWin, Maliit puede no hacerlo bajo KWin 6.3 (alternativa: compilar plasma-keyboard 6.4+ desde fuente, o usar `QT_IM_MODULE=qtvirtualkeyboard` en session-inner.sh). |
| `qtwayland5` (vlc, Qt5) | existe | se instala ademas `qt6-wayland` (Qt6/KDE) |

Presentes en trixie y que en Ubuntu daban duda: kamoso, krita (no se instala, no estaba en la lista), pkexec, polkitd, kde-config-gtk-style, plasma-workspace-wallpapers, plasma-mobile/-nano/-settings 6.3.6.

Mesa: se usa la nativa de Debian (25.0.7), no hace falta build-mesa25.sh ni /opt/mesa25.
