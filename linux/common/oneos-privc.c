/* SPDX-License-Identifier: Apache-2.0
 * OneOS Linux: Knox-KDP-safe non-SUID multi-call privilege & FUSE3 client (oneos-privc).
 *
 * Bind-mounted (with mode 0755, ZERO SUID/SGID bits!) over /usr/bin/{sudo,pkexec,passwd,
 * fusermount3,fusermount} inside the guest's private mount namespace. Communicates with
 * UID-0 oneos-privd over /run/oneos-privd.sock via SCM_RIGHTS so interactive TTY sudo,
 * pkexec, passwd, AppImages, sshfs, and xdg-document-portal work without triggering
 * Samsung Knox KDP (WPON) hypervisor panics.
 */
#define _GNU_SOURCE
#include "oneos-priv-proto.h"

#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/un.h>

extern char **environ;

static int g_sigpipe[2] = { -1, -1 };

static void on_fwd_sig(int sig) {
    unsigned char b = (unsigned char)sig;
    if (g_sigpipe[1] >= 0) {
        ssize_t r = write(g_sigpipe[1], &b, 1);
        (void)r;
    }
}

static const char *get_sock_path(void) {
    const char *e = getenv("ONEOS_PRIVD_SOCK");
    return (e && e[0]) ? e : ONEOS_PRIV_DEFAULT_SOCK;
}

static int connect_broker(void) {
    const char *path = get_sock_path();
    int sfd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (sfd < 0) return -1;
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof(sa));
    sa.sun_family = AF_UNIX;
    snprintf(sa.sun_path, sizeof(sa.sun_path), "%s", path);
    if (connect(sfd, (struct sockaddr *)&sa, sizeof(sa)) != 0) {
        int e = errno;
        close(sfd);
        errno = e;
        return -1;
    }
    return sfd;
}

static bool resolve_user(const char *spec, uid_t *uid_out, gid_t *gid_out) {
    if (!spec || !spec[0]) return false;
    if (spec[0] == '#') {
        char *end = NULL;
        unsigned long v = strtoul(spec + 1, &end, 10);
        if (!end || *end != '\0') return false;
        *uid_out = (uid_t)v;
        struct passwd *pw = getpwuid(*uid_out);
        *gid_out = pw ? pw->pw_gid : (gid_t)v;
        return true;
    }
    struct passwd *pw = getpwnam(spec);
    if (!pw) return false;
    *uid_out = pw->pw_uid;
    *gid_out = pw->pw_gid;
    return true;
}

static int wait_broker_resp(int sfd, bool forward_signals, bool quiet) {
    if (forward_signals && pipe2(g_sigpipe, O_CLOEXEC | O_NONBLOCK) == 0) {
        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_handler = on_fwd_sig;
        sigaction(SIGINT, &sa, NULL);
        sigaction(SIGTERM, &sa, NULL);
        sigaction(SIGHUP, &sa, NULL);
        sigaction(SIGWINCH, &sa, NULL);

        for (;;) {
            struct pollfd pfds[2] = {
                { .fd = sfd, .events = POLLIN },
                { .fd = g_sigpipe[0], .events = POLLIN },
            };
            int pr = poll(pfds, 2, -1);
            if (pr < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (pfds[1].revents & POLLIN) {
                unsigned char sb = 0;
                while (read(g_sigpipe[0], &sb, 1) == 1) {
                    uint32_t sig = (uint32_t)sb;
                    (void)priv_write_all(sfd, &sig, sizeof(sig));
                }
            }
            if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
                break;
            }
        }
        close(g_sigpipe[0]);
        close(g_sigpipe[1]);
        g_sigpipe[0] = g_sigpipe[1] = -1;
    }

    struct oneos_priv_resp resp;
    if (priv_read_all(sfd, &resp, sizeof(resp)) != 0 || resp.magic != ONEOS_PRIV_MAGIC) {
        if (!quiet) fprintf(stderr, "oneos-privc: lost connection to oneos-privd\n");
        return 1;
    }
    if (resp.err_len > 0 && resp.err_len < 4096) {
        char *ebuf = malloc(resp.err_len + 1);
        if (ebuf) {
            if (priv_read_all(sfd, ebuf, resp.err_len) == 0) {
                ebuf[resp.err_len] = '\0';
                if (!quiet) fprintf(stderr, "%s\n", ebuf);
            }
            free(ebuf);
        }
    }
    return (resp.exit_code < 0) ? 1 : (int)resp.exit_code;
}

