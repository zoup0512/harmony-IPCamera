#pragma once

#include <memory>
#include <string>
#include <vector>

#include "uvc_encoder.h"
#include "uvc_frames.h"
#include "uvc_transfer.h"

namespace ipcam {

// Single-use capture for a live or diagnostic worker. Acquire our own reference
// while the USB Manager pipe and the ArkTS descriptor buffer are both live.
class UvcCapture {
 public:
  UvcCapture(int fd, const uint8_t* descriptor, size_t size);
  ~UvcCapture();
  UvcCapture(const UvcCapture&) = delete;
  UvcCapture& operator=(const UvcCapture&) = delete;

  // Before Start, select an exact capture size (0 x 0 chooses automatically)
  // and a fixed clockwise rotation. Diagnostics omit this step.
  bool Configure(int width, int height, int rotation, bool mirror, uint64_t surfaceId);
  using Cancelled = std::function<bool()>;
  bool Start(CameraStreamer::FrameSink sink, CameraStreamer::ErrorSink onError,
             const Cancelled& cancelled, std::string& error);
  bool Read(std::string& error);
  std::string Description() const;
  int Width() const { return mode_.width; }
  int Height() const { return mode_.height; }
  int EncodedWidth() const { return encoder_.EncodedWidth(); }
  int EncodedHeight() const { return encoder_.EncodedHeight(); }
  bool AttachPreview(uint64_t surfaceId) { return encoder_.AttachPreview(surfaceId); }
  bool RequestKeyFrame() { return encoder_.RequestKeyFrame(); }

 private:
  bool Negotiate(const Cancelled& cancelled, std::string& error);

  std::vector<uint8_t> descriptor_;
  int fd_;
  UvcMode mode_;
  int requestedWidth_ = 0;
  int requestedHeight_ = 0;
  CaptureOrientation orientation_;
  uint64_t surfaceId_ = 0;
  int packetSize_ = 0;
  bool claimed_ = false;
  UvcTransfer transfer_;
  std::unique_ptr<UvcFrames> frames_;
  UvcEncoder encoder_;
};

}  // namespace ipcam
