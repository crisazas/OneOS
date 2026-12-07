/* SPDX-License-Identifier: LGPL-2.1-or-later */
/*
 * OneOS Linux: native libcamera pipeline handler bridging Android camera2 (x400-camd)
 * over /tmp/x400-cam.sock into standard libcamera::Camera devices.
 *
 * Enables plasma-camera (KDE Plasma Mobile), GStreamer libcamerasrc, PipeWire
 * spa-libcamera, and all libcamera applications on stock Android GKI kernels
 * without custom kernel modules.
 */

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <deque>
#include <errno.h>
#include <fstream>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <sstream>
#include <string>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>
#include <vector>

#include <libcamera/base/log.h>
#include <libcamera/base/memfd.h>
#include <libcamera/base/object.h>
#include <libcamera/base/shared_fd.h>
#include <libcamera/base/signal.h>
#include <libcamera/base/utils.h>

#include <libcamera/control_ids.h>
#include <libcamera/controls.h>
#include <libcamera/formats.h>
#include <libcamera/pixel_format.h>
#include <libcamera/property_ids.h>
#include <libcamera/stream.h>

#include "libcamera/internal/camera.h"
#include "libcamera/internal/formats.h"
#include "libcamera/internal/framebuffer.h"
#include "libcamera/internal/pipeline_handler.h"
#include "libcamera/internal/request.h"

