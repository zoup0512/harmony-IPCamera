#ifndef IPCAMERA_CAMERA_PROBE_H
#define IPCAMERA_CAMERA_PROBE_H

#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <thread>

namespace ipcam {

class UvcCapture;

// Diagnostic sessions own a loopback-only server. No normal clients, archives,
// microphone or automatic camera selection are attached to this pipeline.
class CameraProbe {
 public:
  struct Status {
    std::string phase = "idle";
    uint64_t frames = 0;
    int64_t firstFrameMs = 0;
    std::string error;
    std::string description;
  };

  ~CameraProbe();
  bool Start(bool pattern, const std::string& id, int width, int height);
  bool StartUvc(int fd, const uint8_t* descriptor, size_t size);
  void Stop();
  Status GetStatus();

 private:
  using Clock = std::chrono::steady_clock;
  bool Queue(bool pattern, const std::string& id, int width, int height, std::unique_ptr<UvcCapture> uvc);
  void Run(bool pattern, std::string id, int width, int height, std::unique_ptr<UvcCapture> uvc);
  void Fail(const std::string& message);
  std::thread worker_;
  std::mutex mu_;
  std::condition_variable wake_;
  Clock::time_point lastPicture_;
  Status status_;
};

}  // namespace ipcam
#endif
