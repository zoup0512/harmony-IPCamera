#include "uvc_encoder.h"
#include "osd_pipeline.h"

#include <multimedia/image_framework/image/image_source_native.h>
#include <multimedia/image_framework/image/pixelmap_native.h>

namespace ipcam {
namespace {

// UVC MJPEG may omit the four standard baseline tables (ITU-T T.81 Annex K).
constexpr uint8_t kDefaultDht[] = {
    0xff, 0xc4, 0x01, 0xa2, 0x00, 0x00, 0x01, 0x05, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a,
    0x0b, 0x10, 0x00, 0x02, 0x01, 0x03, 0x03, 0x02, 0x04, 0x03, 0x05, 0x05, 0x04, 0x04, 0x00, 0x00,
    0x01, 0x7d, 0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51,
    0x61, 0x07, 0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52,
    0xd1, 0xf0, 0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26,
    0x27, 0x28, 0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47,
    0x48, 0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67,
    0x68, 0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83, 0x84, 0x85, 0x86, 0x87,
    0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5,
    0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3,
    0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
    0xe1, 0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6,
    0xf7, 0xf8, 0xf9, 0xfa, 0x01, 0x00, 0x03, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a,
    0x0b, 0x11, 0x00, 0x02, 0x01, 0x02, 0x04, 0x04, 0x03, 0x04, 0x07, 0x05, 0x04, 0x04, 0x00, 0x01,
    0x02, 0x77, 0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07,
    0x61, 0x71, 0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33,
    0x52, 0xf0, 0x15, 0x62, 0x72, 0xd1, 0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19,
    0x1a, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46,
    0x47, 0x48, 0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66,
    0x67, 0x68, 0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x82, 0x83, 0x84, 0x85,
    0x86, 0x87, 0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3,
    0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba,
    0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8,
    0xd9, 0xda, 0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6,
    0xf7, 0xf8, 0xf9, 0xfa,
};

int BigEndian16(const uint8_t* bytes) {
  return (bytes[0] << 8) | bytes[1];
}

// Bound the decode allocation to the negotiated resolution before handing
// the frame to ImageSource. Preserve any tables sent by the camera.
bool PrepareJpeg(const uint8_t* data, size_t len, int width, int height, std::vector<uint8_t>& jpeg) {
  if (len < 4 || data[0] != 0xff || data[1] != 0xd8 || data[len - 2] != 0xff || data[len - 1] != 0xd9) {
    return false;
  }
  bool haveDimensions = false;
  bool haveTables = false;
  size_t pos = 2;
  while (pos < len && data[pos] == 0xff) {
    const size_t start = pos;
    while (pos < len && data[pos] == 0xff) ++pos;
    if (len - pos < 3) return false;
    const uint8_t marker = data[pos++];
    const size_t size = BigEndian16(data + pos);
    if (size < 2 || size > len - pos) return false;
    if (marker == 0xc0 || marker == 0xc2) {
      if (haveDimensions || size < 8 || data[pos + 2] != 8 ||
          BigEndian16(data + pos + 3) != height || BigEndian16(data + pos + 5) != width) return false;
      haveDimensions = true;
    } else if (marker == 0xc4) {
      haveTables = true;
    } else if (marker == 0xda) {
      if (!haveDimensions) return false;
      jpeg.clear();
      jpeg.reserve(len + sizeof(kDefaultDht));
      jpeg.insert(jpeg.end(), data, data + start);
      if (!haveTables) jpeg.insert(jpeg.end(), std::begin(kDefaultDht), std::end(kDefaultDht));
      jpeg.insert(jpeg.end(), data + start, data + len);
      return true;
    }
    pos += size;
  }
  return false;
}

Image_ErrorCode DecodeJpeg(std::vector<uint8_t>& jpeg, std::vector<uint8_t>& nv12) {
  OH_ImageSourceNative* source = nullptr;
  OH_DecodingOptions* options = nullptr;
  OH_PixelmapNative* pixels = nullptr;
  OH_Pixelmap_ImageInfo* info = nullptr;
  auto err = OH_ImageSourceNative_CreateFromDataWithUserBuffer(jpeg.data(), jpeg.size(), &source);
  if (err == IMAGE_SUCCESS) err = OH_DecodingOptions_Create(&options);
  if (err == IMAGE_SUCCESS) err = OH_DecodingOptions_SetPixelFormat(options, PIXEL_FORMAT_NV12);
  if (err == IMAGE_SUCCESS) {
    err = OH_ImageSourceNative_CreatePixelmapUsingAllocator(source, options, IMAGE_ALLOCATOR_TYPE_SHARE_MEMORY, &pixels);
  }
  if (err == IMAGE_SUCCESS) err = OH_PixelmapImageInfo_Create(&info);
  if (err == IMAGE_SUCCESS) err = OH_PixelmapNative_GetImageInfo(pixels, info);
  int32_t format = 0;
  if (err == IMAGE_SUCCESS) err = OH_PixelmapImageInfo_GetPixelFormat(info, &format);
  if (err == IMAGE_SUCCESS && format != PIXEL_FORMAT_NV12) err = IMAGE_SOURCE_UNSUPPORTED_OPTIONS;
  size_t bytes = nv12.size();
  if (err == IMAGE_SUCCESS) err = OH_PixelmapNative_ReadPixels(pixels, nv12.data(), &bytes);
  if (err == IMAGE_SUCCESS && bytes != nv12.size()) err = IMAGE_BAD_PARAMETER;
  if (info) OH_PixelmapImageInfo_Release(info);
  if (pixels) OH_PixelmapNative_Release(pixels);
  if (options) OH_DecodingOptions_Release(options);
  if (source) OH_ImageSourceNative_Release(source);
  return err;
}

void ConvertYuy2(const uint8_t* data, int width, int height, uint8_t* nv12) {
  uint8_t* uv = nv12 + width * height;
  for (int y = 0; y < height; y += 2) {
    const uint8_t* top = data + y * width * 2;
    const uint8_t* bottom = top + width * 2;
    uint8_t* luma = nv12 + y * width;
    for (int x = 0; x < width; x += 2) {
      const int offset = 2 * x;
      luma[x] = top[offset];
      luma[x + 1] = top[offset + 2];
      luma[width + x] = bottom[offset];
      luma[width + x + 1] = bottom[offset + 2];
      uv[x] = (top[offset + 1] + bottom[offset + 1] + 1) / 2;
      uv[x + 1] = (top[offset + 3] + bottom[offset + 3] + 1) / 2;
    }
    uv += width;
  }
}

}  // namespace

UvcEncoder::~UvcEncoder() { Stop(); }

bool UvcEncoder::Start(int width, int height, int fps, bool mjpeg, CameraStreamer::FrameSink sink,
                       CameraStreamer::ErrorSink onError, CaptureOrientation orientation, uint64_t surfaceId) {
  if (encoder_.IsRunning() || width <= 0 || height <= 0 || ((width | height) & 1) ||
      width > 4096 || height > 4096 || width * height > 4096 * 2160 || fps <= 0 || !orientation.Valid()) return false;
  CameraStreamer::RunConfig config;
  config.externalInput = true;
  config.orientation = orientation;
  config.previewId = surfaceId;
  config.width = width;
  config.height = height;
  config.fpsMax = fps;
  config.mime = "video/avc";
  config.bitrate = 4000000;
  config.iFrameMs = 2000;
  mjpeg_ = mjpeg;
  decodeFailures_ = 0;
  nv12_.resize(width * height * 3 / 2);
  return encoder_.StartRun(config, std::move(sink), std::move(onError), false);
}

bool UvcEncoder::AttachPreview(uint64_t surfaceId) {
  return encoder_.IsRunning() && encoder_.osd_ && encoder_.AttachPreview(surfaceId);
}

void UvcEncoder::Feed(const uint8_t* data, size_t len) {
  if (!data || !encoder_.IsRunning()) return;
  const int width = encoder_.CaptureWidth();
  const int height = encoder_.CaptureHeight();
  const size_t rawBytes = static_cast<size_t>(width) * height * 2;
  if (mjpeg_) {
    const bool valid = len <= rawBytes + 65536 && PrepareJpeg(data, len, width, height, jpeg_);
    const auto result = valid ? DecodeJpeg(jpeg_, nv12_) : IMAGE_BAD_PARAMETER;
    if (result != IMAGE_SUCCESS) {
      // Drop corrupt frames; persistent format errors should be actionable.
      if (++decodeFailures_ == 5) encoder_.Fail(valid ? "UVC JPEG decode" : "UVC JPEG header", result);
      return;
    }
    decodeFailures_ = 0;
  } else {
    if (len != rawBytes) return;
    ConvertYuy2(data, width, height, nv12_.data());
  }
  if (encoder_.osd_) encoder_.osd_->PushNv12(nv12_.data(), nv12_.size());
  else encoder_.FeedNv12(nv12_.data(), nv12_.size());
}

void UvcEncoder::Stop() {
  encoder_.Stop();
}

}  // namespace ipcam
