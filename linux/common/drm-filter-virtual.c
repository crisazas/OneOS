/* OneOS Linux: tiny LD_PRELOAD shim for Qualcomm qcom,sde-kms DRM/KMS.
 * Qualcomm's msm_drm exposes writeback Virtual-1/Virtual-2 connectors as CONNECTED,
 * which causes KWin 6's unified Atomic Mode Setting commit to fail on enc32/enc64.
 * Marking DRM_MODE_CONNECTOR_VIRTUAL as DRM_MODE_DISCONNECTED lets KWin/wlroots
 * cleanly drive DSI-1 (1080x2340@120Hz) and DP-1 (USB-C) with full atomic KMS. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdint.h>
#include <xf86drmMode.h>

static drmModeConnectorPtr filter_conn(drmModeConnectorPtr c) {
    if (c && c->connector_type == DRM_MODE_CONNECTOR_VIRTUAL) {
        c->connection = DRM_MODE_DISCONNECTED;
        c->count_modes = 0;
    }
    return c;
}

drmModeConnectorPtr drmModeGetConnector(int fd, uint32_t connector_id) {
    static drmModeConnectorPtr (*real_fn)(int, uint32_t);
    if (!real_fn) real_fn = dlsym(RTLD_NEXT, "drmModeGetConnector");
    return filter_conn(real_fn(fd, connector_id));
}

drmModeConnectorPtr drmModeGetConnectorCurrent(int fd, uint32_t connector_id) {
    static drmModeConnectorPtr (*real_fn)(int, uint32_t);
    if (!real_fn) real_fn = dlsym(RTLD_NEXT, "drmModeGetConnectorCurrent");
    return filter_conn(real_fn(fd, connector_id));
}
