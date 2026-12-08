/*
 * x400-audiod: Android-side audio bridge (bionic, NDK, AAudio through Android's audioserver).
 *
 *   x400-audiod [--dir DIR] [--out-test] [--log FILE]
 *
 * Two unix stream sockets in DIR (default /data/local/tmp/oneos/rootfs/tmp, which the guest sees as /tmp):
 *   x400-audio-out.sock   guest -> speaker : raw PCM s16le 48000 Hz stereo, no header
 *   x400-audio-in.sock    microphone -> guest: raw PCM s16le 48000 Hz stereo (the mono mic is duplicated)
 * One client per socket. The AAudio stream is opened when a client connects and closed when it goes away,
 * so the speaker amplifier / microphone are not kept powered while nobody uses them.
 * Every second per connection it logs bytes, frames and RMS/peak (the Android-side evidence).
 * X400_STREAM_INDEX (0..15, default 5) is the Android music-stream volume it sets in audio_policy (see policy_volume()).
 * X400_MAXAMP (percent of full scale, default 100) is a hard ceiling: samples are clipped to it, never scaled.
 */
#include <aaudio/AAudio.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define RATE 48000
#define FRAMES 480

static FILE *dlogf;
static double max_amp = 1.0;
static int low_latency = 0;
static char route_file[256] = "/data/local/tmp/oneos/rootfs/tmp/x400-audio-route";
static char mute_file[256] = "/data/local/tmp/oneos/rootfs/tmp/x400-mic-mute";
static char dolby_file[256] = "/data/local/tmp/oneos/rootfs/tmp/x400-audio-dolby";
static pthread_mutex_t log_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t route_mu = PTHREAD_MUTEX_INITIALIZER;

enum { ROUTE_MEDIA = 0, ROUTE_EARPIECE = 1, ROUTE_SPEAKER = 2 };
static volatile int g_active_route = -1;

static int dolby_parse_mode(const char *s)
{
	if (!s) return -1;
	while (*s == ' ' || *s == '\t' || *s == '\r' || *s == '\n') s++;
	if (!strncasecmp(s, "auto", 4) || !strncasecmp(s, "dynamic", 7) || !strncasecmp(s, "on", 2) || s[0] == '1') return 0;
	if (!strncasecmp(s, "movie", 5)) return 1;
	if (!strncasecmp(s, "music", 5)) return 2;
	if (!strncasecmp(s, "voice", 5)) return 3;
	if (!strncasecmp(s, "game", 4)) return 4;
	return -1; /* off */
}

static const char *dolby_mode_name(int m)
{
	switch (m) {
	case 0: return "auto";
	case 1: return "movie";
	case 2: return "music";
	case 3: return "voice";
	case 4: return "game";
	default: return "off";
	}
}

static int read_desired_dolby(void)
{
	char b[32];
	int fd = open(dolby_file, O_RDONLY | O_CLOEXEC);
	if (fd < 0) return -1;
	ssize_t n = read(fd, b, sizeof b - 1);
	close(fd);
	if (n <= 0) return -1;
	b[n] = '\0';
	return dolby_parse_mode(b);
}

static int read_mic_muted(void)
{
	char b[8];
	int fd = open(mute_file, O_RDONLY | O_CLOEXEC);
	if (fd < 0) return 0;
	ssize_t n = read(fd, b, sizeof b - 1);
	close(fd);
	return (n > 0 && b[0] == '1') ? 1 : 0;
}

static int read_desired_route(void)
{
	char b[32];
	int fd = open(route_file, O_RDONLY | O_CLOEXEC);
	if (fd < 0) return ROUTE_MEDIA;
	ssize_t n = read(fd, b, sizeof b - 1);
	close(fd);
	if (n <= 0) return ROUTE_MEDIA;
	b[n] = '\0';
	if (strstr(b, "earpiece")) return ROUTE_EARPIECE;
	if (strstr(b, "speaker")) return ROUTE_SPEAKER;
	return ROUTE_MEDIA;
}

static const char *route_name(int r)
{
	if (r == ROUTE_EARPIECE) return "earpiece";
	if (r == ROUTE_SPEAKER) return "speaker";
	return "media";
}