namespace libcamera {

LOG_DEFINE_CATEGORY(OneOS)

namespace {

constexpr uint32_t kCamMagic = 0x58344300u;
constexpr uint32_t kCamReqOpen = 1;
constexpr uint32_t kCamFormat = 1;
constexpr uint32_t kCamFrame = 2;
constexpr uint32_t kCamError = 3;
constexpr uint32_t kCamFps = 30;
constexpr const char *kDefaultSock = "/tmp/x400-cam.sock";
constexpr const char *kDefaultList = "/tmp/x400-cam-list";

struct CamReq {
	uint32_t magic, cmd;
	uint32_t id;
	uint32_t width, height;
	uint32_t fps;
};

struct CamHdr {
	uint32_t magic, type;
	uint32_t width, height, stride, pixfmt;
	uint32_t size;
	uint32_t rotation;
	uint32_t facing;
	int32_t error;
	uint64_t seq, ts_ns;
};

struct OneOSCamInfo {
	uint32_t androidId = 0;
	bool back = true;
	int rotation = 90;
	std::string label;
};

uint64_t currentTimestamp()
{
	const auto now = std::chrono::steady_clock::now();
	return std::chrono::duration_cast<std::chrono::nanoseconds>(
		now.time_since_epoch()).count();
}

bool readAll(int fd, void *buf, size_t len)
{
	char *p = static_cast<char *>(buf);
	while (len > 0) {
		ssize_t r = ::recv(fd, p, len, 0);
		if (r < 0 && errno == EINTR)
			continue;
		if (r <= 0)
			return false;
		p += r;
		len -= static_cast<size_t>(r);
	}
	return true;
}

void rotateNv12_90_270(const uint8_t *src, uint8_t *dst, uint32_t sw, uint32_t sh, uint32_t deg)
{
	const uint32_t dw = sh;
	const uint32_t dh = sw;
	const uint8_t *srcUv = src + static_cast<size_t>(sw) * sh;
	uint8_t *dstUv = dst + static_cast<size_t>(dw) * dh;
	const uint32_t suw = sw >> 1;
	const uint32_t suh = sh >> 1;
	const uint32_t duw = dw >> 1;

	if (deg == 270) {
		for (uint32_t y = 0; y < sh; y++) {
			const uint8_t *row = src + static_cast<size_t>(y) * sw;
			for (uint32_t x = 0; x < sw; x++)
				dst[static_cast<size_t>(dh - 1 - x) * dw + y] = row[x];
		}
		for (uint32_t uy = 0; uy < suh; uy++) {
			const uint16_t *row = reinterpret_cast<const uint16_t *>(srcUv + static_cast<size_t>(uy) * sw);
			for (uint32_t ux = 0; ux < suw; ux++)
				reinterpret_cast<uint16_t *>(dstUv)[static_cast<size_t>(suw - 1 - ux) * duw + uy] = row[ux];
		}
	} else {
		for (uint32_t y = 0; y < sh; y++) {
			const uint8_t *row = src + static_cast<size_t>(y) * sw;
			const uint32_t dx = dw - 1 - y;
			for (uint32_t x = 0; x < sw; x++)
				dst[static_cast<size_t>(x) * dw + dx] = row[x];
		}
		for (uint32_t uy = 0; uy < suh; uy++) {
			const uint16_t *row = reinterpret_cast<const uint16_t *>(srcUv + static_cast<size_t>(uy) * sw);
			const uint32_t dux = duw - 1 - uy;
			for (uint32_t ux = 0; ux < suw; ux++)
				reinterpret_cast<uint16_t *>(dstUv)[static_cast<size_t>(ux) * duw + dux] = row[ux];
		}
	}
}

void scaleNv12Nearest(const uint8_t *src, uint32_t sw, uint32_t sh,
		      uint8_t *dst, uint32_t dw, uint32_t dh)
{
	if (sw == dw && sh == dh) {
		std::memcpy(dst, src, static_cast<size_t>(dw) * dh * 3 / 2);
		return;
	}
	for (uint32_t y = 0; y < dh; y++) {
		uint32_t sy = (y * sh) / dh;
		const uint8_t *srow = src + static_cast<size_t>(sy) * sw;
		uint8_t *drow = dst + static_cast<size_t>(y) * dw;
		for (uint32_t x = 0; x < dw; x++)
			drow[x] = srow[(x * sw) / dw];
	}
	const uint8_t *suv = src + static_cast<size_t>(sw) * sh;
	uint8_t *duv = dst + static_cast<size_t>(dw) * dh;
	const uint32_t suw = sw >> 1, suh = sh >> 1;
	const uint32_t duw = dw >> 1, duh = dh >> 1;
	for (uint32_t y = 0; y < duh; y++) {
		uint32_t sy = (y * suh) / duh;
		const uint16_t *srow = reinterpret_cast<const uint16_t *>(suv + static_cast<size_t>(sy) * sw);
		uint16_t *drow = reinterpret_cast<uint16_t *>(duv + static_cast<size_t>(y) * dw);
		for (uint32_t x = 0; x < duw; x++)
			drow[x] = srow[(x * suw) / duw];
	}
}

bool detectPortraitDisplay()
{
	if (const char *env = std::getenv("X400_CAM_PORTRAIT"))
		return std::atoi(env) > 0;

	std::ifstream f("/tmp/linux-device.env");
	if (!f.is_open())
		return false;

	int w = 0, h = 0;
	std::string line;
	while (std::getline(f, line)) {
		if (line.rfind("DISPLAY_WIDTH=", 0) == 0)
			w = std::atoi(line.c_str() + 14);
		else if (line.rfind("DISPLAY_HEIGHT=", 0) == 0)
			h = std::atoi(line.c_str() + 15);
	}
	return w > 0 && h > w;
}

std::string cameraSockPath()
{
	if (const char *env = std::getenv("X400_CAM_SOCK"))
		return env;
	return kDefaultSock;
}

std::vector<OneOSCamInfo> discoverCameras()
{
	std::vector<OneOSCamInfo> cams;
	std::ifstream f(kDefaultList);
	if (f.is_open()) {
		std::string line;
		while (std::getline(f, line)) {
			if (line.empty())
				continue;
			std::istringstream iss(line);
			OneOSCamInfo info;
			std::string facingStr;
			float focal = 0.0f;
			if (!(iss >> info.androidId >> facingStr >> info.rotation >> focal))
				continue;
			info.back = (facingStr == "back");
			std::getline(iss >> std::ws, info.label);
			if (info.label.empty())
				info.label = info.back ? "Rear Camera" : "Front Camera";
			cams.push_back(std::move(info));
		}
	}

	if (!cams.empty())
		return cams;

	struct stat st;
	if (::stat(cameraSockPath().c_str(), &st) == 0) {
		cams.push_back({ 0, true, 90, "Rear Camera" });
		cams.push_back({ 1, false, 270, "Front Camera" });
	}
	return cams;
}

} /* namespace */

class OneOSCameraData : public Camera::Private
{
public:
	static constexpr unsigned int kMaxStreams = 3;

