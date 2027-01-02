#pragma once

#include <memory>
#include <string>

namespace ipcam {

class UvcFrames;

// One reader owns the asynchronous queue on the borrowed USB pipe. The caller
// keeps the pipe and the selected streaming interface open through Stop().
class UvcTransfer {
 public:
  UvcTransfer();
  ~UvcTransfer();
  bool Start(int fd, int endpoint, int packetSize, std::string& error);
  bool Read(UvcFrames& frames, std::string& error);
  void Stop();

 private:
  struct Request;
  bool Submit(Request& request, std::string& error);
  int fd_ = -1;
  std::unique_ptr<Request[]> requests_;
};

}  // namespace ipcam