static void dlog(const char *fmt, ...)
{
	char ts[32];
	time_t t = time(NULL);
	strftime(ts, sizeof ts, "%H:%M:%S", localtime(&t));
	pthread_mutex_lock(&log_mu);
	fprintf(dlogf, "%s ", ts);
	va_list ap;
	va_start(ap, fmt);
	vfprintf(dlogf, fmt, ap);
	va_end(ap);
	fputc('\n', dlogf);
	fflush(dlogf);
	pthread_mutex_unlock(&log_mu);
}

/* With One UI's framework stopped nobody gives audio_policy the volume range and index (AudioService does), every curve is
 * "invalid" and the track gain is -inf: silent speaker. Same calls as x400-setvol.c; idempotent, so it runs at start and on every
 * speaker open. audioserver restarting (init relaunches it after a crash) loses them again: stage/host.sh watches its pid and
 * re-applies through x400-setvol. */
static int stream_index = 5;

/* Samsung Dolby Atmos DAX3 (libswdapaidl.so) attached to AUDIO_SESSION_OUTPUT_MIX (0) via libaudioclient AudioEffect.
 * Gracefully no-ops on devices without the Samsung DAP effect UUID. Automatically bypassed during voice calls. */
typedef struct {
	int32_t status;
	uint32_t psize;
	uint32_t vsize;
	int32_t data[4];
} dap_effect_param_t;

static struct {
	int probed;
	int available;
	void *eff;
	ptrdiff_t refbase_off;
	int applied_mode; /* -2=uninitialized, -1=off, 0..4=DAX profile */
	void (*ctor)(void *, const void *);
	void (*inc_strong)(const void *, const void *);
	void (*dec_strong)(const void *, const void *);
	void *(*op_new)(size_t);
	int (*set_str)(void *, const char *, const char *, int, void *, void *, int, int, const void *, int, int);
	int (*set_en)(void *, int);
	int (*set_param)(void *, void *);
	void *vt_dev;
	void *vt_attr;
} g_dolby = { .applied_mode = -2 };

static void dolby_destroy_locked(void)
{
	if (g_dolby.eff && g_dolby.dec_strong) {
		g_dolby.dec_strong((uint8_t *)g_dolby.eff + g_dolby.refbase_off, g_dolby.eff);
	}
	g_dolby.eff = NULL;
	g_dolby.applied_mode = -2;
}