	OneOSCameraData(PipelineHandler *pipe, const OneOSCamInfo &info, bool portrait)
		: Camera::Private(pipe), info_(info), portrait_(portrait)
	{
		if (portrait_) {
			resolutions_ = {
				Size(1080, 1920),
				Size(720, 1280),
				Size(480, 640),
				Size(1920, 1080),
				Size(1280, 720),
				Size(640, 480),
			};
			defaultSize_ = Size(720, 1280);
			stillSize_ = Size(1080, 1920);
		} else {
			resolutions_ = {
				Size(1920, 1080),
				Size(1280, 720),
				Size(640, 480),
			};
			defaultSize_ = Size(1280, 720);
			stillSize_ = Size(1920, 1080);
		}

		properties_.set(properties::Model, info_.label);
		properties_.set(properties::Location,
				info_.back ? properties::CameraLocationBack
					   : properties::CameraLocationFront);
		properties_.set(properties::Rotation, 0);
		properties_.set(properties::PixelArrayActiveAreas,
				{ Rectangle(defaultSize_) });

		ControlInfoMap::Map ctrls;
		ctrls.emplace(&controls::AeEnable, ControlInfo(false, true, true));
		ctrls.emplace(&controls::ExposureValue, ControlInfo(-2.0f, 2.0f, 0.0f));
		ctrls.emplace(&controls::ExposureTime, ControlInfo(1000, 100000, 33333));
		ctrls.emplace(&controls::FrameDurationLimits,
			      ControlInfo(static_cast<int64_t>(33333),
					  static_cast<int64_t>(100000),
					  static_cast<int64_t>(33333)));
		controlInfo_ = ControlInfoMap(std::move(ctrls), controls::controls);

		streams_.resize(kMaxStreams);
	}

	~OneOSCameraData()
	{
		stopReader();
	}

	int startReader()
	{
		stopReader();

		int fd = openCamdSocket();
		if (fd < 0)
			return fd;

		{
			std::lock_guard<std::mutex> lk(sockMtx_);
			sockFd_ = fd;
		}
		seq_ = 0;
		const uint64_t gen = generation_.fetch_add(1) + 1;
		active_.store(true);
		stopping_.store(false);
		readerThread_ = std::thread(&OneOSCameraData::readerLoop, this, gen);
		return 0;
	}

	void stopReader()
	{
		active_.store(false);
		generation_.fetch_add(1);
		stopping_.store(true);
		{
			std::lock_guard<std::mutex> lk(sockMtx_);
			if (sockFd_ >= 0)
				::shutdown(sockFd_, SHUT_RDWR);
		}
		if (readerThread_.joinable())
			readerThread_.join();
		{
			std::lock_guard<std::mutex> lk(sockMtx_);
			if (sockFd_ >= 0) {
				::close(sockFd_);
				sockFd_ = -1;
			}
		}
		std::lock_guard<std::mutex> lk(reqMtx_);
		pendingReqs_.clear();
	}

	void enqueueRequest(Request *req)
	{
		std::lock_guard<std::mutex> lk(reqMtx_);
		if (!stopping_.load())
			pendingReqs_.push_back(req);
	}

	OneOSCamInfo info_;
	bool portrait_ = false;
	std::vector<Size> resolutions_;
	Size defaultSize_;
	Size stillSize_;
	Size primarySize_;
	std::vector<Stream> streams_;
	std::atomic<bool> active_{ false };
	std::atomic<uint64_t> generation_{ 0 };

	/* Emitted from readerThread_ with ConnectionTypeQueued to PipelineHandlerOneOS thread. */
	Signal<OneOSCameraData *, Request *, uint64_t, unsigned int, uint64_t, bool> requestReady;

private:
	int openCamdSocket()
	{
		int fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
		if (fd < 0)
			return -errno;

		struct sockaddr_un sa {};
		sa.sun_family = AF_UNIX;
		std::snprintf(sa.sun_path, sizeof(sa.sun_path), "%s", cameraSockPath().c_str());
		if (::connect(fd, reinterpret_cast<struct sockaddr *>(&sa), sizeof(sa)) < 0) {
			int err = -errno;
			::close(fd);
			LOG(OneOS, Error) << "Failed to connect to " << sa.sun_path << ": " << strerror(-err);
			return err;
		}

		wantRot_ = (primarySize_.width < primarySize_.height);
		reqW_ = wantRot_ ? primarySize_.height : primarySize_.width;
		reqH_ = wantRot_ ? primarySize_.width : primarySize_.height;

		CamReq rq { kCamMagic, kCamReqOpen, info_.androidId, reqW_, reqH_, kCamFps };
		CamHdr hd {};
		if (::send(fd, &rq, sizeof(rq), MSG_NOSIGNAL) != static_cast<ssize_t>(sizeof(rq)) ||
		    !readAll(fd, &hd, sizeof(hd)) || hd.magic != kCamMagic || hd.type == kCamError) {
			::close(fd);
			LOG(OneOS, Error) << "x400-camd failed to open Android camera " << info_.androidId
					  << " (type=" << hd.type << " err=" << hd.error << ")";
			return -EIO;
		}

		rotDeg_ = (hd.rotation == 270) ? 270 : 90;
		return fd;
	}

