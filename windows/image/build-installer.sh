#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Builds a bootable GPT FAT32 Windows 11 ARM64 unattended installer image + empty target qcow2
# directly on Linux (no Windows PC or macOS required) for Samsung Galaxy S25 Gunyah.
#
# Upstream credit: adapted from Droid-VM/win11-arm64-image-builder (pinned in windows/VERSIONS.env).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=../VERSIONS.env
source "${REPO_ROOT}/windows/VERSIONS.env"

SRC_ISO=""
DRIVERS_PATH=""
IMAGE_INDEX="${IMAGE_INDEX:-1}"
USERNAME="${USERNAME:-oneos}"
PASSWORD="${PASSWORD:-oneos}"
DISK_SIZE="${DISK_SIZE:-40G}"
USE_DOCKER=1

usage() {
    cat <<'EOF'
Usage: windows/image/build-installer.sh --iso <win11-arm64.iso> --drivers <drivers.zip|dir> [options]

Options:
  --iso PATH            Official Microsoft Windows 11 ARM64 ISO (required)
  --drivers PATH        Built Gunyah ARM64 drivers zip or directory (required)
  --index N             install.wim edition index (default: 1; use --list-editions to inspect)
  --list-editions       Print editions in install.wim and exit
  --username NAME       Local administrator username (default: oneos)
  --password PASS       Local administrator password (default: oneos)
  --disk-size SIZE      Target qcow2 virtual disk size (default: 40G)
  --no-docker           Run directly on host (requires wimtools, hivexregedit, xorriso, mtools, gdisk)
  -h, --help            Show this help
EOF
}

LIST_ONLY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --iso)           SRC_ISO="${2:-}"; shift 2 ;;
        --drivers)       DRIVERS_PATH="${2:-}"; shift 2 ;;
        --index)         IMAGE_INDEX="${2:-1}"; shift 2 ;;
        --list-editions) LIST_ONLY=1; shift ;;
        --username)      USERNAME="${2:-oneos}"; shift 2 ;;
        --password)      PASSWORD="${2:-oneos}"; shift 2 ;;
        --disk-size)     DISK_SIZE="${2:-40G}"; shift 2 ;;
        --no-docker)     USE_DOCKER=0; shift ;;
        -h|--help)       usage; exit 0 ;;
        *)               echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

[ -n "${SRC_ISO}" ] && [ -f "${SRC_ISO}" ] || { echo "ERROR: valid --iso required" >&2; usage >&2; exit 2; }
SRC_ISO="$(realpath "${SRC_ISO}")"

if [ "${LIST_ONLY}" = "0" ]; then
    [ -n "${DRIVERS_PATH}" ] && [ -e "${DRIVERS_PATH}" ] || { echo "ERROR: valid --drivers zip or directory required" >&2; usage >&2; exit 2; }
    DRIVERS_PATH="$(realpath "${DRIVERS_PATH}")"
fi

if [ "${USE_DOCKER}" = "1" ]; then
    IMAGE="oneos-windows-imgbuilder:bookworm"
    docker build -t "${IMAGE}" -f "${SCRIPT_DIR}/Dockerfile" "${SCRIPT_DIR}"
    D_ARGS=(--no-docker --iso /input/win11.iso --index "${IMAGE_INDEX}" --username "${USERNAME}" --password "${PASSWORD}" --disk-size "${DISK_SIZE}")
    VOLS=(-v "${REPO_ROOT}:/workspace" -v "${SRC_ISO}:/input/win11.iso:ro")
    if [ "${LIST_ONLY}" = "1" ]; then
        D_ARGS+=(--list-editions)
    else
        VOLS+=(-v "${DRIVERS_PATH}:/input/drivers:ro")
        D_ARGS+=(--drivers /input/drivers)
    fi
    exec docker run --rm --privileged \
        -e "HOST_UID=$(id -u)" \
        -e "HOST_GID=$(id -g)" \
        "${VOLS[@]}" \
        -w /workspace \
        "${IMAGE}" \
        bash windows/image/build-installer.sh "${D_ARGS[@]}"
fi

git config --global --add safe.directory '*' 2>/dev/null || true

