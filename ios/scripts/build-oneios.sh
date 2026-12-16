#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# End-to-end reproducible builder for OneiOS native-EL1 Gunyah XNU + iOS 27.0.1 (24A446)
# images, VerifiedRoot policies, Adreno 830 Metal/Turnip gpuaddon, ADT/TrustCache, and UEFI boot disk.
#
# No Apple binaries are committed or distributed; Apple IPSW assets are fetched directly from
# Apple's CDN by the device owner at build time under gitignored out/ios/.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=../VERSIONS.env
source "${REPO_ROOT}/ios/VERSIONS.env"

STAGE="all"
JOBS="${JOBS:-$(nproc)}"
IN_DOCKER=0

usage() {
    cat <<'EOF'
Usage: ios/scripts/build-oneios.sh [options]

Options:
  --stage STAGE         Run one stage or full pipeline (default: all):
                          fetch     - Clone pinned OneiOS + iOS SDK, apply Gunyah patches, fetch externals
                          images    - Fetch Apple 24A446 IPSW locally and build os/systemos/app/data.seed + kernel-inputs
                          policies  - Generate local RSA-3072 keys, RootAnchor.c, and VerifiedRoot root-policies.bin
                          kernel    - Build native-EL1 Gunyah XNU (xnu.macho + libDroidVMSourceStorage.a)
                          prelink   - Prelink native-EL1 XNU with 24A446 kexts (NATIVE_VM=1 -> kernel.kc)
                          gpuaddon  - Build NativeAdrenoMetal.bundle (Turnip + metal2vulkan-rt) -> kernel.kc.gpuaddon
                          adt-tc    - Build kernel.kc.adt (/chosen/memory-map/GpuAddon) + multi-TrustCache v2
                          disk      - Pack 320 MiB FAT32 out/ios/efi/droidvm-disk.img (requires UniXNU.efi & DarwinBoot.efi)
                          all       - Run every stage above in order
  --jobs N              Parallel compile jobs (default: nproc)
  -h, --help            Show this help

All compilation runs inside the pinned ios/docker/Dockerfile container (oneos-ios-builder:24.04).
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --stage)      STAGE="${2:-all}"; shift 2 ;;
        --jobs)       JOBS="${2:-$(nproc)}"; shift 2 ;;
        --in-docker)  IN_DOCKER=1; shift ;;
        -h|--help)    usage; exit 0 ;;
        *) echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

case "${STAGE}" in
    all|fetch|images|policies|kernel|prelink|gpuaddon|adt-tc|disk) ;;
    *) echo "ERROR: invalid --stage '${STAGE}'" >&2; usage >&2; exit 2 ;;
esac

IMAGE="${ONEOS_IOS_DOCKER_IMAGE:-oneos-ios-builder:24.04}"
ONEIOS_DIR="${REPO_ROOT}/out/ios/src/OneiOS"
SDK_ROOT="${REPO_ROOT}/out/ios/sdk"
EFI_DIR="${REPO_ROOT}/out/ios/efi"
BUILD_ID="${IOS_BUILD:-24A446}"
OS_PROFILE="${IOS_PROFILE:-ios-27.0.1-24A446}"
IMG_PROFILE="profiles/ios-27.0.1-iPhone18,2.toml"
ROOT_VOL_UUID="BBA627F7-F5DC-47E9-BD09-F4186021465B"

if [ "${IN_DOCKER}" = "0" ]; then
    mkdir -p "${ONEIOS_DIR}" "${SDK_ROOT}" "${EFI_DIR}" "${REPO_ROOT}/out/ios/verified-root" "${REPO_ROOT}/out/ios/cargo-home"
    echo "==> Ensuring builder image ${IMAGE}..."
    docker build -t "${IMAGE}" -f "${REPO_ROOT}/ios/docker/Dockerfile" "${REPO_ROOT}/ios/docker"
    # Run as root inside ephemeral container so /usr/bin/{xcrun,plutil,codesign,csh} shims for XNU
    # can be installed cleanly without bubblewrap, then chown outputs back to host UID:GID on exit.
    HOST_UID="$(id -u)"
    HOST_GID="$(id -g)"
    exec docker run --rm \
        -e HOST_UID="${HOST_UID}" \
        -e HOST_GID="${HOST_GID}" \
        -e JOBS="${JOBS}" \
        -e ONEOS_REPO=/repo \
        -e ONEOS_WORK=/work \
        -v "${REPO_ROOT}:/repo" \
        -v "${ONEIOS_DIR}:/work" \
        -v "${SDK_ROOT}:/sdk" \
        -w /work \
        "${IMAGE}" \
        bash /repo/ios/scripts/build-oneios.sh --in-docker --stage "${STAGE}" --jobs "${JOBS}"
