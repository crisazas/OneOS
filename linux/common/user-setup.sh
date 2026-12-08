#!/bin/sh
# linux-x400 (unified multi-distro): creates desktop user x400 (uid 12000) idempotently on Ubuntu, Debian, and Arch.
U=${X400_USER:-x400}
[ "$U" = root ] && exit 1
H=/home/$U
touch /etc/.x400-writable 2> /dev/null && rm -f /etc/.x400-writable || { echo "user: the root is read-only, no user made"; exit 1; }
command -v setpriv > /dev/null || { echo "user: no setpriv"; exit 1; }

# Android kernel group semantics: 3003 = inet (network sockets), 1023 = media_rw (/mnt/oneui), 1004 = input (/dev/input/event*)
for g in "x400 12000" "inet 3003" "media_rw 1023" "ainput 1004"; do
    set -- $g; getent group "$2" > /dev/null || groupadd -g "$2" "$1"
done

# Auto-detect admin group (wheel on Arch, sudo on Debian/Ubuntu) and ensure supplementary groups exist
ADMIN_GRP=sudo
getent group wheel > /dev/null && ! getent group sudo > /dev/null && ADMIN_GRP=wheel
SUPP="$ADMIN_GRP"
for g in audio video render plugdev netdev bluetooth; do
    getent group "$g" > /dev/null || groupadd -r "$g" 2>/dev/null || true
    getent group "$g" > /dev/null && SUPP="$SUPP,$g"
done

if ! id "$U" > /dev/null 2>&1; then
    useradd -m -u 12000 -g 12000 -s /bin/bash -G "$SUPP,3003,1023,1004" "$U" || { echo "user: useradd failed"; exit 1; }
else
    usermod -aG 1004 "$U" 2>/dev/null || true
fi

# Arch pacman >= 7.0 downloads as user `alpm`: add it to Android's inet group (3003) so pacman can open sockets
if id alpm > /dev/null 2>&1; then
    usermod -aG 3003 alpm 2>/dev/null || true
fi

# Drop file capability CAP_SYS_NICE from kwin_wayland so glibc honors LD_PRELOAD/LD_LIBRARY_PATH for non-root user
if [ -f /usr/bin/kwin_wayland ]; then
    if command -v setcap > /dev/null; then
        setcap -r /usr/bin/kwin_wayland 2>/dev/null || true
    fi
    python3 -c 'import os,sys; os.removexattr(sys.argv[1], "security.capability")' /usr/bin/kwin_wayland 2>/dev/null || true
fi

mkdir -p /etc/sudoers.d
printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$U" > /etc/sudoers.d/x400-user && chmod 440 /etc/sudoers.d/x400-user
h=$(hostname 2> /dev/null); [ -n "$h" ] && ! grep -q -w "$h" /etc/hosts 2> /dev/null && echo "127.0.0.1 $h" >> /etc/hosts

if [ ! -e "$H/.x400-migrated" ]; then
    for d in .config .local/share; do
        [ -d "/root/$d" ] || continue
        mkdir -p "$H/$d" && cp -a "/root/$d/." "$H/$d/"
    done
    [ -d /root/Desktop ] && mkdir -p "$H/Desktop" && cp -a /root/Desktop/. "$H/Desktop/"
    [ -f "$H/.local/share/user-places.xbel" ] && sed -i "s#file:///root#file://$H#g" "$H/.local/share/user-places.xbel"
    : > "$H/.x400-migrated"
fi

if [ -s /tmp/x400/user/password.hash ]; then
    usermod -p "$(cat /tmp/x400/user/password.hash)" "$U" && echo "user: password set from hash"
else
    PASS_CUR=$(awk -F: -v u="$U" '$1==u {print $2}' /etc/shadow 2>/dev/null || echo "")
    case "$PASS_CUR" in ''|'!'|'*'|'!*' )
        printf '%s:%s\n' "$U" "${X400_DEFAULT_PASS:-147147}" | chpasswd 2>/dev/null && echo "user: default password set"
        ;;
    esac
fi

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

mkdir -p "$H/.config"
[ -f "$H/.config/plasmamobilerc" ] && grep -q '^\[InitialStart\]' "$H/.config/plasmamobilerc" || printf '\n[InitialStart]\nwizardRun=true\n' >> "$H/.config/plasmamobilerc"

SMD="$H/.local/share/plasma-systemmonitor"; mkdir -p "$SMD"
if [ -f /usr/share/plasma-systemmonitor/overview.page ] && { [ ! -f "$SMD/overview.page" ] || grep -q '^# x400$' "$SMD/overview.page" || grep -q '"gpu/all/usage"' "$SMD/overview.page"; }; then
    { echo "# x400"; sed -e 's#^Title=GPU$#Title=Battery#' -e 's#"gpu/all/usage"#"power/battery_battery/chargePercentage"#g' \
          -e 's#"disk/(?!all).\*/used"#"disk/all/used"#' -e 's#^chartFace=org.kde.ksysguard.applicationstable#chartFace=org.kde.ksysguard.processtable#' \
          /usr/share/plasma-systemmonitor/overview.page; } > "$SMD/overview.page"
fi

printf '[Desktop Entry]\nType=Application\nName=KDE Partition Manager\nNoDisplay=true\n' > "$H/.local/share/applications/org.kde.partitionmanager.desktop"
for d in Desktop Documents Downloads Music Pictures Videos; do mkdir -p "$H/$d"; done
chown -R "$U:$U" "$H"
echo "user: $U ($(id -u "$U")) ready, home $H"
