/* SPDX-License-Identifier: Apache-2.0
 * OneOS Linux: Knox-KDP-safe root privilege & FUSE3 mount broker (oneos-privd).
 *
 * Runs as UID 0 inside the guest chroot (started by session-inner.sh before dropping
 * to the desktop user) and serves non-SUID clients (sudo, pkexec, passwd, fusermount3,
 * fusermount) over a root:desktop 0660 Unix domain socket with SO_PEERCRED verification.
 * Because the broker is already UID 0, zero SUID/SGID exec transitions occur and
 * Samsung Knox KDP (CONFIG_KDP_CRED) never triggers a WPON hypervisor panic.
 */
#define _GNU_SOURCE
#include "oneos-priv-proto.h"

#include <ctype.h>
#include <fcntl.h>
#include <grp.h>
#include <limits.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>

static volatile sig_atomic_t g_stop = 0;
static uid_t g_allowed_uid = 12000;
static gid_t g_allowed_gid = 12000;

static void on_term(int s) { (void)s; g_stop = 1; }

static void dlog(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "oneos-privd: ");
    vfprintf(stderr, fmt, ap);
    fprintf(stderr, "\n");
    fflush(stderr);
    va_end(ap);
}

static void send_resp(int cfd, int32_t exit_code, const char *err_fmt, ...) {
    char msg[512];
    msg[0] = '\0';
    if (err_fmt && err_fmt[0]) {
        va_list ap;
        va_start(ap, err_fmt);
        vsnprintf(msg, sizeof(msg), err_fmt, ap);
        va_end(ap);
    }
    struct oneos_priv_resp resp;
    resp.magic = ONEOS_PRIV_MAGIC;
    resp.exit_code = exit_code;
    resp.err_len = (uint32_t)strlen(msg);
    (void)priv_write_all(cfd, &resp, sizeof(resp));
    if (resp.err_len > 0)
        (void)priv_write_all(cfd, msg, resp.err_len);
}

/* Upstream libfuse wire format: 1-byte dummy payload + SCM_RIGHTS carrying fuse_fd */
static int fuse_send_fd(int commfd, int fuse_fd) {
    char dummy = 0;
    struct iovec iov = { .iov_base = &dummy, .iov_len = 1 };
    union {
        char buf[CMSG_SPACE(sizeof(int))];
        struct cmsghdr align;
    } u;
    memset(&u, 0, sizeof(u));
    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = u.buf;
    msg.msg_controllen = sizeof(u.buf);
    struct cmsghdr *cm = CMSG_FIRSTHDR(&msg);
    cm->cmsg_level = SOL_SOCKET;
    cm->cmsg_type = SCM_RIGHTS;
    cm->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(cm), &fuse_fd, sizeof(int));
    msg.msg_controllen = cm->cmsg_len;
    ssize_t n;
    do {
        n = sendmsg(commfd, &msg, MSG_NOSIGNAL);
    } while (n < 0 && errno == EINTR);
    return (n == 1) ? 0 : -1;
}

static bool is_safe_preserved_env(const char *kv) {
    static const char *const prefixes[] = {
        "TERM=", "COLORTERM=", "LANG=", "LC_", "TZ=",
        "DISPLAY=", "WAYLAND_DISPLAY=", "XDG_RUNTIME_DIR=",
        "XDG_SESSION_TYPE=", "XDG_CURRENT_DESKTOP=", "XDG_SESSION_DESKTOP=",
        "XDG_DATA_DIRS=", "XDG_CONFIG_DIRS=",
        "DBUS_SESSION_BUS_ADDRESS=", "DBUS_SYSTEM_BUS_ADDRESS=",
        "QT_", "QSG_", "PLASMA_", "KDE_", "GDK_", "GTK_",
        "VK_DRIVER_FILES=", "MESA_", "GALLIUM_DRIVER=", "TU_DEBUG=",
        "GBM_", "HYBRIS_", "LIBEGL=", "LIBGLESV2=", "__EGL_", "__GLX_",
        "EDITOR=", "VISUAL=", "PAGER=", "TMPDIR=",
        "http_proxy=", "https_proxy=", "no_proxy=",
        "HTTP_PROXY=", "HTTPS_PROXY=", "NO_PROXY=",
        NULL
    };
    for (size_t i = 0; prefixes[i]; i++) {
        if (strncmp(kv, prefixes[i], strlen(prefixes[i])) == 0)
            return true;
    }
    return false;
}

