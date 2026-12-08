#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# OneOS Linux: Knox-KDP-safe SUID/SGID handling (O(1) stamp-checked) and privilege/FUSE3
# broker (oneos-privd + oneos-privc). Sourced by linux/session/common.sh for ALL DEs.
# shellcheck disable=SC2034,SC2154

NO_NS_SANDBOX=0
if [ -r /proc/config.gz ] && \
   ! zcat /proc/config.gz 2>/dev/null | grep -q '^CONFIG_USER_NS=y$' && \
   ! zcat /proc/config.gz 2>/dev/null | grep -q '^CONFIG_PID_NS=y$'; then
  NO_NS_SANDBOX=1
fi

# 1. Fast O(1) strip of known SUID/SGID hot-list on every boot (< 1 ms)
for sb in /usr/lib/*/chrome-sandbox /opt/*/chrome-sandbox \
          /usr/lib/utempter/utempter /usr/bin/unix_chkpwd \
          /usr/lib/polkit-1/polkit-agent-helper-1 /usr/bin/pkexec \
          /usr/bin/fusermount3 /usr/bin/fusermount \
          /usr/bin/sudo /usr/bin/passwd /usr/bin/su; do
  [ -f "$sb" ] && [ ! -L "$sb" ] && chmod a-s "$sb" 2>/dev/null || true
done

# 2. Full /usr/bin /usr/lib /opt SUID/SGID scan ONLY when package DB is newer than our stamp
#    (avoids an O(filesystem) walk on every boot; pacman hook also keeps Arch rootfs clean).
if [ "$NO_NS_SANDBOX" = 1 ]; then
  KDP_STAMP=/var/lib/oneos-kdp-nosuid.stamp
  NEED_SCAN=0
  if [ ! -f "$KDP_STAMP" ]; then
    NEED_SCAN=1
  else
    stamp_mt=$(stat -c %Y "$KDP_STAMP" 2>/dev/null || echo 0)
    for db in /var/lib/pacman/local /var/lib/dpkg/status; do
      if [ -e "$db" ]; then
        db_mt=$(stat -c %Y "$db" 2>/dev/null || echo 0)
        [ "$db_mt" -gt "$stamp_mt" ] && NEED_SCAN=1
      fi
    done
  fi
  if [ "$NEED_SCAN" = 1 ]; then
    find /usr/bin /usr/lib /opt -xdev -type f \( -perm -4000 -o -perm -2000 \) -exec chmod a-s {} + 2>/dev/null || true
    if [ -w /var/lib ] 2>/dev/null; then
      : > "$KDP_STAMP" 2>/dev/null || true
    fi
  fi

  # Install Arch pacman hooks once so upgrades never leave fresh SUID/SGID binaries behind
  if [ -d /etc/pacman.d/hooks ] && [ -w /etc/pacman.d/hooks ] 2>/dev/null; then
    rm -f /etc/pacman.d/hooks/99-oneos-chrome-sandbox.hook 2>/dev/null || true
    if [ ! -f /etc/pacman.d/hooks/99-oneos-kdp-nosuid.hook ]; then
      cat > /etc/pacman.d/hooks/99-oneos-kdp-nosuid.hook <<'CHHOOK'
