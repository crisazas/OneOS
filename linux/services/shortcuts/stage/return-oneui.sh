#!/bin/sh
# Asks for confirmation and returns cleanly to One UI via oneos-hwd D-Bus (Knox-KDP-safe, zero sudo).
MSG_ASK="Se cerrará el escritorio Linux y volverá One UI (tarda unos 30-60 s).\n\nLo que tengas sin guardar se perderá. Los paquetes y ajustes ya guardados se conservan.\n\n¿Volver a One UI ahora?"
if command -v zenity >/dev/null 2>&1; then
  zenity --question --title="Volver a One UI" --text="$MSG_ASK" --ok-label="Volver a One UI" --cancel-label="Cancelar" || exit 0
elif command -v kdialog >/dev/null 2>&1; then
  kdialog --title "Volver a One UI" --warningyesno "$MSG_ASK" || exit 0
fi

# Preferred Knox-KDP-safe path: oneos-hwd --return-oneui (writes /run/x400-return/oneos_return as root + host fallback)
if [ -x /tmp/x400/sensors/oneos-hwd ]; then
  DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket /tmp/x400/sensors/oneos-hwd --return-oneui >/dev/null 2>&1 && exit 0
fi

# Legacy fallback for non-S25 devices without oneos-hwd
REQ=/run/x400-return
if [ -d "$REQ" ]; then
  if [ "$(id -u)" = 0 ]; then echo app > "$REQ/oneos_return"; else echo app | sudo -n tee "$REQ/oneos_return" > /dev/null; fi
fi