static int do_remote_exec(uid_t tgt_uid, gid_t tgt_gid, uint32_t flags,
                          char **cmd_argv, int cmd_argc,
                          char **extra_env, int extra_envc) {
    /* If already root and targeting root, execute directly (never loop back into broker) */
    if (geteuid() == 0 && tgt_uid == 0 && tgt_gid == 0 && !getenv("ONEOS_PRIVD_FORCE")) {
        for (int i = 0; i < extra_envc; i++) putenv(extra_env[i]);
        execvp(cmd_argv[0], cmd_argv);
        fprintf(stderr, "oneos-privc: exec '%s': %s\n", cmd_argv[0], strerror(errno));
        return (errno == ENOENT) ? 127 : 126;
    }

    int sfd = connect_broker();
    if (sfd < 0) {
        fprintf(stderr, "oneos-privc: cannot connect to %s: %s\n", get_sock_path(), strerror(errno));
        return 1;
    }

    uint8_t *payload = malloc(ONEOS_PRIV_MAX_PAYLOAD);
    if (!payload) { close(sfd); return 1; }
    size_t pos = 0;

    char cwd[PATH_MAX];
    if (!getcwd(cwd, sizeof(cwd))) snprintf(cwd, sizeof(cwd), "/");

    int ok = 0;
    ok |= buf_put_str(payload, ONEOS_PRIV_MAX_PAYLOAD, &pos, cwd);
    ok |= buf_put_u32(payload, ONEOS_PRIV_MAX_PAYLOAD, &pos, (uint32_t)cmd_argc);
    for (int i = 0; i < cmd_argc; i++)
        ok |= buf_put_str(payload, ONEOS_PRIV_MAX_PAYLOAD, &pos, cmd_argv[i]);

    uint32_t envc = 0;
    if (environ) {
        for (char **ep = environ; *ep; ep++) envc++;
    }
    envc += (uint32_t)extra_envc;
    ok |= buf_put_u32(payload, ONEOS_PRIV_MAX_PAYLOAD, &pos, envc);
    if (environ) {
        for (char **ep = environ; *ep; ep++)
            ok |= buf_put_str(payload, ONEOS_PRIV_MAX_PAYLOAD, &pos, *ep);
    }
    for (int i = 0; i < extra_envc; i++)
        ok |= buf_put_str(payload, ONEOS_PRIV_MAX_PAYLOAD, &pos, extra_env[i]);

    if (ok != 0) {
        fprintf(stderr, "oneos-privc: command/environment exceeds %u bytes\n", ONEOS_PRIV_MAX_PAYLOAD);
        free(payload);
        close(sfd);
        return 1;
    }

    struct oneos_priv_req req;
    memset(&req, 0, sizeof(req));
    req.magic = ONEOS_PRIV_MAGIC;
    req.op = ONEOS_OP_EXEC;
    req.flags = flags;
    req.target_uid = (uint32_t)tgt_uid;
    req.target_gid = (uint32_t)tgt_gid;
    req.n_fds = 3;
    req.payload_len = (uint32_t)pos;

    int stdio_fds[3] = { STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO };
    if (priv_send_req(sfd, &req, stdio_fds, 3) != 0 ||
        priv_write_all(sfd, payload, pos) != 0) {
        fprintf(stderr, "oneos-privc: failed to send request: %s\n", strerror(errno));
        free(payload);
        close(sfd);
        return 1;
    }
    free(payload);

    int rc = wait_broker_resp(sfd, true, false);
    close(sfd);
    return rc;
}

