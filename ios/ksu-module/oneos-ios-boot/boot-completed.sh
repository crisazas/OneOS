#!/system/bin/sh
# Fallback hook for KernelSU late-load (e.g. DFroot jailbreak activation after cold reboot).
# Delegates to service.sh only if service.sh did not already handle this boot/late-load event.
export PATH="/data/adb/ksu/bin:/system/bin:/vendor/bin:/sbin:${PATH}"
MODDIR="${0%/*}"
STAGE="/data/local/tmp/oneos-ios"

# Give service.sh a brief head start if both stages fired back-to-back
sleep 2

# If service.sh already handled a return-to-oneui or already triggered iOS recently, do nothing
NOW="$(date +%s 2>/dev/null || echo 0)"
for tsfile in "${STAGE}/.returned-oneui.ts" "${STAGE}/.boot-handled.ts"; do
    if [ -f "${tsfile}" ]; then
        TS="$(cat "${tsfile}" 2>/dev/null || echo 0)"
        DIFF=$((NOW - TS))
        if [ "${DIFF}" -ge 0 ] && [ "${DIFF}" -lt 60 ] 2>/dev/null; then
            exit 0
        fi
    fi
done

# Skip if run-kms.sh or crosvm is already alive
if ps -A -o ARGS 2>/dev/null | grep -q '/data/local/tmp/oneos-ios/run-kms.sh'; then
    exit 0
fi

exec sh "${MODDIR}/service.sh" boot-completed
