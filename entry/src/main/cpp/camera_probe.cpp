#include "camera_probe.h"

#include "camera_streamer.h"
#include "rtsp_server.h"
#include "test_source.h"
#include "uvc_capture.h"

namespace ipcam {

CameraProbe::~CameraProbe() {
  Stop();
  if (worker_.joinable()) worker_.join();
}

bool CameraProbe::Start(bool pattern, const std::string& id, int width, int height) {
  if (pattern != id.empty() || width <= 0 || height <= 0) return false;
  return Queue(pattern, id, width, height, nullptr);
}

bool CameraProbe::StartUvc(int fd, const uint8_t* descriptor, size_t size) {
  if (fd < 0 || !descriptor || size < 9 || size > 65535 + 18) return false;
  return Queue(false, {}, 0, 0, std::make_unique<UvcCapture>(fd, descriptor, size));
}

bool CameraProbe::Queue(bool pattern, const std::string& id, int width, int height,
                        std::unique_ptr<UvcCapture> uvc) {
  std::lock_guard<std::mutex> lock(mu_);
  if (status_.phase != "idle" && status_.phase != "failed") return false;
  // The worker publishes its terminal state only after all callbacks drain.
  if (worker_.joinable()) worker_.join();
  status_ = Status{};
  status_.phase = "starting";
  try {
    worker_ = std::thread(&CameraProbe::Run, this, pattern, id, width, height, std::move(uvc));
  } catch (...) {
    status_.phase = "failed";
    status_.error = "Cannot start diagnostic worker";
    return false;
  }
  return true;
}

CameraProbe::Status CameraProbe::GetStatus() {
  std::lock_guard<std::mutex> lock(mu_);
  return status_;
}

void CameraProbe::Stop() {
  std::lock_guard<std::mutex> lock(mu_);
  if (status_.phase == "idle" || status_.phase == "failed") return;
  status_.phase = "stopping";
  wake_.notify_one();
}

void CameraProbe::Fail(const std::string& message) {
  std::lock_guard<std::mutex> lock(mu_);
  if (status_.phase == "stopping") return;
  status_.error = message;
  status_.phase = "stopping";
  wake_.notify_one();
}

void CameraProbe::Run(bool pattern, std::string id, int width, int height, std::unique_ptr<UvcCapture> uvc) {
  RtspServer server;
  RtspConfig config;
  config.loopbackOnly = true;
  config.port = 18556;
  config.path = uvc ? "uvc" : (pattern ? "pattern" : "usb");
  const auto start = Clock::now();
  auto error = [this](const std::string& message) { Fail(message); };
  auto frame = [this, &server, start](const uint8_t* bytes, size_t size, TimestampUs) {
    std::lock_guard<std::mutex> lock(mu_);
    if (status_.phase == "stopping") return;
    const auto picture = server.PushH264(bytes, size, NowMonotonicUs());
    if (picture == RtspServer::Picture::None) return;
    if (!status_.frames) {
      if (picture != RtspServer::Picture::RandomAccess || !server.GetVideoParams().ready) return;
      status_.firstFrameMs = std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - start).count();
      status_.phase = "running";
    }
    ++status_.frames;
    lastPicture_ = Clock::now();
  };

  CameraStreamer camera;
  TestPatternSource bars;
  std::string usbError;
  if (!server.Start(config, nullptr)) {
    Fail("Loopback RTSP port 18556 unavailable");
  } else if (uvc && GetStatus().phase == "starting") {
    const auto cancelled = [this] { return GetStatus().phase == "stopping"; };
    if (!uvc->Start(frame, error, cancelled, usbError)) {
      Fail(usbError);
    } else {
      std::lock_guard<std::mutex> lock(mu_);
      status_.description = uvc->Description();
    }
  } else if (GetStatus().phase == "starting") {
    const bool opened = pattern
        ? bars.Start(640, 480, 15, 1000000, frame, error)
        : camera.Start(width, height, 4000000, "video/avc", false, 2000, 0, false,
                       frame, error, id, {}, -1, {CaptureRotation::Deg0, false}, CAMERA_CONNECTION_USB_PLUGIN);
    if (!opened) Fail("Could not start video source");
  }
  {
    std::unique_lock<std::mutex> lock(mu_);
    if (!status_.frames) lastPicture_ = Clock::now();
    while (status_.phase != "stopping") {
      const auto deadline = lastPicture_ + std::chrono::seconds(5);
      if (Clock::now() >= deadline) {
        status_.error = status_.frames ? "Video stalled" : "No H.264 keyframe with SPS/PPS";
        status_.phase = "stopping";
        break;
      }
      if (uvc) {
        // Read yields at least every 50 ms while idle. Encoding callbacks
        // take mu_ as well, so USB and codec work must run outside it.
        lock.unlock();
        if (!uvc->Read(usbError)) Fail(usbError);
        lock.lock();
      } else {
        wake_.wait_until(lock, deadline);
      }
    }
  }
  uvc.reset();
  camera.Stop();
  bars.Stop();
  server.Stop();
  std::lock_guard<std::mutex> lock(mu_);
  status_.phase = status_.error.empty() ? "idle" : "failed";
}

}  // namespace ipcam
