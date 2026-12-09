#!/system/bin/sh
# SPDX-License-Identifier: Apache-2.0
# OneOS Linux Android app root helper.
# All arguments and stdin payloads are strictly allowlisted; no arbitrary shell execution.
set -eu

STAGE=/data/local/tmp/oneos
LSTAGE="$STAGE/linux"
ROOTFS="$STAGE/rootfs"
LOGDIR="$STAGE/data/x400/logs"

BB=""
for c in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
    [ -x "$c" ] && { BB=$c; break; }
done

die() { echo "ERROR: $*" >&2; exit 1; }

is_mounted() {
    grep -q " $ROOTFS " /proc/mounts 2>/dev/null
}

detect_fstype() {
    f=$1
    [ -f "$f" ] || { echo "none"; return 0; }
    if [ -n "$BB" ]; then
        magic=$($BB od -A n -t x1 -j 1024 -N 4 "$f" 2>/dev/null | tr -d ' \n')
        if [ "$magic" = "e2e1f5e0" ]; then
            echo "erofs"; return 0
        fi
        extm=$($BB od -A n -t x1 -j 1080 -N 2 "$f" 2>/dev/null | tr -d ' \n')
        if [ "$extm" = "53ef" ]; then
            echo "ext4"; return 0
        fi
    fi
    echo "unknown"
}

validate_user_env_line() {
    line=$1
    case "$line" in
        ''|'#'*) return 0 ;;
        *[!A-Za-z0-9_=.-]*) die "disallowed characters in user.env line: $line" ;;
    esac
    key=${line%%=*}
    val=${line#*=}
    [ "$key" != "$line" ] || die "expected KEY=VALUE: $line"
    case "$key" in
        ONEOS_SHARE|X400_SHARE)
            case "$val" in ro|rw|0) ;; *) die "invalid $key=$val" ;; esac ;;
        ONEOS_DE|X400_DE)
            case "$val" in kde|omarchy|cosmic) ;; *) die "invalid $key=$val" ;; esac ;;
        ONEOS_PLASMA_MOBILE|X400_PLASMA_MOBILE)
            case "$val" in 0|1) ;; *) die "invalid $key=$val" ;; esac ;;
        ONEOS_HZ|X400_HZ)
            case "$val" in 60|90|120) ;; *) die "invalid $key=$val" ;; esac ;;
        ONEOS_GPU|X400_GPU)
            case "$val" in auto|turnip|hybris|zink|sw) ;; *) die "invalid $key=$val" ;; esac ;;
        ONEOS_THERMAL_CAP|X400_THERMAL_CAP)
            case "$val" in 0|70|75|78|82|85) ;; *) die "invalid $key=$val" ;; esac ;;
        ONEOS_LOCKSCREEN)
            case "$val" in 0|1) ;; *) die "invalid ONEOS_LOCKSCREEN=$val" ;; esac ;;
        *)
            die "unknown key in user.env: $key" ;;
    esac
}

