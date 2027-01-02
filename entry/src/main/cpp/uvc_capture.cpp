#include "uvc_capture.h"

#include <algorithm>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <sys/ioctl.h>
#include <linux/usbdevice_fs.h>
#include <unistd.h>

namespace ipcam {
namespace {

constexpr uint16_t kProbe = 0x0100;
constexpr uint16_t kCommit = 0x0200;
constexpr uint8_t kSetCur = 0x01;
constexpr uint8_t kGetCur = 0x81;
constexpr uint8_t kGetLen = 0x85;

int Control(int fd, int interfaceId, uint8_t request, uint16_t selector, uint8_t* data, uint16_t size) {
  usbdevfs_ctrltransfer transfer{};
  transfer.bRequestType = (request & 0x80) ? 0xa1 : 0x21;  // Class, interface
  transfer.bRequest = request;
  transfer.wValue = selector;
  transfer.wIndex = interfaceId;
  transfer.wLength = size;
  transfer.timeout = 1200;
  transfer.data = data;
  const int result = ioctl(fd, USBDEVFS_CONTROL, &transfer);
  if (result >= 0 && result != size) errno = EPROTO;
  return result;
}

bool UsbError(std::string& error, const char* step) {
  const int code = errno;
  error = std::string("UVC ") + step + " (" + std::to_string(code) + ") " + strerror(code);
  return false;
}

uint32_t ReadLe32(const uint8_t* p) {
  return p[0] | (p[1] << 8) | (p[2] << 16) | (static_cast<uint32_t>(p[3]) << 24);
}

bool PreferMode(const UvcMode& a, const UvcMode& b) {
  if (a.mjpeg != b.mjpeg) return a.mjpeg;
  return std::abs(a.width * a.height - 640 * 480) < std::abs(b.width * b.height - 640 * 480);
}

// Interface numbers can recur in different configurations. Only use the
// active one, since changing configurations would affect other functions.
bool ActiveConfiguration(int fd, std::vector<uint8_t>& raw) {
  if (raw.size() < 18 || raw[0] != 18 || raw[1] != 1 || raw[17] <= 1) return true;
  uint8_t active = 0;
  usbdevfs_ctrltransfer getConfig{0x80, 8, 0, 0, 1, 1200, &active};
  if (ioctl(fd, USBDEVFS_CONTROL, &getConfig) != 1 || !active) return false;
  for (size_t pos = 18; raw.size() - pos >= 9;) {
    const auto* config = raw.data() + pos;
    const size_t size = config[2] | (config[3] << 8);
    if (config[0] != 9 || config[1] != 2 || size < 9 || size > raw.size() - pos) return false;
    if (config[5] == active) {
      raw = std::vector<uint8_t>(config, config + size);
      return true;
    }
    pos += size;
  }
  return false;
}

}  // namespace

UvcCapture::UvcCapture(int fd, const uint8_t* descriptor, size_t size)
    : descriptor_(descriptor, descriptor + size), fd_(fcntl(fd, F_DUPFD_CLOEXEC, 0)) {}

UvcCapture::~UvcCapture() {
  transfer_.Stop();
  if (claimed_) {
    unsigned int interfaceId = mode_.interfaceId;
    usbdevfs_setinterface idle{interfaceId, 0};
    ioctl(fd_, USBDEVFS_SETINTERFACE, &idle);
    ioctl(fd_, USBDEVFS_RELEASEINTERFACE, &interfaceId);
  }
  if (fd_ >= 0) close(fd_);
  encoder_.Stop();
}

bool UvcCapture::Configure(int width, int height, int rotation, bool mirror, uint64_t surfaceId) {
  CaptureOrientation orientation{static_cast<CaptureRotation>(rotation), mirror};
  if (claimed_ || !orientation.Valid() || orientation.rotation == CaptureRotation::Auto) return false;
  if (width || height) {
    const auto modes = UvcIsoModes(descriptor_.data(), descriptor_.size());
    if (std::none_of(modes.begin(), modes.end(), [&](const UvcMode& mode) {
      return mode.width == width && mode.height == height;
    })) return false;
  }
  requestedWidth_ = width;
  requestedHeight_ = height;
  orientation_ = orientation;
  surfaceId_ = surfaceId;
  return true;
}

bool UvcCapture::Negotiate(const Cancelled& cancelled, std::string& error) {
  if (!ActiveConfiguration(fd_, descriptor_)) {
    error = "UVC: cannot identify the active USB configuration";
    return false;
  }
  auto modes = UvcIsoModes(descriptor_.data(), descriptor_.size());
  // Filter again after selecting the active configuration. GET_CUR must
  // return one of these candidates, including the exact requested size.
  if (requestedWidth_) {
    modes.erase(std::remove_if(modes.begin(), modes.end(), [this](const UvcMode& mode) {
      return mode.width != requestedWidth_ || mode.height != requestedHeight_;
    }), modes.end());
  }
  if (modes.empty()) {
    error = "UVC: no isochronous MJPEG or YUY2 modes";
    return false;
  }
  if (cancelled()) return false;
  mode_ = *std::min_element(modes.begin(), modes.end(), PreferMode);
  unsigned int interfaceId = mode_.interfaceId;
  if (ioctl(fd_, USBDEVFS_CLAIMINTERFACE, &interfaceId) < 0) return UsbError(error, "claim");
  claimed_ = true;
  usbdevfs_setinterface alt{interfaceId, 0};
  if (ioctl(fd_, USBDEVFS_SETINTERFACE, &alt) < 0) return UsbError(error, "idle");

  // GET_LEN is optional on early UVC devices. Only send known probe layouts.
  int length = mode_.version >= 0x0150 ? 48 : (mode_.version >= 0x0110 ? 34 : 26);
  uint8_t size[2]{};
  if (length > 26 && Control(fd_, interfaceId, kGetLen, kProbe, size, 2) == 2 && !size[1] &&
      (size[0] == 26 || size[0] == 34 || size[0] == 48)) length = size[0];
  // Some UVC 1.0 firmware stalls SET_CUR unless its current payload and
  // compression parameters are carried through the negotiation.
  if (cancelled()) return false;
  uint8_t probe[48]{};
  const int current = Control(fd_, interfaceId, kGetCur, kProbe, probe, length);
  if (current == 26 || current == 34 || current == 48) length = current;
  else std::fill(std::begin(probe), std::end(probe), 0);
  if (cancelled()) return false;
  probe[0] = 1;  // dwFrameInterval is specified.
  probe[2] = mode_.formatIndex;
  probe[3] = mode_.frameIndex;
  for (int i = 0; i < 4; ++i) probe[4 + i] = mode_.interval >> (8 * i);
  if (Control(fd_, interfaceId, kSetCur, kProbe, probe, length) != length) {
    if (errno != EPIPE || length == 26) return UsbError(error, "SET probe");
    if (cancelled()) return false;
    length = 26;
    if (Control(fd_, interfaceId, kSetCur, kProbe, probe, length) != length) return UsbError(error, "SET probe 26");
  }
  if (cancelled()) return false;
  if (Control(fd_, interfaceId, kGetCur, kProbe, probe, length) != length) return UsbError(error, "GET probe");
  const auto selected = std::find_if(modes.begin(), modes.end(), [&](const UvcMode& m) {
    return m.interfaceId == mode_.interfaceId && m.endpoint == mode_.endpoint &&
           m.formatIndex == probe[2] && m.frameIndex == probe[3];
  });
  if (selected == modes.end() || !ReadLe32(probe + 4)) {
    error = "UVC: invalid negotiated mode";
    return false;
  }
  mode_ = *selected;
  mode_.interval = ReadLe32(probe + 4);
  const uint32_t payload = ReadLe32(probe + 22);
  const auto stream = SelectUvcAlternate(descriptor_.data(), descriptor_.size(), mode_, payload);
  if (!stream.bytes) {
    error = "UVC: no isochronous endpoint for " + std::to_string(payload) + " bytes";
    return false;
  }
  if (cancelled()) return false;
  if (Control(fd_, interfaceId, kSetCur, kCommit, probe, length) != length) return UsbError(error, "commit");
  if (cancelled()) return false;
  alt.altsetting = stream.setting;
  if (ioctl(fd_, USBDEVFS_SETINTERFACE, &alt) < 0) return UsbError(error, "stream");
  packetSize_ = stream.bytes;
  return true;
}

bool UvcCapture::Start(CameraStreamer::FrameSink sink, CameraStreamer::ErrorSink onError,
                       const Cancelled& cancelled, std::string& error) {
  if (fd_ < 0) {
    error = "UVC: invalid USB file descriptor";
    return false;
  }
  if (!Negotiate(cancelled, error) || cancelled()) return false;
  const int fps = std::clamp(static_cast<int>(10000000.0 / mode_.interval + 0.5), 1, 120);
  if (!encoder_.Start(mode_.width, mode_.height, fps, mode_.mjpeg, std::move(sink), std::move(onError),
                      orientation_, surfaceId_)) {
    error = "UVC: H.264 encoder failed";
    return false;
  }
  frames_ = std::make_unique<UvcFrames>(mode_, [this](const uint8_t* data, size_t len) {
    encoder_.Feed(data, len);
  });
  return !cancelled() && transfer_.Start(fd_, mode_.endpoint, packetSize_, error);
}

bool UvcCapture::Read(std::string& error) {
  return transfer_.Read(*frames_, error);
}

std::string UvcCapture::Description() const {
  return std::string(mode_.mjpeg ? "MJPEG " : "YUY2 ") + std::to_string(mode_.width) + " × " +
         std::to_string(mode_.height) + " · ISO " + std::to_string(packetSize_) + " B";
}

}  // namespace ipcam
