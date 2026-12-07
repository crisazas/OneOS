/*
 * bthci-pty: Linux guest-side raw PTY <-> Unix socket H4 relay for btattach.
 *
 * Connects to the Android-side oneos_bthci Unix socket (e.g. /run/x400-radio/bthci.sock),
 * allocates a raw PTY inside the guest's /dev/pts, writes its slave path to --pty-file,
 * and relays raw HCI H4 bytes with zero buffering delay.
 *
 * Cross-compile:
 *   aarch64-linux-gnu-gcc -O2 -Wall -Wextra -o bthci-pty bthci-pty.c
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <termios.h>
#include <unistd.h>

static volatile sig_atomic_t g_stop = 0;
static void on_sig(int s) { (void)s; g_stop = 1; }

static int write_all(int fd, const unsigned char *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        off += (size_t)n;
    }
    return 0;
}

static int connect_unix(const char *path, int timeout_ms) {
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(path) >= sizeof(addr.sun_path)) return -1;
    strcpy(addr.sun_path, path);

    int waited = 0;
    while (!g_stop) {
        int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (fd < 0) return -1;
        if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0)
            return fd;
        int e = errno;
        close(fd);
        if (waited >= timeout_ms) {
            fprintf(stderr, "bthci-pty: connect(%s) failed: %s\n", path, strerror(e));
            return -1;
        }
        usleep(100000);
        waited += 100;
    }
    return -1;
}

int main(int argc, char **argv) {
    const char *sock_path = "/run/x400-radio/bthci.sock";
    const char *pty_file = "/run/x400-radio/bthci.pty";
    int timeout_ms = 10000;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--socket") == 0 && i + 1 < argc) sock_path = argv[++i];
        else if (strcmp(argv[i], "--pty-file") == 0 && i + 1 < argc) pty_file = argv[++i];
        else if (strcmp(argv[i], "--timeout-ms") == 0 && i + 1 < argc) timeout_ms = atoi(argv[++i]);
        else {
            fprintf(stderr, "Usage: %s [--socket PATH] [--pty-file PATH] [--timeout-ms MS]\n", argv[0]);
            return 2;
        }
    }

    signal(SIGTERM, on_sig);
    signal(SIGINT, on_sig);
    signal(SIGHUP, on_sig);
    signal(SIGPIPE, SIG_IGN);

    int sfd = connect_unix(sock_path, timeout_ms);
    if (sfd < 0) return 1;

    int master = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (master < 0 || grantpt(master) < 0 || unlockpt(master) < 0) {
        perror("bthci-pty: openpty");
        close(sfd);
        return 1;
    }
    char slave_name[128];
    if (ptsname_r(master, slave_name, sizeof(slave_name)) != 0) {
        perror("bthci-pty: ptsname_r");
        close(master);
        close(sfd);
        return 1;
    }
    int slave = open(slave_name, O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (slave < 0) {
        perror("bthci-pty: open slave");
        close(master);
        close(sfd);
        return 1;
    }

    struct termios tio;
    if (tcgetattr(slave, &tio) == 0) {
        cfmakeraw(&tio);
        tcsetattr(slave, TCSANOW, &tio);
    }
    if (tcgetattr(master, &tio) == 0) {
        cfmakeraw(&tio);
        tcsetattr(master, TCSANOW, &tio);
    }

    if (pty_file && pty_file[0]) {
        char tmp[256];
        snprintf(tmp, sizeof(tmp), "%s.tmp", pty_file);
        FILE *f = fopen(tmp, "w");
        if (f) {
            fprintf(f, "%s\n", slave_name);
            fclose(f);
            rename(tmp, pty_file);
        }
    }
    fprintf(stderr, "bthci-pty: relaying %s <-> %s\n", slave_name, sock_path);
    fflush(stderr);

    unsigned char buf[4096];
    while (!g_stop) {
        struct pollfd fds[2] = {
            { .fd = master, .events = POLLIN },
            { .fd = sfd,    .events = POLLIN },
        };
        int pr = poll(fds, 2, 250);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr == 0) continue;

        if (fds[0].revents & POLLIN) {
            ssize_t n = read(master, buf, sizeof(buf));
            if (n <= 0) break;
            if (write_all(sfd, buf, (size_t)n) < 0) break;
        }
        if (fds[1].revents & POLLIN) {
            ssize_t n = read(sfd, buf, sizeof(buf));
            if (n <= 0) break;
            if (write_all(master, buf, (size_t)n) < 0) break;
        }
        if ((fds[0].revents & (POLLERR | POLLNVAL)) ||
            (fds[1].revents & (POLLERR | POLLHUP | POLLNVAL))) {
            break;
        }
    }

    if (pty_file && pty_file[0]) unlink(pty_file);
    close(sfd);
    close(slave);
    close(master);
    fprintf(stderr, "bthci-pty: stopped\n");
    return 0;
}
