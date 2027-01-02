#include "usb_live_source.h"

#include <algorithm>
#include <utility>

#include "uvc_capture.h"

namespace ipcam {
namespace {

constexpr auto kVideoTimeout = std::chrono::seconds(5);

struct AccessUnit {
  bool picture = false;
  bool idr = false;
  bool sps = false;
  bool pps = false;
};

// Keep parameter sets from this encoder only. Never cache preview pictures.
AccessUnit InspectAvc(const uint8_t* data, size_t size, std::vector<uint8_t>& sps, std::vector<uint8_t>& pps) {
  AccessUnit unit;
  size_t start = size;
  auto inspect = [&](size_t end) {
    while (end > start && !data[end - 1]) --end;
    if (end <= start + 1 || (data[start] & 0x80)) return;
    const int type = data[start] & 31;
    if (type >= 1 && type <= 5) unit.picture = true;
    if (type == 5) unit.idr = true;
    if (type != 7 && type != 8) return;
    if (end - start > 65535 || (type == 7 && end - start < 4)) return;
    auto& param = type == 7 ? sps : pps;
    param.assign({0, 0, 0, 1});
    param.insert(param.end(), data + start, data + end);
    if (type == 7) unit.sps = true;
    else unit.pps = true;
  };
  for (size_t i = 0; i + 2 < size; ++i) {
    if (data[i] || data[i + 1] || data[i + 2] != 1) continue;
    if (start < size) inspect(i);
    i += 2;
    start = i + 1;
  }
  if (start < size) inspect(size);
  return unit;
}

}  // namespace

UsbLiveSource::~UsbLiveSource() { Stop(); }

bool UsbLiveSource::Start(const Options& options, int fd, const uint8_t* raw, size_t size,
                          CameraStreamer::FrameSink sink, CameraStreamer::ErrorSink onFailure) {
  std::lock_guard<std::mutex> lifecycle(lifecycleMu_);
  const CaptureOrientation orientation{static_cast<CaptureRotation>(options.rotation), options.mirror};
  if (worker_.joinable() || !sink || !orientation.Valid() || fd < -1) return false;
  std::unique_ptr<UvcCapture> uvc;
  if (fd >= 0) {
    if (!raw || size < 9 || size > 65535 + 18 || !options.cameraId.empty()) return false;
    uvc = std::make_unique<UvcCapture>(fd, raw, size);
    if (!uvc->Configure(options.width, options.height, options.rotation, options.mirror, options.surfaceId)) return false;
  } else if (options.cameraId.empty() || options.width <= 0 || options.height <= 0) {
    return false;
  }
  std::lock_guard<std::mutex> lock(mu_);
  status_ = Status{};
  status_.phase = "starting";
  stopping_ = keyRequested_ = haveIdr_ = false;
  previewId_ = options.surfaceId;
  sampleFrames_ = 0;
  sps_.clear();
  pps_.clear();
  sink_ = std::move(sink);
  try {
    worker_ = std::thread(&UsbLiveSource::Run, this, options, std::move(uvc), std::move(onFailure));
  } catch (...) {
    sink_ = nullptr;
    status_.phase = "failed";
    status_.error = "Cannot start USB camera worker";
    return false;
  }
  return true;
}

UsbLiveSource::Status UsbLiveSource::GetStatus() const {
  std::lock_guard<std::mutex> lock(mu_);
  return status_;
}

bool UsbLiveSource::Publish() {
  std::lock_guard<std::mutex> lock(mu_);
  if (stopping_ || status_.phase != "preview") return false;
  publishStart_ = Clock::now();
  status_.phase = "publishing";
  keyRequested_ = true;
  wake_.notify_one();
  return true;
}

bool UsbLiveSource::IsPublished() const {
  std::lock_guard<std::mutex> lock(mu_);
  return !stopping_ && status_.phase == "running";
}

bool UsbLiveSource::RequestKeyFrame() {
  std::lock_guard<std::mutex> lock(mu_);
  if (stopping_ || status_.phase == "idle" || status_.phase == "failed") return false;
  keyRequested_ = true;
  wake_.notify_one();
  return true;
}

bool UsbLiveSource::AttachPreview(uint64_t surfaceId) {
  std::lock_guard<std::mutex> lock(mu_);
  if (stopping_ || status_.phase == "idle" || status_.phase == "failed") return false;
  previewId_ = surfaceId;
  wake_.notify_one();
  return true;
}

void UsbLiveSource::Stop() {
  std::lock_guard<std::mutex> lifecycle(lifecycleMu_);
  {
    std::lock_guard<std::mutex> lock(mu_);
    stopping_ = true;
    wake_.notify_one();
  }
  if (worker_.joinable()) worker_.join();
  std::lock_guard<std::mutex> lock(mu_);
  status_ = Status{};
  sink_ = nullptr;
}

void UsbLiveSource::Fail(const std::string& message) {
  std::lock_guard<std::mutex> lock(mu_);
  if (stopping_ || status_.phase == "failed") return;
  status_.phase = "failed";
  status_.error = message.empty() ? "USB camera unavailable" : message;
  wake_.notify_one();
}

void UsbLiveSource::UpdatePhase() {
  // A codec callback can precede Start's return and the actual geometry.
  if (status_.phase == "starting" && haveIdr_ && status_.encodedWidth && status_.encodedHeight) {
    status_.phase = "preview";
  }
}

void UsbLiveSource::OnFrame(const uint8_t* data, size_t size, TimestampUs pts) {
  if (!data || size < 5) return;
  std::lock_guard<std::mutex> output(outputMu_);
  const auto unit = InspectAvc(data, size, sps_, pps_);
  bool first;
  {
    std::lock_guard<std::mutex> lock(mu_);
    if (stopping_ || status_.phase == "failed") return;
    if (unit.picture) {
      lastPicture_ = Clock::now();
      if (!sampleFrames_) sampleStart_ = lastPicture_;
      ++sampleFrames_;
      const auto elapsed = std::chrono::duration<double>(lastPicture_ - sampleStart_).count();
      if (elapsed >= 1) {
        status_.fps = (sampleFrames_ - 1) / elapsed;
        sampleFrames_ = 1;
        sampleStart_ = lastPicture_;
      }
    }
    if (unit.idr && !sps_.empty() && !pps_.empty()) haveIdr_ = true;
    UpdatePhase();
    first = status_.phase == "publishing";
    if (!first && status_.phase != "running") return;
    // Both USB paths feed NV12 through CameraStreamer::PushFrame, which
    // stamps input PTS with steady_clock. Exclude pictures still queued at
    // the instant the user confirmed publication, including old IDRs.
    const auto boundary = std::chrono::duration_cast<std::chrono::microseconds>(
        publishStart_.time_since_epoch()).count();
    if (unit.picture && pts <= boundary) return;
    if (first && !unit.idr) return;
  }
  const auto now = NowMonotonicUs();
  if (first && !(unit.sps && unit.pps)) {
    std::vector<uint8_t> config(sps_);
    config.insert(config.end(), pps_.begin(), pps_.end());
    sink_(config.data(), config.size(), now);
  }
  sink_(data, size, now);
  if (first) {
    std::lock_guard<std::mutex> lock(mu_);
    if (!stopping_ && status_.phase == "publishing") status_.phase = "running";
  }
}

void UsbLiveSource::Run(Options options, std::unique_ptr<UvcCapture> uvc, CameraStreamer::ErrorSink onFailure) {
  CameraStreamer camera;
  auto cancelled = [this] {
    std::lock_guard<std::mutex> lock(mu_);
    return stopping_ || status_.phase == "failed";
  };
  auto frame = [this](const uint8_t* data, size_t size, TimestampUs pts) { OnFrame(data, size, pts); };
  auto error = [this](const std::string& message) { Fail(message); };
  std::string reason;
  if (!cancelled()) {
    const CaptureOrientation orientation{static_cast<CaptureRotation>(options.rotation), options.mirror};
    const bool opened = uvc
        ? uvc->Start(frame, error, cancelled, reason)
        : camera.Start(options.width, options.height, 4000000, "video/avc", false, 2000,
                       options.surfaceId, true, frame, error, options.cameraId, {}, -1,
                       orientation, CAMERA_CONNECTION_USB_PLUGIN);
    if (!opened) Fail(reason);
  }
  {
    std::unique_lock<std::mutex> lock(mu_);
    status_.width = uvc ? uvc->Width() : camera.CaptureWidth();
    status_.height = uvc ? uvc->Height() : camera.CaptureHeight();
    status_.encodedWidth = uvc ? uvc->EncodedWidth() : camera.EncodedWidth();
    status_.encodedHeight = uvc ? uvc->EncodedHeight() : camera.EncodedHeight();
    UpdatePhase();
    lastPicture_ = Clock::now();
    const auto firstDeadline = lastPicture_ + kVideoTimeout;
    uint64_t attached = options.surfaceId;
    while (!stopping_ && status_.phase != "failed") {
      auto deadline = lastPicture_ + kVideoTimeout;
      if (status_.phase == "starting") deadline = firstDeadline;
      if (status_.phase == "publishing") deadline = publishStart_ + kVideoTimeout;
      if (Clock::now() >= deadline) {
        status_.error = status_.phase == "starting" || status_.phase == "publishing"
            ? "USB camera keyframe timeout" : "USB camera stalled";
        status_.phase = "failed";
        break;
      }
      if (!uvc && !keyRequested_ && attached == previewId_) {
        wake_.wait_until(lock, deadline);
        continue;
      }
      const auto surface = previewId_;
      const bool request = std::exchange(keyRequested_, false);
      lock.unlock();
      // SDK calls and input reads may themselves invoke the frame/error callbacks.
      if (attached != surface) {
        if (!(uvc ? uvc->AttachPreview(surface) : camera.AttachPreview(surface))) Fail("USB preview unavailable");
        attached = surface;
      }
      if (request) {
        if (uvc) uvc->RequestKeyFrame();
        else camera.RequestKeyFrame();
      }
      if (uvc && !cancelled() && !uvc->Read(reason)) Fail(reason);
      lock.lock();
    }
    reason = status_.error;
  }
  uvc.reset();
  camera.Stop();
  if (!reason.empty() && onFailure) onFailure(reason);
}

}  // namespace ipcam