static int dolby_ensure_locked(void)
{
	if (g_dolby.eff) return 1;
	if (g_dolby.probed && !g_dolby.available) return 0;
	if (!g_dolby.probed) {
		g_dolby.probed = 1;
		void *hc = dlopen("libaudioclient.so", RTLD_NOW);
		void *hf = dlopen("libaudiofoundation.so", RTLD_NOW);
		void *hu = dlopen("libutils.so", RTLD_NOW);
		void *hx = dlopen("libc++.so", RTLD_NOW);
		if (hc && hf && hu) {
			g_dolby.ctor = dlsym(hc, "_ZN7android11AudioEffectC1ERKNS_7content22AttributionSourceStateE");
			g_dolby.set_str = dlsym(hc, "_ZN7android11AudioEffect3setEPKcS2_iPFviPvS3_ES3_15audio_session_tiRKNS_19AudioDeviceTypeAddrEbb");
			g_dolby.set_en = dlsym(hc, "_ZN7android11AudioEffect10setEnabledEb");
			g_dolby.set_param = dlsym(hc, "_ZN7android11AudioEffect12setParameterEP14effect_param_s");
			g_dolby.inc_strong = dlsym(hu, "_ZNK7android7RefBase9incStrongEPKv");
			g_dolby.dec_strong = dlsym(hu, "_ZNK7android7RefBase9decStrongEPKv");
			g_dolby.op_new = hx ? dlsym(hx, "_Znwm") : NULL;
			g_dolby.vt_dev = dlsym(hf, "_ZTVN7android19AudioDeviceTypeAddrE");
			g_dolby.vt_attr = dlsym(RTLD_DEFAULT, "_ZTVN7android7content22AttributionSourceStateE");
		}
		if (!g_dolby.ctor || !g_dolby.set_str || !g_dolby.set_en || !g_dolby.set_param ||
		    !g_dolby.inc_strong || !g_dolby.dec_strong || !g_dolby.vt_dev) {
			dlog("dolby: libaudioclient AudioEffect symbols unavailable (disabled)");
			g_dolby.available = 0;
			return 0;
		}
		g_dolby.available = 1;
	}

	uint8_t attr[256];
	memset(attr, 0, sizeof attr);
	if (g_dolby.vt_attr) *(void **)attr = (char *)g_dolby.vt_attr + 16;
	*(int32_t *)(attr + 0x08) = (int32_t)getpid();
	*(int32_t *)(attr + 0x0c) = (int32_t)getuid();

	uint8_t dev[64];
	memset(dev, 0, sizeof dev);
	*(void **)dev = (char *)g_dolby.vt_dev + 16;

	uint8_t *eff = g_dolby.op_new ? g_dolby.op_new(1024) : calloc(1, 1024);
	if (!eff) return 0;
	memset(eff, 0, 1024);
	g_dolby.ctor(eff, attr);
	/* Itanium C++ ABI virtual-base offset to RefBase lives at vptr[-3] (offset -24) */
	ptrdiff_t vbo = 0x1c8;
	char *vptr = *(char **)eff;
	if (vptr) {
		ptrdiff_t cand = *(ptrdiff_t *)(vptr - 24);
		if (cand >= 0x80 && cand <= 0x380) vbo = cand;
	}
	g_dolby.refbase_off = vbo;
	g_dolby.inc_strong(eff + vbo, eff);

	static const char *kDapType = "46d279d9-9be7-453d-9d7c-ef937f675587";
	static const char *kDapUuid = "6ab06da4-c516-4611-8166-452799218539";
	int r = g_dolby.set_str(eff, kDapType, kDapUuid, 0, NULL, NULL, 0 /*AUDIO_SESSION_OUTPUT_MIX*/, 0, dev, 0, 0);
	if (r != 0) {
		g_dolby.dec_strong(eff + vbo, eff);
		if (r == -2 || r == -22 || r == -38) {
			dlog("dolby: Samsung DAX3 effect not present on this device (r=%d)", r);
			g_dolby.available = 0;
		} else {
			dlog("dolby: AudioEffect::set(dap) failed (r=%d), will retry", r);
		}
		return 0;
	}
	g_dolby.eff = eff;
	g_dolby.applied_mode = -1;
	dlog("dolby: Samsung DAX3 attached to output mix (vbo=0x%tx)", vbo);
	return 1;
}

static void dolby_sync(int route)
{
	int want = (route == ROUTE_MEDIA) ? read_desired_dolby() : -1;
	pthread_mutex_lock(&route_mu);
	if (want == g_dolby.applied_mode) {
		pthread_mutex_unlock(&route_mu);
		return;
	}
	if (want < 0) {
		if (g_dolby.eff) {
			int r = g_dolby.set_en(g_dolby.eff, 0);
			if (r == -32) dolby_destroy_locked();
			dlog("dolby: OFF (%s, r=%d)", route == ROUTE_MEDIA ? "user" : "call-bypass", r);
		}
		g_dolby.applied_mode = -1;
		pthread_mutex_unlock(&route_mu);
		return;
	}
	for (int attempt = 0; attempt < 2; attempt++) {
		if (!dolby_ensure_locked()) break;
		dap_effect_param_t p;
		memset(&p, 0, sizeof p);
		p.psize = 4;
		p.vsize = 4;
		p.data[0] = 0; /* EFFECT_PARAM_PROFILE */
		p.data[1] = want;
		int rp = g_dolby.set_param(g_dolby.eff, &p);
		int re = g_dolby.set_en(g_dolby.eff, 1);
		if (rp == -32 || re == -32) {
			dlog("dolby: audioserver restarted (DEAD_OBJECT), reattaching");
			dolby_destroy_locked();
			continue;
		}
		if (rp == 0 && p.status == 0 && re == 0) {
			g_dolby.applied_mode = want;
			dlog("dolby: ON profile=%s (%d)", dolby_mode_name(want), want);
		} else {
			dlog("dolby: apply profile=%s failed (rp=%d st=%d re=%d)", dolby_mode_name(want), rp, p.status, re);
		}
		break;
	}
	pthread_mutex_unlock(&route_mu);
}