static const char *resolve_real_bin_if_wrapped(const char *cmd, char *out, size_t out_sz) {
    if (!cmd || !cmd[0]) return cmd;
    const char *base = strrchr(cmd, '/');
    base = base ? base + 1 : cmd;
    if (strcmp(base, "passwd") == 0 || strcmp(base, "fusermount3") == 0 || strcmp(base, "fusermount") == 0) {
        snprintf(out, out_sz, "%s/%s", ONEOS_REAL_BINS_DIR, base);
        if (access(out, X_OK) == 0) return out;
    }
    return cmd;
}

static void handle_exec(int cfd, const struct ucred *cred, const struct oneos_priv_req *req,
                        const uint8_t *payload, size_t plen, int *fds, size_t nfds) {
    if (nfds < 3) {
        send_resp(cfd, -EINVAL, "missing stdio file descriptors");
        return;
    }

    size_t pos = 0;
    const char *cwd = NULL;
    uint32_t argc = 0, envc = 0;
    if (buf_get_str(payload, plen, &pos, &cwd) < 0 ||
        buf_get_u32(payload, plen, &pos, &argc) < 0 ||
        argc == 0 || argc > 1024) {
        send_resp(cfd, -EINVAL, "malformed exec argv");
        return;
    }

    char **argv = calloc((size_t)argc + 1, sizeof(char *));
    if (!argv) {
        send_resp(cfd, -ENOMEM, "oom");
        return;
    }
    for (uint32_t i = 0; i < argc; i++) {
        const char *s = NULL;
        if (buf_get_str(payload, plen, &pos, &s) < 0) {
            free(argv);
            send_resp(cfd, -EINVAL, "malformed argv entry");
            return;
        }
        argv[i] = (char *)s;
    }
    if (buf_get_u32(payload, plen, &pos, &envc) < 0 || envc > 1024) {
        free(argv);
        send_resp(cfd, -EINVAL, "malformed exec envc");
        return;
    }

    const char **client_env = NULL;
    if (envc > 0) {
        client_env = calloc(envc, sizeof(char *));
        if (!client_env) {
            free(argv);
            send_resp(cfd, -ENOMEM, "oom");
            return;
        }
        for (uint32_t i = 0; i < envc; i++) {
            if (buf_get_str(payload, plen, &pos, &client_env[i]) < 0) {
                free(client_env);
                free(argv);
                send_resp(cfd, -EINVAL, "malformed env entry");
                return;
            }
        }
    }

    uid_t tgt_uid = (req->target_uid == 0xFFFFFFFFu) ? 0 : (uid_t)req->target_uid;
    gid_t tgt_gid = (req->target_gid == 0xFFFFFFFFu) ? 0 : (gid_t)req->target_gid;

    /* Fork worker child (in its own process group so forwarded signals reach the job cleanly) */
    pid_t pid = fork();
    if (pid < 0) {
        int e = errno;
        free(client_env);
        free(argv);
        send_resp(cfd, -e, "fork failed: %s", strerror(e));
        return;
    }

    if (pid == 0) {
        setpgid(0, 0);
        signal(SIGINT, SIG_DFL);
        signal(SIGTERM, SIG_DFL);
        signal(SIGHUP, SIG_DFL);
        signal(SIGPIPE, SIG_DFL);
        signal(SIGCHLD, SIG_DFL);

        /* Safely move received fds onto 0, 1, 2 without clobbering each other */
        int tmp_fds[3] = { -1, -1, -1 };
        for (int i = 0; i < 3; i++) {
            tmp_fds[i] = fcntl(fds[i], F_DUPFD_CLOEXEC, 10);
            if (tmp_fds[i] < 0) _exit(126);
        }
        for (int i = 0; i < 3; i++) {
            if (dup2(tmp_fds[i], i) < 0) _exit(126);
            close(tmp_fds[i]);
        }
        for (size_t i = 0; i < nfds; i++) {
            if (fds[i] > 2) close(fds[i]);
        }
        if (cfd > 2) close(cfd);

        if (cwd && cwd[0]) {
            if (chdir(cwd) != 0) {
                if (chdir("/") != 0) _exit(126);
            }
        }

        /* Build clean environment */
        bool keep_all = (req->flags & ONEOS_EXEC_KEEP_ENV) != 0;
        struct passwd *tpw = getpwuid(tgt_uid);
        struct passwd *cpw = getpwuid(cred->uid);
        clearenv();
        setenv("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", 1);
        setenv("HOME", (tpw && tpw->pw_dir && tpw->pw_dir[0]) ? tpw->pw_dir : "/root", 1);
        setenv("USER", (tpw && tpw->pw_name) ? tpw->pw_name : "root", 1);
        setenv("LOGNAME", (tpw && tpw->pw_name) ? tpw->pw_name : "root", 1);
        setenv("SHELL", (tpw && tpw->pw_shell && tpw->pw_shell[0]) ? tpw->pw_shell : "/bin/bash", 1);
        if (cpw && cpw->pw_name) setenv("SUDO_USER", cpw->pw_name, 1);
        char uidbuf[32], gidbuf[32];
        snprintf(uidbuf, sizeof(uidbuf), "%u", (unsigned)cred->uid);
        snprintf(gidbuf, sizeof(gidbuf), "%u", (unsigned)cred->gid);
        setenv("SUDO_UID", uidbuf, 1);
        setenv("SUDO_GID", gidbuf, 1);

        for (uint32_t i = 0; i < envc; i++) {
            const char *kv = client_env[i];
            const char *eq = strchr(kv, '=');
            if (!eq || eq == kv) continue;
            if (!keep_all && !is_safe_preserved_env(kv)) continue;
            char key[128];
            size_t klen = (size_t)(eq - kv);
            if (klen >= sizeof(key)) continue;
            memcpy(key, kv, klen);
            key[klen] = '\0';
            /* Never let caller override PATH unless -E was explicitly requested */
            if (!keep_all && strcmp(key, "PATH") == 0) continue;
            setenv(key, eq + 1, 1);
        }

        /* Only drop privileges if caller explicitly asked for a non-root target user (when running as root) */
        if (geteuid() == 0 && (tgt_uid != 0 || tgt_gid != 0)) {
            if (tpw && tpw->pw_name)
                (void)initgroups(tpw->pw_name, tgt_gid);
            if (setgid(tgt_gid) != 0 || setuid(tgt_uid) != 0)
                _exit(126);
        }

        char real_cmd[PATH_MAX];
        const char *exec_cmd = resolve_real_bin_if_wrapped(argv[0], real_cmd, sizeof(real_cmd));
        execvp(exec_cmd, argv);
        fprintf(stderr, "oneos-privd: exec '%s': %s\n", exec_cmd, strerror(errno));
        _exit(errno == ENOENT ? 127 : 126);
    }

    /* Parent: close stdio fds, relay client signals while waiting for child */
    for (size_t i = 0; i < nfds; i++) close(fds[i]);

    int status = 0;
    bool exited = false;
    while (!exited) {
        pid_t w = waitpid(pid, &status, WNOHANG);
        if (w == pid) {
            exited = true;
            break;
        }
        if (w < 0 && errno != EINTR) {
            exited = true;
            status = 1 << 8;
            break;
        }
        struct pollfd pfd = { .fd = cfd, .events = POLLIN };
        int pr = poll(&pfd, 1, 50);
        if (pr > 0 && (pfd.revents & POLLIN)) {
            uint32_t sig = 0;
            ssize_t r = recv(cfd, &sig, sizeof(sig), MSG_DONTWAIT);
            if (r == (ssize_t)sizeof(sig)) {
                if (sig == SIGINT || sig == SIGTERM || sig == SIGHUP || sig == SIGWINCH) {
                    kill(-pid, (int)sig);
                }
            } else if (r == 0) {
                /* Client vanished: terminate child group cleanly */
                kill(-pid, SIGHUP);
                kill(-pid, SIGTERM);
                break;
            }
        }
    }

    if (!exited) {
        (void)waitpid(pid, &status, 0);
    }

    int32_t code = 1;
    if (WIFEXITED(status)) code = WEXITSTATUS(status);
    else if (WIFSIGNALED(status)) code = 128 + WTERMSIG(status);

    free(client_env);
    free(argv);
    send_resp(cfd, code, NULL);
}

