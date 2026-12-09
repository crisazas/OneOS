// linux-x400: side keys. Opens event0 (gpio_keys, Volume Up) and event1 (s2mpu15-power-keys, Volume Down + Power) O_RDONLY and
// NEVER takes EVIOCGRAB: One UI's return shortcut (Volume Up + Volume Down for 3 s, watched by OneOS/x400_keywatch) keeps seeing every event.
// Volume Up/Down -> wpctl set-volume, on release, or on each auto-repeat while held; if both were held at once nothing is changed,
// so the return shortcut does not also move the volume. Power, a short press -> backlight off, the next short press -> backlight back to what it was.
// A press longer than --short ms (default 800) is ignored. Usage: keys [--step 5] [--short 800] [--up DEV] [--down DEV] [--bl DIR] [--quiet]
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static volatile int stopping;
static volatile int suspend_req;
static volatile int wake_req;
static void on_sig(int n) { (void)n; stopping = 1; }
static void on_usr1(int n) { (void)n; suspend_req = 1; }
static void on_usr2(int n) { (void)n; wake_req = 1; }
static void on_chld(int n) { (void)n; while (waitpid(-1, NULL, WNOHANG) > 0) {} }

static int has_oneos_hw_power(void)
{
  return access("/run/x400-hw/hw.sock", F_OK) == 0 &&
         access("/tmp/x400/sensors/oneos-hwd", X_OK) == 0;
}

static void run_oneos_hw_power(const char *flag)
{
  pid_t p = fork();
  if (p == 0) {
    setsid();
    int z = open("/dev/null", O_RDWR);
    if (z >= 0) { dup2(z, 0); dup2(z, 1); dup2(z, 2); if (z > 2) close(z); }
    setenv("DBUS_SYSTEM_BUS_ADDRESS", "unix:path=/run/dbus/system_bus_socket", 1);
    execl("/tmp/x400/sensors/oneos-hwd", "oneos-hwd", flag, (char *)NULL);
    _exit(127);
  }
}

static void write_str_file(const char *path, const char *s)
{
  int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
  if (fd < 0) return;
  (void)write(fd, s, strlen(s));
  close(fd);
}

static void lock_desktop(void)
{
  /* Lock Omarchy shell if running (non-blocking, best-effort). */
  if (access("/usr/bin/omarchy-shell", X_OK) != 0) return;
  pid_t p = fork();
  if (p == 0) {
    setsid();
    int z = open("/dev/null", O_RDWR);
    if (z >= 0) { dup2(z, 0); dup2(z, 1); dup2(z, 2); if (z > 2) close(z); }
    execl("/bin/sh", "sh", "-c",
          "XDG_RUNTIME_DIR=/run/user/$(id -u x400 2>/dev/null || echo 12000) "
          "OMARCHY_PATH=/usr/share/omarchy "
          "setpriv --reuid=x400 --regid=x400 --init-groups /usr/bin/omarchy-shell -q omarchy.lock lock",
          (char *)NULL);
    _exit(127);
  }
}

static int try_mem_suspend(void)
{
  const char *no = getenv("X400_NO_SUSPEND");
  if (no && no[0] == '1') return -1;
  int fd = open("/sys/power/state", O_WRONLY | O_CLOEXEC);
  if (fd < 0) return -1;
  ssize_t n = write(fd, "mem", 3);
  int err = errno;
  close(fd);
  if (n == 3) return 0;
  errno = err;
  return -1;
}

static int bl_read(const char *dir, const char *name);
static int bl_write(const char *dir, int v);

static void do_sleep(const char *bl, struct pollfd pf[3], int quiet, int *off, int *saved, int *power)
{
  lock_desktop();
  *saved = bl_read(bl, "brightness");
  if (*saved <= 0) *saved = bl_read(bl, "max_brightness") / 4;
  write_str_file("/tmp/fb/power", "0\n");
  bl_write(bl, 0);
  *off = 1;
  if (!quiet) fprintf(stderr, "keys: power -> screen off + lock, attempting mem suspend\n");
  usleep(180000);
  if (try_mem_suspend() == 0) {
    /* Woke up from real deep sleep via hardware IRQ (e.g. Power button):
     * drain wakeup key events briefly, then bring panel + backlight right back. */
    usleep(220000);
    struct input_event drain;
    for (int j = 0; j < 3; j++)
      if (pf[j].fd >= 0) while (read(pf[j].fd, &drain, sizeof drain) == sizeof drain) {}
    *power = 0;
    write_str_file("/tmp/fb/power", "2\n");
    bl_write(bl, *saved > 0 ? *saved : 1);
    *off = 0;
    if (!quiet) fprintf(stderr, "keys: resumed from mem suspend -> screen on\n");
  } else if (!quiet) {
    fprintf(stderr, "keys: mem suspend skipped/busy (%s), staying in panel-off\n", strerror(errno));
  }
}

static long now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000 + t.tv_nsec / 1000000; }

