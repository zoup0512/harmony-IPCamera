#pragma once

#include <chrono>
#include <condition_variable>
#include <memory>
#include <mutex>
#include <thread>

#include "camera_streamer.h"

namespace ipcam {

class UvcCapture;

// One private preview followed by at most one publication. The owner calls
// Stop before replacing a source. Failure notification runs on the worker
// after the encoder drains; it must enqueue teardown rather than join itself.
class UsbLiveSource {
 public:
  struct Options {
    int width = 0, height = 0, rotation = 0;
    bool mirror = false;
    uint64_t surfaceId = 0;
    std::string cameraId;
  };
  struct Status {
    std::string phase = "idle", error;
    int width = 0, height = 0, encodedWidth = 0, encodedHeight = 0;
    double fps = 0;
  };

  ~UsbLiveSource();
  bool Start(const Options& options, int fd, const uint8_t* raw, size_t size,
             CameraStreamer::FrameSink sink, CameraStreamer::ErrorSink onFailure);
  Status GetStatus() const;
  bool Publish();
  bool IsPublished() const;
  bool RequestKeyFrame();
  bool AttachPreview(uint64_t surfaceId);
  void Stop();

 private:
  using Clock = std::chrono::steady_clock;
  void Run(Options options, std::unique_ptr<UvcCapture> uvc, CameraStreamer::ErrorSink onFailure);
  void Fail(const std::string& message);
  void OnFrame(const uint8_t* data, size_t size, TimestampUs pts);
  void UpdatePhase();

  std::mutex lifecycleMu_;
  std::thread worker_;
  mutable std::mutex mu_;
  std::condition_variable wake_;
  Status status_;
  bool stopping_ = false;
  bool keyRequested_ = false;
  uint64_t previewId_ = 0;
  Clock::time_point lastPicture_, sampleStart_, publishStart_;
  unsigned sampleFrames_ = 0;
  bool haveIdr_ = false;

  // Encoder output callbacks serialize delivery independently from controls.
  std::mutex outputMu_;
  CameraStreamer::FrameSink sink_;
  std::vector<uint8_t> sps_, pps_;
};

}  // namespace ipcam
