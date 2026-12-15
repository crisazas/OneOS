#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Install or update the OneOS iOS 27 KernelSU boot module (/data/adb/modules/oneos-ios-boot)
# and stage the unified RAM-Plus-agnostic /data/local/tmp/oneos-ios/run-kms.sh runner.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
MOD_SRC="${REPO_ROOT}/ios/ksu-module/oneos-ios-boot"
MOD_DST="/data/adb/modules/oneos-ios-boot"
STAGE="/data/local/tmp/oneos-ios"

ENABLE_AUTO=0
RESET_CONF=0
PUSH_BINS=0

usage() {
    cat <<'EOF'
Usage: ios/scripts/install-ksu-module.sh [options]

Options:
  --enable-auto    Set AUTO_BOOT_IOS=1 after install (default: keep existing or 0)
  --reset-config   Overwrite /data/adb/modules/oneos-ios-boot/settings.conf with defaults
  --push-bins      Also push crosvm/udmabuf/sentinel/wifi-bridge/hw-bridge/droidvm-disk.img (default: skip)
  -h, --help       Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --enable-auto)  ENABLE_AUTO=1; shift ;;
        --reset-config) RESET_CONF=1; shift ;;
        --push-bins)    PUSH_BINS=1; shift ;;
        -h|--help)      usage; exit 0 ;;
        *) echo "ERROR: unknown arg: $1" >&2; usage >&2; exit 2 ;;
    esac
done

echo "==> Checking ADB and root..."
adb shell 'su -c id' | grep -q 'uid=0' || { echo "ERROR: root not active on S25." >&2; exit 1; }

echo "==> Staging unified on-device KMS runner (${STAGE}/run-kms.sh)..."
STAGE_ARGS=(--full --cpus 8 --thermal auto --max-mem 9216 --parcel-mb 512 --coalesce-mb 1024 --host-reserve-mb 1280 --return-mode reboot --stage-only)
[ "${PUSH_BINS}" = "0" ] && STAGE_ARGS=(--no-push "${STAGE_ARGS[@]}")
"${SCRIPT_DIR}/oneos-ios-kms.sh" "${STAGE_ARGS[@]}"

echo "==> Installing KernelSU module to ${MOD_DST}..."
TMP_STAGE="/data/local/tmp/oneos-ios-ksu-stage"
adb shell "rm -rf ${TMP_STAGE} && mkdir -p ${TMP_STAGE}"
for f in module.prop settings.conf service.sh boot-completed.sh action.sh uninstall.sh; do
    adb push "${MOD_SRC}/${f}" "${TMP_STAGE}/${f}" >/dev/null
done

adb shell "su -c '
set -e
mkdir -p ${MOD_DST}
cp ${TMP_STAGE}/module.prop ${MOD_DST}/module.prop
cp ${TMP_STAGE}/service.sh ${MOD_DST}/service.sh
cp ${TMP_STAGE}/boot-completed.sh ${MOD_DST}/boot-completed.sh
cp ${TMP_STAGE}/action.sh ${MOD_DST}/action.sh
cp ${TMP_STAGE}/uninstall.sh ${MOD_DST}/uninstall.sh
if [ \"${RESET_CONF}\" = \"1\" ] || [ ! -f ${MOD_DST}/settings.conf ]; then
    cp ${TMP_STAGE}/settings.conf ${MOD_DST}/settings.conf
fi
if [ \"${ENABLE_AUTO}\" = \"1\" ]; then
    sed -i \"s/^AUTO_BOOT_IOS=.*/AUTO_BOOT_IOS=1/\" ${MOD_DST}/settings.conf
fi
chmod 0644 ${MOD_DST}/module.prop ${MOD_DST}/settings.conf
chmod 0755 ${MOD_DST}/service.sh ${MOD_DST}/boot-completed.sh ${MOD_DST}/action.sh ${MOD_DST}/uninstall.sh
rm -rf ${TMP_STAGE} ${MOD_DST}/disable ${MOD_DST}/remove ${MOD_DST}/boot.stamp ${MOD_DST}/boot.crash
sh -n ${MOD_DST}/service.sh
sh -n ${MOD_DST}/boot-completed.sh
sh -n ${MOD_DST}/action.sh
sh -n ${MOD_DST}/uninstall.sh
sh -n ${STAGE}/run-kms.sh
sync
echo \"==> Installed ${MOD_DST} successfully:\"
ls -la ${MOD_DST}
echo \"==> Active settings.conf:\"
grep -v \"^#\" ${MOD_DST}/settings.conf | grep -v \"^$\"
'"