static int mode_sudo(int argc, char **argv) {
    uid_t tgt_uid = 0;
    gid_t tgt_gid = 0;
    uint32_t flags = 0;
    bool login_shell = false;
    bool run_shell = false;
    bool validate_only = false;
    int i = 1;

    while (i < argc && argv[i][0] == '-') {
        const char *a = argv[i];
        if (strcmp(a, "--") == 0) { i++; break; }
        if (strcmp(a, "-V") == 0 || strcmp(a, "--version") == 0) {
            printf("Sudo version 1.9.16 (oneos-privc Knox-KDP-safe broker)\n");
            return 0;
        }
        if (strcmp(a, "-h") == 0 || strcmp(a, "--help") == 0) {
            printf("usage: sudo [-EHinSsv] [-u user] [VAR=val ...] command [arg ...]\n");
            return 0;
        }
        if (strcmp(a, "-l") == 0 || strcmp(a, "--list") == 0) {
            printf("User %s may run the following commands:\n    (ALL : ALL) NOPASSWD: ALL\n",
                   getenv("USER") ? getenv("USER") : "x400");
            return 0;
        }
        if (strcmp(a, "-k") == 0 || strcmp(a, "-K") == 0) {
            if (i + 1 >= argc) return 0;
            i++; continue;
        }
        if (strcmp(a, "-v") == 0 || strcmp(a, "--validate") == 0) {
            validate_only = true; i++; continue;
        }
        if (strcmp(a, "-i") == 0 || strcmp(a, "--login") == 0) {
            login_shell = true; i++; continue;
        }
        if (strcmp(a, "-s") == 0 || strcmp(a, "--shell") == 0) {
            run_shell = true; i++; continue;
        }
        if (strcmp(a, "-E") == 0 || strcmp(a, "--preserve-env") == 0 ||
            strncmp(a, "--preserve-env=", 15) == 0) {
            flags |= ONEOS_EXEC_KEEP_ENV; i++; continue;
        }
        if (strcmp(a, "-n") == 0 || strcmp(a, "-H") == 0 || strcmp(a, "-A") == 0 ||
            strcmp(a, "-S") == 0 || strcmp(a, "-P") == 0 || strcmp(a, "-b") == 0) {
            i++; continue;
        }
        if (strcmp(a, "-u") == 0 || strcmp(a, "--user") == 0) {
            if (i + 1 >= argc) { fprintf(stderr, "sudo: option requires an argument -- u\n"); return 1; }
            if (!resolve_user(argv[++i], &tgt_uid, &tgt_gid)) {
                fprintf(stderr, "sudo: unknown user %s\n", argv[i]);
                return 1;
            }
            i++; continue;
        }
        if (strncmp(a, "--user=", 7) == 0) {
            if (!resolve_user(a + 7, &tgt_uid, &tgt_gid)) {
                fprintf(stderr, "sudo: unknown user %s\n", a + 7);
                return 1;
            }
            i++; continue;
        }
        if (strcmp(a, "-g") == 0 || strcmp(a, "-p") == 0 || strcmp(a, "-C") == 0 ||
            strcmp(a, "-D") == 0 || strcmp(a, "-r") == 0 || strcmp(a, "-t") == 0) {
            if (i + 1 < argc) i += 2; else i++;
            continue;
        }
        /* Handle bundled short flags like -nE, -Hu, -si */
        if (a[1] != '-' && strlen(a) > 2) {
            for (size_t k = 1; a[k]; k++) {
                if (a[k] == 'E') flags |= ONEOS_EXEC_KEEP_ENV;
                else if (a[k] == 'i') login_shell = true;
                else if (a[k] == 's') run_shell = true;
                else if (a[k] == 'v') validate_only = true;
            }
            i++; continue;
        }
        i++;
    }

    /* Collect leading VAR=VAL assignments */
    char *extra_env[64];
    int extra_envc = 0;
    while (i < argc && strchr(argv[i], '=') != NULL && argv[i][0] != '=' && argv[i][0] != '/') {
        if (extra_envc < 64) extra_env[extra_envc++] = argv[i];
        i++;
    }

    if (validate_only && i >= argc) {
        int sfd = connect_broker();
        if (sfd < 0) {
            fprintf(stderr, "sudo: cannot connect to oneos-privd (%s): %s\n", get_sock_path(), strerror(errno));
            return 1;
        }
        struct oneos_priv_req req;
        memset(&req, 0, sizeof(req));
        req.magic = ONEOS_PRIV_MAGIC;
        req.op = ONEOS_OP_PING;
        if (priv_send_req(sfd, &req, NULL, 0) != 0) { close(sfd); return 1; }
        int rc = wait_broker_resp(sfd, false, false);
        close(sfd);
        return rc;
    }

    if (i >= argc) {
        if (login_shell || run_shell) {
            const char *sh = getenv("SHELL");
            if (!sh || !sh[0]) sh = "/bin/bash";
            char *sh_argv[3] = { (char *)sh, login_shell ? (char *)"-l" : NULL, NULL };
            return do_remote_exec(tgt_uid, tgt_gid, flags, sh_argv, login_shell ? 2 : 1, extra_env, extra_envc);
        }
        fprintf(stderr, "usage: sudo [-EHinSsv] [-u user] command [arg ...]\n");
        return 1;
    }

    if (extra_envc > 0) flags |= ONEOS_EXEC_KEEP_ENV;
    return do_remote_exec(tgt_uid, tgt_gid, flags, &argv[i], argc - i, extra_env, extra_envc);
}