BUILDER_SRC="${REPO_ROOT}/out/windows/src/win11-arm64-image-builder"
OUT_DIR="${REPO_ROOT}/out/windows/image"
mkdir -p "$(dirname "${BUILDER_SRC}")" "${OUT_DIR}"

if [ ! -d "${BUILDER_SRC}/.git" ]; then
    git clone --depth 1 "${WIN11_BUILDER_URL}" "${BUILDER_SRC}"
fi
ACTUAL_COMMIT="$(git -C "${BUILDER_SRC}" rev-parse HEAD)"
if [ "${ACTUAL_COMMIT}" != "${WIN11_BUILDER_COMMIT}" ]; then
    git -C "${BUILDER_SRC}" fetch --depth 1 origin "${WIN11_BUILDER_COMMIT}"
    git -C "${BUILDER_SRC}" checkout --detach "${WIN11_BUILDER_COMMIT}"
fi

WORK="$(mktemp -d /tmp/oneos-win-img.XXXXXX)"
MNT="${WORK}/mnt"
mkdir -p "${MNT}"
cleanup() {
    umount "${MNT}" 2>/dev/null || true
    rm -rf "${WORK}"
}
trap cleanup EXIT

echo "==> Mounting Windows 11 ARM64 ISO (UDF/ISO-9660)..."
mount -o loop,ro "${SRC_ISO}" "${MNT}"

WIM="${MNT}/sources/install.wim"
[ -f "${WIM}" ] || WIM="${MNT}/sources/install.esd"
[ -f "${WIM}" ] || { echo "ERROR: sources/install.wim not found in ISO" >&2; ls -la "${MNT}" "${MNT}/sources" 2>&1 || true; exit 1; }

if [ "${LIST_ONLY}" = "1" ]; then
    echo "Editions in $(basename "${SRC_ISO}"):"
    wimlib-imagex info "${WIM}" | awk '/^Index:/ {idx=$2} /^Name:/ {sub(/^Name:[[:space:]]*/,""); printf "  [%s] %s\n", idx, $0}'
    exit 0
fi

echo "==> Copying ISO payload into staging directory..."
mkdir -p "${WORK}/iso"
cp -a "${MNT}/." "${WORK}/iso/"
chmod -R u+w "${WORK}/iso"
WIM="${WORK}/iso/sources/$(basename "${WIM}")"

# Resolve drivers zip or folder
DRV_ROOT="${WORK}/drv-root"
mkdir -p "${DRV_ROOT}"
if [ -f "${DRIVERS_PATH}" ]; then
    unzip -q "${DRIVERS_PATH}" -d "${DRV_ROOT}"
else
    cp -a "${DRIVERS_PATH}/." "${DRV_ROOT}/"
fi
if [ -d "${DRV_ROOT}/drivers" ]; then
    DRIVER_DIR="${DRV_ROOT}/drivers"
else
    DRIVER_DIR="${DRV_ROOT}"
fi
DRIVER_CERT=""
for c in "${DRV_ROOT}/OneOS_Win_Test.cer" "${DRV_ROOT}/DroidVM_Test.cer" "${DRV_ROOT}"/*.cer; do
    [ -f "${c}" ] && { DRIVER_CERT="${c}"; break; }
done

ASSETS="${BUILDER_SRC}/macos"

echo "==> [1/4] Patching install media BCD and install.wim BCD-Template (index ${IMAGE_INDEX}) with testsigning..."
BCD_FILE="${WORK}/iso/efi/microsoft/boot/bcd"
[ -f "${BCD_FILE}" ] || BCD_FILE="$(find "${WORK}/iso" -ipath '*/efi/microsoft/boot/bcd' | head -n 1)"
[ -f "${BCD_FILE}" ] || { echo "ERROR: EFI BCD not found in ISO" >&2; exit 1; }
chmod u+w "${BCD_FILE}"
python3 "${ASSETS}/bcd-testsigning.py" "${BCD_FILE}"

wimlib-imagex extract "${WIM}" "${IMAGE_INDEX}" "/Windows/System32/config/BCD-Template" \
    --dest-dir="${WORK}" --no-acls >/dev/null
chmod u+w "${WORK}/BCD-Template"
python3 "${ASSETS}/bcd-testsigning.py" "${WORK}/BCD-Template"
wimlib-imagex update "${WIM}" "${IMAGE_INDEX}" \
    --command="add \"${WORK}/BCD-Template\" /Windows/System32/config/BCD-Template" >/dev/null

