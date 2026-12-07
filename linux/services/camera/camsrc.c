// linux-x400: x400-camsrc, runs in the guest. Publishes the device's cameras as PipeWire Video/Source nodes (media.role Camera, which is
// what xdg-desktop-portal's Camera portal and GStreamer pipewiredeviceprovider list) and takes frames from x400-camd (Android side) over
// /tmp/x400-cam.sock (camproto.h).
// The camera is only open while somebody uses the node: STREAMING opens the socket (x400-camd opens the sensor), leaving it closes the
// socket (the sensor is closed). Frames are NV12.
// When a portrait size (w < h, e.g. 720x1280 on phones) is negotiated, camsrc requests the landscape sensor frame (h x w) from x400-camd
// and rotates the NV12 buffer clockwise by the sensor's ACAMERA_SENSOR_ORIENTATION (90 or 270 deg) so the picture is upright.
// Usage: x400-camsrc [front|back|both]
// Env:   X400_CAM_SOCK      socket path override (default /tmp/x400-cam.sock)
//        X400_CAM_PORTRAIT  1 to advertise portrait sizes first (auto-enabled on portrait displays)
#define _GNU_SOURCE
#include "camproto.h"
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <pipewire/pipewire.h>
#include <spa/param/video/format-utils.h>
#include <spa/pod/builder.h>
#include <spa/param/props.h>

struct cam_size { uint32_t w, h; };
// Landscape tablets (llvmpipe-friendly 640x480 first, 1280x720 second)
static const struct cam_size SIZES_LANDSCAPE[] = { { 640, 480 }, { 1280, 720 } };
// Portrait phones (upright HD 720x1280 and 480x640 first, landscape 1280x720 and 640x480 also offered)
static const struct cam_size SIZES_PORTRAIT[]  = { { 720, 1280 }, { 480, 640 }, { 1280, 720 }, { 640, 480 } };
#define FPS 30

struct cam {
	const char *name, *desc;
	uint32_t id;			// Android camera id
	struct pw_stream *stream;
	struct spa_hook listener;
	struct spa_source *ev;
	pthread_t th;
	int th_on;
	pthread_mutex_t m;
	int fd;				// socket owned by the reader thread, shutdown() by the loop thread
	volatile int stop;
	uint8_t *last;			// newest frame (already rotated to c->w x c->h if portrait)
	size_t lastcap, lastsize;
	uint64_t seq, ts;
	int fresh;
	uint32_t w, h;			// negotiated PipeWire output size
	unsigned trig, trig_err, processed;
};

static struct pw_main_loop *loop;
static const char *sockpath = CAM_SOCK_GUEST;
static int portrait_mode = 0;

static int read_all(int fd, void *b, size_t n)
{
	char *p = b;

	while (n) {
		ssize_t r = recv(fd, p, n, 0);
		if (r < 0 && errno == EINTR) continue;
		if (r <= 0) return -1;
		p += r; n -= r;
	}
	return 0;
}

// Rotate a tightly packed NV12 frame (sw x sh) clockwise by 90 or 270 degrees into dst (sh x sw).
static void rotate_nv12_90_270(const uint8_t *src, uint8_t *dst, uint32_t sw, uint32_t sh, uint32_t deg)
{
	const uint32_t dw = sh;
	const uint32_t dh = sw;
	const uint8_t *src_uv = src + (size_t)sw * sh;
	uint8_t *dst_uv = dst + (size_t)dw * dh;
	const uint32_t suw = sw >> 1, suh = sh >> 1;
	const uint32_t duw = dw >> 1;

	if (deg == 270) {
		for (uint32_t y = 0; y < sh; y++) {
			const uint8_t *row = src + (size_t)y * sw;
			for (uint32_t x = 0; x < sw; x++)
				dst[(size_t)(dh - 1 - x) * dw + y] = row[x];
		}
		for (uint32_t uy = 0; uy < suh; uy++) {
			const uint16_t *row = (const uint16_t *)(src_uv + (size_t)uy * sw);
			for (uint32_t ux = 0; ux < suw; ux++)
				((uint16_t *)dst_uv)[(size_t)(suw - 1 - ux) * duw + uy] = row[ux];
		}
	} else {
		// 90 degrees clockwise
		for (uint32_t y = 0; y < sh; y++) {
			const uint8_t *row = src + (size_t)y * sw;
			const uint32_t dx = dw - 1 - y;
			for (uint32_t x = 0; x < sw; x++)
				dst[(size_t)x * dw + dx] = row[x];
		}
		for (uint32_t uy = 0; uy < suh; uy++) {
			const uint16_t *row = (const uint16_t *)(src_uv + (size_t)uy * sw);
			const uint32_t dux = duw - 1 - uy;
			for (uint32_t ux = 0; ux < suw; ux++)
				((uint16_t *)dst_uv)[(size_t)ux * duw + dux] = row[ux];
		}
	}
}