static int mode_pkexec(int argc, char **argv) {
    uid_t tgt_uid = 0;
    gid_t tgt_gid = 0;
    int i = 1;
    while (i < argc && argv[i][0] == '-') {
        const char *a = argv[i];
        if (strcmp(a, "--") == 0) { i++; break; }
        if (strcmp(a, "--version") == 0) {
            printf("pkexec version 125 (oneos-privc Knox-KDP-safe broker)\n");
            return 0;
        }
        if (strcmp(a, "--help") == 0 || strcmp(a, "-h") == 0) {
            printf("usage: pkexec [--user username] [--disable-internal-agent] [--keep-cwd] PROGRAM [ARGUMENTS...]\n");
            return 0;
        }
        if (strcmp(a, "--user") == 0 && i + 1 < argc) {
            if (!resolve_user(argv[++i], &tgt_uid, &tgt_gid)) {
                fprintf(stderr, "pkexec: unknown user %s\n", argv[i]);
                return 127;
            }
            i++; continue;
        }
        if (strcmp(a, "--disable-internal-agent") == 0 || strcmp(a, "--keep-cwd") == 0) {
            i++; continue;
        }
        i++;
    }
    if (i >= argc) {
        char *sh_argv[2] = { (char *)"/bin/bash", NULL };
        return do_remote_exec(tgt_uid, tgt_gid, 0, sh_argv, 1, NULL, 0);
    }
    return do_remote_exec(tgt_uid, tgt_gid, 0, &argv[i], argc - i, NULL, 0);
}

static int mode_passwd(int argc, char **argv) {
    char real_passwd[PATH_MAX];
    snprintf(real_passwd, sizeof(real_passwd), "%s/passwd", ONEOS_REAL_BINS_DIR);
    const char *bin = (access(real_passwd, X_OK) == 0) ? real_passwd : "/usr/bin/passwd";

    if (geteuid() == 0 && !getenv("ONEOS_PRIVD_FORCE")) {
        argv[0] = (char *)bin;
        execv(bin, argv);
        fprintf(stderr, "passwd: exec %s: %s\n", bin, strerror(errno));
        return 126;
    }

    /* If non-root user invokes `passwd` with no target username, default to caller's own account */
    bool has_user = false;
    for (int i = 1; i < argc; i++) {
        if (argv[i][0] != '-') { has_user = true; break; }
    }
    char **nargv = calloc((size_t)argc + 3, sizeof(char *));
    if (!nargv) return 1;
    int nargc = 0;
    nargv[nargc++] = (char *)bin;
    for (int i = 1; i < argc; i++) nargv[nargc++] = argv[i];
    if (!has_user) {
        struct passwd *pw = getpwuid(getuid());
        if (pw && pw->pw_name) nargv[nargc++] = pw->pw_name;
    }
    int rc = do_remote_exec(0, 0, 0, nargv, nargc, NULL, 0);
    free(nargv);
    return rc;
}

