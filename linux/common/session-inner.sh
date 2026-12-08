#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# OneOS Linux (multi-device, multi-distro): guest session entrypoint (runs inside the chroot as root).
# Dispatches to modular session scripts in /tmp/oneos-session (staged from linux/session/):
#   common.sh  - device/distro env, desktop user, DE detection, GPU probing, D-Bus, systemd --user, PipeWire
#   omarchy.sh - Omarchy A (labwc + Quickshell)
#   cosmic.sh  - System76 COSMIC
#   kde.sh     - KDE Plasma Desktop & KDE Plasma Mobile (KWin 6 Wayland)

SESSION_DIR=""
for cand in /tmp/oneos-session "$(cd "$(dirname "$0")/../session" 2>/dev/null && pwd || true)"; do
  if [ -n "$cand" ] && [ -f "$cand/common.sh" ]; then
    SESSION_DIR=$cand
    break
  fi
done
if [ -z "$SESSION_DIR" ]; then
  echo "oneos-linux: FATAL: session modules not found (expected /tmp/oneos-session/common.sh)" >&2
  exit 1
fi

# shellcheck source=../session/common.sh
. "$SESSION_DIR/common.sh"

case "$DE" in
  omarchy)
    # shellcheck source=../session/omarchy.sh
    . "$SESSION_DIR/omarchy.sh"
    ;;
  cosmic)
    # shellcheck source=../session/cosmic.sh
    . "$SESSION_DIR/cosmic.sh"
    ;;
  *)
    # shellcheck source=../session/kde.sh
    . "$SESSION_DIR/kde.sh"
    ;;
esac
