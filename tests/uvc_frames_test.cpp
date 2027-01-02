// Host: python tests/uvc_frames_test.py -v
#include "../entry/src/main/cpp/uvc_frames.h"

#include <cassert>

namespace {
using Bytes = std::vector<uint8_t>;

Bytes Descriptors(bool mjpeg) {
  Bytes data{
    9, 2, 0, 0, 2, 1, 0, 0x80, 50,
    9, 4, 0, 0, 0, 14, 1, 0, 0,  // VideoControl, UVC 1.1
    13, 0x24, 1, 0x10, 1, 13, 0, 0, 0, 0, 0, 1, 1,
    9, 4, 1, 0, 0, 14, 2, 0, 0,  // VideoStreaming
    14, 0x24, 1, 1, 0, 0, 0x83, 0, 2, 0, 0, 0, 1, 0
  };
  const size_t header = data.size() - 14;
  if (mjpeg) {
    data.insert(data.end(), {11, 0x24, 6, 1, 1, 0, 1, 0, 0, 0, 0});
  } else {
    data.insert(data.end(), {27, 0x24, 4, 1, 1, 'Y', 'U', 'Y', '2', 0, 0, 0x10,
                             0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71, 16, 1, 0, 0, 0, 0});
  }
  data.insert(data.end(), {38, 0x24, static_cast<uint8_t>(mjpeg ? 7 : 5), 1, 0,
                           0x80, 2, 0xe0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x60, 9, 0,
                           0x15, 0x16, 5, 0, 3,  // default 30 fps, discrete 30/15/10
                           0x15, 0x16, 5, 0, 0x2a, 0x2c, 10, 0, 0x40, 0x42, 15, 0});
  data[header + 4] = static_cast<uint8_t>(data.size() - header);
  data.insert(data.end(), {9, 4, 1, 1, 1, 14, 2, 0, 0, 7, 5, 0x83, 5, 0, 3, 1});
  data[2] = static_cast<uint8_t>(data.size());
  return data;
}

void Modes() {
  for (bool mjpeg : {true, false}) {
    auto data = Descriptors(mjpeg);
    auto modes = ipcam::UvcModes(data.data(), data.size());
    assert(modes.size() == 1);
    const auto& mode = modes.front();
    assert(mode.interfaceId == 1 && mode.endpoint == 0x83 && mode.version == 0x0110);
    assert(mode.formatIndex == 1 && mode.frameIndex == 1 && mode.mjpeg == mjpeg);
    assert(mode.width == 640 && mode.height == 480 && mode.interval == 666666);
    const size_t frame = data.size() - 16 - 38;
    assert(ipcam::UvcModes(data.data(), frame + 37).empty());
    data[frame + 25] = 4;  // fourth interval would cross the descriptor boundary
    assert(ipcam::UvcModes(data.data(), data.size()).empty());
    data[frame + 25] = 0;  // continuous interval with a 333333-unit step
    data[frame + 34] = 0x15;
    data[frame + 35] = 0x16;
    data[frame + 36] = 5;
    modes = ipcam::UvcModes(data.data(), data.size());
    assert(modes.size() == 1 && modes[0].interval == 666666);
    data[frame + 5] = 0x81;  // odd width cannot be fed into NV12
    assert(ipcam::UvcModes(data.data(), data.size()).empty());
    data[frame + 5] = 0x80;
    data[frame] = 0;
    assert(ipcam::UvcModes(data.data(), data.size()).empty());
  }
}

void FixedIntervalCamera() {
  // GENERAL - UVC 1902:3232 declares a continuous range with identical
  // bounds and zero step, even though it has only one frame rate.
  Bytes data{
    9, 4, 1, 0, 0, 14, 2, 0, 0,
    14, 0x24, 1, 1, 101, 0, 0x83, 0, 3, 1, 1, 0, 1, 0,
    11, 0x24, 6, 1, 2, 0, 1, 0, 0, 0, 0,
    38, 0x24, 7, 2, 1, 0x80, 2, 0xe0, 1, 0, 0xec, 13, 0, 0, 0xec, 13, 0,
    0, 0x20, 0x1c, 0, 0x15, 0x16, 5, 0, 0, 0x15, 0x16, 5, 0, 0x15, 0x16, 5, 0, 0, 0, 0, 0
  };
  const auto modes = ipcam::UvcModes(data.data(), data.size());
  assert(modes.size() == 1);
  assert(modes[0].width == 640 && modes[0].height == 480 && modes[0].interval == 333333);
  assert(modes[0].mjpeg && modes[0].frameIndex == 2 && modes[0].endpoint == 0x83);
}

void JpegFrames() {
  ipcam::UvcMode mode;
  mode.width = 640;
  mode.height = 480;
  mode.mjpeg = true;
  std::vector<Bytes> frames;
  ipcam::UvcFrames stream(mode, [&](const uint8_t* p, size_t n) { frames.emplace_back(p, p + n); });
  auto send = [&](Bytes packet) { stream.Packet(packet.data(), packet.size()); };
  const Bytes jpeg{0xff, 0xd8, 1, 2, 0xff, 0xd9};
  send({6, 0x84, 0, 0, 0, 0, 0xff, 0xd8, 1});  // PTS
  send({2, 0x82, 2, 0xff, 0xd9, 0, 0});
  assert(frames.size() == 1 && frames.back() == jpeg);
  send({2, 0x81, 0xff, 0xd8, 1, 2, 0xff, 0xd9});  // no EOF, next FID closes it
  send({2, 0x80, 0xff, 0xd8});
  stream.Lost();
  send({2, 0x82, 0xff, 0xd9});
  send({2, 0xc3, 0xff, 0xd8, 1, 2, 0xff, 0xd9});  // ERR
  send({2, 0x82, 0xff, 0xd8, 1, 2});              // missing EOI
  send({2, 0x81});
  send({10, 0x83, 0xff, 0xd8, 1, 2, 0xff, 0xd9}); // truncated header
  assert(frames.size() == 2 && frames.back() == jpeg);
  send({2, 0x82, 0xff, 0xd8, 1, 2, 0xff, 0xd9});
  assert(frames.size() == 3 && frames.back() == jpeg);
}

void Yuy2Frames() {
  ipcam::UvcMode mode;
  mode.width = 4;
  mode.height = 2;
  int delivered = 0;
  ipcam::UvcFrames stream(mode, [&](const uint8_t* p, size_t n) {
    assert(n == 16 && p[0] == 1 && p[15] == 16);
    ++delivered;
  });
  const Bytes start{2, 0x80, 1, 2, 3, 4, 5, 6, 7, 8};
  const Bytes end{2, 0x82, 9, 10, 11, 12, 13, 14, 15, 16};
  stream.Packet(start.data(), start.size());
  stream.Packet(end.data(), end.size());
  assert(delivered == 1);
  const Bytes shortFrame{2, 0x83, 1, 2};
  stream.Packet(shortFrame.data(), shortFrame.size());
  stream.Packet(start.data(), start.size());
  stream.Packet(start.data(), start.size());
  stream.Packet(end.data(), end.size());
  assert(delivered == 1);
}
}  // namespace

int main() {
  Modes();
  FixedIntervalCamera();
  JpegFrames();
  Yuy2Frames();
}