static bool fuse_mount_owned_by(const char *real_mnt, uid_t uid) {
    if (uid == 0) return true;
    FILE *f = fopen("/proc/mounts", "r");
    if (!f) return false;
    char line[2048];
    bool ok = false;
    char uid_tok[48];
    snprintf(uid_tok, sizeof(uid_tok), "user_id=%u", (unsigned)uid);

    while (fgets(line, sizeof(line), f)) {
        char *sp1 = strchr(line, ' ');
        if (!sp1) continue;
        char *mp = sp1 + 1;
        char *sp2 = strchr(mp, ' ');
        if (!sp2) continue;
        *sp2 = '\0';
        char *fstype = sp2 + 1;
        char *sp3 = strchr(fstype, ' ');
        if (!sp3) continue;
        *sp3 = '\0';
        char *mopts = sp3 + 1;
        char *sp4 = strchr(mopts, ' ');
        if (sp4) *sp4 = '\0';

        if (strcmp(mp, real_mnt) != 0) continue;
        if (strcmp(fstype, "fuse") != 0 && strncmp(fstype, "fuse.", 5) != 0) continue;

        /* Match user_id=<uid> in mount options or mountpoint owner */
        if (strstr(mopts, uid_tok) != NULL) {
            ok = true;
            break;
        }
        struct stat st;
        if (stat(real_mnt, &st) == 0 && st.st_uid == uid) {
            ok = true;
            break;
        }
    }
    fclose(f);
    return ok;
}