	void readerLoop(uint64_t gen)
	{
		std::vector<uint8_t> rawBuf;
		std::vector<uint8_t> rotBuf;
		CamHdr hd {};
		int reconnects = 0;

		while (!stopping_.load()) {
			int fd;
			{
				std::lock_guard<std::mutex> lk(sockMtx_);
				fd = sockFd_;
			}
			if (fd < 0)
				break;

			if (!readAll(fd, &hd, sizeof(hd)) || hd.magic != kCamMagic || hd.type != kCamFrame) {
				if (stopping_.load() || reconnects >= 3)
					break;
				reconnects++;
				LOG(OneOS, Warning) << "Stream interrupted on camera " << info_.androidId
						    << ", reconnecting (" << reconnects << "/3)";
				{
					std::lock_guard<std::mutex> lk(sockMtx_);
					if (sockFd_ >= 0) {
						::close(sockFd_);
						sockFd_ = -1;
					}
				}
				::usleep(150000);
				if (stopping_.load())
					break;
				int nfd = openCamdSocket();
				if (nfd < 0)
					break;
				std::lock_guard<std::mutex> lk(sockMtx_);
				sockFd_ = nfd;
				continue;
			}

			reconnects = 0;
			if (rawBuf.size() < hd.size)
				rawBuf.resize(hd.size);
			if (!readAll(fd, rawBuf.data(), hd.size))
				continue;

			Request *req = nullptr;
			{
				std::lock_guard<std::mutex> lk(reqMtx_);
				if (!stopping_.load() && !pendingReqs_.empty()) {
					req = pendingReqs_.front();
					pendingReqs_.pop_front();
				}
			}
			if (!req || stopping_.load())
				continue;

			const uint8_t *framePtr = rawBuf.data();
			uint32_t frameW = hd.width;
			uint32_t frameH = hd.height;
			if (wantRot_ && hd.width == reqW_ && hd.height == reqH_) {
				if (rotBuf.size() < hd.size)
					rotBuf.resize(hd.size);
				rotateNv12_90_270(rawBuf.data(), rotBuf.data(), hd.width, hd.height, rotDeg_);
				framePtr = rotBuf.data();
				frameW = hd.height;
				frameH = hd.width;
			}

			bool allOk = true;
			for (const auto &[stream, buffer] : req->buffers()) {
				const Size &dstSize = stream->configuration().size;
				const size_t dstBytes = static_cast<size_t>(dstSize.width) * dstSize.height * 3 / 2;

				Span<const FrameBuffer::Plane> planes = buffer->planes();
				if (!planes.empty() && planes[0].fd.isValid()) {
					void *map = ::mmap(nullptr, dstBytes, PROT_READ | PROT_WRITE,
							   MAP_SHARED, planes[0].fd.get(), 0);
					if (map != MAP_FAILED) {
						scaleNv12Nearest(framePtr, frameW, frameH,
								 static_cast<uint8_t *>(map),
								 dstSize.width, dstSize.height);
						::munmap(map, dstBytes);
					} else {
						allOk = false;
					}
				} else {
					allOk = false;
				}
			}

			if (stopping_.load())
				break;

			const uint64_t ts = currentTimestamp();
			const unsigned int seq = seq_++;
			requestReady.emit(this, req, gen, seq, ts, allOk);
		}
	}

