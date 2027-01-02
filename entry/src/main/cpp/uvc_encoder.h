#pragma once

#include "camera_streamer.h"

namespace ipcam {

// Start, Feed and Stop are serialized on the UVC frame consumer.
class UvcEncoder {
 public:
  ~UvcEncoder();
  bool Start(int width, int height, int fps, bool mjpeg, CameraStreamer::FrameSink sink,
             CameraStreamer::ErrorSink onError, CaptureOrientation orientation = {}, uint64_t surfaceId = 0);
  int EncodedWidth() const { return encoder_.EncodedWidth(); }
  int EncodedHeight() const { return encoder_.EncodedHeight(); }
  bool AttachPreview(uint64_t surfaceId);
  bool RequestKeyFrame() { return encoder_.RequestKeyFrame(); }
  void Feed(const uint8_t* data, size_t len);
  void Stop();

 private:
  CameraStreamer encoder_;
  bool mjpeg_ = false;
  int decodeFailures_ = 0;
  std::vector<uint8_t> jpeg_;
  std::vector<uint8_t> nv12_;
};

}  // namespace ipcam