static int mode_fusermount(int argc, char **argv) {
    bool do_unmount = false;
    bool lazy = false;
    bool quiet = false;
    char opts[2048];
    opts[0] = '\0';
    const char *mnt = NULL;

    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (strcmp(a, "--") == 0) {
            if (i + 1 < argc) mnt = argv[i + 1];
            break;
        }
        if (strcmp(a, "-V") == 0 || strcmp(a, "--version") == 0) {
            printf("fusermount3 version: 3.16.2 (oneos-privc Knox-KDP-safe broker)\n");
            return 0;
        }
        if (strcmp(a, "-h") == 0 || strcmp(a, "--help") == 0) {
            printf("usage: fusermount3 [-o options] [-u [-z] [-q]] mountpoint\n");
            return 0;
        }
        if (strcmp(a, "-u") == 0) { do_unmount = true; continue; }
        if (strcmp(a, "-z") == 0) { lazy = true; continue; }
        if (strcmp(a, "-q") == 0) { quiet = true; continue; }
        if (strcmp(a, "-uz") == 0 || strcmp(a, "-zu") == 0) { do_unmount = true; lazy = true; continue; }
        if (strcmp(a, "-uq") == 0 || strcmp(a, "-qu") == 0) { do_unmount = true; quiet = true; continue; }
        if (strcmp(a, "-uzq") == 0 || strcmp(a, "-uqz") == 0) { do_unmount = true; lazy = true; quiet = true; continue; }
        if (strcmp(a, "-o") == 0 && i + 1 < argc) {
            const char *ov = argv[++i];
            size_t cur = strlen(opts);
            snprintf(opts + cur, sizeof(opts) - cur, "%s%s", cur ? "," : "", ov);
            continue;
        }
        if (strncmp(a, "-o", 2) == 0 && a[2]) {
            size_t cur = strlen(opts);
            snprintf(opts + cur, sizeof(opts) - cur, "%s%s", cur ? "," : "", a + 2);
            continue;
        }
        if (a[0] != '-') {
            mnt = a;
        }
    }

    if (!mnt || !mnt[0]) {
        if (!quiet) fprintf(stderr, "fusermount3: missing mountpoint argument\n");
        return 1;
    }

    /* Resolve relative paths against caller's CWD before passing to broker */
    char resolved[PATH_MAX];
    const char *send_mnt = realpath(mnt, resolved) ? resolved : mnt;

    int sfd = connect_broker();
    if (sfd < 0) {
        if (!quiet) fprintf(stderr, "fusermount3: cannot connect to %s: %s\n", get_sock_path(), strerror(errno));
        return 1;
    }

    uint8_t payload[4096];
    size_t pos = 0;
    struct oneos_priv_req req;
    memset(&req, 0, sizeof(req));
    req.magic = ONEOS_PRIV_MAGIC;

    if (do_unmount) {
        req.op = ONEOS_OP_FUSE_UMOUNT;
        if (lazy) req.flags |= ONEOS_FUSE_LAZY;
        if (quiet) req.flags |= ONEOS_FUSE_QUIET;
        if (buf_put_str(payload, sizeof(payload), &pos, send_mnt) != 0) {
            close(sfd); return 1;
        }
        req.payload_len = (uint32_t)pos;
        if (priv_send_req(sfd, &req, NULL, 0) != 0 ||
            priv_write_all(sfd, payload, pos) != 0) {
            close(sfd); return 1;
        }
    } else {
        const char *cfd_env = getenv("_FUSE_COMMFD");
        if (!cfd_env || !cfd_env[0]) {
            if (!quiet) fprintf(stderr, "fusermount3: _FUSE_COMMFD environment variable not set\n");
            close(sfd);
            return 1;
        }
        int commfd = atoi(cfd_env);
        if (commfd < 0 || fcntl(commfd, F_GETFD) < 0) {
            if (!quiet) fprintf(stderr, "fusermount3: invalid _FUSE_COMMFD=%s\n", cfd_env);
            close(sfd);
            return 1;
        }
        req.op = ONEOS_OP_FUSE_MOUNT;
        req.n_fds = 1;
        if (quiet) req.flags |= ONEOS_FUSE_QUIET;
        if (buf_put_str(payload, sizeof(payload), &pos, send_mnt) != 0 ||
            buf_put_str(payload, sizeof(payload), &pos, opts) != 0) {
            close(sfd); return 1;
        }
        req.payload_len = (uint32_t)pos;
        if (priv_send_req(sfd, &req, &commfd, 1) != 0 ||
            priv_write_all(sfd, payload, pos) != 0) {
            if (!quiet) fprintf(stderr, "fusermount3: failed to send mount request: %s\n", strerror(errno));
            close(sfd);
            return 1;
        }
    }

    int rc = wait_broker_resp(sfd, false, quiet);
    close(sfd);
    return rc;
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    const char *base = (argc > 0 && argv[0]) ? strrchr(argv[0], '/') : NULL;
    base = base ? base + 1 : ((argc > 0 && argv[0]) ? argv[0] : "oneos-privc");

    if (strcmp(base, "oneos-privc") == 0 && argc >= 2) {
        /* Allow explicit dispatch: oneos-privc <sudo|pkexec|passwd|fusermount3> ... */
        base = argv[1];
        argv++;
        argc--;
    }

    if (strcmp(base, "sudo") == 0) return mode_sudo(argc, argv);
    if (strcmp(base, "pkexec") == 0) return mode_pkexec(argc, argv);
    if (strcmp(base, "passwd") == 0) return mode_passwd(argc, argv);
    if (strcmp(base, "fusermount3") == 0 || strcmp(base, "fusermount") == 0)
        return mode_fusermount(argc, argv);

    fprintf(stderr, "oneos-privc: unknown applet '%s' (expected sudo, pkexec, passwd, fusermount3, fusermount)\n", base);
    return 1;
}
