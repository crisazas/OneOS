/* SPDX-License-Identifier: Apache-2.0
 * OneOS Linux: Knox-KDP-safe privilege & FUSE3 broker wire protocol.
 * Shared by oneos-privd (UID 0 daemon) and oneos-privc (non-SUID multi-call client).
 */
#ifndef ONEOS_PRIV_PROTO_H
#define ONEOS_PRIV_PROTO_H

#include <errno.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#define ONEOS_PRIV_MAGIC       0x4F505256u /* "OPRV" */
#define ONEOS_PRIV_DEFAULT_SOCK "/run/oneos-privd.sock"
#define ONEOS_REAL_BINS_DIR    "/run/oneos-real-bins"
#define ONEOS_PRIV_MAX_PAYLOAD (128u * 1024u)
#define ONEOS_PRIV_MAX_FDS     4

enum oneos_priv_op {
    ONEOS_OP_PING        = 0,
    ONEOS_OP_EXEC        = 1,
    ONEOS_OP_FUSE_MOUNT  = 2,
    ONEOS_OP_FUSE_UMOUNT = 3,
};

enum oneos_priv_flags {
    ONEOS_EXEC_KEEP_ENV    = 1u << 0,
    ONEOS_FUSE_LAZY        = 1u << 1,
    ONEOS_FUSE_QUIET       = 1u << 2,
    ONEOS_FUSE_AUTO_UNMOUNT = 1u << 3,
};

struct oneos_priv_req {
    uint32_t magic;
    uint32_t op;
    uint32_t flags;
    uint32_t target_uid;
    uint32_t target_gid;
    uint32_t n_fds;
    uint32_t payload_len;
};

struct oneos_priv_resp {
    uint32_t magic;
    int32_t  exit_code;
    uint32_t err_len;
};

static inline int priv_write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) {
            errno = EPIPE;
            return -1;
        }
        p += (size_t)n;
        len -= (size_t)n;
    }
    return 0;
}

static inline int priv_read_all(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    while (len > 0) {
        ssize_t n = read(fd, p, len);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) {
            errno = ECONNRESET;
            return -1;
        }
        p += (size_t)n;
        len -= (size_t)n;
    }
    return 0;
}

static inline int priv_send_req(int sock, const struct oneos_priv_req *req,
                                const int *fds, size_t n_fds) {
    struct msghdr msg;
    struct iovec iov;
    union {
        char buf[CMSG_SPACE(sizeof(int) * ONEOS_PRIV_MAX_FDS)];
        struct cmsghdr align;
    } cmsg_u;

    memset(&msg, 0, sizeof(msg));
    iov.iov_base = (void *)req;
    iov.iov_len = sizeof(*req);
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;

    if (n_fds > 0) {
        if (n_fds > ONEOS_PRIV_MAX_FDS) {
            errno = EINVAL;
            return -1;
        }
        memset(&cmsg_u, 0, sizeof(cmsg_u));
        msg.msg_control = cmsg_u.buf;
        msg.msg_controllen = CMSG_SPACE(sizeof(int) * n_fds);
        struct cmsghdr *cm = CMSG_FIRSTHDR(&msg);
        cm->cmsg_level = SOL_SOCKET;
        cm->cmsg_type = SCM_RIGHTS;
        cm->cmsg_len = CMSG_LEN(sizeof(int) * n_fds);
        memcpy(CMSG_DATA(cm), fds, sizeof(int) * n_fds);
        msg.msg_controllen = cm->cmsg_len;
    }

    ssize_t n;
    do {
        n = sendmsg(sock, &msg, MSG_NOSIGNAL);
    } while (n < 0 && errno == EINTR);
    return (n == (ssize_t)sizeof(*req)) ? 0 : -1;
}

static inline int priv_recv_req(int sock, struct oneos_priv_req *req,
                                int *fds_out, size_t max_fds, size_t *got_fds) {
    struct msghdr msg;
    struct iovec iov;
    union {
        char buf[CMSG_SPACE(sizeof(int) * ONEOS_PRIV_MAX_FDS)];
        struct cmsghdr align;
    } cmsg_u;

    memset(&msg, 0, sizeof(msg));
    memset(&cmsg_u, 0, sizeof(cmsg_u));
    iov.iov_base = req;
    iov.iov_len = sizeof(*req);
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = cmsg_u.buf;
    msg.msg_controllen = sizeof(cmsg_u.buf);

    ssize_t n;
    do {
        n = recvmsg(sock, &msg, MSG_CMSG_CLOEXEC);
    } while (n < 0 && errno == EINTR);
    if (n != (ssize_t)sizeof(*req)) {
        if (n >= 0) errno = EPROTO;
        return -1;
    }

    size_t nf = 0;
    for (struct cmsghdr *cm = CMSG_FIRSTHDR(&msg); cm; cm = CMSG_NXTHDR(&msg, cm)) {
        if (cm->cmsg_level == SOL_SOCKET && cm->cmsg_type == SCM_RIGHTS) {
            size_t data_len = cm->cmsg_len - CMSG_LEN(0);
            size_t count = data_len / sizeof(int);
            const int *src = (const int *)CMSG_DATA(cm);
            for (size_t i = 0; i < count; i++) {
                if (nf < max_fds) {
                    fds_out[nf++] = src[i];
                } else {
                    close(src[i]);
                }
            }
        }
    }
    if (got_fds) *got_fds = nf;
    return 0;
}

/* Append uint32 + bytes to a growable flat buffer */
static inline int buf_put_u32(uint8_t *buf, size_t cap, size_t *pos, uint32_t v) {
    if (*pos + 4 > cap) return -1;
    memcpy(buf + *pos, &v, 4);
    *pos += 4;
    return 0;
}

static inline int buf_put_str(uint8_t *buf, size_t cap, size_t *pos, const char *s) {
    uint32_t len = s ? (uint32_t)strlen(s) : 0u;
    if (*pos + 4 + (size_t)len + 1 > cap) return -1;
    memcpy(buf + *pos, &len, 4);
    *pos += 4;
    if (len > 0) memcpy(buf + *pos, s, len);
    buf[*pos + len] = '\0';
    *pos += (size_t)len + 1;
    return 0;
}

static inline int buf_get_u32(const uint8_t *buf, size_t len, size_t *pos, uint32_t *out) {
    if (*pos + 4 > len) return -1;
    memcpy(out, buf + *pos, 4);
    *pos += 4;
    return 0;
}

static inline int buf_get_str(const uint8_t *buf, size_t len, size_t *pos, const char **out) {
    uint32_t slen = 0;
    if (buf_get_u32(buf, len, pos, &slen) < 0) return -1;
    if (*pos + (size_t)slen + 1 > len) return -1;
    if (buf[*pos + slen] != '\0') return -1;
    *out = (const char *)(buf + *pos);
    *pos += (size_t)slen + 1;
    return 0;
}

#endif /* ONEOS_PRIV_PROTO_H */