echo "==> [2/4] Staging autounattend.xml, Gunyah drivers (rdmapool/viostor/NetKVM/vioinput/viosnd/pvmpower/viofs) and cert..."
mkdir -p "${WORK}/iso/\$WinpeDriver\$" "${WORK}/iso/sources/\$OEM\$/\$1/DroidVM/drivers" "${WORK}/iso/sources/\$OEM\$/\$1/DroidVM/certs"

UA_IMAGE_INDEX="${IMAGE_INDEX}" UA_USERNAME="${USERNAME}" UA_PASSWORD="${PASSWORD}" \
perl -0777 -pe '
  BEGIN { for my $k (qw(UA_USERNAME UA_PASSWORD)) {
    $ENV{$k} =~ s/&/&amp;/g; $ENV{$k} =~ s/</&lt;/g; $ENV{$k} =~ s/>/&gt;/g; $ENV{$k} =~ s/"/&quot;/g; } }
  s/\@\@IMAGE_INDEX\@\@/$ENV{UA_IMAGE_INDEX}/g;
  s/\@\@USERNAME\@\@/$ENV{UA_USERNAME}/g;
  s/\@\@PASSWORD\@\@/$ENV{UA_PASSWORD}/g;
  # Shut down cleanly after WinPE applies the image so we can patch ESP BCD before Phase B
  s{(</UserData>)}{$1\n      <Restart>Shutdown</Restart>}s;
  # Running natively on Gunyah S25: skip sysprep /generalize and install pvmpower devnode instead
  s{<CommandLine>cmd /c %WINDIR%\\System32\\Sysprep\\sysprep\.exe[^<]*</CommandLine>}{<CommandLine>cmd /c if exist C:\\DroidVM\\pvmpower-devnode.ps1 powershell -NoProfile -ExecutionPolicy Bypass -File C:\\DroidVM\\pvmpower-devnode.ps1</CommandLine>}s;
' "${ASSETS}/autounattend.xml" > "${WORK}/iso/autounattend.xml"

# Gunyah WinPE boot-critical drivers are loaded via winpeshl.ini from boot.wim (X:\OneOSDrivers).
# Do NOT populate \$WinpeDriver\$ with duplicate or root-enumerated INFs (pvmpower), which triggers
# Windows 11 24H2/25H2 Setup error 0x80070103 - 0x40031.
rm -rf "${WORK}/iso/\$WinpeDriver\$"

# Inject rdmapool + viostor + vioinput into boot.wim index 2 (RAM WinPE) via winpeshl.ini + drvload
# so WinPE on Gunyah can bind ACPI\RDMA0000 and mount the virtio-blk disks before setup.exe scans media.
BOOT_WIM="${WORK}/iso/sources/boot.wim"
if [ -f "${BOOT_WIM}" ]; then
    echo "==> Injecting Gunyah WinPE drivers (rdmapool/viostor/vioscsi/vioinput) + winpeshl.ini into boot.wim..."
    mkdir -p "${WORK}/bootwim/OneOSDrivers" "${WORK}/bootwim/Windows/System32"
    for d in rdmapool viostor vioscsi vioinput; do
        [ -d "${DRIVER_DIR}/${d}" ] && cp -a "${DRIVER_DIR}/${d}" "${WORK}/bootwim/OneOSDrivers/${d}"
    done
    printf '[LaunchApps]\r\n%%SYSTEMROOT%%\\System32\\cmd.exe, "/c drvload X:\\OneOSDrivers\\rdmapool\\rdmapool.inf & drvload X:\\OneOSDrivers\\viostor\\viostor.inf & drvload X:\\OneOSDrivers\\vioscsi\\vioscsi.inf & drvload X:\\OneOSDrivers\\vioinput\\vioinput.inf & ping -n 4 127.0.0.1 >nul"\r\n%%SYSTEMDRIVE%%\\setup.exe\r\n' \
        > "${WORK}/bootwim/Windows/System32/winpeshl.ini"
    wimlib-imagex update "${BOOT_WIM}" 2 >/dev/null <<WIMCMD
add "${WORK}/bootwim/OneOSDrivers" /OneOSDrivers
add "${WORK}/bootwim/Windows/System32/winpeshl.ini" /Windows/System32/winpeshl.ini
WIMCMD
fi

# All Gunyah drivers for installed OS
for d in NetKVM rdmapool pvmpower vioinput viostor vioscsi viosnd viofs viorng vioserial viosock; do
    if [ -d "${DRIVER_DIR}/${d}" ]; then
        cp -a "${DRIVER_DIR}/${d}" "${WORK}/iso/sources/\$OEM\$/\$1/DroidVM/drivers/${d}"
    fi
done

cp -a "${WORK}/iso/sources/\$OEM\$/\$1/DroidVM/drivers" "${WORK}/iso/droidvm-drivers"
cp -f "${ASSETS}/debloat.ps1" "${ASSETS}/setup-ssh.ps1" "${ASSETS}/setup-ems-sac.ps1" \
    "${WORK}/iso/sources/\$OEM\$/\$1/DroidVM/"
[ -f "${DRV_ROOT}/pvmpower-devnode.ps1" ] && \
    cp -f "${DRV_ROOT}/pvmpower-devnode.ps1" "${WORK}/iso/sources/\$OEM\$/\$1/DroidVM/"
if [ -n "${DRIVER_CERT}" ]; then
    cp -f "${DRIVER_CERT}" "${WORK}/iso/sources/\$OEM\$/\$1/DroidVM/certs/$(basename "${DRIVER_CERT}")"
fi

echo "==> [3/4] Splitting install.wim (< 3800 MiB .swm for FAT32 compatibility)..."
wimlib-imagex split "${WIM}" "${WORK}/iso/sources/install.swm" 3800 >/dev/null
rm -f "${WIM}"

echo "==> [4/4] Building bootable GPT FAT32 installer image + target ${DISK_SIZE} sparse qcow2..."
CONTENT_MB="$(du -sm "${WORK}/iso" | awk '{print $1}')"
PART_MB=$(( CONTENT_MB + 384 ))
DISK_MB=$(( PART_MB + 8 ))

INST_IMG="${OUT_DIR}/win11-arm64-installer.img"
ESP_PART="${WORK}/inst-part.fat32"
rm -f "${INST_IMG}"
truncate -s "${PART_MB}M" "${ESP_PART}"
mkfs.vfat -F 32 -n WIN11ARM64 "${ESP_PART}" >/dev/null
mcopy -s -i "${ESP_PART}" "${WORK}/iso/"* ::/

truncate -s "${DISK_MB}M" "${INST_IMG}"
sgdisk -Z "${INST_IMG}" >/dev/null 2>&1 || true
# Use Microsoft Basic Data (0700) rather than EF00: UEFI boots FAT32 from 0700 cleanly
# AND Windows PE automatically assigns a drive letter instead of hiding the partition.
sgdisk -n 1:2048:0 -t 1:0700 -c 1:WIN11INST "${INST_IMG}" >/dev/null
dd if="${ESP_PART}" of="${INST_IMG}" bs=512 seek=2048 conv=notrunc status=none

SYS_QCOW="${OUT_DIR}/win11-arm64-system.qcow2"
if [ ! -f "${SYS_QCOW}" ]; then
    qemu-img create -f qcow2 "${SYS_QCOW}" "${DISK_SIZE}" >/dev/null
fi

INST_SHA="$(sha256sum "${INST_IMG}" | awk '{print $1}')"
{
    echo "built_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "win11_builder_commit=${WIN11_BUILDER_COMMIT}"
    echo "image_index=${IMAGE_INDEX}"
    echo "username=${USERNAME}"
    echo "installer_img=$(basename "${INST_IMG}")"
    echo "installer_sha256=${INST_SHA}"
    echo "system_qcow2=$(basename "${SYS_QCOW}")"
    echo "disk_size=${DISK_SIZE}"
} > "${OUT_DIR}/BUILD-installer.stamp"

if [ -n "${HOST_UID:-}" ] && [ -n "${HOST_GID:-}" ]; then
    chown -R "${HOST_UID}:${HOST_GID}" "${OUT_DIR}" 2>/dev/null || true
fi

echo "==> Installer & target disk ready:"
ls -lh "${INST_IMG}" "${SYS_QCOW}"
cat "${OUT_DIR}/BUILD-installer.stamp"