static int connect_camd(struct cam *c)
{
	struct sockaddr_un sa = { .sun_family = AF_UNIX };
	int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);

	snprintf(sa.sun_path, sizeof sa.sun_path, "%s", sockpath);
	if (fd < 0 || connect(fd, (struct sockaddr *)&sa, sizeof sa)) {
		if (fd >= 0) close(fd);
		return -1;
	}
	(void)c;
	return fd;
}

static void *reader(void *arg)
{
	struct cam *c = arg;
	uint8_t *buf = NULL, *rotbuf = NULL;
	size_t cap = 0, rotcap = 0;

	while (!c->stop) {
		int fd = connect_camd(c);
		int want_rot = (c->w < c->h);
		uint32_t req_w = want_rot ? c->h : c->w;
		uint32_t req_h = want_rot ? c->w : c->h;
		struct cam_req rq = { CAM_MAGIC, CAM_REQ_OPEN, c->id, req_w, req_h, FPS };
		struct cam_hdr hd;
		uint32_t rot_deg = 90;

		if (fd < 0) { fprintf(stderr, "camsrc[%s]: cannot connect %s: %s\n", c->name, sockpath, strerror(errno)); sleep(1); continue; }
		pthread_mutex_lock(&c->m); c->fd = fd; pthread_mutex_unlock(&c->m);
		if (c->stop || send(fd, &rq, sizeof rq, MSG_NOSIGNAL) != (ssize_t)sizeof rq || read_all(fd, &hd, sizeof hd) || hd.magic != CAM_MAGIC) goto out;
		if (hd.type == CAM_ERROR) { fprintf(stderr, "camsrc[%s]: camd could not open camera %u: %d\n", c->name, c->id, hd.error); goto retry; }
		rot_deg = (hd.rotation == 270) ? 270 : 90;
		fprintf(stderr, "camsrc[%s]: camera %u open, sensor %ux%u -> out %ux%u (rot=%u)\n",
			c->name, c->id, hd.width, hd.height, c->w, c->h, want_rot ? rot_deg : 0);
		while (!c->stop && !read_all(fd, &hd, sizeof hd) && hd.magic == CAM_MAGIC && hd.type == CAM_FRAME) {
			if (hd.size > cap) { cap = hd.size; buf = realloc(buf, cap); }
			if (read_all(fd, buf, hd.size)) break;
			const uint8_t *out_ptr = buf;
			if (want_rot && hd.width == req_w && hd.height == req_h) {
				if (hd.size > rotcap) { rotcap = hd.size; rotbuf = realloc(rotbuf, rotcap); }
				rotate_nv12_90_270(buf, rotbuf, hd.width, hd.height, rot_deg);
				out_ptr = rotbuf;
			}
			pthread_mutex_lock(&c->m);
			if (c->lastcap < hd.size) { c->lastcap = hd.size; c->last = realloc(c->last, hd.size); }
			memcpy(c->last, out_ptr, hd.size);
			c->lastsize = hd.size; c->seq = hd.seq; c->ts = hd.ts_ns; c->fresh = 1;
			pthread_mutex_unlock(&c->m);
			pw_loop_signal_event(pw_main_loop_get_loop(loop), c->ev);
		}
		goto out;
retry:
		sleep(2);
out:
		pthread_mutex_lock(&c->m); c->fd = -1; pthread_mutex_unlock(&c->m);
		close(fd);
	}
	free(buf);
	free(rotbuf);
	return NULL;
}

static void start_reader(struct cam *c)
{
	if (c->th_on) return;
	c->stop = 0; c->fd = -1;
	if (!pthread_create(&c->th, NULL, reader, c)) c->th_on = 1;
}

static void stop_reader(struct cam *c)
{
	if (!c->th_on) return;
	c->stop = 1;
	pthread_mutex_lock(&c->m);
	if (c->fd >= 0) shutdown(c->fd, SHUT_RDWR);
	pthread_mutex_unlock(&c->m);
	pthread_join(c->th, NULL);
	c->th_on = 0;
	fprintf(stderr, "camsrc[%s]: camera closed\n", c->name);
}

// a frame arrived on the reader thread: let the graph run once
static void on_event(void *data, uint64_t count)
{
	struct cam *c = data;
	int r = pw_stream_trigger_process(c->stream);

	(void)count;
	if (r < 0 && !c->trig_err++)
		fprintf(stderr, "camsrc[%s]: pw_stream_trigger_process: %s\n", c->name, strerror(-r));
	c->trig++;
}