static void dolby_reset(void)
{
	pthread_mutex_lock(&route_mu);
	dolby_destroy_locked();
	pthread_mutex_unlock(&route_mu);
}

static void policy_volume_and_route(int route)
{
	static void *h;
	static int (*init)(int, int, int);
	static int (*set)(int, int, int, unsigned);
	static int (*set_phone)(int, unsigned);
	static int (*set_force)(int, int);
	pthread_mutex_lock(&route_mu);
	if (!h) {
		h = dlopen("libaudiobase.so", RTLD_NOW);
		if (h) {
			init = dlsym(h, "_ZN7android11AudioSystem16initStreamVolumeE19audio_stream_type_tii");
			set = dlsym(h, "_ZN7android11AudioSystem20setStreamVolumeIndexE19audio_stream_type_tib15audio_devices_t");
			set_phone = dlsym(h, "_ZN7android11AudioSystem13setPhoneStateE12audio_mode_tj");
			set_force = dlsym(h, "_ZN7android11AudioSystem11setForceUseE24audio_policy_force_use_t25audio_policy_forced_cfg_t");
		}
		if (!init || !set) dlog("policy volume: libaudiobase symbols not found");
	}
	if (init && set) {
		int a = init(3, 0, 15), b = set(3, stream_index, 0, 0x2);
		set(3, stream_index, 0, 0x1);
		/* Also initialize STREAM_VOICE_CALL (0) on BOTH earpiece (0x1) and speaker (0x2) */
		init(0, 0, 15);
		int c = set(0, 15, 0, 0x1);
		int d = set(0, 15, 0, 0x2);
		dlog("policy volume: MUSIC=%d (%d,%d) VOICE_CALL=15 earpiece/speaker (%d,%d)", stream_index, a, b, c, d);
	}
	if (set_phone && set_force) {
		if (route == ROUTE_EARPIECE) {
			int p = set_phone(3 /*AUDIO_MODE_IN_COMMUNICATION*/, 0);
			int f = set_force(0 /*FOR_COMMUNICATION*/, 0 /*FORCE_NONE -> earpiece*/);
			dlog("route -> earpiece (setPhoneState=%d setForceUse=%d)", p, f);
		} else if (route == ROUTE_SPEAKER) {
			/* Android 15 AudioPolicyManager ignores legacy setForceUse(FOR_COMMUNICATION, FORCE_SPEAKER)
			 * without system_server's AudioDeviceBroker, leaving VOICE_COMMUNICATION stuck on Earpiece (dev=2).
			 * AUDIO_MODE_NORMAL + AAUDIO_USAGE_MEDIA routes cleanly to Speaker (dev=3) with Dolby bypassed. */
			int f = set_force(0 /*FOR_COMMUNICATION*/, 0 /*FORCE_NONE*/);
			int p = set_phone(0 /*AUDIO_MODE_NORMAL*/, 0);
			dlog("route -> speaker (setPhoneState=%d setForceUse=%d)", p, f);
		} else {
			int f = set_force(0 /*FOR_COMMUNICATION*/, 0 /*FORCE_NONE*/);
			int p = set_phone(0 /*AUDIO_MODE_NORMAL*/, 0);
			dlog("route -> media (setPhoneState=%d setForceUse=%d)", p, f);
		}
	}
	g_active_route = route;
	pthread_mutex_unlock(&route_mu);
	dolby_sync(route);
}

static void policy_volume(void)
{
	policy_volume_and_route(read_desired_route());
}

static int listen_unix(const char *path)
{
	struct sockaddr_un a = { .sun_family = AF_UNIX };
	strncpy(a.sun_path, path, sizeof a.sun_path - 1);
	unlink(path);
	int s = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
	if (s < 0 || bind(s, (struct sockaddr *)&a, sizeof a) < 0 || listen(s, 1) < 0) {
		dlog("listen %s: %s", path, strerror(errno));
		exit(1);
	}
	chmod(path, 0777);
	return s;
}