	std::mutex sockMtx_;
	int sockFd_ = -1;
	bool wantRot_ = false;
	uint32_t reqW_ = 1280;
	uint32_t reqH_ = 720;
	uint32_t rotDeg_ = 90;
	unsigned int seq_ = 0;

	std::atomic<bool> stopping_{ false };
	std::thread readerThread_;
	std::mutex reqMtx_;
	std::deque<Request *> pendingReqs_;
};

class OneOSCameraConfiguration : public CameraConfiguration
{
public:
	static constexpr unsigned int kBufferCount = 4;

	OneOSCameraConfiguration(const OneOSCameraData *data)
		: CameraConfiguration(), data_(data)
	{
	}

	Status validate() override
	{
		if (config_.empty())
			return Invalid;

		Status status = Valid;
		if (config_.size() > OneOSCameraData::kMaxStreams) {
			config_.resize(OneOSCameraData::kMaxStreams);
			status = Adjusted;
		}

		for (StreamConfiguration &cfg : config_) {
			bool found = false;
			for (const Size &s : data_->resolutions_) {
				if (s == cfg.size) {
					found = true;
					break;
				}
			}
			if (!found) {
				cfg.size = data_->defaultSize_;
				status = Adjusted;
			}

			if (cfg.pixelFormat != formats::NV12) {
				cfg.pixelFormat = formats::NV12;
				status = Adjusted;
			}

			if (cfg.colorSpace != ColorSpace::Rec709 &&
			    cfg.colorSpace != ColorSpace::Sycc) {
				cfg.colorSpace = ColorSpace::Rec709;
				status = Adjusted;
			}

			const PixelFormatInfo &info = PixelFormatInfo::info(cfg.pixelFormat);
			cfg.stride = info.stride(cfg.size.width, 0, 1);
			cfg.frameSize = info.frameSize(cfg.size, 1);
			cfg.bufferCount = kBufferCount;
		}

		return status;
	}

private:
	const OneOSCameraData *data_;
};

class PipelineHandlerOneOS : public PipelineHandler
{
public:
	PipelineHandlerOneOS(CameraManager *manager)
		: PipelineHandler(manager)
	{
	}

	~PipelineHandlerOneOS()
	{
		if (resetCreated_)
			created_ = false;
	}

	std::unique_ptr<CameraConfiguration>
	generateConfiguration(Camera *camera, Span<const StreamRole> roles) override
	{
		OneOSCameraData *data = cameraData(camera);
		auto config = std::make_unique<OneOSCameraConfiguration>(data);

		if (roles.empty())
			return config;

		for (const StreamRole role : roles) {
			switch (role) {
			case StreamRole::Viewfinder:
			case StreamRole::StillCapture:
			case StreamRole::VideoRecording:
				break;
			default:
				return {};
			}

			std::map<PixelFormat, std::vector<SizeRange>> formatsMap;
			std::vector<SizeRange> ranges;
			for (const Size &s : data->resolutions_)
				ranges.emplace_back(s);
			formatsMap[formats::NV12] = std::move(ranges);

			StreamFormats streamFormats(formatsMap);
			StreamConfiguration cfg(streamFormats);
			cfg.pixelFormat = formats::NV12;
			cfg.size = (role == StreamRole::StillCapture) ? data->stillSize_ : data->defaultSize_;
			cfg.bufferCount = OneOSCameraConfiguration::kBufferCount;
			cfg.colorSpace = ColorSpace::Rec709;

			config->addConfiguration(cfg);
		}

		config->validate();
		return config;
	}

	int configure(Camera *camera, CameraConfiguration *config) override
	{
		OneOSCameraData *data = cameraData(camera);
		data->primarySize_ = config->at(0).size;
		for (auto [i, c] : utils::enumerate(*config)) {
			c.setStream(&data->streams_[i]);
			if (static_cast<uint64_t>(c.size.width) * c.size.height >
			    static_cast<uint64_t>(data->primarySize_.width) * data->primarySize_.height)
				data->primarySize_ = c.size;
		}
		return 0;
	}