cmd=${1:-}
case "$cmd" in
    status)
        model=$(getprop ro.product.model 2>/dev/null || echo unknown)
        dev_id=""
        dev_name=""
        disp_backend=""
        gpu_backend=""
        if [ -f "$LSTAGE/device.env" ]; then
            dev_id=$(sed -n 's/^DEVICE_ID=//p' "$LSTAGE/device.env" | tr -d '"' | head -n 1)
            dev_name=$(sed -n 's/^DEVICE_NAME=//p' "$LSTAGE/device.env" | tr -d '"' | head -n 1)
            disp_backend=$(sed -n 's/^DISPLAY_BACKEND=//p' "$LSTAGE/device.env" | cut -d'#' -f1 | tr -d ' "' | head -n 1)
            gpu_backend=$(sed -n 's/^GPU_BACKEND=//p' "$LSTAGE/device.env" | cut -d'#' -f1 | tr -d ' "' | head -n 1)
        fi
        distro=$(cat "$STAGE/rootfs.distro" 2>/dev/null | tr -d '\r\n' || true)
        [ -n "$distro" ] || distro=$(sed -n 's/^ONEOS_DISTRO=//p' "$LSTAGE/distro.env" 2>/dev/null | head -n 1 || true)
        [ -n "$distro" ] || distro=$(sed -n 's/^X400_DISTRO=//p' "$LSTAGE/distro.env" 2>/dev/null | head -n 1 || true)
        img_exists=0
        img_bytes=0
        img_fstype=none
        if [ -f "$STAGE/system.raw" ]; then
            img_exists=1
            img_bytes=$(stat -c '%s' "$STAGE/system.raw" 2>/dev/null || echo 0)
            img_fstype=$(detect_fstype "$STAGE/system.raw")
        fi
        img_sha=$(cat "$STAGE/rootfs.id" 2>/dev/null | tr -d '\r\n' || true)
        mounted=0
        is_mounted && mounted=1
        scripts_ok=0
        if [ -x "$STAGE/oneos_switch.sh" ] && [ -x "$STAGE/guest_prepare.sh" ] && [ -x "$STAGE/guest_start.sh" ] && \
           [ -f "$LSTAGE/session-inner.sh" ] && [ -f "$LSTAGE/device.env" ] && [ -f "$LSTAGE/session/common.sh" ]; then
            scripts_ok=1
        fi
        stamp_rev=""
        stamp_utc=""
        if [ -f "$LSTAGE/BUILD.stamp" ]; then
            stamp_rev=$(sed -n 's/^git_rev=//p' "$LSTAGE/BUILD.stamp" | head -n 1)
            stamp_utc=$(sed -n 's/^built_utc=//p' "$LSTAGE/BUILD.stamp" | head -n 1)
        fi
        free_kb=$(df -kP /data/local/tmp 2>/dev/null | tail -n 1 | awk '{print $4}' || echo 0)
        persist_exists=0
        persist_bytes=0
        if [ -f "$STAGE/persist.img" ]; then
            persist_exists=1
            persist_bytes=$(stat -c '%s' "$STAGE/persist.img" 2>/dev/null || echo 0)
        fi
        direct_rw=0
        [ -e "$LSTAGE/direct-rw" ] && direct_rw=1

        echo "root_ok=1"
        echo "model=$model"
        echo "device_id=$dev_id"
        echo "device_name=$dev_name"
        echo "display_backend=$disp_backend"
        echo "gpu_backend=$gpu_backend"
        echo "distro=$distro"
        echo "img_exists=$img_exists"
        echo "img_bytes=$img_bytes"
        echo "img_fstype=$img_fstype"
        echo "img_sha=$img_sha"
        echo "mounted=$mounted"
        echo "scripts_ok=$scripts_ok"
        echo "stamp_rev=$stamp_rev"
        echo "stamp_utc=$stamp_utc"
        echo "free_kb=$free_kb"
        echo "persist_exists=$persist_exists"
        echo "persist_bytes=$persist_bytes"
        echo "direct_rw=$direct_rw"
        if [ -f "$LSTAGE/user.env" ]; then
            while IFS= read -r l || [ -n "$l" ]; do
                case "$l" in
                    X400_*=*|ONEOS_*=*) echo "uenv_$l" ;;
                esac
            done < "$LSTAGE/user.env"
        fi
        ;;

    write-user-env)
        mkdir -p "$LSTAGE"
        tmp="$LSTAGE/user.env.tmp.$$"
        trap 'rm -f "$tmp"' EXIT
        : > "$tmp"
        while IFS= read -r line || [ -n "$line" ]; do
            line=$(printf '%s' "$line" | tr -d '\r')
            validate_user_env_line "$line"
            printf '%s\n' "$line" >> "$tmp"
        done
        chmod 644 "$tmp"
        chown 0:0 "$tmp" 2>/dev/null || true
        mv -f "$tmp" "$LSTAGE/user.env"
        trap - EXIT
        echo "OK"
        ;;

    install-image)
        src=${2:-}
        distro=${3:-plasma-mobile}
        want_sha=${4:-}
        [ -n "$src" ] && [ -f "$src" ] || die "source image missing"
        case "$src" in
            /data/user/*/com.oneos.linux/*|/data/data/com.oneos.linux/*|/data/local/tmp/*|/storage/emulated/0/*|/sdcard/*) ;;
            *) die "refusing image path outside allowed app/storage directories: $src" ;;
        esac
        case "$distro" in
            plasma-mobile|omarchy|arch|debian|ubuntu) ;;
            *) die "unsupported distro: $distro" ;;
        esac
        is_mounted && die "a Linux session is currently mounted ($ROOTFS); return to One UI first"

        fstype=$(detect_fstype "$src")
        [ "$fstype" = "ext4" ] || [ "$fstype" = "erofs" ] || die "image is neither ext4 nor erofs (detected: $fstype)"

        got_sha=$(sha256sum "$src" | awk '{print $1}')
        if [ -n "$want_sha" ] && [ "$got_sha" != "$want_sha" ]; then
            die "SHA-256 mismatch (expected $want_sha, got $got_sha)"
        fi

        mkdir -p "$STAGE" "$LSTAGE"
        # Use atomic O(1) rename when staging from our own app cache on /data (avoids a 10 GB double-copy!)
        case "$src" in
            */com.oneos.linux/cache/images/*)
                mv -f "$src" "$STAGE/system.raw.new" 2>/dev/null || cp -f "$src" "$STAGE/system.raw.new" ;;
            *)
                cp -f "$src" "$STAGE/system.raw.new" ;;
        esac
        chown 0:0 "$STAGE/system.raw.new" 2>/dev/null || true
        chmod 644 "$STAGE/system.raw.new"
        chcon u:object_r:apex_data_file:s0 "$STAGE/system.raw.new" 2>/dev/null || true
        mv -f "$STAGE/system.raw.new" "$STAGE/system.raw"
        printf '%s\n' "$got_sha" > "$STAGE/rootfs.id"
        printf '%s\n' "$distro" > "$STAGE/rootfs.distro"
        chmod 644 "$STAGE/rootfs.id" "$STAGE/rootfs.distro"
        # Update distro.env if missing or switching distros (canonical ONEOS_* keys)
        case "$distro" in
            plasma-mobile)
                printf 'ONEOS_DISTRO=plasma-mobile\nONEOS_DE=kde\nONEOS_PLASMA_MOBILE=1\nONEOS_LIBDIR=/usr/lib\nONEOS_MAXFR=120\nONEOS_NEED_SYNCFD_SHIM=0\n' > "$LSTAGE/distro.env" ;;
            omarchy)
                printf 'ONEOS_DISTRO=omarchy\nONEOS_DE=omarchy\nONEOS_LIBDIR=/usr/lib\nONEOS_MAXFR=90\nONEOS_NEED_SYNCFD_SHIM=0\n' > "$LSTAGE/distro.env" ;;
            arch)
                printf 'ONEOS_DISTRO=arch\nONEOS_LIBDIR=/usr/lib\nONEOS_VULKAN_ICD=/usr/share/vulkan/icd.d/virtio_icd.aarch64.json\nONEOS_MAXFR=90\nONEOS_NEED_SYNCFD_SHIM=0\n' > "$LSTAGE/distro.env" ;;
            debian)
                printf 'ONEOS_DISTRO=debian\nONEOS_LIBDIR=/usr/lib/aarch64-linux-gnu\nONEOS_VULKAN_ICD=/usr/share/vulkan/icd.d/virtio_icd.json\nONEOS_MAXFR=range\nONEOS_NEED_SYNCFD_SHIM=1\n' > "$LSTAGE/distro.env" ;;
            ubuntu)
                printf 'ONEOS_DISTRO=ubuntu\nONEOS_LIBDIR=/usr/lib/aarch64-linux-gnu\nONEOS_VULKAN_ICD=/usr/share/vulkan/icd.d/virtio_icd.json\nONEOS_MAXFR=zero\nONEOS_NEED_SYNCFD_SHIM=1\n' > "$LSTAGE/distro.env" ;;
        esac
        chmod 644 "$LSTAGE/distro.env"
        if [ "$fstype" = "ext4" ] && { [ "$distro" = "plasma-mobile" ] || [ "$distro" = "omarchy" ]; }; then
            : > "$LSTAGE/direct-rw"
            chmod 644 "$LSTAGE/direct-rw"
        elif [ "$fstype" = "erofs" ]; then
            rm -f "$LSTAGE/direct-rw"
        fi
        echo "OK:$fstype:$got_sha"
        ;;

    install-stage)
        src=${2:-}
        want_sha=${3:-}
        [ -n "$src" ] && [ -f "$src" ] || die "source stage archive missing"
        case "$src" in
            /data/user/*/com.oneos.linux/*|/data/data/com.oneos.linux/*|/data/local/tmp/*|/storage/emulated/0/*|/sdcard/*) ;;
            *) die "refusing stage archive outside allowed app/storage directories: $src" ;;
        esac
        is_mounted && die "a Linux session is currently mounted ($ROOTFS); return to One UI first"

        got_sha=$(sha256sum "$src" | awk '{print $1}')
        if [ -n "$want_sha" ] && [ "$got_sha" != "$want_sha" ]; then
            die "stage SHA-256 mismatch (expected $want_sha, got $got_sha)"
        fi

        tmp="/data/local/tmp/oneos_stage_extract.$$"
        trap 'rm -rf "$tmp"' EXIT
        rm -rf "$tmp" && mkdir -p "$tmp"
        if [ -n "$BB" ]; then
            "$BB" tar -C "$tmp" -xzf "$src"
        else
            tar -C "$tmp" -xzf "$src"
        fi

        # Validate archive integrity before touching /data/local/tmp/oneos
        [ -f "$tmp/oneos_switch.sh" ] && [ -f "$tmp/guest_prepare.sh" ] && [ -f "$tmp/guest_start.sh" ] && \
            [ -f "$tmp/linux/device.env" ] && [ -f "$tmp/linux/session-inner.sh" ] && [ -f "$tmp/linux/session/common.sh" ] \
            || die "invalid OneOS stage archive (missing required runtime scripts)"

        mkdir -p "$STAGE" "$LSTAGE"
        # Copy top-level switcher scripts & helpers (never touches system.raw, data/, logs/, rootfs.id, persist.img)
        for f in "$tmp"/*; do
            [ -e "$f" ] || continue
            bn=${f##*/}
            case "$bn" in
                linux|system.raw|data|logs|rootfs|persist.img|rootfs.id|rootfs.distro) continue ;;
            esac
            cp -af "$f" "$STAGE/$bn"
            chown 0:0 "$STAGE/$bn" 2>/dev/null || true
        done
        chmod 755 "$STAGE"/*.sh 2>/dev/null || true
        for exe in zygote_exec oneos_btaudio; do
            [ -f "$STAGE/$exe" ] && chmod 755 "$STAGE/$exe" || true
        done

        # Replace managed runtime subdirectories cleanly, preserving user.env and direct-rw
        for sub in session lib turnip vpu-ffmpeg libcamera groups mesa25 hybris; do
            rm -rf "${LSTAGE:?}/${sub:?}"
            if [ -d "$tmp/linux/$sub" ]; then
                mv -f "$tmp/linux/$sub" "$LSTAGE/$sub"
            fi
        done
        for f in "$tmp/linux"/*; do
            [ -e "$f" ] || continue
            bn=${f##*/}
            case "$bn" in
                user.env|direct-rw|session|lib|turnip|vpu-ffmpeg|libcamera|groups|mesa25|hybris) continue ;;
            esac
            cp -af "$f" "$LSTAGE/$bn"
        done
        for exe in session-inner.sh display.sh keys pend capture inputd wlhost x400vt x400-loopdio oneos-privd oneos-privc; do
            [ -f "$LSTAGE/$exe" ] && chmod 755 "$LSTAGE/$exe" || true
        done
        chown -R 0:0 "$LSTAGE" 2>/dev/null || true
        chown 0:0 "$STAGE" "$STAGE"/*.sh 2>/dev/null || true
        chmod -R a+rX "$LSTAGE/session" "$LSTAGE/groups" 2>/dev/null || true
        for optdir in turnip vpu-ffmpeg libcamera; do
            [ -d "$LSTAGE/$optdir" ] && chmod -R a+rX "$LSTAGE/$optdir" 2>/dev/null || true
        done

        s_dev=$(sed -n 's/^DEVICE_ID=//p' "$LSTAGE/device.env" | tr -d '"' | head -n 1 || true)
        s_rev=$(sed -n 's/^git_rev=//p' "$LSTAGE/BUILD.stamp" | head -n 1 || true)
        rm -rf "$tmp"
        trap - EXIT
        echo "OK:${s_dev:-unknown}:${s_rev:-unknown}:$got_sha"
        ;;

    launch)
        is_mounted && die "a Linux session is already mounted ($ROOTFS)"
        [ -x "$STAGE/oneos_switch.sh" ] || die "missing $STAGE/oneos_switch.sh (deploy Linux scripts first)"
        [ -x "$STAGE/guest_prepare.sh" ] || die "missing $STAGE/guest_prepare.sh"
        [ -x "$STAGE/guest_start.sh" ] || die "missing $STAGE/guest_start.sh"
        [ -f "$STAGE/system.raw" ] || die "missing $STAGE/system.raw (import or download a Linux image first)"
        mkdir -p "$STAGE/data"
        # Detach into init's mount namespace just like OneOS upstream
        if [ -n "$BB" ]; then
            "$BB" nsenter -t 1 -m -- "$BB" setsid /system/bin/sh -c \
                "cd '$STAGE' && ONEOS_RETURN_MODE=inplace exec /system/bin/sh '$STAGE/oneos_switch.sh' > '$STAGE/data/takeover.log' 2>&1" \
                </dev/null >/dev/null 2>&1 &
        else
            nsenter -t 1 -m -- setsid /system/bin/sh -c \
                "cd '$STAGE' && ONEOS_RETURN_MODE=inplace exec /system/bin/sh '$STAGE/oneos_switch.sh' > '$STAGE/data/takeover.log' 2>&1" \
                </dev/null >/dev/null 2>&1 &
        fi
        echo "LAUNCHED"
        ;;

    read-log)
        which_log=${2:-takeover}
        target=""
        case "$which_log" in
            takeover)      target="$STAGE/data/takeover.log" ;;
            session-inner) target="$LOGDIR/session-inner.log" ;;
            kwin)          target="$LOGDIR/kwin.log" ;;
            gpu-choice)    target="$LOGDIR/gpu-choice.txt" ;;
            fsck)          target="$STAGE/system.fsck.log" ;;
            dex)
                if [ -r "$LOGDIR/oneos-dex-session.log" ]; then
                    target="$LOGDIR/oneos-dex-session.log"
                else
                    target="$ROOTFS/tmp/oneos-dex-session.log"
                fi ;;
            privd)
                if [ -r "$LOGDIR/oneos-privd.log" ]; then
                    target="$LOGDIR/oneos-privd.log"
                else
                    target="$ROOTFS/tmp/oneos-privd.log"
                fi ;;
            *) die "unknown log key: $which_log" ;;
        esac
        if [ -r "$target" ]; then
            tail -n 400 "$target"
        else
            echo "(No data yet: $target does not exist)"
        fi
        ;;

    resize-image)
        target_gb=${2:-}
        case "$target_gb" in
            ''|*[!0-9]*) die "invalid target size in GB: $target_gb" ;;
        esac
        [ "$target_gb" -ge 4 ] && [ "$target_gb" -le 512 ] || die "target size must be between 4 and 512 GB"
        is_mounted && die "a Linux session is currently mounted ($ROOTFS); return to One UI first"

        [ -f "$STAGE/system.raw" ] || die "missing $STAGE/system.raw"
        sys_fs=$(detect_fstype "$STAGE/system.raw")
        if [ "$sys_fs" = "ext4" ]; then
            target="$STAGE/system.raw"
        elif [ "$sys_fs" = "erofs" ] && [ -f "$STAGE/persist.img" ] && [ "$(detect_fstype "$STAGE/persist.img")" = "ext4" ]; then
            target="$STAGE/persist.img"
        else
            die "only ext4 images can be expanded (detected system.raw=$sys_fs)"
        fi

        orig_bytes=$(stat -c '%s' "$target" 2>/dev/null || echo 0)
        # Use awk (not mksh 32-bit arithmetic) for byte/KB -> MiB conversions
        orig_mb=$(awk -v b="$orig_bytes" 'BEGIN { printf "%d", int(b / 1048576) }')
        target_mb=$((target_gb * 1024))
        [ "$target_mb" -gt "$orig_mb" ] || die "new size (${target_gb} GB) must be larger than current size (${orig_mb} MiB)"

        free_mb=$(df -kP /data/local/tmp 2>/dev/null | tail -n 1 | awk '{ printf "%d", int($4 / 1024) }')
        add_mb=$((target_mb - orig_mb))
        need_mb=$((add_mb + 4096))
        [ "$free_mb" -ge "$need_mb" ] || die "not enough free space on Android (${free_mb} MiB free, need ${need_mb} MiB including 4 GB safety headroom)"

        # Detach any stale loop device holding the image
        if [ -n "$BB" ]; then
            tbase=${target##*/}
            "$BB" losetup -a 2>/dev/null | grep "$tbase" | cut -d: -f1 | while IFS= read -r l; do
                [ -n "$l" ] && "$BB" losetup -d "$l" 2>/dev/null || true
            done
        fi

        E2FSCK=""
        for c in /system/bin/e2fsck /vendor/bin/e2fsck; do
            [ -x "$c" ] && { E2FSCK=$c; break; }
        done
        [ -n "$E2FSCK" ] || E2FSCK=$(command -v e2fsck 2>/dev/null || true)
        [ -n "$E2FSCK" ] || die "e2fsck not found on device"

        RSLOG="$STAGE/resize.fsck.log"
        : > "$RSLOG"
        rc=0
        "$E2FSCK" -f -p "$target" >> "$RSLOG" 2>&1 || rc=$?
        [ "$rc" -le 1 ] || die "pre-resize e2fsck failed (rc=$rc): $(tail -n 5 "$RSLOG")"

        TRUNC="$BB truncate"
        [ -n "$BB" ] || TRUNC="truncate"
        $TRUNC -s "${target_gb}G" "$target" || die "truncate failed"

        RESIZE2FS=""
        for c in /system/bin/resize2fs /system/bin/resize2fs_static /vendor/bin/resize2fs; do
            [ -x "$c" ] && { RESIZE2FS=$c; break; }
        done
        [ -n "$RESIZE2FS" ] || RESIZE2FS=$(command -v resize2fs 2>/dev/null || true)

        resize_ok=0
        if [ -n "$RESIZE2FS" ]; then
            if "$RESIZE2FS" "$target" >> "$RSLOG" 2>&1; then
                resize_ok=1
            fi
        elif [ "$target" = "$STAGE/system.raw" ] && [ -n "$BB" ]; then
            # Fallback when host Android ROM omits resize2fs: online ext4 resize using guest's own /usr/bin/resize2fs
            [ -x /data/adb/ksud ] && /data/adb/ksud sepolicy patch "allow kernel apex_data_file file { read write }" >/dev/null 2>&1 || true
            chcon u:object_r:apex_data_file:s0 "$target" 2>/dev/null || true
            RMNT="/data/local/tmp/oneos_resize_mnt.$$"
            RLOOP=$("$BB" losetup -f 2>/dev/null || true)
            if [ -n "$RLOOP" ] && mkdir -p "$RMNT" && "$BB" losetup "$RLOOP" "$target" 2>> "$RSLOG"; then
                if "$BB" mount -t ext4 -o rw,noatime "$RLOOP" "$RMNT" 2>> "$RSLOG"; then
                    if [ -x "$RMNT/usr/bin/resize2fs" ]; then
                        "$BB" mount -t proc proc "$RMNT/proc" 2>> "$RSLOG" || true
                        "$BB" mount --bind /dev "$RMNT/dev" 2>> "$RSLOG" || true
                        if chroot "$RMNT" /usr/bin/resize2fs "$RLOOP" >> "$RSLOG" 2>&1; then
                            resize_ok=1
                        fi
                        "$BB" umount "$RMNT/dev" 2>/dev/null || true
                        "$BB" umount "$RMNT/proc" 2>/dev/null || true
                    else
                        echo "guest /usr/bin/resize2fs not found" >> "$RSLOG"
                    fi
                    "$BB" umount "$RMNT" 2>/dev/null || true
                fi
                "$BB" losetup -d "$RLOOP" 2>/dev/null || true
            fi
            rmdir "$RMNT" 2>/dev/null || true
        else
            echo "resize2fs not found on host Android" >> "$RSLOG"
        fi

        if [ "$resize_ok" != 1 ]; then
            $TRUNC -s "$orig_bytes" "$target" 2>/dev/null || true
            die "resize2fs failed (rolled back to original size): $(tail -n 6 "$RSLOG")"
        fi

        rc=0
        "$E2FSCK" -f -p "$target" >> "$RSLOG" 2>&1 || rc=$?
        [ "$rc" -le 1 ] || die "post-resize e2fsck returned $rc: $(tail -n 5 "$RSLOG")"
        [ -x /system/bin/tune2fs ] && /system/bin/tune2fs -c 0 -i 0 -m 1 "$target" >/dev/null 2>&1 || true
        chown 0:0 "$target" 2>/dev/null || true
        chmod 644 "$target" 2>/dev/null || true
        chcon u:object_r:apex_data_file:s0 "$target" 2>/dev/null || true
        new_bytes=$(stat -c '%s' "$target" 2>/dev/null || echo 0)
        echo "OK:${target##*/}:${target_gb}G:$new_bytes"
        ;;

    persist-reset)
        is_mounted && die "cannot reset persistence while a Linux session is mounted"
        if [ -x "$STAGE/persist-reset.sh" ]; then
            /system/bin/sh "$STAGE/persist-reset.sh"
        else
            rm -f "$STAGE/persist.img" "$STAGE/persist.distro"
        fi
        echo "OK"
        ;;

    *)
        die "unknown subcommand: $cmd"
        ;;
esac