[Trigger]
Operation = Install
Operation = Upgrade
Type = Path
Target = usr/bin/*
Target = usr/lib/*
Target = opt/*

[Action]
Description = [oneos-linux] Stripping SUID/SGID bits (Android kernel lacks USER_NS and Samsung KDP panics with WPON on SUID/SGID)
When = PostTransaction
Exec = /usr/bin/sh -c 'find /usr/bin /usr/lib /opt -xdev -type f \( -perm -4000 -o -perm -2000 \) -exec chmod a-s {} + 2>/dev/null || true; : > /var/lib/oneos-kdp-nosuid.stamp 2>/dev/null || true'
CHHOOK
    fi
    if [ ! -f /etc/pacman.d/hooks/99-oneos-ksycoca.hook ]; then
      cat > /etc/pacman.d/hooks/99-oneos-ksycoca.hook <<'SYHOOK'
[Trigger]
Operation = Install
Operation = Upgrade
Operation = Remove
Type = Path
Target = usr/share/applications/*.desktop

[Action]
Description = [oneos-linux] Refreshing KDE Plasma application menu cache (ksycoca6)
When = PostTransaction
Exec = /usr/bin/sh -c 'command -v kbuildsycoca6 >/dev/null 2>&1 || exit 0; for rd in /run/user/*; do [ -S "$rd/bus" ] || continue; uid=${rd##*/}; usr=$(id -nu "$uid" 2>/dev/null) || continue; home=$(getent passwd "$usr" | cut -d: -f6); [ -d "$home" ] || continue; setpriv --reuid="$uid" --regid="$uid" --init-groups env HOME="$home" USER="$usr" XDG_RUNTIME_DIR="$rd" XDG_MENU_PREFIX=plasma- XDG_DATA_DIRS=/usr/local/share:/usr/share DBUS_SESSION_BUS_ADDRESS="unix:path=$rd/bus" kbuildsycoca6 --noincremental >/dev/null 2>&1 || true; done'
SYHOOK
    fi
  fi

  # Disable Chromium / Electron / QtWebEngine namespace sandboxes on kernels without USER_NS/PID_NS
  export QTWEBENGINE_DISABLE_SANDBOX=1 ELECTRON_DISABLE_SANDBOX=1
  if [ -d /etc/profile.d ] && [ -w /etc/profile.d ] 2>/dev/null; then
    printf 'export TMPDIR=/tmp QTWEBENGINE_DISABLE_SANDBOX=1 ELECTRON_DISABLE_SANDBOX=1 XDG_DATA_DIRS=/usr/local/share:/usr/share\n' > /etc/profile.d/oneos-sandbox.sh
    chmod 644 /etc/profile.d/oneos-sandbox.sh 2>/dev/null || true
  fi
  mkdir -p "$UH/.config"
  for cf in chromium-flags.conf electron-flags.conf code-flags.conf; do
    if [ ! -f "$UH/.config/$cf" ]; then
      printf '%s\n' \
        '--no-sandbox' \
        '--ozone-platform-hint=auto' \
        '--enable-features=WaylandWindowDecorations' > "$UH/.config/$cf"
      [ "$U" != root ] && chown "$UIDN:$UIDN" "$UH/.config/$cf" 2>/dev/null || true
    fi
  done
fi

# 3. Restore full sudo, pkexec, passwd, and fusermount3/fusermount (AppImages, sshfs, xdg-document-portal)
#    functionality WITHOUT SUID bits via our UID-0 Unix-socket broker (oneos-privd + oneos-privc).
WANT_PRIV_BROKER=${ONEOS_PRIV_BROKER:-$NO_NS_SANDBOX}
if [ "$WANT_PRIV_BROKER" = 1 ] && [ "$U" != root ] && [ -x /tmp/oneos-privd ] && [ -x /tmp/oneos-privc ]; then
  rm -f /run/oneos-privd.sock
  /tmp/oneos-privd --socket /run/oneos-privd.sock --uid "$UIDN" --gid "$UIDN" > /tmp/oneos-privd.log 2>&1 &
  n=0
  while [ "$n" -lt 20 ] && [ ! -S /run/oneos-privd.sock ]; do
    sleep 0.1
    n=$((n + 1))
  done
  if [ -S /run/oneos-privd.sock ]; then
    mkdir -p /run/oneos-real-bins
    chmod 755 /run/oneos-real-bins
    BOUND_TOOLS=""
    for tool in sudo pkexec passwd fusermount3 fusermount; do
      for dir in /usr/bin /bin; do
        [ "$dir" = /bin ] && [ -L /bin ] && continue
        tgt="$dir/$tool"
        [ -f "$tgt" ] && [ ! -L "$tgt" ] || continue
        if [ ! -e "/run/oneos-real-bins/$tool" ]; then
          : > "/run/oneos-real-bins/$tool"
          mount --bind "$tgt" "/run/oneos-real-bins/$tool" 2>/dev/null || rm -f "/run/oneos-real-bins/$tool"
        fi
        if mount --bind /tmp/oneos-privc "$tgt" 2>/dev/null; then
          BOUND_TOOLS="${BOUND_TOOLS:+$BOUND_TOOLS, }$tool"
        fi
      done
    done
    echo "oneos-linux: Knox-KDP-safe privilege & FUSE3 broker active (/run/oneos-privd.sock: ${BOUND_TOOLS:-none})" >> /tmp/gpu-choice.txt
  else
    echo "oneos-linux: WARNING: oneos-privd did not create /run/oneos-privd.sock (see /tmp/oneos-privd.log)" >> /tmp/gpu-choice.txt
  fi
fi