/* Parse FUSE -o option list into kernel mount() flags, source, fstype, and filtered data opts */
static void parse_fuse_opts(const char *opts, unsigned long *mflags,
                            char *source, size_t source_sz,
                            char *fstype, size_t fstype_sz,
                            char *kopts, size_t kopts_sz,
                            bool *auto_unmount) {
    *mflags = MS_NOSUID | MS_NODEV;
    snprintf(source, source_sz, "fuse");
    snprintf(fstype, fstype_sz, "fuse");
    kopts[0] = '\0';
    *auto_unmount = false;
    if (!opts || !opts[0]) return;

    char copy[2048];
    snprintf(copy, sizeof(copy), "%s", opts);
    char *saveptr = NULL;
    for (char *tok = strtok_r(copy, ",", &saveptr); tok; tok = strtok_r(NULL, ",", &saveptr)) {
        if (!tok[0]) continue;
        if (strcmp(tok, "ro") == 0)             { *mflags |= MS_RDONLY; continue; }
        if (strcmp(tok, "rw") == 0)             { *mflags &= ~(unsigned long)MS_RDONLY; continue; }
        if (strcmp(tok, "nosuid") == 0)         { *mflags |= MS_NOSUID; continue; }
        if (strcmp(tok, "nodev") == 0)          { *mflags |= MS_NODEV; continue; }
        if (strcmp(tok, "noexec") == 0)         { *mflags |= MS_NOEXEC; continue; }
        if (strcmp(tok, "noatime") == 0)        { *mflags |= MS_NOATIME; continue; }
        if (strcmp(tok, "nodiratime") == 0)     { *mflags |= MS_NODIRATIME; continue; }
        if (strcmp(tok, "relatime") == 0)       { *mflags |= MS_RELATIME; continue; }
        if (strcmp(tok, "sync") == 0)           { *mflags |= MS_SYNCHRONOUS; continue; }
        if (strcmp(tok, "dirsync") == 0)        { *mflags |= MS_DIRSYNC; continue; }
        if (strcmp(tok, "suid") == 0 || strcmp(tok, "dev") == 0 ||
            strcmp(tok, "exec") == 0 || strcmp(tok, "async") == 0 ||
            strcmp(tok, "atime") == 0 || strcmp(tok, "nonempty") == 0 ||
            strcmp(tok, "large_read") == 0 || strcmp(tok, "blkdev") == 0) {
            continue;
        }
        if (strcmp(tok, "auto_unmount") == 0) {
            *auto_unmount = true;
            continue;
        }
        if (strncmp(tok, "fsname=", 7) == 0) {
            snprintf(source, source_sz, "%s", tok + 7);
            continue;
        }
        if (strncmp(tok, "subtype=", 8) == 0) {
            snprintf(fstype, fstype_sz, "fuse.%s", tok + 8);
            if (strcmp(source, "fuse") == 0)
                snprintf(source, source_sz, "%s", tok + 8);
            continue;
        }
        /* Reject caller attempts to spoof kernel fd/rootmode/user_id/group_id */
        if (strncmp(tok, "fd=", 3) == 0 || strncmp(tok, "rootmode=", 9) == 0 ||
            strncmp(tok, "user_id=", 8) == 0 || strncmp(tok, "group_id=", 9) == 0) {
            continue;
        }
        /* Allow safe FUSE kernel options */
        if (strcmp(tok, "allow_other") == 0 || strcmp(tok, "allow_root") == 0 ||
            strcmp(tok, "default_permissions") == 0 ||
            strncmp(tok, "max_read=", 9) == 0 || strncmp(tok, "blksize=", 8) == 0) {
            const char *emit = (strcmp(tok, "allow_root") == 0) ? "allow_other" : tok;
            size_t cur = strlen(kopts);
            snprintf(kopts + cur, kopts_sz - cur, "%s%s", cur ? "," : "", emit);
        }
    }
}