static void run(char *const argv[])
{
  pid_t p = fork();
  if (p == 0) { setsid(); int z = open("/dev/null", O_RDWR); dup2(z, 0); dup2(z, 1); dup2(z, 2); execvp(argv[0], argv); _exit(127); }
}

static int bl_read(const char *dir, const char *name)
{
  char path[256], buf[32]; snprintf(path, sizeof path, "%s/%s", dir, name);
  int fd = open(path, O_RDONLY); if (fd < 0) return -1;
  ssize_t n = read(fd, buf, sizeof buf - 1); close(fd); if (n <= 0) return -1; buf[n] = 0; return atoi(buf);
}

static int bl_write(const char *dir, int v)
{
  char path[256], buf[32]; snprintf(path, sizeof path, "%s/brightness", dir);
  int fd = open(path, O_WRONLY); if (fd < 0) return -1;
  int n = snprintf(buf, sizeof buf, "%d\n", v); int r = write(fd, buf, n) == n ? 0 : -1; close(fd); return r;
}

int main(int argc, char **argv)
{
  const char *dev[3] = { "/dev/input/event0", "/dev/input/event1", NULL }, *bl = "/sys/class/backlight/panel";
  int step = 5, shortms = 800, quiet = 0, grab = 0;
  for (int i = 1; i < argc; i++) {
    if (!strcmp(argv[i], "--step") && i + 1 < argc) step = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--short") && i + 1 < argc) shortms = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--up") && i + 1 < argc) dev[0] = argv[++i];
    else if (!strcmp(argv[i], "--down") && i + 1 < argc) dev[1] = argv[++i];
    else if (!strcmp(argv[i], "--pwr") && i + 1 < argc) dev[2] = argv[++i];
    else if (!strcmp(argv[i], "--bl") && i + 1 < argc) bl = argv[++i];
    else if (!strcmp(argv[i], "--grab")) grab = 1;
    else if (!strcmp(argv[i], "--quiet")) quiet = 1;
    else { fprintf(stderr, "usage: keys [--step N] [--short MS] [--up DEV] [--down DEV] [--pwr DEV] [--bl DIR] [--grab] [--quiet]\n"); return 2; }
  }
  struct sigaction sa = { .sa_handler = on_sig }; sigemptyset(&sa.sa_mask);
  sigaction(SIGTERM, &sa, NULL); sigaction(SIGINT, &sa, NULL); sigaction(SIGHUP, &sa, NULL);
  struct sigaction su = { .sa_handler = on_usr1 }; sigemptyset(&su.sa_mask);
  sigaction(SIGUSR1, &su, NULL);
  struct sigaction su2 = { .sa_handler = on_usr2 }; sigemptyset(&su2.sa_mask);
  sigaction(SIGUSR2, &su2, NULL);
  struct sigaction sc = { .sa_handler = on_chld, .sa_flags = SA_RESTART }; sigemptyset(&sc.sa_mask); sigaction(SIGCHLD, &sc, NULL);
  {
    char pids[32]; snprintf(pids, sizeof pids, "%d\n", (int)getpid());
    write_str_file("/tmp/keys.pid", pids);
    write_str_file("/tmp/fb/power", "2\n");
  }
  struct pollfd pf[3];
  for (int i = 0; i < 3; i++) {
    pf[i].fd = -1; pf[i].events = POLLIN;
    if (!dev[i] || !dev[i][0]) continue;
    int dup = 0;
    for (int j = 0; j < i; j++) if (dev[j] && !strcmp(dev[j], dev[i])) dup = 1;
    if (dup) continue;
    pf[i].fd = open(dev[i], O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (pf[i].fd < 0) { fprintf(stderr, "keys: %s: %s\n", dev[i], strerror(errno)); return 1; }
    if (grab && ioctl(pf[i].fd, EVIOCGRAB, 1) < 0 && !quiet)
      fprintf(stderr, "keys: EVIOCGRAB %s: %s\n", dev[i], strerror(errno));
  }
  int held[2] = { 0, 0 }, repeated[2] = { 0, 0 }, combo = 0, combo_fired = 0, power = 0, off = 0, saved = -1;
  long pdown = 0, combo_start = 0, next_rep[2] = { 0, 0 };
  char pct_up[16], pct_down[16]; snprintf(pct_up, sizeof pct_up, "%d%%+", step); snprintf(pct_down, sizeof pct_down, "%d%%-", step);
  if (!quiet) fprintf(stderr, "keys: reading %s, %s%s%s %s grab, backlight %s\n", dev[0], dev[1], dev[2] ? ", " : "", dev[2] ? dev[2] : "", grab ? "with" : "without", bl);
  while (!stopping) {
    if (wake_req) {
      wake_req = 0;
      if (has_oneos_hw_power()) {
        run_oneos_hw_power("--wake");
      } else if (off) {
        write_str_file("/tmp/fb/power", "2\n");
        bl_write(bl, saved > 0 ? saved : 1);
        off = 0;
        if (!quiet) fprintf(stderr, "keys: SIGUSR2 -> screen on\n");
      }
      continue;
    }
    if (suspend_req && !off) {
      suspend_req = 0;
      if (has_oneos_hw_power()) run_oneos_hw_power("--sleep");
      else do_sleep(bl, pf, quiet, &off, &saved, &power);
      continue;
    }
    int timeout_ms = 500;
    if (combo && !combo_fired && combo_start > 0) {
      long rem = 3000 - (now_ms() - combo_start);
      timeout_ms = rem <= 10 ? 10 : (rem > 150 ? 150 : (int)rem);
    } else if (!combo && ((held[0] && next_rep[0] > 0) || (held[1] && next_rep[1] > 0))) {
      long now = now_ms(), soonest = 500;
      for (int k = 0; k < 2; k++) {
        if (held[k] && next_rep[k] > 0) {
          long rem = next_rep[k] - now;
          if (rem < soonest) soonest = rem;
        }
      }
      timeout_ms = soonest < 10 ? 10 : (soonest > 100 ? 100 : (int)soonest);
    }
    if (poll(pf, 3, timeout_ms) < 0 && errno != EINTR) break;
    if (wake_req) {
      wake_req = 0;
      if (has_oneos_hw_power()) {
        run_oneos_hw_power("--wake");
      } else if (off) {
        write_str_file("/tmp/fb/power", "2\n");
        bl_write(bl, saved > 0 ? saved : 1);
        off = 0;
        if (!quiet) fprintf(stderr, "keys: SIGUSR2 -> screen on\n");
      }
      continue;
    }
    if (suspend_req && !off) {
      suspend_req = 0;
      if (has_oneos_hw_power()) run_oneos_hw_power("--sleep");
      else do_sleep(bl, pf, quiet, &off, &saved, &power);
      continue;
    }
    for (int i = 0; i < 3; i++) {
      if (pf[i].fd < 0 || !(pf[i].revents & POLLIN)) continue;
      struct input_event e;
      while (read(pf[i].fd, &e, sizeof e) == sizeof e) {
        if (e.type != EV_KEY) continue;
        if (e.code == KEY_VOLUMEUP || e.code == KEY_VOLUMEDOWN) {
          int k = e.code == KEY_VOLUMEDOWN;
          char *const a[] = { "wpctl", "set-volume", "-l", "1.0", "@DEFAULT_AUDIO_SINK@", k ? pct_down : pct_up, NULL };
          if (e.value == 1) {
            held[k] = 1; repeated[k] = 0;
            if (held[0] && held[1]) {
              combo = 1;
              if (combo_start == 0) combo_start = now_ms();
              combo_fired = 0;
              next_rep[0] = next_rep[1] = 0;
            } else {
              if (grab) { repeated[k] = 1; run(a); }
              next_rep[k] = now_ms() + 350;
            }
          } else if (e.value == 2) {
            if (!combo) { repeated[k] = 1; next_rep[k] = now_ms() + 120; run(a); }
          } else {
            held[k] = 0; next_rep[k] = 0;
            if (!combo && !repeated[k]) run(a);
            if (!held[0] || !held[1]) { combo_start = 0; combo_fired = 0; }
            if (!held[0] && !held[1]) combo = 0;
          }
        } else if (e.code == KEY_POWER) {
          if (e.value == 1) { power = 1; pdown = now_ms(); }
          else if (e.value == 0 && power) {
            power = 0;
            if (now_ms() - pdown > shortms) continue;
            if (has_oneos_hw_power()) {
              run_oneos_hw_power("--power-toggle");
              if (!quiet) fprintf(stderr, "keys: power -> oneos-hwd --power-toggle\n");
            } else if (!off) {
              do_sleep(bl, pf, quiet, &off, &saved, &power);
            } else {
              write_str_file("/tmp/fb/power", "2\n");
              bl_write(bl, saved > 0 ? saved : 1);
              off = 0;
              if (!quiet) fprintf(stderr, "keys: power -> screen on\n");
            }
          }
        }
      }
    }
    if (combo && !combo_fired && combo_start > 0 && (now_ms() - combo_start) >= 3000) {
      combo_fired = 1;
      if (!quiet) fprintf(stderr, "keys: Vol Up + Vol Down held 3s -> returning to One UI\n");
      if (has_oneos_hw_power()) {
        run_oneos_hw_power("--return-oneui");
      } else if (access("/run/x400-return", W_OK) == 0) {
        write_str_file("/run/x400-return/oneos_return", "keys\n");
      }
    }
    if (!combo) {
      long now = now_ms();
      for (int k = 0; k < 2; k++) {
        if (held[k] && next_rep[k] > 0 && now >= next_rep[k]) {
          char *const a[] = { "wpctl", "set-volume", "-l", "1.0", "@DEFAULT_AUDIO_SINK@", k ? pct_down : pct_up, NULL };
          repeated[k] = 1;
          next_rep[k] = now + 90;
          run(a);
        }
      }
    }
  }
  if (off) { write_str_file("/tmp/fb/power", "2\n"); if (saved > 0) bl_write(bl, saved); }
  unlink("/tmp/keys.pid");
  for (int i = 0; i < 3; i++) if (pf[i].fd >= 0) close(pf[i].fd);
  return 0;
}