fi

# --- Inside container: /repo = OneOS repo root, /work = out/ios/src/OneiOS, /sdk = out/ios/sdk ---
REPO="/repo"
WORK="/work"
EFI="${REPO}/out/ios/efi"
SDK_DIR="/sdk/repo/iPhoneOS27.0.sdk"
git config --global --add safe.directory '*'

fix_perms() {
    if [ -n "${HOST_UID:-}" ] && [ -n "${HOST_GID:-}" ]; then
        chown -R "${HOST_UID}:${HOST_GID}" "${REPO}/out/ios/efi" "${REPO}/out/ios/verified-root" 2>/dev/null || true
    fi
}
trap fix_perms EXIT

ensure_oneios_tool() {
    local bin="${WORK}/tools/oneios-tool/target/release/oneios-tool"
    if [ ! -x "${bin}" ]; then
        echo "==> Building oneios-tool..."
        (cd "${WORK}/tools/oneios-tool" && cargo build --release)
    fi
    export ONEIOS_TOOL="${bin}"
}

install_xnu_usrbin_shims() {
    local usrbin="${WORK}/out/toolchain/unixnu/usrbin"
    if [ -d "${usrbin}" ]; then
        for shim in xcrun plutil codesign csh; do
            if [ -x "${usrbin}/${shim}" ] && [ ! -x "/usr/bin/${shim}" ]; then
                install -m 0755 "${usrbin}/${shim}" "/usr/bin/${shim}"
            fi
        done
        [ -e /bin/csh ] || ln -sf /usr/bin/csh /bin/csh
    fi
}

