#!/bin/sh
# Safe, isolated libhybris PoC runner on SM-X400.
# Uses Arch util-linux unshare --propagation private so NO mount ever touches
# Android's host mount namespace (and everything auto-tears down on exit).
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TAR="$ROOT/out/hybris/hybris-poc.tar"
[ -f "$TAR" ] || { echo "ERROR: $TAR not found" >&2; exit 1; }

adb push "$TAR" /data/local/tmp/hybris-poc.tar >/dev/null

# Prepare an Android-side script (no quoting traps)
TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT
cat > "$TMP" << 'EOF'
#!/system/bin/sh
set -eu
ONEOS=/data/local/tmp/oneos
POC=/data/local/tmp/hybris-poc
rm -rf "$POC/hybris"
mkdir -p "$POC/hybris" "$POC/erofs" "$POC/upper" "$POC/work" "$POC/root"
tar -xf /data/local/tmp/hybris-poc.tar -C "$POC"

# If OneOS rootfs is already mounted, reuse its rootfs dir read-only;
# otherwise mount system.raw (EROFS) cleanly inside the private namespace.
if [ -x "$ONEOS/rootfs/usr/bin/unshare" ]; then
    LD="$ONEOS/rootfs/usr/lib/ld-linux-aarch64.so.1"
    LP="$ONEOS/rootfs/usr/lib"
    UNSHARE="$ONEOS/rootfs/usr/bin/unshare"
    R="$ONEOS/rootfs"
    NEED_MOUNT_RAW=0
else
    # Mount EROFS temporarily inside a private mount ns? Need unshare first!
    # Fallback: mount system.raw once on $POC/erofs (ro,loop) ONLY if not mounted.
    if [ ! -x "$POC/erofs/usr/bin/unshare" ]; then
        mount -t erofs -o ro,loop "$ONEOS/system.raw" "$POC/erofs"
    fi
    LD="$POC/erofs/usr/lib/ld-linux-aarch64.so.1"
    LP="$POC/erofs/usr/lib"
    UNSHARE="$POC/erofs/usr/bin/unshare"
    R="$POC/root"
    NEED_MOUNT_RAW=1
fi

exec "$LD" --library-path "$LP" "$UNSHARE" -m --propagation private /system/bin/sh -eu -c '
    # Belt-and-suspenders: abort if / still has shared propagation
    if awk "\$5 == \"/\" {print}" /proc/self/mountinfo | grep -q "shared:"; then
        echo "ABORT: root mount is still shared!" >&2
        exit 99
    fi
    if [ "$1" = "1" ]; then
        mkdir -p "$2/ov"
        mount -t tmpfs -o size=64m tmpfs "$2/ov"
        mkdir -p "$2/ov/upper/system" "$2/ov/upper/vendor" "$2/ov/upper/apex" "$2/ov/upper/odm" "$2/ov/upper/opt/hybris" "$2/ov/work"
        mount -t overlay overlay -o "lowerdir=$2/erofs,upperdir=$2/ov/upper,workdir=$2/ov/work" "$3"
    fi
    R="$3"
    [ -e "$R/proc/self" ] || mount -t proc proc "$R/proc"
    [ -d "$R/sys/class" ] || mount -o rbind /sys "$R/sys"
    [ -c "$R/dev/null" ]  || mount -o rbind /dev "$R/dev"
    for d in system vendor apex odm; do
        [ -d "/$d" ] || continue
        mkdir -p "$R/$d"
        mount -o rbind "/$d" "$R/$d"
    done
    mkdir -p "$R/opt/hybris"
    mount -o bind "$2/hybris" "$R/opt/hybris"
    shift 3
    exec chroot "$R" /usr/bin/env -i \
        PATH=/usr/bin:/bin HOME=/root \
        LD_LIBRARY_PATH=/opt/hybris/lib \
        __EGL_VENDOR_LIBRARY_FILENAMES=/opt/hybris/share/glvnd/egl_vendor.d/10_libhybris.json \
        EGL_PLATFORM=null \
        LIBEGL=libGLES_mali.so \
        LIBGLESV2=libGLES_mali.so \
        HYBRIS_LD_LIBRARY_PATH=/vendor/lib64/egl:/vendor/lib64/hw:/vendor/lib64:/system/lib64:/apex/com.android.runtime/lib64/bionic:/opt/hybris/compat \
        "$@"
' _ "$NEED_MOUNT_RAW" "$POC" "$R" "$@"
EOF

adb push "$TMP" /data/local/tmp/hybris-run-poc.sh >/dev/null
adb shell su -c "chmod 755 /data/local/tmp/hybris-run-poc.sh && /data/local/tmp/hybris-run-poc.sh ${*:-/opt/hybris/bin/test_mali_egl}"
