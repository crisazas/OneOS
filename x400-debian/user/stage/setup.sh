#!/bin/sh
# linux-x400 (Debian 13 port of x400/user/stage/setup.sh)
# Runs in the guest as root, in the foreground, at the start of session-inner.sh (nothing else may start before it ends).
# Makes the user the desktop runs as (X400_USER, default x400, uid 12000) and exits 0; any other exit code makes session-inner.sh run as root, as before.
# Idempotent: the root is persistent, so what an earlier session made is kept. It needs a writable root (the persistent overlay), not the read-only image.
U=${X400_USER:-x400}
[ "$U" = root ] && exit 1
H=/home/$U
touch /etc/.x400-writable 2> /dev/null && rm -f /etc/.x400-writable || { echo "user: the root is read-only, no user made"; exit 1; }
command -v setpriv > /dev/null || { echo "user: no setpriv"; exit 1; }
# The kernel is Android's, so ids mean what they mean there: uid 1000 is "system", which is not what a desktop user should be, so the user is 12000 (an unused app uid);
# 3003 (inet) is the group Android's kernel asks for to open network sockets, 1023 (media_rw) the one One UI's files carry (/mnt/oneui). The guest needs the numbers, the names are for ls.
for g in "x400 12000" "inet 3003" "media_rw 1023"; do
    set -- $g; getent group "$2" > /dev/null || groupadd -g "$2" "$1"
done
# Debian: its base has no render, netdev nor bluetooth groups (Ubuntu's useradd -G found them), and useradd -G fails on a missing one: made here
for g in render netdev bluetooth; do getent group "$g" > /dev/null || groupadd -r "$g"; done
if ! id "$U" > /dev/null 2>&1; then
    useradd -m -u 12000 -g 12000 -s /bin/bash -G sudo,audio,video,render,plugdev,netdev,bluetooth,3003,1023 "$U" || { echo "user: useradd failed"; exit 1; }
fi
# kwin_wayland carries a file capability (CAP_SYS_NICE): for a user that is not root, glibc then runs it in secure-execution mode and ignores LD_LIBRARY_PATH and LD_PRELOAD,
# so KWin would not load the Vulkan layer path (/usr/local/lib/x400) nor the fd-leak shim. The capability is dropped from the copy in the persistent layer (the image is untouched);
# KWin only used it to ask for real-time scheduling, which fails in this guest anyway.
for b in /usr/bin/kwin_wayland; do
    python3 -c 'import os,sys; os.removexattr(sys.argv[1], "security.capability")' "$b" 2> /dev/null
done
# sudo without a password: root is one command away, it is just not what everything runs as
printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$U" > /etc/sudoers.d/x400-user && chmod 440 /etc/sudoers.d/x400-user
# sudo looks its own host name up; this guest's (Android's) is not in /etc/hosts
h=$(hostname 2> /dev/null); [ -n "$h" ] && ! grep -q -w "$h" /etc/hosts 2> /dev/null && echo "127.0.0.1 $h" >> /etc/hosts
# Once: what the desktop kept as root (Plasma's settings, Dolphin's places, the shortcuts) is copied to the user. Nothing is moved or removed from /root.
if [ ! -e "$H/.x400-migrated" ]; then
    for d in .config .local/share; do
        [ -d "/root/$d" ] || continue
        mkdir -p "$H/$d" && cp -a "/root/$d/." "$H/$d/"
    done
    [ -d /root/Desktop ] && mkdir -p "$H/Desktop" && cp -a /root/Desktop/. "$H/Desktop/"
    [ -f "$H/.local/share/user-places.xbel" ] && sed -i "s#file:///root#file://$H#g" "$H/.local/share/user-places.xbel"
    : > "$H/.x400-migrated"
