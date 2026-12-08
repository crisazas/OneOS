#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# OneOS Linux: validates device.env profiles (required keys, enums, numeric ranges, staged script syntax).
# Usage:
#   sh linux/common/check-device.sh devices/s25/device.env
#   sh linux/common/check-device.sh --all
set -eu

ROOT=$(cd "$(dirname "$0")/../.." && pwd)

is_uint() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

is_pos_int() {
    is_uint "${1:-}" && [ "${1:-0}" -gt 0 ]
}

is_decimal() {
    case "${1:-}" in
        ''|.|*[!0-9.]*|*.*.*) return 1 ;;
        *) return 0 ;;
    esac
}

validate_one() {
    env_file=$1
    [ -f "$env_file" ] || { echo "FAIL: missing $env_file" >&2; return 1; }
    dev_dir=$(dirname "$env_file")
    dir_id=$(basename "$dev_dir")

    # Validate in an isolated subshell so sourcing device.env never leaks variables
    # shellcheck disable=SC2154
    (
        set -eu
        # Clear any inherited variables that device.env is expected to set
        unset DEVICE_ID DEVICE_NAME DEVICE_MODEL SOC_FAMILY \
              DISPLAY_BACKEND DISPLAY_DRM_DEV DISPLAY_DRM_OUTPUT \
              DISPLAY_WIDTH DISPLAY_HEIGHT DISPLAY_HZ DISPLAY_ROTATION \
              DISPLAY_SCALE_PLASMA DISPLAY_SCALE_OMARCHY DISPLAY_SCALE_COSMIC \
              GPU_BACKEND GPU_KGSL_DEV GPU_VK_ICD GPU_EGL_LIB GPU_GLESV2_LIB \
              HAS_PEN THERMAL_CAP_C THERMAL_STEP_FREQ

        sh -n "$env_file"
        # shellcheck disable=SC1090
        . "$env_file"

        err=0
        fail() { echo "FAIL [$env_file]: $*" >&2; err=1; }

        for k in DEVICE_ID DEVICE_NAME DEVICE_MODEL SOC_FAMILY DISPLAY_BACKEND DISPLAY_WIDTH DISPLAY_HEIGHT DISPLAY_HZ GPU_BACKEND; do
            eval "val=\${$k:-}"
            [ -n "$val" ] || fail "missing required key: $k"
        done

        if [ -n "${DEVICE_ID:-}" ] && [ "$DEVICE_ID" != "$dir_id" ]; then
            fail "DEVICE_ID ($DEVICE_ID) does not match directory name ($dir_id)"
        fi

        case "${DISPLAY_BACKEND:-}" in
            drm|wlhost) ;;
            *) fail "invalid DISPLAY_BACKEND='${DISPLAY_BACKEND:-}' (expected drm|wlhost)" ;;
        esac

        case "${GPU_BACKEND:-}" in
            turnip|hybris|hybris-mali|hybris-adreno|zink|sw) ;;
            *) fail "invalid GPU_BACKEND='${GPU_BACKEND:-}' (expected turnip|hybris|hybris-mali|hybris-adreno|zink|sw)" ;;
        esac

        is_pos_int "${DISPLAY_WIDTH:-}"  || fail "DISPLAY_WIDTH must be a positive integer (got '${DISPLAY_WIDTH:-}')"
        is_pos_int "${DISPLAY_HEIGHT:-}" || fail "DISPLAY_HEIGHT must be a positive integer (got '${DISPLAY_HEIGHT:-}')"
        is_pos_int "${DISPLAY_HZ:-}"     || fail "DISPLAY_HZ must be a positive integer (got '${DISPLAY_HZ:-}')"

        if [ -n "${DISPLAY_ROTATION:-}" ]; then
            case "$DISPLAY_ROTATION" in
                0|1|2|3) ;;
                *) fail "DISPLAY_ROTATION must be 0..3 (got '$DISPLAY_ROTATION')" ;;
            esac
        fi

        if [ -n "${HAS_PEN:-}" ]; then
            case "$HAS_PEN" in
                0|1) ;;
                *) fail "HAS_PEN must be 0 or 1 (got '$HAS_PEN')" ;;
            esac
        fi

        for sk in DISPLAY_SCALE_PLASMA DISPLAY_SCALE_OMARCHY DISPLAY_SCALE_COSMIC; do
            eval "sv=\${$sk:-}"
            [ -z "$sv" ] || is_decimal "$sv" || fail "$sk must be numeric (got '$sv')"
        done

        if [ -n "${THERMAL_CAP_C:-}" ]; then
            is_uint "$THERMAL_CAP_C" || fail "THERMAL_CAP_C must be an integer >= 0 (got '$THERMAL_CAP_C')"
        fi
        if [ -n "${THERMAL_STEP_FREQ:-}" ]; then
            is_pos_int "$THERMAL_STEP_FREQ" || fail "THERMAL_STEP_FREQ must be a positive integer (got '$THERMAL_STEP_FREQ')"
        fi

        if [ "${DISPLAY_BACKEND:-}" = drm ]; then
            [ -n "${DISPLAY_DRM_DEV:-}" ]    || fail "DISPLAY_BACKEND=drm requires DISPLAY_DRM_DEV"
            [ -n "${DISPLAY_DRM_OUTPUT:-}" ] || fail "DISPLAY_BACKEND=drm requires DISPLAY_DRM_OUTPUT"
        fi

        if [ "${GPU_BACKEND:-}" = turnip ]; then
            [ -n "${GPU_KGSL_DEV:-}" ] || fail "GPU_BACKEND=turnip requires GPU_KGSL_DEV"
            [ -n "${GPU_VK_ICD:-}" ]   || fail "GPU_BACKEND=turnip requires GPU_VK_ICD"
        fi

        # Validate syntax of any shell scripts staged under this device profile
        for s in "$dev_dir"/*/stage/*; do
            [ -f "$s" ] || continue
            shebang=$(head -n 1 "$s" 2>/dev/null || true)
            case "$shebang" in
                '#!/bin/sh'*|'#!/system/bin/sh'*|'#!/usr/bin/env sh'*)
                    sh -n "$s" || fail "syntax error in $s" ;;
            esac
        done

        [ "$err" -eq 0 ] || exit 1
        echo "OK: $env_file (${DEVICE_ID}: ${DISPLAY_BACKEND}, ${GPU_BACKEND}, ${DISPLAY_WIDTH}x${DISPLAY_HEIGHT}@${DISPLAY_HZ})"
    )
}

if [ $# -eq 0 ] || [ "${1:-}" = "--all" ]; then
    rc=0
    found=0
    for f in "$ROOT"/devices/*/device.env; do
        [ -f "$f" ] || continue
        found=1
        validate_one "$f" || rc=1
    done
    [ "$found" -eq 1 ] || { echo "FAIL: no devices/*/device.env found" >&2; exit 1; }
    exit "$rc"
fi

rc=0
for arg in "$@"; do
    validate_one "$arg" || rc=1
done
exit "$rc"