static void on_process(void *data)
{
	struct cam *c = data;
	struct pw_buffer *b = pw_stream_dequeue_buffer(c->stream);
	struct spa_data *d;
	struct spa_meta_header *h;

	if (!b) return;
	c->processed++;
	d = &b->buffer->datas[0];
	pthread_mutex_lock(&c->m);
	if (d->data && c->last && c->lastsize <= d->maxsize) {
		memcpy(d->data, c->last, c->lastsize);
		d->chunk->offset = 0;
		d->chunk->size = c->lastsize;
		d->chunk->stride = c->w;
		if ((h = spa_buffer_find_meta_data(b->buffer, SPA_META_Header, sizeof *h))) {
			// camd stamps frames with CLOCK_MONOTONIC since boot, which has nothing to do with the running time of the consumer's clock (gstpipewiresrc takes this as the PTS of a live,
			// clock-providing source): -1 means no PTS, so the sink shows the frame when it arrives instead of holding it back or dropping it as late
			h->pts = (uint64_t)-1;
			h->seq = c->seq;
			h->flags = 0;
			h->dts_offset = 0;
		}
	} else {
		d->chunk->size = 0;
	}
	pthread_mutex_unlock(&c->m);
	pw_stream_queue_buffer(c->stream, b);
}

static void on_state(void *data, enum pw_stream_state old, enum pw_stream_state state, const char *error)
{
	struct cam *c = data;

	fprintf(stderr, "camsrc[%s]: %s -> %s%s%s\n", c->name, pw_stream_state_as_string(old), pw_stream_state_as_string(state), error ? ": " : "", error ? error : "");
	if (state == PW_STREAM_STATE_STREAMING) start_reader(c);
	else {
		fprintf(stderr, "camsrc[%s]: triggers %u processed %u errors %u\n", c->name, c->trig, c->processed, c->trig_err);
		stop_reader(c);
	}
}

static void on_param(void *data, uint32_t id, const struct spa_pod *param)
{
	struct cam *c = data;
	struct spa_video_info_raw vi;
	uint8_t buf[1024];
	struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof buf);
	const struct spa_pod *params[2];

	if (id != SPA_PARAM_Format || !param) return;
	if (spa_format_video_raw_parse(param, &vi) < 0) return;
	c->w = vi.size.width; c->h = vi.size.height;
	fprintf(stderr, "camsrc[%s]: format %ux%u\n", c->name, c->w, c->h);
	params[0] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
		SPA_PARAM_BUFFERS_buffers, SPA_POD_CHOICE_RANGE_Int(4, 2, 8),
		SPA_PARAM_BUFFERS_blocks, SPA_POD_Int(1),
		SPA_PARAM_BUFFERS_size, SPA_POD_Int(c->w * c->h * 3 / 2),
		SPA_PARAM_BUFFERS_stride, SPA_POD_Int(c->w),
		SPA_PARAM_BUFFERS_dataType, SPA_POD_CHOICE_FLAGS_Int((1u << SPA_DATA_MemFd) | (1u << SPA_DATA_MemPtr)));
	params[1] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta,
		SPA_PARAM_META_type, SPA_POD_Id(SPA_META_Header),
		SPA_PARAM_META_size, SPA_POD_Int(sizeof(struct spa_meta_header)));
	pw_stream_update_params(c->stream, params, 2);
}

static const struct pw_stream_events ev = {
	PW_VERSION_STREAM_EVENTS,
	.state_changed = on_state,
	.param_changed = on_param,
	.process = on_process,
};

static int cam_publish(struct cam *c)
{
	uint8_t buf[4096];
	struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof buf);
	const struct cam_size *sizes = portrait_mode ? SIZES_PORTRAIT : SIZES_LANDSCAPE;
	int nsizes = portrait_mode ? (int)(sizeof SIZES_PORTRAIT / sizeof SIZES_PORTRAIT[0])
				   : (int)(sizeof SIZES_LANDSCAPE / sizeof SIZES_LANDSCAPE[0]);
	const struct spa_pod *params[4];
	struct pw_properties *p = pw_properties_new(
		PW_KEY_MEDIA_CLASS, "Video/Source", PW_KEY_MEDIA_TYPE, "Video", PW_KEY_MEDIA_CATEGORY, "Capture", PW_KEY_MEDIA_ROLE, "Camera",
		PW_KEY_NODE_NAME, c->name, PW_KEY_NODE_DESCRIPTION, c->desc, PW_KEY_NODE_NICK, c->desc, "node.pause-on-idle", "true",
		"api.x400.camera.id", c->id == 0 ? "0" : "1", NULL);

	pthread_mutex_init(&c->m, NULL);
	c->fd = -1;
	c->ev = pw_loop_add_event(pw_main_loop_get_loop(loop), on_event, c);
	c->stream = pw_stream_new_simple(pw_main_loop_get_loop(loop), c->name, p, &ev, c);
	if (!c->stream) return -1;
	for (int i = 0; i < nsizes; i++)
		params[i] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
			SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video),
			SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw),
			SPA_FORMAT_VIDEO_format, SPA_POD_Id(SPA_VIDEO_FORMAT_NV12),
			SPA_FORMAT_VIDEO_size, SPA_POD_Rectangle(&SPA_RECTANGLE(sizes[i].w, sizes[i].h)),
			SPA_FORMAT_VIDEO_framerate, SPA_POD_Fraction(&SPA_FRACTION(FPS, 1)));
	return pw_stream_connect(c->stream, PW_DIRECTION_OUTPUT, PW_ID_ANY,
				 PW_STREAM_FLAG_DRIVER | PW_STREAM_FLAG_MAP_BUFFERS, params, nsizes);
}