fi
# The user's password (sudo stays without one; the lock screen is off: KWin runs with --no-lockscreen). Only its hash travels, in an untracked file (x400/user/stage/password.hash, made by
# `openssl passwd -6`); without the file the account stays locked for passwords, as before.
[ -s /tmp/x400/user/password.hash ] && usermod -p "$(cat /tmp/x400/user/password.hash)" "$U" && echo "user: password set"
# Apps that draw with OpenGL (the viewfinder of Kamoso, Haruna's video, System Monitor's charts) cannot under QT_QUICK_BACKEND=software, which the session sets for everything: Kamoso showed black,
# System Monitor said "fallen back to software rendering". On Debian they run on the GPU (Zink on Venus, the session's own environment) with Qt's OpenGL backend: the garbage Qt Quick drew there
# on Ubuntu is gone with VK_EXT_extended_dynamic_state hidden (X400_NO_EDS=1, set by session-inner.sh; measured with System Monitor and Kamoso). X400_GLAPP=sw runs them on llvmpipe instead.
# Their launchers are overridden in the user's applications folder (same file names).
cat > /usr/local/bin/x400-glapp <<'EOT'
#!/bin/sh
unset QT_QUICK_BACKEND TMPDIR TMP TEMP
if [ "${X400_GLAPP:-gpu}" = sw ]; then
  unset VK_LAYER_PATH VK_INSTANCE_LAYERS LD_LIBRARY_PATH LIBGL_DRIVERS_PATH __EGL_VENDOR_LIBRARY_FILENAMES GBM_BACKENDS_PATH __GLX_VENDOR_LIBRARY_NAME
  export LIBGL_ALWAYS_SOFTWARE=1 MESA_LOADER_DRIVER_OVERRIDE=llvmpipe GALLIUM_DRIVER=llvmpipe QSG_RHI_BACKEND=opengl LP_NUM_THREADS=${LP_NUM_THREADS:-3}
else
  export X400_NO_EDS=${X400_NO_EDS:-1}
fi
exec "$@"
EOT
chmod 755 /usr/local/bin/x400-glapp
mkdir -p "$H/.local/share/applications"
for f in org.kde.plasma-systemmonitor org.kde.kamoso org.kde.haruna; do
    [ -f "/usr/share/applications/$f.desktop" ] && sed 's|^Exec=|Exec=/usr/local/bin/x400-glapp |' "/usr/share/applications/$f.desktop" > "$H/.local/share/applications/$f.desktop"
done
# Plasma Mobile's first-start wizard ("Welcome to Plasma Mobile", Wi-Fi, time, cellular...) would stand in front of the desktop in every new home: mark it as run (the key plasma-mobile-initial-start reads)
[ -f "$H/.config/plasmamobilerc" ] && grep -q '^\[InitialStart\]' "$H/.config/plasmamobilerc" || printf '\n[InitialStart]\nwizardRun=true\n' >> "$H/.config/plasmamobilerc"
# System Monitor's Overview page asks for sensors this guest cannot give (gpu/all/usage: the GPU is not on PCI, disk/<device>/used: no udisks) and for the Applications table, which needs systemd's
# scopes: a red "missing sensors" banner and an empty table. A copy in the user's folder (it wins over /usr/share; replaced while it is ours or still asks for the GPU sensor, which is what the app's own saved copy of the stock page does; a page the user edited is left alone) uses
# what exists: the battery in the GPU's place, the whole disk's use, the process table.
SMD="$H/.local/share/plasma-systemmonitor"; mkdir -p "$SMD"
if [ -f /usr/share/plasma-systemmonitor/overview.page ] && { [ ! -f "$SMD/overview.page" ] || grep -q '^# x400$' "$SMD/overview.page" || grep -q '"gpu/all/usage"' "$SMD/overview.page"; }; then
    { echo "# x400"; sed -e 's#^Title=GPU$#Title=Battery#' -e 's#"gpu/all/usage"#"power/battery_battery/chargePercentage"#g' \
          -e 's#"disk/(?!all).\*/used"#"disk/all/used"#' -e 's#^chartFace=org.kde.ksysguard.applicationstable#chartFace=org.kde.ksysguard.processtable#' \
          /usr/share/plasma-systemmonitor/overview.page; } > "$SMD/overview.page"
fi
# KDE Partition Manager shows no disk here (no /dev/sd*, no polkit) and would be able to format the phone's own partitions if one day it did: hidden from the menu. KSystemLog has no journal to read
# (no systemd, no syslog): the apps that need a systemd journal or polkit are not listed by this setup, see the README.
mkdir -p "$H/.local/share/applications"
printf '[Desktop Entry]\nType=Application\nName=KDE Partition Manager\nNoDisplay=true\n' > "$H/.local/share/applications/org.kde.partitionmanager.desktop"
# the folders apps save into (Kamoso: "The file or folder /home/x400/Pictures does not exist"); the image has no xdg-user-dirs
for d in Desktop Documents Downloads Music Pictures Videos; do mkdir -p "$H/$d"; done
chown -R "$U:$U" "$H"
echo "user: $U ($(id -u "$U")) ready, home $H"