static void handle_fuse_mount(int cfd, const struct ucred *cred, const struct oneos_priv_req *req,
                              const uint8_t *payload, size_t plen, int *fds, size_t nfds) {
    if (nfds < 1) {
        send_resp(cfd, -EINVAL, "fusermount3: missing _FUSE_COMMFD fd");
        return;
    }
    int commfd = fds[0];
    size_t pos = 0;
    const char *mnt = NULL, *opts = NULL;
    if (buf_get_str(payload, plen, &pos, &mnt) < 0 ||
        buf_get_str(payload, plen, &pos, &opts) < 0 || !mnt || !mnt[0]) {
        close(commfd);
        send_resp(cfd, -EINVAL, "fusermount3: malformed mount request");
        return;
    }

    char real_mnt[PATH_MAX];
    if (!realpath(mnt, real_mnt)) {
        int e = errno;
        close(commfd);
        send_resp(cfd, -e, "fusermount3: bad mount point %s: %s", mnt, strerror(e));
        return;
    }
    struct stat st;
    if (stat(real_mnt, &st) != 0) {
        int e = errno;
        close(commfd);
        send_resp(cfd, -e, "fusermount3: stat %s: %s", real_mnt, strerror(e));
        return;
    }
    if (!S_ISDIR(st.st_mode)) {
        close(commfd);
        send_resp(cfd, -ENOTDIR, "fusermount3: %s is not a directory", real_mnt);
        return;
    }
    if (cred->uid != 0 && st.st_uid != cred->uid) {
        close(commfd);
        send_resp(cfd, -EPERM, "fusermount3: mount point %s is not owned by uid %u", real_mnt, (unsigned)cred->uid);
        return;
    }

    int fuse_fd = open("/dev/fuse", O_RDWR | O_CLOEXEC);
    if (fuse_fd < 0) {
        int e = errno;
        close(commfd);
        send_resp(cfd, -e, "fusermount3: failed to open /dev/fuse: %s", strerror(e));
        return;
    }

    unsigned long mflags = 0;
    char source[256], fstype[128], extra_opts[1024];
    bool auto_unmount = (req->flags & ONEOS_FUSE_AUTO_UNMOUNT) != 0;
    bool parsed_auto = false;
    parse_fuse_opts(opts, &mflags, source, sizeof(source), fstype, sizeof(fstype),
                    extra_opts, sizeof(extra_opts), &parsed_auto);
    if (parsed_auto) auto_unmount = true;

    char mdata[1536];
    snprintf(mdata, sizeof(mdata), "fd=%d,rootmode=%o,user_id=%u,group_id=%u%s%s",
             fuse_fd, (unsigned)(st.st_mode & S_IFMT),
             (unsigned)cred->uid, (unsigned)cred->gid,
             extra_opts[0] ? "," : "", extra_opts);

    if (mount(source, real_mnt, fstype, mflags, mdata) != 0) {
        int e = errno;
        close(fuse_fd);
        close(commfd);
        send_resp(cfd, -e, "fusermount3: mount failed on %s: %s", real_mnt, strerror(e));
        return;
    }

    if (fuse_send_fd(commfd, fuse_fd) != 0) {
        int e = errno;
        umount2(real_mnt, MNT_DETACH);
        close(fuse_fd);
        close(commfd);
        send_resp(cfd, -e, "fusermount3: failed to send /dev/fuse fd over _FUSE_COMMFD: %s", strerror(e));
        return;
    }
    close(fuse_fd);

    if (auto_unmount) {
        /* Detached watcher: unmounts automatically when FUSE daemon closes commfd */
        pid_t wp = fork();
        if (wp == 0) {
            close(cfd);
            struct pollfd pf = { .fd = commfd, .events = POLLHUP | POLLERR };
            for (;;) {
                int r = poll(&pf, 1, -1);
                if (r < 0 && errno == EINTR) continue;
                break;
            }
            close(commfd);
            umount2(real_mnt, MNT_DETACH);
            _exit(0);
        }
    }
    close(commfd);
    send_resp(cfd, 0, NULL);
}