static void on_quit(void *data, int sig)
{
	(void)data; (void)sig;
	pw_main_loop_quit(loop);
}

static int load_cam_list(struct cam *cams, int maxn, const char *which)
{
	FILE *f = fopen("/tmp/x400-cam-list", "r");
	int n = 0;

	if (f) {
		char line[256];
		while (n < maxn && fgets(line, sizeof line, f)) {
			unsigned int id = 0;
			int rot = 0;
			float focal = 0.0f;
			char facing[16] = { 0 };
			int pos = 0;
			if (sscanf(line, "%u %15s %d %f %n", &id, facing, &rot, &focal, &pos) < 4)
				continue;
			int is_back = !strcmp(facing, "back");
			if (!strcmp(which, "back") && !is_back) continue;
			if (!strcmp(which, "front") && is_back) continue;
			char *lbl = line + pos;
			size_t l = strlen(lbl);
			while (l > 0 && (lbl[l - 1] == '\n' || lbl[l - 1] == '\r')) lbl[--l] = '\0';
			char *nstr = malloc(48);
			snprintf(nstr, 48, "x400-camera-%u", id);
			if (id == 0) snprintf(nstr, 48, "x400-camera-back");
			else if (id == 1) snprintf(nstr, 48, "x400-camera-front");
			cams[n].name = nstr;
			cams[n].desc = strdup(l > 0 ? lbl : (is_back ? "Rear Camera" : "Front Camera"));
			cams[n].id = id;
			n++;
		}
		fclose(f);
	}
	if (n == 0) {
		if (strcmp(which, "front") != 0 && n < maxn) {
			cams[n].name = "x400-camera-back";
			cams[n].desc = "Rear Camera";
			cams[n].id = 0;
			n++;
		}
		if (strcmp(which, "back") != 0 && n < maxn) {
			cams[n].name = "x400-camera-front";
			cams[n].desc = "Front Camera";
			cams[n].id = 1;
			n++;
		}
	}
	return n;
}

int main(int argc, char **argv)
{
	static struct cam cams[8];
	const char *which = argc > 1 ? argv[1] : "both";
	const char *pm = getenv("X400_CAM_PORTRAIT");
	int ncams = 0;

	if (getenv("X400_CAM_SOCK")) sockpath = getenv("X400_CAM_SOCK");
	if (pm && atoi(pm) > 0) portrait_mode = 1;
	signal(SIGPIPE, SIG_IGN);
	pw_init(&argc, &argv);
	loop = pw_main_loop_new(NULL);
	pw_loop_add_signal(pw_main_loop_get_loop(loop), SIGINT, on_quit, NULL);
	pw_loop_add_signal(pw_main_loop_get_loop(loop), SIGTERM, on_quit, NULL);

	/* Wait briefly for x400-camd to write /tmp/x400-cam-list on session boot */
	for (int w = 0; w < 20 && access("/tmp/x400-cam-list", R_OK) != 0; w++)
		usleep(250000);
	ncams = load_cam_list(cams, 8, which);

	for (int i = 0; i < ncams; i++) {
		if (cam_publish(&cams[i]) < 0) { fprintf(stderr, "camsrc: cannot publish %s\n", cams[i].name); return 1; }
		fprintf(stderr, "camsrc: published %s '%s' (Android camera %u, portrait=%d)\n",
			cams[i].name, cams[i].desc, cams[i].id, portrait_mode);
	}
	pw_main_loop_run(loop);
	for (int i = 0; i < ncams; i++)
		if (cams[i].stream) { stop_reader(&cams[i]); pw_stream_destroy(cams[i].stream); }
	pw_main_loop_destroy(loop);
	pw_deinit();
	return 0;
}
