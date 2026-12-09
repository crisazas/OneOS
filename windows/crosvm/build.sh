#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Reproducible source build of Droid-VM/crosvm (Gunyah + PCIe ECAM) for aarch64-linux-android.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=../VERSIONS.env
source "${REPO_ROOT}/windows/VERSIONS.env"

USE_DOCKER=0
CLEAN=0
FEATURES="${CROSVM_FEATURES:-gunyah,qcow,net,audio,audio_aaudio,balloon,config-file,usb,android-sparse,default-no-sandbox}"

usage() {
    cat <<'EOF'
Usage: windows/crosvm/build.sh [options]

Options:
  --docker              Run build inside pinned windows/docker/Dockerfile container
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

NDK_DIR="$(find_ndk || true)"
if [ -z "${NDK_DIR}" ]; then
    echo "ERROR: Android NDK not found. Set ANDROID_NDK_HOME (e.g. ~/Android/Sdk/ndk/28.2.13676358)." >&2
    exit 1
fi

if [ "${USE_DOCKER}" = "1" ]; then
    IMAGE="oneos-windows-build:24.04"
    docker build -t "${IMAGE}" -f "${REPO_ROOT}/windows/docker/Dockerfile" "${REPO_ROOT}/windows/docker"
    EXTRA_ARGS=(--features "${FEATURES}")
    [ "${CLEAN}" = "1" ] && EXTRA_ARGS+=(--clean)
    exec docker run --rm \
        -u "$(id -u):$(id -g)" \
        -e ANDROID_NDK_HOME=/opt/android-ndk \
        -e CARGO_HOME=/workspace/out/windows/cargo-home \
        -v "${REPO_ROOT}:/workspace" \
        -v "${NDK_DIR}:/opt/android-ndk:ro" \
        -w /workspace \
        "${IMAGE}" \
        bash windows/crosvm/build.sh "${EXTRA_ARGS[@]}"
fi

SRC_ROOT="${REPO_ROOT}/out/windows/src"
CROSVM_SRC="${SRC_ROOT}/crosvm"
MINIJAIL_SRC="${SRC_ROOT}/minijail"
LIBCAP_SRC="${SRC_ROOT}/libcap"
DEPS_DIR="${REPO_ROOT}/out/windows/crosvm-deps-android-arm64"
TARGET_DIR="${REPO_ROOT}/out/windows/crosvm-target"
OUT_DIR="${REPO_ROOT}/out/windows/crosvm"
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
        git -C "${dir}" fetch --depth 1 origin "${commit}"
        git -C "${dir}" checkout --detach "${commit}"
        actual="$(git -C "${dir}" rev-parse HEAD)"
    fi
    if [ "${actual}" != "${commit}" ]; then
        echo "ERROR: ${name} commit mismatch: got ${actual}, expected ${commit}" >&2
        exit 1
    fi
}

fetch_pinned "crosvm"   "${CROSVM_URL}"   "${CROSVM_BRANCH}" "${CROSVM_COMMIT}"   "${CROSVM_SRC}"
fetch_pinned "minijail" "${MINIJAIL_URL}" ""                 "${MINIJAIL_COMMIT}" "${MINIJAIL_SRC}"
fetch_pinned "libcap"   "${LIBCAP_URL}"   "${LIBCAP_TAG}"    "${LIBCAP_COMMIT}"   "${LIBCAP_SRC}"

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

LIBCLANG_DIR="$(dirname "$(find /usr/lib -name 'libclang-*.so*' -o -name 'libclang.so*' 2>/dev/null | head -n 1)")"
export LIBCLANG_PATH="${LIBCLANG_DIR}"
export RUSTUP_TOOLCHAIN="${RUST_VERSION}"
export CARGO_TARGET_DIR="${TARGET_DIR}"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="${CC_TARGET}"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS="-C link-arg=-laaudio"
export CC_aarch64_linux_android="${CC_TARGET}"
export AR_aarch64_linux_android="${AR_TARGET}"
export RANLIB_aarch64_linux_android="${RANLIB_TARGET}"
export PKG_CONFIG_ALLOW_CROSS=1
export PKG_CONFIG_PATH="${DEPS_DIR}/lib/pkgconfig"
export MINIJAIL_DIR="${MINIJAIL_SRC}"
export MINIJAIL_BINDGEN_TARGET="aarch64-linux-android"
export BINDGEN_EXTRA_CLANG_ARGS="--target=aarch64-linux-android${ANDROID_API} --sysroot=${NDK_SYSROOT} -I${DEPS_DIR}/include"

(
    cd "${CROSVM_SRC}"
    cargo build \
        --release \
        --target "${TARGET_TRIPLE}" \
        --no-default-features \
        --features "${FEATURES}"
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
