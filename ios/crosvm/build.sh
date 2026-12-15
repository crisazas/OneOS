#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Reproducible source build of Droid-VM/crosvm (Gunyah + PCIe ECAM) for aarch64-linux-android.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=../VERSIONS.env
source "${REPO_ROOT}/ios/VERSIONS.env"

USE_DOCKER=0
CLEAN=0
FEATURES="${CROSVM_FEATURES:-gunyah,gpu,virgl_renderer,vnc,kms_display,media,qcow,net,audio,audio_aaudio,balloon,config-file,usb,android-sparse,default-no-sandbox}"

usage() {
    cat <<'EOF'
Usage: ios/crosvm/build.sh [options]

Options:
  --docker              Run build inside pinned ios/docker/Dockerfile container
  --features LIST       Override Cargo --features list
  --clean               Clean static C deps & Cargo target before building
  -h, --help            Show this help

Environment:
  ANDROID_NDK_HOME      Path to Android NDK (auto-detected under ~/Android/Sdk/ndk/ if unset)
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --docker)
            USE_DOCKER=1
            shift
            ;;
        --features)
            FEATURES="${2:-}"
            shift 2
            ;;
        --clean)
            CLEAN=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

find_ndk() {
    if [ -n "${ANDROID_NDK_HOME:-}" ] && [ -d "${ANDROID_NDK_HOME}" ]; then
        echo "${ANDROID_NDK_HOME}"
        return 0
    fi
    for d in \
        /opt/android-ndk \
        "${HOME}/Android/Sdk/ndk/28.2.13676358" \
        "${HOME}/Android/Sdk/ndk/"* \
        /opt/android-sdk/ndk/*; do
        if [ -d "${d}/toolchains/llvm/prebuilt/linux-x86_64/bin" ]; then
            echo "${d}"
            return 0
        fi
    done
    return 1
}

if [ "${USE_DOCKER}" = "1" ]; then
    IMAGE="${ONEOS_IOS_DOCKER_IMAGE:-oneos-ios-builder:24.04}"
    docker build -t "${IMAGE}" -f "${REPO_ROOT}/ios/docker/Dockerfile" "${REPO_ROOT}/ios/docker"
    mkdir -p "${REPO_ROOT}/out/ios/cargo-home"
    EXTRA_ARGS=(--features "${FEATURES}")
    [ "${CLEAN}" = "1" ] && EXTRA_ARGS+=(--clean)
    exec docker run --rm \
        -u "$(id -u):$(id -g)" \
        -e ANDROID_NDK_HOME=/opt/android-ndk \
        -e RUSTUP_HOME=/opt/rustup \
        -e CARGO_HOME=/workspace/out/ios/cargo-home \
        -v "${REPO_ROOT}:/workspace" \
        -w /workspace \
        "${IMAGE}" \
        bash ios/crosvm/build.sh "${EXTRA_ARGS[@]}"
fi

NDK_DIR="$(find_ndk || true)"
if [ -z "${NDK_DIR}" ]; then
    echo "ERROR: Android NDK not found. Pass --docker or set ANDROID_NDK_HOME (e.g. ~/Android/Sdk/ndk/28.2.13676358)." >&2
    exit 1
fi

SRC_ROOT="${REPO_ROOT}/out/ios/src"
CROSVM_SRC="${SRC_ROOT}/crosvm"
VIRGL_SRC="${SRC_ROOT}/virglrenderer"
VIRTIO_MEDIA_SRC="${SRC_ROOT}/virtio-media"
V4L2R_SRC="${SRC_ROOT}/v4l2r"
LIBEPOXY_SRC="${SRC_ROOT}/libepoxy"
MINIJAIL_SRC="${SRC_ROOT}/minijail"
LIBCAP_SRC="${SRC_ROOT}/libcap"
LIBVNC_SRC="${SRC_ROOT}/libvncserver"
DEPS_DIR="${REPO_ROOT}/out/ios/crosvm-deps-android-arm64"
TARGET_DIR="${REPO_ROOT}/out/ios/crosvm-target"
OUT_DIR="${REPO_ROOT}/out/ios/crosvm"
mkdir -p "${SRC_ROOT}" "${DEPS_DIR}" "${OUT_DIR}"

fetch_pinned() {
    local name="$1" url="$2" branch="$3" commit="$4" dir="$5"
    if [ ! -d "${dir}/.git" ]; then
        if [ -n "${branch}" ]; then
            git clone --depth 1 --branch "${branch}" "${url}" "${dir}"
        else
            git clone --depth 1 "${url}" "${dir}"
        fi
    fi
    local actual
    actual="$(git -C "${dir}" rev-parse HEAD)"
    if [ "${actual}" != "${commit}" ]; then
        echo "==> Fetching pinned ${name} commit ${commit} (current: ${actual})..."
        if [ -n "${branch}" ]; then
            git -C "${dir}" fetch --depth 1 origin "${branch}" || git -C "${dir}" fetch --depth 1 origin "${commit}"
        else
            git -C "${dir}" fetch --depth 1 origin "${commit}"
        fi
        git -C "${dir}" checkout -f --detach "${commit}" || git -C "${dir}" checkout -f --detach FETCH_HEAD
        actual="$(git -C "${dir}" rev-parse HEAD)"
    fi
    if [ "${actual}" != "${commit}" ]; then
        echo "ERROR: ${name} commit mismatch: got ${actual}, expected ${commit}" >&2
        exit 1
    fi
}

fetch_pinned "crosvm"        "${CROSVM_URL}"        "${CROSVM_BRANCH}"        "${CROSVM_COMMIT}"        "${CROSVM_SRC}"
fetch_pinned "virglrenderer" "${VIRGLRENDERER_URL}" "${VIRGLRENDERER_BRANCH}" "${VIRGLRENDERER_COMMIT}" "${VIRGL_SRC}"
fetch_pinned "virtio-media"  "${VIRTIO_MEDIA_URL}"  "${VIRTIO_MEDIA_BRANCH}"  "${VIRTIO_MEDIA_COMMIT}"  "${VIRTIO_MEDIA_SRC}"
fetch_pinned "v4l2r"         "${V4L2R_URL}"         "${V4L2R_BRANCH}"         "${V4L2R_COMMIT}"         "${V4L2R_SRC}"
fetch_pinned "libepoxy"      "${LIBEPOXY_URL}"      "${LIBEPOXY_TAG}"         "${LIBEPOXY_COMMIT}"      "${LIBEPOXY_SRC}"
fetch_pinned "minijail"      "${MINIJAIL_URL}"      ""                        "${MINIJAIL_COMMIT}"      "${MINIJAIL_SRC}"
fetch_pinned "libcap"        "${LIBCAP_URL}"        "${LIBCAP_TAG}"           "${LIBCAP_COMMIT}"        "${LIBCAP_SRC}"
fetch_pinned "libvncserver"  "${LIBVNCSERVER_URL}"  "${LIBVNCSERVER_BRANCH}"  "${LIBVNCSERVER_COMMIT}"  "${LIBVNC_SRC}"

TOOLCHAIN_BIN="${NDK_DIR}/toolchains/llvm/prebuilt/linux-x86_64/bin"
NDK_SYSROOT="${NDK_DIR}/toolchains/llvm/prebuilt/linux-x86_64/sysroot"
TARGET_TRIPLE="aarch64-linux-android"
CC_TARGET="${TOOLCHAIN_BIN}/${TARGET_TRIPLE}${ANDROID_API}-clang"
AR_TARGET="${TOOLCHAIN_BIN}/llvm-ar"
RANLIB_TARGET="${TOOLCHAIN_BIN}/llvm-ranlib"
STRIP_TARGET="${TOOLCHAIN_BIN}/llvm-strip"

[ -x "${CC_TARGET}" ] || { echo "ERROR: NDK compiler not found: ${CC_TARGET}" >&2; exit 1; }

if [ "${CLEAN}" = "1" ]; then
    rm -rf "${DEPS_DIR}" "${TARGET_DIR}"
    mkdir -p "${DEPS_DIR}"
fi

# 1. Build static libcap.a for aarch64-linux-android
LIBCAP_BUILD="${DEPS_DIR}/libcap-build"
if [ ! -f "${DEPS_DIR}/lib/libcap.a" ]; then
    echo "==> Building pinned libcap (${LIBCAP_TAG}) for ${TARGET_TRIPLE}${ANDROID_API}..."
    rm -rf "${LIBCAP_BUILD}"
    cp -a "${LIBCAP_SRC}" "${LIBCAP_BUILD}"
    make -C "${LIBCAP_BUILD}/libcap" \
        CC="${CC_TARGET}" \
        AR="${AR_TARGET}" \
        RANLIB="${RANLIB_TARGET}" \
        BUILD_CC="gcc" \
        BUILD_CFLAGS="-O2" \
        DYNAMIC=no \
        PAM_CAP=no \
        GOLANG=no \
        INDENT= \
        libcap.a
    mkdir -p "${DEPS_DIR}/lib" "${DEPS_DIR}/include/sys"
    cp -f "${LIBCAP_BUILD}/libcap/libcap.a" "${DEPS_DIR}/lib/libcap.a"
    cp -f "${LIBCAP_BUILD}/libcap/include/sys/capability.h" "${DEPS_DIR}/include/sys/capability.h"
    cp -rf "${LIBCAP_BUILD}/libcap/include/uapi" "${DEPS_DIR}/include/" 2>/dev/null || true
fi

# 2. Build static libminijail.a for aarch64-linux-android + pkg-config file
MINIJAIL_BUILD="${DEPS_DIR}/minijail-build"
if [ ! -f "${DEPS_DIR}/lib/libminijail.a" ]; then
    echo "==> Building pinned google/minijail (${MINIJAIL_COMMIT:0:12}) for ${TARGET_TRIPLE}${ANDROID_API}..."
    rm -rf "${MINIJAIL_BUILD}"
    mkdir -p "${MINIJAIL_BUILD}" "${DEPS_DIR}/lib/pkgconfig"

    # Generate libsyscalls.c and libconstants.c matching Android.bp
    "${CC_TARGET}" -dD -E -I"${MINIJAIL_SRC}" -I"${DEPS_DIR}/include" \
        "${MINIJAIL_SRC}/gen_syscalls.c" > "${MINIJAIL_BUILD}/gen_syscalls.i"
    "${MINIJAIL_SRC}/gen_syscalls.sh" "${MINIJAIL_BUILD}/gen_syscalls.i" "${MINIJAIL_BUILD}/libsyscalls.c"
    "${CC_TARGET}" -dD -E -I"${MINIJAIL_SRC}" -I"${DEPS_DIR}/include" \
        "${MINIJAIL_SRC}/gen_constants.c" > "${MINIJAIL_BUILD}/gen_constants.i"
    "${MINIJAIL_SRC}/gen_constants.sh" "${MINIJAIL_BUILD}/gen_constants.i" "${MINIJAIL_BUILD}/libconstants.c"

    MJ_CFLAGS=(
        -O2 -fPIC
        -D_FILE_OFFSET_BITS=64
        -DALLOW_DEBUG_LOGGING
        -DALLOW_DUPLICATE_SYSCALLS
        '-DDEFAULT_PIVOT_ROOT="/var/empty"'
        '-DBINDMOUNT_ALLOWED_PREFIXES=""'
        -I"${MINIJAIL_SRC}"
        -I"${DEPS_DIR}/include"
        -Wall
    )

    MJ_OBJS=()
    for src in bpf.c landlock_util.c libminijail.c signal_handler.c syscall_filter.c syscall_wrapper.c system.c util.c; do
        src_path="${MINIJAIL_SRC}/${src}"
        if [ "${src}" = "system.c" ]; then
            cp -f "${src_path}" "${MINIJAIL_BUILD}/system.c"
            patch -s -d "${MINIJAIL_BUILD}" -p1 < "${SCRIPT_DIR}/patches/minijail-ndk-securebits.patch"
            src_path="${MINIJAIL_BUILD}/system.c"
        fi
        obj="${MINIJAIL_BUILD}/${src%.c}.o"
        "${CC_TARGET}" "${MJ_CFLAGS[@]}" -c "${src_path}" -o "${obj}"
        MJ_OBJS+=("${obj}")
    done
    for gen in libsyscalls.c libconstants.c; do
        obj="${MINIJAIL_BUILD}/${gen%.c}.o"
        "${CC_TARGET}" "${MJ_CFLAGS[@]}" -c "${MINIJAIL_BUILD}/${gen}" -o "${obj}"
        MJ_OBJS+=("${obj}")
    done

    "${AR_TARGET}" rcs "${DEPS_DIR}/lib/libminijail.a" "${MJ_OBJS[@]}"
    cp -f "${MINIJAIL_SRC}/libminijail.h" "${DEPS_DIR}/include/libminijail.h"

    cat > "${DEPS_DIR}/lib/pkgconfig/libminijail.pc" <<EOF
prefix=${DEPS_DIR}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: libminijail
Description: Minijail static library for Android arm64
Version: 18
Libs: -L\${libdir} -lminijail -lcap
Cflags: -I\${includedir}
EOF
fi

# 2b. Build tiny libprocessgroup.a dlopen trampoline for AOSP-private symbols not in NDK stubs
PG_SRC="${DEPS_DIR}/processgroup_shim.c"
cat > "${PG_SRC}.new" <<'EOF'
#include <dlfcn.h>
#include <stdbool.h>
#include <stddef.h>
#include <sys/types.h>

typedef bool (*pg_fn_t)(uid_t, pid_t, size_t, const char *const *);
typedef void (*log_close_fn_t)(void);

bool android_set_process_profiles(uid_t uid, pid_t pid, size_t n, const char *const *profiles) {
    static pg_fn_t real_fn = NULL;
    static bool resolved = false;
    if (!resolved) {
        resolved = true;
        void *h = dlopen("libprocessgroup.so", RTLD_LAZY);
        if (h) real_fn = (pg_fn_t)dlsym(h, "android_set_process_profiles");
    }
    if (real_fn) return real_fn(uid, pid, n, profiles);
    return true;
}

void __android_log_close(void) {
    static log_close_fn_t real_fn = NULL;
    static bool resolved = false;
    if (!resolved) {
        resolved = true;
        void *h = dlopen("liblog.so", RTLD_LAZY);
        if (h) real_fn = (log_close_fn_t)dlsym(h, "__android_log_close");
    }
    if (real_fn) real_fn();
}
EOF
if [ ! -f "${DEPS_DIR}/lib/libprocessgroup.a" ] || ! cmp -s "${PG_SRC}" "${PG_SRC}.new" 2>/dev/null; then
    echo "==> Building libprocessgroup.a dlopen shim for ${TARGET_TRIPLE}${ANDROID_API}..."
    mv -f "${PG_SRC}.new" "${PG_SRC}"
    "${CC_TARGET}" -O2 -fPIC -c "${PG_SRC}" -o "${DEPS_DIR}/processgroup_shim.o"
    "${AR_TARGET}" rcs "${DEPS_DIR}/lib/libprocessgroup.a" "${DEPS_DIR}/processgroup_shim.o"
else
    rm -f "${PG_SRC}.new"
fi

# 2c. Build static libvncserver.a + libvnc_server_bridge.a for aarch64-linux-android (when vnc feature is enabled)
EXTRA_LINK_FLAGS="-C link-arg=-laaudio"
if printf ',%s,' "${FEATURES}" | grep -q ',vnc,'; then
    VNC_BUILD="${DEPS_DIR}/vnc-build"
    if [ ! -f "${DEPS_DIR}/lib/libvncserver.a" ] || [ ! -f "${DEPS_DIR}/lib/libvnc_server_bridge.a" ]; then
        echo "==> Building pinned Droid-VM/libvncserver (${LIBVNCSERVER_COMMIT:0:12}) + crosvm VNC bridge..."
        rm -rf "${VNC_BUILD}"
        mkdir -p "${VNC_BUILD}/inc/rfb"
        cp -a "${LIBVNC_SRC}/include/rfb/"* "${VNC_BUILD}/inc/rfb/"
        # Strip LIBJPEG define so libvncserver links only against NDK libz (Raw/Hextile/ZRLE/Zlib/Ultra/H264)
        sed -i '/LIBVNCSERVER_HAVE_LIBJPEG/d' "${VNC_BUILD}/inc/rfb/rfbconfig.h"

        VNC_CFLAGS=(
            -O2 -fPIC
            -DLIBVNCSERVER_HAVE_LIBZ
            -I"${VNC_BUILD}/inc"
            -I"${LIBVNC_SRC}/src/libvncserver"
            -I"${LIBVNC_SRC}/src/common"
            -Wno-unused-parameter -Wno-sign-compare -Wno-missing-field-initializers
            -Wno-implicit-function-declaration -Wno-pointer-sign
            -Wno-incompatible-pointer-types-discards-qualifiers
            -Wno-user-defined-warnings -Wno-int-conversion
        )
        VNC_SRCS=(
            src/libvncserver/main.c src/libvncserver/rfbserver.c src/libvncserver/rfbregion.c
            src/libvncserver/auth.c src/libvncserver/sockets.c src/libvncserver/stats.c
            src/libvncserver/corre.c src/libvncserver/hextile.c src/libvncserver/rre.c
            src/libvncserver/translate.c src/libvncserver/cutpaste.c src/libvncserver/httpd.c
            src/libvncserver/cursor.c src/libvncserver/font.c src/libvncserver/draw.c
            src/libvncserver/selbox.c src/libvncserver/cargs.c src/libvncserver/ultra.c
            src/libvncserver/scale.c src/common/vncauth.c src/common/sockets.c
            src/common/crypto_included.c src/common/sha1.c src/common/d3des.c
            src/libvncserver/rfbssl_none.c src/libvncserver/zlib.c src/libvncserver/zrle.c
            src/libvncserver/zrleoutstream.c src/libvncserver/zrlepalettehelper.c
            src/common/minilzo.c
        )
        VNC_OBJS=()
        for s in "${VNC_SRCS[@]}"; do
            obj="${VNC_BUILD}/$(echo "${s}" | tr '/' '_').o"
            "${CC_TARGET}" "${VNC_CFLAGS[@]}" -c "${LIBVNC_SRC}/${s}" -o "${obj}"
            VNC_OBJS+=("${obj}")
        done
        "${AR_TARGET}" rcs "${DEPS_DIR}/lib/libvncserver.a" "${VNC_OBJS[@]}"

        # Build crosvm's vnc_server_bridge.c + vnc_h264_rfb.c
        BRIDGE_DIR="${CROSVM_SRC}/gpu_display/src"
        BRIDGE_OBJS=()
        for s in vnc_server_bridge.c vnc_h264_rfb.c; do
            obj="${VNC_BUILD}/${s%.c}.o"
            "${CC_TARGET}" -O2 -fPIC -std=gnu11 \
                -I"${BRIDGE_DIR}" -I"${VNC_BUILD}/inc" \
                -c "${BRIDGE_DIR}/${s}" -o "${obj}"
            BRIDGE_OBJS+=("${obj}")
        done
        "${AR_TARGET}" rcs "${DEPS_DIR}/lib/libvnc_server_bridge.a" "${BRIDGE_OBJS[@]}"
    fi
    EXTRA_LINK_FLAGS="${EXTRA_LINK_FLAGS} -C link-arg=-lvnc_server_bridge -C link-arg=-lvncserver -C link-arg=-lz"
fi

# 2d. Build static libdrm_shim.a + libepoxy.a + libvirglrenderer.a (drm2kgsl Adreno 830 + Venus)
if printf ',%s,' "${FEATURES}" | grep -q ',virgl_renderer,'; then
    VIRGL_SHIM_INC="${DEPS_DIR}/virgl-shims-inc"
    mkdir -p "${VIRGL_SHIM_INC}/cutils" "${VIRGL_SHIM_INC}/log" "${DEPS_DIR}/lib/pkgconfig"

    cat > "${VIRGL_SHIM_INC}/xf86drm.h" <<'EOF'
#ifndef _ONEOS_XF86DRM_SHIM_H_
#define _ONEOS_XF86DRM_SHIM_H_
#include <stdint.h>
#include <stddef.h>
#include <drm/drm.h>
#define DRM_NODE_PRIMARY 0
#define DRM_NODE_CONTROL 1
#define DRM_NODE_RENDER  2
typedef struct _drmVersion {
    int version_major;
    int version_minor;
    int version_patchlevel;
    int name_len;
    char *name;
    int date_len;
    char *date;
    int desc_len;
    char *desc;
} drmVersion, *drmVersionPtr;
int drmIoctl(int fd, unsigned long request, void *arg);
int drmOpenWithType(const char *name, const char *busid, int type);
drmVersionPtr drmGetVersion(int fd);
void drmFreeVersion(drmVersionPtr v);
#endif
EOF

    cat > "${VIRGL_SHIM_INC}/cutils/properties.h" <<'EOF'
#ifndef _ONEOS_CUTILS_PROPERTIES_H_
#define _ONEOS_CUTILS_PROPERTIES_H_
#include <string.h>
#include <sys/system_properties.h>
#define PROPERTY_VALUE_MAX PROP_VALUE_MAX
#define PROPERTY_KEY_MAX   PROP_NAME_MAX
static inline int property_get(const char *key, char *value, const char *default_value) {
    int len = __system_property_get(key, value);
    if (len > 0) return len;
    if (default_value) {
        strncpy(value, default_value, PROPERTY_VALUE_MAX - 1);
        value[PROPERTY_VALUE_MAX - 1] = '\0';
        return (int)strlen(value);
    }
    value[0] = '\0';
    return 0;
}
#endif
EOF

    cat > "${VIRGL_SHIM_INC}/log/log.h" <<'EOF'
#ifndef _ONEOS_LOG_LOG_H_
#define _ONEOS_LOG_LOG_H_
#include <android/log.h>
#ifndef LOG_TAG
#define LOG_TAG "virglrenderer"
#endif
#define LOG_PRI(prio, tag, ...) __android_log_print(prio, tag, __VA_ARGS__)
#define ALOGI(...) __android_log_print(ANDROID_LOG_INFO,  LOG_TAG, __VA_ARGS__)
#define ALOGW(...) __android_log_print(ANDROID_LOG_WARN,  LOG_TAG, __VA_ARGS__)
#define ALOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)
#define ALOGD(...) __android_log_print(ANDROID_LOG_DEBUG, LOG_TAG, __VA_ARGS__)
#define ALOGV(...) __android_log_print(ANDROID_LOG_VERBOSE, LOG_TAG, __VA_ARGS__)
#endif
EOF

    if [ ! -f "${DEPS_DIR}/lib/libdrm_shim.a" ]; then
        cat > "${DEPS_DIR}/drm_shim.c" <<'EOF'
#include <errno.h>
#include <sys/ioctl.h>
#include "xf86drm.h"
int drmIoctl(int fd, unsigned long request, void *arg) {
    int ret;
    do { ret = ioctl(fd, request, arg); } while (ret == -1 && (errno == EINTR || errno == EAGAIN));
    return ret;
}
int drmOpenWithType(const char *name, const char *busid, int type) {
    (void)name; (void)busid; (void)type;
    errno = ENOENT;
    return -1;
}
drmVersionPtr drmGetVersion(int fd) { (void)fd; return NULL; }
void drmFreeVersion(drmVersionPtr v) { (void)v; }
EOF
        "${CC_TARGET}" -O2 -fPIC -I"${VIRGL_SHIM_INC}" -c "${DEPS_DIR}/drm_shim.c" -o "${DEPS_DIR}/drm_shim.o"
        "${AR_TARGET}" rcs "${DEPS_DIR}/lib/libdrm_shim.a" "${DEPS_DIR}/drm_shim.o"
    fi

    # 2e. Build static libepoxy.a (EGL + GLES only, no X11/GLX)
    if [ ! -f "${DEPS_DIR}/lib/libepoxy.a" ]; then
        echo "==> Building pinned libepoxy (${LIBEPOXY_TAG}) for ${TARGET_TRIPLE}${ANDROID_API}..."
        EPOXY_BUILD="${DEPS_DIR}/epoxy-build"
        rm -rf "${EPOXY_BUILD}"
        mkdir -p "${EPOXY_BUILD}"
        cat > "${EPOXY_BUILD}/android-arm64.ini" <<EOF
[binaries]
c = '${CC_TARGET}'
ar = '${AR_TARGET}'
strip = '${STRIP_TARGET}'
pkgconfig = 'pkg-config'

[built-in options]
c_args = ['-O2', '-fPIC']

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
EOF
        meson setup "${EPOXY_BUILD}/build" "${LIBEPOXY_SRC}" \
            --cross-file "${EPOXY_BUILD}/android-arm64.ini" \
            --prefix "${DEPS_DIR}" \
            --libdir lib \
            -Ddefault_library=static \
            -Degl=yes -Dglx=no -Dx11=false -Dtests=false -Ddocs=false
        ninja -C "${EPOXY_BUILD}/build" install
    fi

    # 2f. Build static libvirglrenderer.a (Droid-VM/virglrenderer wip/winvpu: drm2kgsl Adreno 830 + Venus)
    VIRGL_PATCH_SIG="$(sha256sum "${SCRIPT_DIR}/patches"/virglrenderer-*.patch 2>/dev/null | sha256sum | awk '{print $1}')"
    if [ ! -f "${DEPS_DIR}/lib/libvirglrenderer.a" ] || [ "$(cat "${DEPS_DIR}/lib/.virgl-patches.sig" 2>/dev/null || true)" != "${VIRGL_PATCH_SIG}" ]; then
        git -C "${VIRGL_SRC}" checkout -- .
        rm -f "${VIRGL_SRC}"/src/drm/drm2kgsl/*.rej "${VIRGL_SRC}"/src/drm/drm2kgsl/*.orig
        for p in "${SCRIPT_DIR}/patches"/virglrenderer-*.patch; do
            [ -f "${p}" ] || continue
            echo "==> Applying $(basename "${p}")"
            patch -d "${VIRGL_SRC}" -tNp1 < "${p}"
        done
        rm -f "${DEPS_DIR}/lib/libvirglrenderer.a"
    fi
    if [ ! -f "${DEPS_DIR}/lib/libvirglrenderer.a" ]; then
        echo "==> Building pinned Droid-VM/virglrenderer (${VIRGLRENDERER_COMMIT:0:12}) for ${TARGET_TRIPLE}${ANDROID_API}..."
        VIRGL_BUILD="${DEPS_DIR}/virgl-build"
        rm -rf "${VIRGL_BUILD}"
        mkdir -p "${VIRGL_BUILD}"

        VIRGL_CFLAGS=(
            -O2 -fPIC -std=gnu17
            -DHAVE_CONFIG_H
            -D__USE_GNU
            -DHAVE_MEMFD_CREATE=1
            -include "${VIRGL_SRC}/prebuilt-intermediates/config.h"
            -Wno-unused-parameter -Wno-sign-compare -Wno-missing-field-initializers
            -Wno-unused-function -Wno-unused-variable -Wno-deprecated-declarations
            -I"${VIRGL_SHIM_INC}"
            -I"${DEPS_DIR}/include"
            -I"${VIRGL_SRC}/prebuilt-intermediates"
            -I"${VIRGL_SRC}/prebuilt-intermediates/venus"
            -I"${VIRGL_SRC}/src"
            -I"${VIRGL_SRC}/src/drm"
            -I"${VIRGL_SRC}/src/drm/drm-uapi"
            -I"${VIRGL_SRC}/src/gallium/auxiliary"
            -I"${VIRGL_SRC}/src/gallium/auxiliary/util"
            -I"${VIRGL_SRC}/src/gallium/include"
            -I"${VIRGL_SRC}/src/mesa"
            -I"${VIRGL_SRC}/src/mesa/compat"
            -I"${VIRGL_SRC}/src/mesa/pipe"
            -I"${VIRGL_SRC}/src/mesa/util"
            -I"${VIRGL_SRC}/src/venus"
            -I"${NDK_SYSROOT}/usr/include/drm"
        )
        # Generate u_format_table.c directly from source u_format.csv (avoids stale prebuilt-intermediates)
        python3 "${VIRGL_SRC}/src/gallium/auxiliary/util/u_format_table.py" \
            "${VIRGL_SRC}/src/gallium/auxiliary/util/u_format.csv" \
            > "${VIRGL_BUILD}/u_format_table.c"

        VIRGL_SRCS=(
            src/gallium/auxiliary/cso_cache/cso_cache.c
            src/gallium/auxiliary/cso_cache/cso_hash.c
            src/gallium/auxiliary/tgsi/tgsi_build.c
            src/gallium/auxiliary/tgsi/tgsi_dump.c
            src/gallium/auxiliary/tgsi/tgsi_info.c
            src/gallium/auxiliary/tgsi/tgsi_iterate.c
            src/gallium/auxiliary/tgsi/tgsi_parse.c
            src/gallium/auxiliary/tgsi/tgsi_sanity.c
            src/gallium/auxiliary/tgsi/tgsi_scan.c
            src/gallium/auxiliary/tgsi/tgsi_strings.c
            src/gallium/auxiliary/tgsi/tgsi_text.c
            src/gallium/auxiliary/tgsi/tgsi_util.c
            src/gallium/auxiliary/util/u_debug_describe.c
            src/gallium/auxiliary/util/u_format.c
            src/gallium/auxiliary/util/u_hash_table.c
            src/gallium/auxiliary/util/u_texture.c
            src/virgl_fence.c
            src/drm/drm_context.c
            src/drm/drm_fence.c
            src/drm/drm_renderer.c
            src/drm/drm_util.c
            src/drm/drm2kgsl/drm2kgsl_renderer.c
            src/mesa/util/anon_file.c
            src/mesa/util/bitscan.c
            src/mesa/util/hash_table.c
            src/mesa/util/os_file.c
            src/mesa/util/os_misc.c
            src/mesa/util/ralloc.c
            src/mesa/util/u_cpu_detect.c
            src/mesa/util/u_debug.c
            src/mesa/util/u_math.c
            src/venus/vkr_acceleration_structure.c
            src/venus/vkr_allocator.c
            src/venus/vkr_buffer.c
            src/venus/vkr_command_buffer.c
            src/venus/vkr_common.c
            src/venus/vkr_context.c
            src/venus/vkr_cs.c
            src/venus/vkr_descriptor_heap.c
            src/venus/vkr_descriptor_set.c
            src/venus/vkr_device.c
            src/venus/vkr_device_memory.c
            src/venus/vkr_host_copy.c
            src/venus/vkr_image.c
            src/venus/vkr_instance.c
            src/venus/vkr_library.c
            src/venus/vkr_physical_device.c
            src/venus/vkr_pipeline.c
            src/venus/vkr_query_pool.c
            src/venus/vkr_queue.c
            src/venus/vkr_render_pass.c
            src/venus/vkr_renderer.c
            src/venus/vkr_ring.c
            src/venus/vkr_transport.c
            src/venus/vkr_virgl_adapter.c
            src/iov.c
            src/virgl_context.c
            src/virglrenderer.c
            src/virgl_resource.c
            src/virgl_util.c
            src/vrend_blitter.c
            src/vrend_debug.c
            src/vrend_decode.c
            src/vrend_formats.c
            src/vrend_object.c
            src/vrend_renderer.c
            src/vrend_shader.c
            src/vrend_tweaks.c
            src/vrend_winsys.c
            src/vrend_winsys_egl.c
            src/vrend_winsys_gbm_stubs.c
        )
        VIRGL_OBJS=()
        "${CC_TARGET}" "${VIRGL_CFLAGS[@]}" -c "${VIRGL_BUILD}/u_format_table.c" -o "${VIRGL_BUILD}/u_format_table.o"
        VIRGL_OBJS+=("${VIRGL_BUILD}/u_format_table.o")
        for s in "${VIRGL_SRCS[@]}"; do
            obj="${VIRGL_BUILD}/$(echo "${s}" | tr '/' '_').o"
            "${CC_TARGET}" "${VIRGL_CFLAGS[@]}" -c "${VIRGL_SRC}/${s}" -o "${obj}"
            VIRGL_OBJS+=("${obj}")
        done
        "${AR_TARGET}" rcs "${DEPS_DIR}/lib/libvirglrenderer.a" "${VIRGL_OBJS[@]}"
        printf '%s\n' "${VIRGL_PATCH_SIG}" > "${DEPS_DIR}/lib/.virgl-patches.sig"
        mkdir -p "${DEPS_DIR}/include/virgl"
        cp -f "${VIRGL_SRC}/src/virglrenderer.h" "${DEPS_DIR}/include/virgl/virglrenderer.h"
    fi

    cat > "${DEPS_DIR}/lib/pkgconfig/virglrenderer.pc" <<EOF
prefix=${DEPS_DIR}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: virglrenderer
Description: Droid-VM virglrenderer (drm2kgsl Adreno 830 + Venus) static library
Version: 1.0.1
Cflags: -I\${includedir}/virgl
Libs: -L\${libdir} -lvirglrenderer -lepoxy -ldrm_shim -llog -ldl -lm
EOF
    export CROSVM_USE_SYSTEM_VIRGLRENDERER=1
    export CROSVM_USE_SYSTEM_MINIGBM=1
fi

# 3. Build droidvm-shim bare-metal Gunyah boot shim from source
SHIM_OUT="${CROSVM_SRC}/hypervisor/src/gunyah/shim.bin"
if [ ! -f "${SHIM_OUT}" ] || [ "${CLEAN}" = "1" ]; then
    echo "==> Building droidvm-shim (aarch64-unknown-none-softfloat) from source..."
    (
        cd "${CROSVM_SRC}/droidvm-shim"
        RUSTUP_TOOLCHAIN="${RUST_VERSION}" \
        CARGO_TARGET_DIR="${TARGET_DIR}/shim" \
        cargo build --release --bin droidvm-shim --target aarch64-unknown-none-softfloat
    )
    "${TOOLCHAIN_BIN}/llvm-objcopy" -O binary \
        "${TARGET_DIR}/shim/aarch64-unknown-none-softfloat/release/droidvm-shim" \
        "${SHIM_OUT}"
    ls -lh "${SHIM_OUT}"
fi

# 4. Build Droid-VM/crosvm for aarch64-linux-android
echo "==> Building Droid-VM/crosvm (${CROSVM_COMMIT:0:12}) for ${TARGET_TRIPLE}..."
echo "    features: ${FEATURES}"

for p in "${SCRIPT_DIR}/patches"/crosvm-*.patch; do
    [ -f "${p}" ] || continue
    if ! patch -d "${CROSVM_SRC}" -sfRp1 --dry-run < "${p}" >/dev/null 2>&1; then
        echo "==> Applying $(basename "${p}")"
        patch -d "${CROSVM_SRC}" -tNp1 < "${p}"
    fi
done

for p in "${SCRIPT_DIR}/patches"/v4l2r-*.patch; do
    [ -f "${p}" ] || continue
    if ! patch -d "${V4L2R_SRC}" -sfRp1 --dry-run < "${p}" >/dev/null 2>&1; then
        echo "==> Applying $(basename "${p}")"
        patch -d "${V4L2R_SRC}" -tNp1 < "${p}"
    fi
done

LIBCLANG_DIR="$(dirname "$(find /usr/lib -name 'libclang-*.so*' -o -name 'libclang.so*' 2>/dev/null | head -n 1)")"
export LIBCLANG_PATH="${LIBCLANG_DIR}"
export RUSTUP_TOOLCHAIN="${RUST_VERSION}"
export CARGO_TARGET_DIR="${TARGET_DIR}"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="${CC_TARGET}"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS="${EXTRA_LINK_FLAGS}"
export CC_aarch64_linux_android="${CC_TARGET}"
export AR_aarch64_linux_android="${AR_TARGET}"
export RANLIB_aarch64_linux_android="${RANLIB_TARGET}"
export PKG_CONFIG_ALLOW_CROSS=1
export PKG_CONFIG_PATH="${DEPS_DIR}/lib/pkgconfig"
export MINIJAIL_DIR="${MINIJAIL_SRC}"
export MINIJAIL_BINDGEN_TARGET="aarch64-linux-android"
CLANG_RES_DIR="$("${CC_TARGET}" -print-resource-dir)"
mkdir -p "${DEPS_DIR}/v4l2_inc"
cp -f "${NDK_SYSROOT}/usr/include/linux/videodev2.h" "${DEPS_DIR}/v4l2_inc/videodev2.h"
export V4L2R_VIDEODEV2_H_PATH="${DEPS_DIR}/v4l2_inc"
export BINDGEN_EXTRA_CLANG_ARGS="--target=aarch64-linux-android${ANDROID_API} --sysroot=${NDK_SYSROOT} -resource-dir=${CLANG_RES_DIR} -I${DEPS_DIR}/include"

(
    cd "${CROSVM_SRC}"
    cargo build \
        --release \
        --target "${TARGET_TRIPLE}" \
        --no-default-features \
        --features "${FEATURES}" \
        --config "patch.crates-io.v4l2r.path=\"${V4L2R_SRC}/lib\""
)

BIN_SRC="${TARGET_DIR}/${TARGET_TRIPLE}/release/crosvm"
BIN_OUT="${OUT_DIR}/crosvm-android-arm64"
STAMP_OUT="${OUT_DIR}/BUILD-android-arm64.stamp"

cp -f "${BIN_SRC}" "${BIN_OUT}"
"${STRIP_TARGET}" --strip-unneeded "${BIN_OUT}" || true
chmod +x "${BIN_OUT}"

BIN_SHA="$(sha256sum "${BIN_OUT}" | awk '{print $1}')"
{
    echo "built_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "crosvm_url=${CROSVM_URL}"
    echo "crosvm_commit=${CROSVM_COMMIT}"
    echo "minijail_commit=${MINIJAIL_COMMIT}"
    echo "libcap_tag=${LIBCAP_TAG}"
    echo "libcap_commit=${LIBCAP_COMMIT}"
    echo "rust_version=${RUST_VERSION}"
    echo "android_api=${ANDROID_API}"
    echo "features=${FEATURES}"
    echo "bin_file=$(basename "${BIN_OUT}")"
    echo "bin_sha256=${BIN_SHA}"
} > "${STAMP_OUT}"

echo "==> Build complete:"
ls -lh "${BIN_OUT}"
cat "${STAMP_OUT}"