	int exportFrameBuffers([[maybe_unused]] Camera *camera,
			       Stream *stream,
			       std::vector<std::unique_ptr<FrameBuffer>> *buffers) override
	{
		const StreamConfiguration &cfg = stream->configuration();
		const PixelFormatInfo &info = PixelFormatInfo::info(cfg.pixelFormat);

		std::vector<unsigned int> planeSizes;
		unsigned int totalSize = 0;
		for (size_t i = 0; i < info.numPlanes(); ++i) {
			unsigned int sz = info.planeSize(cfg.size, i);
			planeSizes.push_back(sz);
			totalSize += sz;
		}

		for (unsigned int i = 0; i < cfg.bufferCount; ++i) {
			SharedFD fd(MemFd::create("oneos-cam", totalSize));
			if (!fd.isValid()) {
				buffers->clear();
				return -ENOMEM;
			}
			std::vector<FrameBuffer::Plane> planes;
			unsigned int offset = 0;
			for (unsigned int sz : planeSizes) {
				planes.emplace_back(FrameBuffer::Plane{ fd, offset, sz });
				offset += sz;
			}
			buffers->push_back(std::make_unique<FrameBuffer>(planes));
		}

		return cfg.bufferCount;
	}

	int start(Camera *camera, [[maybe_unused]] const ControlList *controls) override
	{
		OneOSCameraData *data = cameraData(camera);
		data->requestReady.connect(this, &PipelineHandlerOneOS::onRequestReady,
					   ConnectionTypeQueued);
		int ret = data->startReader();
		if (ret < 0)
			data->requestReady.disconnect(this);
		return ret;
	}

	void stopDevice(Camera *camera) override
	{
		OneOSCameraData *data = cameraData(camera);
		/* Mark inactive & bump generation BEFORE joining readerThread_ so any
		 * in-flight queued onRequestReady messages are cleanly ignored and every
		 * remaining queued request is cancelled as RequestCancelled in FIFO order. */
		data->stopReader();
		thread()->dispatchMessages(Message::Type::InvokeMessage, this);
		data->requestReady.disconnect(this);

		while (!data->queuedRequests_.empty())
			cancelRequest(data->queuedRequests_.front());
	}

	int queueRequestDevice(Camera *camera, Request *request) override
	{
		OneOSCameraData *data = cameraData(camera);
		data->enqueueRequest(request);
		return 0;
	}

	bool match([[maybe_unused]] DeviceEnumerator *enumerator) override
	{
		if (created_)
			return false;

		std::vector<OneOSCamInfo> cams = discoverCameras();
		if (cams.empty())
			return false;

		created_ = true;
		const bool portrait = detectPortraitDisplay();

		for (const auto &info : cams) {
			auto data = std::make_unique<OneOSCameraData>(this, info, portrait);
			std::set<Stream *> streams;
			for (Stream &s : data->streams_)
				streams.insert(&s);

			std::string id = "oneos-cam-" + std::to_string(info.androidId);
			std::shared_ptr<Camera> cam = Camera::create(std::move(data), id, streams);
			registerCamera(std::move(cam));
			LOG(OneOS, Info) << "Registered " << id << " (" << info.label
					 << ", portrait=" << portrait << ")";
		}

		resetCreated_ = true;
		return true;
	}

private:
	static bool created_;
	bool resetCreated_ = false;

	OneOSCameraData *cameraData(Camera *camera)
	{
		return static_cast<OneOSCameraData *>(camera->_d());
	}

	void onRequestReady(OneOSCameraData *data, Request *request, uint64_t gen,
			    unsigned int seq, uint64_t ts, bool ok)
	{
		if (!data->active_.load() || gen != data->generation_.load())
			return;

		request->_d()->metadata().set(controls::SensorTimestamp, ts);
		bool done = false;
		for (const auto &[stream, buffer] : request->buffers()) {
			FrameMetadata &fmd = buffer->_d()->metadata();
			fmd.status = ok ? FrameMetadata::Status::FrameSuccess
					: FrameMetadata::Status::FrameError;
			fmd.sequence = seq;
			fmd.timestamp = ts;
			if (ok) {
				Span<const FrameBuffer::Plane> planes = buffer->planes();
				for (const auto [i, p] : utils::enumerate(planes))
					fmd.planes()[i].bytesused = p.length;
			}
			if (completeBuffer(request, buffer))
				done = true;
		}
		if (done)
			completeRequest(request);
	}
};

/* static */
bool PipelineHandlerOneOS::created_ = false;

REGISTER_PIPELINE_HANDLER(PipelineHandlerOneOS, "oneos")

} /* namespace libcamera */