static AAudioStream *open_stream(int dir, int ch, int route)
{
	AAudioStreamBuilder *b;
	AAudioStream *s = NULL;
	int in_call = (route == ROUTE_EARPIECE || route == ROUTE_SPEAKER);
	int use_earpiece = (route == ROUTE_EARPIECE);
	int perf = (dir == AAUDIO_DIRECTION_OUTPUT && low_latency && !in_call)
		? AAUDIO_PERFORMANCE_MODE_LOW_LATENCY
		: AAUDIO_PERFORMANCE_MODE_NONE;
	for (int attempt = 0; attempt < 2; attempt++) {
		AAudio_createStreamBuilder(&b);
		AAudioStreamBuilder_setDirection(b, dir);
		AAudioStreamBuilder_setSampleRate(b, RATE);
		AAudioStreamBuilder_setChannelCount(b, ch);
		AAudioStreamBuilder_setFormat(b, AAUDIO_FORMAT_PCM_I16);
		AAudioStreamBuilder_setSharingMode(b, AAUDIO_SHARING_MODE_SHARED);
		AAudioStreamBuilder_setPerformanceMode(b, perf);
		if (perf == AAUDIO_PERFORMANCE_MODE_NONE)
			AAudioStreamBuilder_setBufferCapacityInFrames(b, 9600);
		if (dir == AAUDIO_DIRECTION_INPUT)
			/* Samsung AIDL HAL routes VOICE_COMMUNICATION input to silent DSP dev=22 without system_server;
			 * CAMCORDER routes to the real hardware MEMS mic (dev=24) in both media and call modes. */
			AAudioStreamBuilder_setInputPreset(b, AAUDIO_INPUT_PRESET_CAMCORDER);
		else
			AAudioStreamBuilder_setUsage(b, use_earpiece ? AAUDIO_USAGE_VOICE_COMMUNICATION : AAUDIO_USAGE_MEDIA);
		aaudio_result_t r = AAudioStreamBuilder_openStream(b, &s);
		AAudioStreamBuilder_delete(b);
		if (r == AAUDIO_OK) {
			/* Samsung AIDL HAL mmap_no_irq_out (burst<=192) stalls without system_server; fall back to primary_out */
			if (dir == AAUDIO_DIRECTION_OUTPUT && perf == AAUDIO_PERFORMANCE_MODE_LOW_LATENCY &&
			    AAudioStream_getFramesPerBurst(s) <= 192) {
				dlog("AAudio output low-latency burst=%d (MMAP), falling back to primary_out", AAudioStream_getFramesPerBurst(s));
				AAudioStream_close(s);
				s = NULL;
				perf = AAUDIO_PERFORMANCE_MODE_NONE;
				continue;
			}
			break;
		}
		dlog("AAudio open %s (route=%s perf=%d): %s", dir == AAUDIO_DIRECTION_INPUT ? "input" : "output", route_name(route), perf, AAudio_convertResultToText(r));
		if (perf == AAUDIO_PERFORMANCE_MODE_NONE) return NULL;
		perf = AAUDIO_PERFORMANCE_MODE_NONE;
	}
	if (!s) return NULL;
	if (dir == AAUDIO_DIRECTION_OUTPUT) {
		int32_t burst = AAudioStream_getFramesPerBurst(s);
		int32_t cap = AAudioStream_getBufferCapacityInFrames(s);
		int32_t want;
		if (low_latency && burst > 0 && burst <= 960) {
			want = burst * 2;
			if (want < 480) want = 480;
		} else {
			want = burst > 0 ? burst * 3 : 1440;
			if (want < 1440) want = 1440;
		}
		if (cap > 0 && want > cap) want = cap;
		AAudioStream_setBufferSizeInFrames(s, want);
	}
	AAudioStream_requestStart(s);
	return s;
}

struct meter { const char *name; long bytes, frames; double acc, pk; double t0; };

static void meter_add(struct meter *m, const int16_t *s, int n)
{
	for (int i = 0; i < n; i++) {
		double v = s[i] / 32768.0;
		m->acc += v * v;
		if (fabs(v) > m->pk) m->pk = fabs(v);
	}
	m->frames += n / 2;
	m->bytes += n * 2;
}

static double mono()
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec + t.tv_nsec * 1e-9;
}

