#include "uvc_transfer.h"

#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <vector>

#include <poll.h>
#include <sys/ioctl.h>
#include <linux/usbdevice_fs.h>

#include "uvc_frames.h"

namespace ipcam {
namespace {

constexpr int kQueueDepth = 8;
constexpr int kPackets = 16;

int UsbIoctl(int fd, unsigned long code, void* arg) {
  int result;
  do {
    result = ioctl(fd, code, arg);
  } while (result < 0 && errno == EINTR);
  return result;
}

bool TransferError(std::string& error, const char* step, int code) {
  error = std::string("UVC ") + step + " (" + std::to_string(code) + ")";
  return false;
}

}  // namespace

struct UvcTransfer::Request {
  usbdevfs_urb urb{};
  // usbfs expects a variable number of packet descriptors inline after the URB.
  usbdevfs_iso_packet_desc packets[kPackets]{};
  std::vector<uint8_t> data;
  bool pending = false;
};

UvcTransfer::UvcTransfer() = default;
UvcTransfer::~UvcTransfer() { Stop(); }

bool UvcTransfer::Start(int fd, int endpoint, int packetSize, std::string& error) {
  static_assert(offsetof(Request, packets) == offsetof(usbdevfs_urb, iso_frame_desc));
  if (fd_ >= 0 || fd < 0 || endpoint < 0x81 || endpoint > 0x8f || packetSize <= 0 || packetSize > 3072) {
    return TransferError(error, "invalid isochronous endpoint", EINVAL);
  }
  requests_ = std::make_unique<Request[]>(kQueueDepth);
  fd_ = fd;
  for (int i = 0; i < kQueueDepth; ++i) {
    auto& request = requests_[i];
    request.data.resize(packetSize * kPackets);
    auto& urb = request.urb;
    urb.type = USBDEVFS_URB_TYPE_ISO;
    urb.endpoint = endpoint;
    urb.flags = USBDEVFS_URB_ISO_ASAP;
    urb.buffer = request.data.data();
    urb.buffer_length = packetSize * kPackets;
    urb.number_of_packets = kPackets;
    for (auto& packet : request.packets) packet.length = packetSize;
    if (!Submit(request, error)) {
      Stop();
      return false;
    }
  }
  return true;
}

bool UvcTransfer::Submit(Request& request, std::string& error) {
  if (UsbIoctl(fd_, USBDEVFS_SUBMITURB, &request.urb) < 0) {
    return TransferError(error, "submit isochronous transfer", errno);
  }
  request.pending = true;
  return true;
}

bool UvcTransfer::Read(UvcFrames& frames, std::string& error) {
  if (fd_ < 0) return TransferError(error, "transfer stopped", EBADF);
  // usbfs signals completions with POLLOUT, including IN transfers.
  pollfd descriptor{fd_, POLLOUT, 0};
  const int ready = poll(&descriptor, 1, 50);
  if (!ready || (ready < 0 && errno == EINTR)) return true;
  if (ready < 0) return TransferError(error, "poll", errno);
  if (descriptor.revents & (POLLHUP | POLLERR | POLLNVAL)) {
    return TransferError(error, "device disconnected", ENODEV);
  }

  usbdevfs_urb* completed = nullptr;
  if (UsbIoctl(fd_, USBDEVFS_REAPURBNDELAY, &completed) < 0) {
    if (errno == EAGAIN) return true;
    return TransferError(error, "reap isochronous transfer", errno);
  }
  for (int i = 0; i < kQueueDepth; ++i) {
    auto& request = requests_[i];
    if (&request.urb != completed || !request.pending) continue;
    request.pending = false;
    if (completed->status && completed->status != -EXDEV) {
      return TransferError(error, "isochronous transfer", -completed->status);
    }
    // Each packet occupies the entire requested slot, even for a short read.
    const uint8_t* data = request.data.data();
    for (const auto& packet : request.packets) {
      if (packet.status || packet.actual_length > packet.length) frames.Lost();
      else frames.Packet(data, packet.actual_length);
      data += packet.length;
    }
    return Submit(request, error);
  }
  return TransferError(error, "unexpected USB completion", EIO);
}

void UvcTransfer::Stop() {
  if (fd_ < 0) return;
  for (int i = 0; i < kQueueDepth; ++i) {
    auto& request = requests_[i];
    if (request.pending) UsbIoctl(fd_, USBDEVFS_DISCARDURB, &request.urb);
  }
  // DISCARDURB synchronously cancels in-flight requests. Both canceled and
  // already completed URBs stay in the completion queue until reaped.
  usbdevfs_urb* completed = nullptr;
  while (UsbIoctl(fd_, USBDEVFS_REAPURBNDELAY, &completed) == 0) {}
  fd_ = -1;
  requests_.reset();
}

}  // namespace ipcam