stage_fetch() {
    echo "==> [1/8 fetch] Cloning pinned OneiOS (${ONEIOS_COMMIT:0:12}) & applying Gunyah patches..."
    if [ ! -d "${WORK}/.git" ]; then
        rm -rf "${WORK:?}"/* "${WORK:?}"/.[!.]* 2>/dev/null || true
        git clone --depth 1 --branch "${ONEIOS_BRANCH}" "${ONEIOS_URL}" "${WORK}"
    fi
    if [ "$(git -C "${WORK}" rev-parse HEAD)" != "${ONEIOS_COMMIT}" ]; then
        git -C "${WORK}" fetch --depth 1 origin "${ONEIOS_COMMIT}"
        git -C "${WORK}" checkout -f --detach "${ONEIOS_COMMIT}"
    fi
    # Reset tracked files and copy/apply all Gunyah patches idempotently
    git -C "${WORK}" checkout -- .
    cp -f "${REPO}/ios/patches/oneios"/oneos-gunyah-*.patch "${WORK}/kernel/device/patches/xnu-12377/"
    mkdir -p "${WORK}/kernel/patches/armcpu"
    rm -f "${WORK}/kernel/patches/armcpu"/*.patch
    cp -f "${REPO}/ios/patches/droid-vm-unixnu"/*.patch "${WORK}/kernel/patches/armcpu/" 2>/dev/null || true
    for p in "${REPO}/ios/patches/oneios"/0*.patch; do
        [ -f "${p}" ] || continue
        echo "    applying $(basename "${p}")"
        patch -d "${WORK}" -tNp1 < "${p}"
    done
    (cd "${WORK}" && bash kernel/fetch.sh)
    if [ -d "${WORK}/external/UniXNU-droidvm/.git" ]; then
        git -C "${WORK}/external/UniXNU-droidvm" checkout -- .
        for p in "${REPO}/ios/patches/unixnu-droidvm"/*.patch; do
            [ -f "${p}" ] || continue
            echo "    applying unixnu-droidvm/$(basename "${p}")"
            patch -d "${WORK}/external/UniXNU-droidvm" -tNp1 < "${p}"
        done
    fi
    ensure_oneios_tool

    echo "==> [1/8 fetch] Fetching pinned iOS SDK headers (${IOS_SDK_COMMIT:0:12})..."
    if [ ! -d "/sdk/repo/.git" ]; then
        git clone --depth 1 "${IOS_SDK_URL}" /sdk/repo
    fi
    if [ "$(git -C /sdk/repo rev-parse HEAD)" != "${IOS_SDK_COMMIT}" ]; then
        git -C /sdk/repo fetch --depth 1 origin "${IOS_SDK_COMMIT}"
        git -C /sdk/repo checkout -f --detach "${IOS_SDK_COMMIT}"
    fi
    if [ -d "${SDK_DIR}" ] && [ ! -e "/sdk/iPhoneOS27.0.sdk" ]; then
        ln -sfn "${SDK_DIR}" /sdk/iPhoneOS27.0.sdk
    fi
}

stage_images() {
    echo "==> [2/8 images] Fetching 24A446 Apple IPSW inputs & building Gunyah APFS images..."
    ensure_oneios_tool
    mkdir -p "${WORK}/inputs/${BUILD_ID}" "${WORK}/out/image-gunyah/${BUILD_ID}"
    (
        cd "${WORK}"
        bash scripts/image/kernel-inputs.sh "${IMG_PROFILE}"
        "${ONEIOS_TOOL}" build image "${IMG_PROFILE}" \
            --repo "${WORK}" \
            --indir "${WORK}/inputs/${BUILD_ID}" \
            --out "${WORK}/out/image-gunyah/${BUILD_ID}" \
            --vm-backend gunyah
    )
}

stage_policies() {
    echo "==> [3/8 policies] Generating local RSA-3072 owner keys & VerifiedRoot policies..."
    python3 "${REPO}/ios/scripts/build-root-policies.py"
}

stage_kernel() {
    echo "==> [4/8 kernel] Building Native-EL1 Gunyah XNU (${OS_PROFILE}, jobs=${JOBS})..."
    ensure_oneios_tool
    (
        cd "${WORK}"
        # Ensure all OneiOS + Gunyah + ArmCpu + UniXNU-droidvm patches are applied cleanly on repeat builds
        git -C "${WORK}" checkout -- .
        cp -f "${REPO}/ios/patches/oneios"/oneos-gunyah-*.patch "${WORK}/kernel/device/patches/xnu-12377/"
        mkdir -p "${WORK}/kernel/patches/armcpu"
        rm -f "${WORK}/kernel/patches/armcpu"/*.patch
        cp -f "${REPO}/ios/patches/droid-vm-unixnu"/*.patch "${WORK}/kernel/patches/armcpu/" 2>/dev/null || true
        for p in "${REPO}/ios/patches/oneios"/0*.patch; do
            [ -f "${p}" ] || continue
            if ! patch -d "${WORK}" -sfRp1 --dry-run < "${p}" >/dev/null 2>&1; then
                echo "    applying $(basename "${p}")"
                patch -d "${WORK}" -tNp1 < "${p}"
            fi
        done
        # Reset Droid-VM-UniXNU so OneiOS stage_sources patches apply cleanly on repeat builds
        if [ -d "${WORK}/external/Droid-VM-UniXNU/.git" ]; then
            git -C "${WORK}/external/Droid-VM-UniXNU" checkout -- .
        fi
        if [ -d "${WORK}/external/UniXNU-droidvm/.git" ]; then
            for p in "${REPO}/ios/patches/unixnu-droidvm"/*.patch; do
                [ -f "${p}" ] || continue
                if ! patch -d "${WORK}/external/UniXNU-droidvm" -sfRp1 --dry-run < "${p}" >/dev/null 2>&1; then
                    echo "    applying unixnu-droidvm/$(basename "${p}")"
                    patch -d "${WORK}/external/UniXNU-droidvm" -tNp1 < "${p}"
                fi
            done
        fi
        # Prepare toolchain first so /usr/bin shims exist inside the container
        bash kernel/linux/setup-toolchain.sh
        bash kernel/linux/unixnu-layout.sh
        install_xnu_usrbin_shims
        ONEIOS_OS_PROFILE="${OS_PROFILE}" \
        JOBS="${JOBS}" \
        bash kernel/build-native-vm.sh
    )
}

stage_prelink() {
    echo "==> [5/8 prelink] Prelinking Native-EL1 XNU + 24A446 kexts (NATIVE_VM=1)..."
    ensure_oneios_tool
    local xnu_macho="${WORK}/out/kernel-native-vm/current/xnu.macho"
    [ -f "${xnu_macho}" ] || { echo "ERROR: missing ${xnu_macho}; run --stage kernel first" >&2; exit 1; }
    (
        cd "${WORK}"
        NATIVE_VM=1 \
        BUILD="${BUILD_ID}" \
        KERNEL="${xnu_macho}" \
        OUT="${WORK}/out/kernel-native-vm/${BUILD_ID}" \
        bash kernel/prelink/build.sh
        chmod 644 "${WORK}/out/kernel-native-vm/${BUILD_ID}/kernel.kc"
    )
}

stage_gpuaddon() {
    echo "==> [6/8 gpuaddon] Building NativeAdrenoMetal.bundle (Turnip + metal2vulkan-rt)..."
    ensure_oneios_tool
    [ -d "/sdk/iPhoneOS27.0.sdk" ] || ln -sfn "${SDK_DIR}" /sdk/iPhoneOS27.0.sdk
    export IOS_SDK="/sdk/iPhoneOS27.0.sdk"
    (
        cd "${WORK}"
        if [ ! -d "${WORK}/out/ios27-tbd" ]; then
            echo "    extracting dyld_shared_cache & generating .tbd stubs from systemos.img..."
            "${ONEIOS_TOOL}" ios tbds \
                --image "${WORK}/out/image-gunyah/${BUILD_ID}/systemos.img" \
                --out "${WORK}/out/ios27-tbd"
        fi
        "${ONEIOS_TOOL}" build guest metal \
            --build "${BUILD_ID}" \
            --out "${WORK}/out/userland-rt"
    )
    cp -f "${WORK}/out/userland-rt/NativeAdrenoMetal.gpuaddon" "${EFI}/kernel.kc.gpuaddon"
    ls -lh "${EFI}/kernel.kc.gpuaddon"
}

stage_adt_tc() {
    echo "==> [7/8 adt-tc] Building kernel.kc.adt + merged multi-TrustCache v2..."
    ensure_oneios_tool
    local dt_bin="${WORK}/out/kernel-inputs/${BUILD_ID}/devicetree.bin"
    local trust_dir="${WORK}/out/image-gunyah/${BUILD_ID}/trust"
    local cdhashes="${WORK}/out/userland-rt/NativeAdrenoMetal.gpuaddon.cdhashes"
    [ -f "${dt_bin}" ] || { echo "ERROR: missing ${dt_bin}; run --stage images first" >&2; exit 1; }

    python3 "${WORK}/external/UniXNU-droidvm/scripts/make-droidvm-adt.py" \
        --fdt "${WORK}/external/UniXNU-droidvm/package/crosvm-gunyah.dtb" \
        --dram-base 0x80000000 \
        --dram-size 0x100000000 \
        --owned-memory-size 0x18000000 \
        --panic-region top \
        --dynamic \
        --reclaim-memory \
        --boot-video-mib 32 \
        --kernel-ctrr-to-be-enabled 0 \
        --chip-id 0x8150 \
        --unique-chip-id 0x1122334455667788 \
        --root-match-volume-uuid "${ROOT_VOL_UUID}" \
        --root-policies \
        --trust-cache \
        --ipad-identity \
        --identity-tree "${dt_bin}" \
        --text-fixup "dyld_shared_cache_arm64e.01,40b17a8,49008052,69008052" \
        --text-fixup "dyld_shared_cache_arm64e.01,40b17bc,280080520895889a,680080521f2003d5" \
        --output "${EFI}/kernel.kc.adt"

    for n in static system app; do
        "${ONEIOS_TOOL}" image im4p "${trust_dir}/${n}.trustcache" "${EFI}/${n}.raw.tc"
    done

    local tc_args=(
        --adt "${EFI}/kernel.kc.adt"
        --artwork-subtype 2556
        --display-scale 3
        --corner-radius 28
        --memory-class 8
        --product-id 4f2b231e0de7fd321395ca8a6a1d67fd435ab76f
        --product-name "iPhone 15 Pro"
        --product-description "iPhone 15 Pro"
        --serial-number "G6T15PRO0001"
        --mlb-serial-number "F1740100123456789"
        --model-number "MTUX3LL/A"
        --region-info "LL/A"
        --regulatory-model-number "A2848"
        --clean-promax-identity
        --tc-out "${EFI}/kernel.kc.trustcache"
        --base-tc "${EFI}/static.raw.tc" "${EFI}/system.raw.tc" "${EFI}/app.raw.tc"
    )
    if [ -f "${cdhashes}" ]; then
        tc_args+=(--cdhashes "${cdhashes}")
    fi
    python3 "${REPO}/ios/scripts/patch-adt-trustcache.py" "${tc_args[@]}"
}

stage_disk() {
    echo "==> [8/8 disk] Packing 320 MiB FAT32 UEFI boot disk (droidvm-disk.img)..."
    bash "${REPO}/ios/scripts/build-efi-disk.sh"
}

case "${STAGE}" in
    all)
        stage_fetch
        stage_images
        stage_policies
        stage_kernel
        stage_prelink
        stage_gpuaddon
        stage_adt_tc
        stage_disk
        ;;
    fetch)    stage_fetch ;;
    images)   stage_images ;;
    policies) stage_policies ;;
    kernel)   stage_kernel ;;
    prelink)  stage_prelink ;;
    gpuaddon) stage_gpuaddon ;;
    adt-tc)   stage_adt_tc ;;
    disk)     stage_disk ;;
esac