static void meter_log(struct meter *m, int force)
{
	double t = mono();
	if (!force && t - m->t0 < 1.0) return;
	long n = m->frames * 2;
	dlog("%s: %ld bytes, %ld frames, rms=%.5f peak=%.4f", m->name, m->bytes, m->frames, n ? sqrt(m->acc / n) : 0.0, m->pk);
	m->acc = 0;
	m->pk = 0;
	m->t0 = t;
}

/* guest -> speaker / earpiece */
static void serve_out(int c)
{
	int bufsize = low_latency ? 32768 : 131072;
	setsockopt(c, SOL_SOCKET, SO_RCVBUF, &bufsize, sizeof bufsize);
	int cur_route = read_desired_route();
	policy_volume_and_route(cur_route);
	AAudioStream *s = open_stream(AAUDIO_DIRECTION_OUTPUT, 2, cur_route);
	if (!s) return;
	dlog("out: client connected, stream open (route=%s dev=%d rate %d ch %d buf %d/%d burst %d)",
	     route_name(cur_route), AAudioStream_getDeviceId(s),
	     AAudioStream_getSampleRate(s), AAudioStream_getChannelCount(s),
	     AAudioStream_getBufferSizeInFrames(s), AAudioStream_getBufferCapacityInFrames(s),
	     AAudioStream_getFramesPerBurst(s));
	struct meter m = { "out", 0, 0, 0, 0, mono() };
	int16_t buf[FRAMES * 2];
	size_t have = 0;
	int tick = 0;
	for (;;) {
		ssize_t n = read(c, (char *)buf + have, sizeof buf - have);
		if (n <= 0) break;
		have += n;
		if (have < sizeof buf) continue;
		if (++tick >= 8) {
			tick = 0;
			int want = read_desired_route();
			if (want != cur_route) {
				dlog("out: live route switch %s -> %s", route_name(cur_route), route_name(want));
				AAudioStream_requestStop(s);
				AAudioStream_close(s);
				cur_route = want;
				policy_volume_and_route(cur_route);
				s = open_stream(AAUDIO_DIRECTION_OUTPUT, 2, cur_route);
				if (!s) return;
				dlog("out: reopened (route=%s dev=%d)", route_name(cur_route), AAudioStream_getDeviceId(s));
			} else {
				dolby_sync(cur_route);
			}
		}
		int lim = (int)(max_amp * 32767);
		for (int i = 0; i < FRAMES * 2; i++) buf[i] = buf[i] > lim ? lim : buf[i] < -lim ? -lim : buf[i];
		meter_add(&m, buf, FRAMES * 2);
		aaudio_result_t r = AAudioStream_write(s, buf, FRAMES, 1000000000LL);
		if (r < 0) {
			dlog("out: write: %s (reopening stream)", AAudio_convertResultToText(r));
			AAudioStream_requestStop(s);
			AAudioStream_close(s);
			dolby_reset();
			cur_route = read_desired_route();
			policy_volume_and_route(cur_route);
			s = open_stream(AAUDIO_DIRECTION_OUTPUT, 2, cur_route);
			if (!s) break;
		}
		have = 0;
		meter_log(&m, 0);
	}
	meter_log(&m, 1);
	if (s) {
		AAudioStream_requestStop(s);
		AAudioStream_close(s);
	}
	dlog("out: client gone, stream closed");
}