static void handle_fuse_umount(int cfd, const struct ucred *cred, const struct oneos_priv_req *req,
                               const uint8_t *payload, size_t plen) {
    size_t pos = 0;
    const char *mnt = NULL;
    if (buf_get_str(payload, plen, &pos, &mnt) < 0 || !mnt || !mnt[0]) {
        send_resp(cfd, -EINVAL, "fusermount3: malformed umount request");
        return;
    }
    char real_mnt[PATH_MAX];
    if (!realpath(mnt, real_mnt)) {
        int e = errno;
        send_resp(cfd, -e, "fusermount3: entry for %s not found: %s", mnt, strerror(e));
        return;
    }
    if (!fuse_mount_owned_by(real_mnt, cred->uid)) {
        send_resp(cfd, -EPERM, "fusermount3: %s is not a FUSE mount owned by uid %u", real_mnt, (unsigned)cred->uid);
        return;
    }
    int flags = (req->flags & ONEOS_FUSE_LAZY) ? MNT_DETACH : 0;
    if (umount2(real_mnt, flags) != 0) {
        int e = errno;
        send_resp(cfd, -e, "fusermount3: failed to unmount %s: %s", real_mnt, strerror(e));
        return;
    }
    send_resp(cfd, 0, NULL);
}

static void serve_client(int cfd) {
    struct ucred cred;
    socklen_t clen = sizeof(cred);
    if (getsockopt(cfd, SOL_SOCKET, SO_PEERCRED, &cred, &clen) != 0) {
        send_resp(cfd, -EPERM, "SO_PEERCRED failed");
        close(cfd);
        return;
    }
    if (cred.uid != 0 && cred.uid != g_allowed_uid) {
        send_resp(cfd, -EPERM, "uid %u not authorized", (unsigned)cred.uid);
        close(cfd);
        return;
    }

    struct oneos_priv_req req;
    int fds[ONEOS_PRIV_MAX_FDS];
    size_t nfds = 0;
    if (priv_recv_req(cfd, &req, fds, ONEOS_PRIV_MAX_FDS, &nfds) != 0 ||
        req.magic != ONEOS_PRIV_MAGIC || req.payload_len > ONEOS_PRIV_MAX_PAYLOAD) {
        for (size_t i = 0; i < nfds; i++) close(fds[i]);
        send_resp(cfd, -EPROTO, "invalid request header");
        close(cfd);
        return;
    }

    uint8_t *payload = NULL;
    if (req.payload_len > 0) {
        payload = malloc(req.payload_len);
        if (!payload) {
            for (size_t i = 0; i < nfds; i++) close(fds[i]);
            send_resp(cfd, -ENOMEM, "oom");
            close(cfd);
            return;
        }
        if (priv_read_all(cfd, payload, req.payload_len) != 0) {
            free(payload);
            for (size_t i = 0; i < nfds; i++) close(fds[i]);
            close(cfd);
            return;
        }
    }

    switch (req.op) {
        case ONEOS_OP_PING:
            for (size_t i = 0; i < nfds; i++) close(fds[i]);
            send_resp(cfd, 0, NULL);
            break;
        case ONEOS_OP_EXEC:
            handle_exec(cfd, &cred, &req, payload, req.payload_len, fds, nfds);
            break;
        case ONEOS_OP_FUSE_MOUNT:
            handle_fuse_mount(cfd, &cred, &req, payload, req.payload_len, fds, nfds);
            break;
        case ONEOS_OP_FUSE_UMOUNT:
            for (size_t i = 0; i < nfds; i++) close(fds[i]);
            handle_fuse_umount(cfd, &cred, &req, payload, req.payload_len);
            break;
        default:
            for (size_t i = 0; i < nfds; i++) close(fds[i]);
            send_resp(cfd, -ENOSYS, "unknown op %u", req.op);
            break;
    }

    free(payload);
    close(cfd);
}

