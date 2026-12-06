#!/bin/sh
# Asks, and if the answer is yes asks OneOS to bring One UI back. It writes the request file OneOS's own guest app writes for "Back to One UI"
# (oneos_return, read by the session watcher in oneos_switch.sh: any content but "tile" is the app request, the same as the volume keys);
# guest_start.sh binds the folder that holds it at /run/x400-return. Run from the desktop launcher: sh /tmp/x400/shortcuts/return-oneui.sh
REQ=/run/x400-return
MSG_NO_REQ="No se puede pedir el regreso desde aquí: falta $REQ.\nUsa Vol+ y Vol- durante 3 s."
MSG_ASK="Se cerrará el escritorio Linux y volverá One UI (tarda unos 2 minutos, con la pantalla en negro).\n\nLo que tengas sin guardar se perderá. Los paquetes y ajustes ya guardados se conservan.\n\n¿Volver a One UI ahora?"
if [ ! -d "$REQ" ]; then
  if command -v zenity >/dev/null 2>&1; then
    zenity --error --title="Volver a One UI" --text="$MSG_NO_REQ"
  elif command -v kdialog >/dev/null 2>&1; then
    kdialog --title "Volver a One UI" --error "$MSG_NO_REQ"
  fi
  exit 1
fi
if command -v zenity >/dev/null 2>&1; then
  zenity --question --title="Volver a One UI" --text="$MSG_ASK" --ok-label="Volver a One UI" --cancel-label="Cancelar" || exit 0
elif command -v kdialog >/dev/null 2>&1; then
  kdialog --title "Volver a One UI" --warningyesno "$MSG_ASK" || exit 0
fi
# the folder is the root's (700): the desktop user writes it through sudo
if [ "$(id -u)" = 0 ]; then echo app > "$REQ/oneos_return"; else echo app | sudo -n tee "$REQ/oneos_return" > /dev/null; fi