/* microphone -> guest */
static void serve_in(int c)
{
	int cur_route = read_desired_route();
	AAudioStream *s = open_stream(AAUDIO_DIRECTION_INPUT, 1, cur_route);
	if (!s) return;
	dlog("in: client connected, stream open (route=%s dev=%d rate %d ch %d)",
	     route_name(cur_route), AAudioStream_getDeviceId(s),
	     AAudioStream_getSampleRate(s), AAudioStream_getChannelCount(s));
	struct meter m = { "in", 0, 0, 0, 0, mono() };
	int16_t mn[FRAMES], st[FRAMES * 2];
	int tick = 0, muted = read_mic_muted();
	for (;;) {
		if (++tick >= 8) {
			tick = 0;
			int wm = read_mic_muted();
			if (wm != muted) {
				muted = wm;
				dlog("in: mic mute -> %s", muted ? "MUTED" : "LIVE");
			}
		}
		aaudio_result_t r = AAudioStream_read(s, mn, FRAMES, 1000000000LL);
		if (r < 0) {
			dlog("in: read: %s (reopening stream)", AAudio_convertResultToText(r));
			AAudioStream_requestStop(s);
			AAudioStream_close(s);
			cur_route = read_desired_route();
			s = open_stream(AAUDIO_DIRECTION_INPUT, 1, cur_route);
			if (!s) break;
			continue;
		}
		if (r == 0) continue;
		if (muted) {
			memset(st, 0, (size_t)r * 4);
		} else {
			for (int i = 0; i < r; i++) st[2 * i] = st[2 * i + 1] = mn[i];
		}
		meter_add(&m, st, r * 2);
		if (send(c, st, r * 4, MSG_NOSIGNAL) < 0) break;
		meter_log(&m, 0);
	}
	meter_log(&m, 1);
	if (s) {
		AAudioStream_requestStop(s);
		AAudioStream_close(s);
	}
	dlog("in: client gone, stream closed");
}

static void *loop(void *arg)
{
	int ls = ((int *)arg)[0], is_out = ((int *)arg)[1];
	for (;;) {
		int c = accept(ls, NULL, NULL);
		if (c < 0) { if (errno == EINTR) continue; dlog("accept: %s", strerror(errno)); sleep(1); continue; }
		if (is_out) serve_out(c); else serve_in(c);
		close(c);
	}
	return NULL;
}

int main(int argc, char **argv)
{
	const char *dir = "/data/local/tmp/oneos/rootfs/tmp", *log = NULL;
	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--dir") && i + 1 < argc) dir = argv[++i];
		else if (!strcmp(argv[i], "--log") && i + 1 < argc) log = argv[++i];
	}
	dlogf = log ? fopen(log, "a") : stderr;
	if (!dlogf) dlogf = stderr;
	if (getenv("X400_MAXAMP")) max_amp = atof(getenv("X400_MAXAMP")) / 100.0;
	if (getenv("X400_STREAM_INDEX")) stream_index = atoi(getenv("X400_STREAM_INDEX"));
	if (getenv("X400_AUDIO_LOW_LATENCY")) low_latency = atoi(getenv("X400_AUDIO_LOW_LATENCY"));
	signal(SIGPIPE, SIG_IGN);
	char po[256], pi[256];
	snprintf(po, sizeof po, "%s/x400-audio-out.sock", dir);
	snprintf(pi, sizeof pi, "%s/x400-audio-in.sock", dir);
	snprintf(route_file, sizeof route_file, "%s/x400-audio-route", dir);
	snprintf(mute_file, sizeof mute_file, "%s/x400-mic-mute", dir);
	snprintf(dolby_file, sizeof dolby_file, "%s/x400-audio-dolby", dir);
	{
		int rf = open(route_file, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
		if (rf >= 0) { (void)write(rf, "media\n", 6); close(rf); chmod(route_file, 0666); }
		int mf = open(mute_file, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
		if (mf >= 0) { (void)write(mf, "0\n", 2); close(mf); chmod(mute_file, 0666); }
		/* Preserve pre-existing guest dolby setting if present; otherwise seed from X400_DOLBY (default off). */
		int df = open(dolby_file, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0666);
		if (df >= 0) {
			const char *init_dolby = dolby_mode_name(dolby_parse_mode(getenv("X400_DOLBY")));
			char line[16];
			int ln = snprintf(line, sizeof line, "%s\n", init_dolby);
			if (ln > 0) (void)write(df, line, (size_t)ln);
			close(df);
			chmod(dolby_file, 0666);
		}
	}
	static int a_out[2], a_in[2];
	a_out[0] = listen_unix(po); a_out[1] = 1;
	a_in[0] = listen_unix(pi); a_in[1] = 0;
	dlog("x400-audiod up: %s, %s (output ceiling %.0f %%)", po, pi, max_amp * 100);
	policy_volume();
	pthread_t t;
	pthread_create(&t, NULL, loop, a_in);
	loop(a_out);
	return 0;
}