int main(int argc, char **argv) {
    const char *sock_path = ONEOS_PRIV_DEFAULT_SOCK;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--socket") == 0 && i + 1 < argc) {
            sock_path = argv[++i];
        } else if (strcmp(argv[i], "--uid") == 0 && i + 1 < argc) {
            g_allowed_uid = (uid_t)strtoul(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "--gid") == 0 && i + 1 < argc) {
            g_allowed_gid = (gid_t)strtoul(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "--allow-self") == 0) {
            g_allowed_uid = geteuid();
            g_allowed_gid = getegid();
        }
    }

    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, on_term);
    signal(SIGINT, on_term);
    /* Auto-reap forked per-connection handlers */
    signal(SIGCHLD, SIG_IGN);

    unlink(sock_path);
    int sfd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (sfd < 0) {
        dlog("socket failed: %s", strerror(errno));
        return 1;
    }
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof(sa));
    sa.sun_family = AF_UNIX;
    snprintf(sa.sun_path, sizeof(sa.sun_path), "%s", sock_path);
    if (bind(sfd, (struct sockaddr *)&sa, sizeof(sa)) != 0) {
        dlog("bind %s failed: %s", sock_path, strerror(errno));
        close(sfd);
        return 1;
    }
    if (geteuid() == 0) {
        if (chown(sock_path, 0, g_allowed_gid) != 0)
            dlog("warning: chown %s failed: %s", sock_path, strerror(errno));
        chmod(sock_path, 0660);
    } else {
        chmod(sock_path, 0600);
    }
    if (listen(sfd, 32) != 0) {
        dlog("listen failed: %s", strerror(errno));
        close(sfd);
        unlink(sock_path);
        return 1;
    }

    dlog("listening on %s (allowed uid=%u gid=%u)", sock_path, (unsigned)g_allowed_uid, (unsigned)g_allowed_gid);

    while (!g_stop) {
        struct pollfd pfd = { .fd = sfd, .events = POLLIN };
        int pr = poll(&pfd, 1, 500);
        if (pr <= 0) continue;
        int cfd = accept4(sfd, NULL, NULL, SOCK_CLOEXEC);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            continue;
        }
        /* Handle each client in a forked worker so concurrent sudo/fusermount calls never block each other */
        pid_t wp = fork();
        if (wp == 0) {
            close(sfd);
            signal(SIGCHLD, SIG_DFL);
            serve_client(cfd);
            _exit(0);
        }
        close(cfd);
    }

    close(sfd);
    unlink(sock_path);
    return 0;
}
