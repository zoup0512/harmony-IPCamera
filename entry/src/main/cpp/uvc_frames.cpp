#include "uvc_frames.h"

#include <algorithm>
#include <array>
#include <iterator>
#include <utility>

namespace ipcam {
namespace {

uint16_t Read16(const uint8_t* p) {
  return static_cast<uint16_t>(p[0] | (p[1] << 8));
}

uint32_t Read32(const uint8_t* p) {
  return Read16(p) | (static_cast<uint32_t>(Read16(p + 2)) << 16);
}

// Both VS_FRAME_MJPEG and VS_FRAME_UNCOMPRESSED use the same interval layout.
uint32_t FrameInterval(const uint8_t* frame) {
  constexpr uint32_t target = 666667;  // 15 fps
  const unsigned count = frame[25];
  if (count == 0) {
    if (frame[0] < 38) return 0;
    const uint32_t low = Read32(frame + 26);
    const uint32_t high = Read32(frame + 30);
    const uint32_t step = Read32(frame + 34);
    if (low == 0 || high < low) return 0;
    if (step == 0) return low == high ? low : 0;
    const uint64_t delta = std::clamp(target, low, high) - low;
    const uint64_t steps = std::min<uint64_t>((delta + step / 2) / step, (high - low) / step);
    return static_cast<uint32_t>(low + steps * step);
  }
  if (frame[0] < 26 + 4 * count) return 0;
  uint32_t best = 0;
  uint32_t bestDistance = UINT32_MAX;
  for (unsigned i = 0; i < count; ++i) {
    const uint32_t interval = Read32(frame + 26 + 4 * i);
    const uint32_t distance = interval < target ? target - interval : interval - target;
    if (interval != 0 && distance < bestDistance) {
      best = interval;
      bestDistance = distance;
    }
  }
  return best;
}

bool IsYuy2(const uint8_t* format) {
  static constexpr uint8_t guid[] = {
      'Y', 'U', 'Y', '2', 0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71};
  return format[0] >= 27 && format[21] == 16 &&
         std::equal(std::begin(guid), std::end(guid), format + 5);
}

size_t RawBytes(const UvcMode& mode) {
  if (mode.width <= 0 || mode.height <= 0 || mode.width % 2 || mode.height % 2 ||
      mode.width > 4096 || mode.height > 4096 || mode.width * mode.height > 4096 * 2160) return 0;
  return static_cast<size_t>(mode.width) * mode.height * 2;
}

}  // namespace

std::vector<UvcMode> UvcModes(const uint8_t* data, size_t size) {
  std::vector<UvcMode> modes;
  if (!data) return modes;
  // A composite device may associate different streaming interfaces with
  // different video functions. The VC header supplies the UVC version for each.
  std::array<int, 256> versions{};
  UvcMode mode;
  int configuration = 0;
  int subclass = 0;
  for (size_t pos = 0; size - pos >= 2;) {
    const auto* d = data + pos;
    const size_t length = d[0];
    if (length < 2 || length > size - pos) break;
    pos += length;
    if (d[1] == 2) {  // configuration
      versions.fill(0);
      configuration = length >= 9 ? d[5] : 0;
      subclass = 0;
    } else if (d[1] == 4) {  // interface
      mode = UvcMode{};
      subclass = 0;
      if (length < 9 || d[5] != 0x0e || d[3] != 0) continue;
      mode.configuration = configuration;
      subclass = d[6];
      mode.interfaceId = d[2];
      if (versions[d[2]]) mode.version = versions[d[2]];
    } else if (d[1] == 0x24 && length >= 3) {  // CS_INTERFACE
      const int subtype = d[2];
      if (subclass == 1 && subtype == 1 && length >= 12 && length >= 12u + d[11]) {
        for (int i = 0; i < d[11]; ++i) versions[d[12 + i]] = Read16(d + 3);
      }
      if (subclass != 2) continue;
      if (subtype == 1) {  // VS_INPUT_HEADER
        mode.endpoint = length >= 13 && (d[6] & 0xf0) == 0x80 && d[6] != 0x80 ? d[6] : 0;
        mode.formatIndex = 0;
      } else if (subtype == 4 || subtype == 6) {
        mode.mjpeg = subtype == 6;
        const bool supported = mode.mjpeg ? length >= 11 : IsYuy2(d);
        mode.formatIndex = supported ? d[3] : 0;
      } else if (mode.endpoint && mode.formatIndex && subtype == (mode.mjpeg ? 7 : 5) && length >= 26) {
        mode.frameIndex = d[3];
        mode.width = Read16(d + 5);
        mode.height = Read16(d + 7);
        mode.interval = FrameInterval(d);
        if (mode.frameIndex && RawBytes(mode) && mode.interval) modes.push_back(mode);
      }
    }
  }
  return modes;
}

UvcAlternate SelectUvcAlternate(const uint8_t* data, size_t size, const UvcMode& mode, uint32_t payload) {
  if (!data) return {};
  int configuration = 0;
  int setting = 0;
  UvcAlternate best;
  for (size_t pos = 0; size - pos >= 2;) {
    const auto* d = data + pos;
    if (d[0] < 2 || d[0] > size - pos) break;
    pos += d[0];
    if (d[1] == 2) {
      configuration = d[0] >= 9 ? d[5] : 0;
      setting = 0;
    } else if (d[1] == 4) {
      setting = d[0] >= 9 && configuration == mode.configuration && d[2] == mode.interfaceId &&
                d[5] == 14 && d[6] == 2 ? d[3] : 0;
    }
    if (!setting || d[1] != 5 || d[0] < 7 || d[2] != mode.endpoint || (d[3] & 3) != 1) continue;
    const int maxPacket = Read16(d + 4);
    const int transactions = 1 + ((maxPacket >> 11) & 3);
    if (transactions > 3 || (maxPacket & 2047) > 1024) continue;
    const int bytes = (maxPacket & 2047) * transactions;
    if (bytes <= 0 || static_cast<uint32_t>(bytes) < payload) continue;
    // If the camera omits dwMaxPayloadTransferSize reserve the largest alt.
    if (!best.bytes || (payload ? bytes < best.bytes : bytes > best.bytes)) best = {setting, bytes};
  }
  return best;
}

std::vector<UvcMode> UvcIsoModes(const uint8_t* data, size_t size) {
  auto modes = UvcModes(data, size);
  modes.erase(std::remove_if(modes.begin(), modes.end(), [&](const UvcMode& mode) {
    return !SelectUvcAlternate(data, size, mode, 0).bytes;
  }), modes.end());
  return modes;
}

UvcFrames::UvcFrames(const UvcMode& mode, FrameSink onFrame)
    : onFrame_(std::move(onFrame)), mjpeg_(mode.mjpeg), limit_(RawBytes(mode)) {
  // Small MJPEG images can carry tables and metadata larger than the image.
  if (mjpeg_ && limit_) limit_ += 65536;
}

void UvcFrames::Lost() {
  damaged_ = true;
  frame_.clear();
}

void UvcFrames::Finish() {
  if (!damaged_ && !frame_.empty() && onFrame_) {
    if (mjpeg_) {
      // Some devices pad the last isochronous payload after JPEG EOI.
      size_t end = frame_.size();
      while (end >= 4 && !(frame_[end - 2] == 0xff && frame_[end - 1] == 0xd9)) --end;
      if (end >= 4 && frame_[0] == 0xff && frame_[1] == 0xd8) onFrame_(frame_.data(), end);
    } else if (frame_.size() == limit_) {
      onFrame_(frame_.data(), limit_);
    }
  }
  frame_.clear();
  damaged_ = false;
}

void UvcFrames::Packet(const uint8_t* data, size_t size) {
  if (!size) return;  // Unused isochronous slot.
  if (!data || size < 2 || data[0] < 2 || data[0] > size) {
    Lost();
    return;
  }
  const uint8_t flags = data[1];
  const int fid = flags & 1;
  if (fid_ >= 0 && fid_ != fid) Finish();  // Some devices omit EOF.
  fid_ = fid;
  const size_t header = data[0];
  const size_t payload = size - header;
  const size_t minHeader = 2 + ((flags & 4) ? 4 : 0) + ((flags & 8) ? 6 : 0);
  if ((flags & 0x40) || header < minHeader || payload > limit_ - frame_.size()) {
    Lost();
  } else if (!damaged_) {
    frame_.insert(frame_.end(), data + header, data + size);
  }
  if (flags & 2) Finish();
}

}  // namespace ipcam
