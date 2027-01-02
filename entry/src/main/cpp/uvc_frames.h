#pragma once

#include <cstddef>
#include <cstdint>
#include <functional>
#include <vector>

namespace ipcam {

struct UvcMode {
  int interfaceId = 0;
  int endpoint = 0;
  int version = 0x0100;
  int formatIndex = 0;
  int frameIndex = 0;
  int width = 0;
  int height = 0;
  uint32_t interval = 0;  // 100 ns units, as in VS_PROBE_CONTROL
  bool mjpeg = false;
  int configuration = 0;
};

std::vector<UvcMode> UvcModes(const uint8_t* data, size_t size);
std::vector<UvcMode> UvcIsoModes(const uint8_t* data, size_t size);

struct UvcAlternate {
  int setting = 0;
  int bytes = 0;
};

UvcAlternate SelectUvcAlternate(const uint8_t* data, size_t size, const UvcMode& mode, uint32_t payload);

// Feed one isochronous payload at a time. The callback borrows a complete
// MJPEG or YUY2 frame for the duration of the call.
class UvcFrames {
 public:
  using FrameSink = std::function<void(const uint8_t*, size_t)>;
  UvcFrames(const UvcMode& mode, FrameSink onFrame);
  void Packet(const uint8_t* data, size_t size);
  void Lost();

 private:
  void Finish();
  FrameSink onFrame_;
  bool mjpeg_;
  size_t limit_;
  int fid_ = -1;
  bool damaged_ = false;
  std::vector<uint8_t> frame_;
};

}  // namespace ipcam
