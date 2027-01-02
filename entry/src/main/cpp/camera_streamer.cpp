#include "camera_streamer.h"

#include <chrono>
#include <cstring>
#include <limits>

#include <hilog/log.h>
#include <multimedia/player_framework/native_avcodec_videoencoder.h>
#include <multimedia/player_framework/native_avformat.h>
#include <native_window/external_window.h>
#include <ohcamera/camera_input.h>
#include <ohcamera/camera_manager.h>
#include <ohcamera/capture_session.h>
#include <ohcamera/preview_output.h>

#include "camera_capabilities.h"
#include "osd_pipeline.h"

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0xC010
#define LOG_TAG "CameraStreamer"

namespace ipcam {
namespace {

void LogErr(const char* what, int err) {
  OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG, "%{public}s err=%{public}d", what, err);
}

CaptureRotation LensPreviewRotation(Camera_PreviewOutput* output) {
  Camera_ImageRotation angle{};
  auto err = OH_PreviewOutput_GetPreviewRotationWithoutDisplayRotation(output, &angle);
  if (err == CAMERA_OK && angle < 360 && angle % 90 == 0 && static_cast<int>(angle) >= 0) {
    return static_cast<CaptureRotation>(angle);
  }
  LogErr("Preview rotation unavailable", err);
  return CaptureRotation::Auto;
}

}  // namespace

CameraStreamer::CameraStreamer() = default;

CameraStreamer::~CameraStreamer() { Stop(); }

void CameraStreamer::Fail(const std::string& what, int err) {
  LogErr(what.c_str(), err);
  ErrorSink onError;
  {
    std::lock_guard<std::mutex> lk(stateMu_);
    onError = onError_;
  }
  if (onError) onError(what + " err=" + std::to_string(err));
}

void CameraStreamer::OnError(OH_AVCodec*, int32_t errorCode, void* userData) {
  auto self = static_cast<CameraStreamer*>(userData);
  ErrorSink onError;
  {
    std::lock_guard<std::mutex> lk(self->stateMu_);
    onError = self->onError_;
  }
  if (onError) onError("encoder error " + std::to_string(errorCode));
}

void CameraStreamer::OnStreamChanged(OH_AVCodec*, OH_AVFormat*, void*) {}

void CameraStreamer::OnNeedInputBuffer(OH_AVCodec* codec, uint32_t index,
                                       OH_AVBuffer* buffer, void* userData) {
  // Buffer mode (OSD/dual/pixel rotation). Surface mode never gets input
  // callbacks (camera feeds the encoder surface directly).
  // Never block the codec thread and never drop an index: queue it until the
  // producer delivers the next frame, or consume the frame already waiting.
  (void)codec;
  auto self = static_cast<CameraStreamer*>(userData);
  if (!self->bufferInput_.load()) return;
  std::vector<uint8_t> frame;
  const FreeInput input{index, buffer};
  {
    std::lock_guard<std::mutex> lk(self->pendingMu_);
    if (!self->running_.load()) return;
    if (!self->hasPending_ || !self->layoutReady_.load(std::memory_order_acquire)) {
      self->freeInputs_.push_back(input);
      return;
    }
    frame.swap(self->pendingFrame_);
    self->hasPending_ = false;
  }
  if (!self->PushFrame(input, frame.data(), frame.size())) {
    std::lock_guard<std::mutex> lk(self->pendingMu_);
    if (self->running_.load()) self->freeInputs_.push_back(input);
  }
  std::lock_guard<std::mutex> lk(self->pendingMu_);
  if (!self->hasPending_ && self->pendingFrame_.capacity() < frame.capacity()) {
    self->pendingFrame_.swap(frame);  // recycle the allocation for the producer
  }
}

bool CameraStreamer::ReadInputLayout() {
  OH_AVFormat* description = OH_VideoEncoder_GetInputDescription(encoder_);
  if (!description) return false;
  int32_t stride = 0, sliceHeight = 0;
  const bool valid = OH_AVFormat_GetIntValue(description, OH_MD_KEY_VIDEO_STRIDE, &stride) &&
                     OH_AVFormat_GetIntValue(description, OH_MD_KEY_VIDEO_SLICE_HEIGHT, &sliceHeight);
  OH_AVFormat_Destroy(description);
  if (!valid || stride < encW_ || sliceHeight < encH_ || (sliceHeight & 1)) {
    OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG,
                 "unexpected encoder NV12 layout: stride=%{public}d sliceHeight=%{public}d enc=%{public}dx%{public}d",
                 stride, sliceHeight, encW_, encH_);
    return false;
  }

  // NV12 starts its UV plane after all allocated Y rows, including padding.
  const int64_t yBytes = static_cast<int64_t>(stride) * sliceHeight;
  const int64_t bytes = yBytes + yBytes / 2;
  if (bytes > std::numeric_limits<int32_t>::max()) return false;
  inputStride_ = static_cast<size_t>(stride);
  inputUvOffset_ = static_cast<size_t>(yBytes);
  inputBytes_ = static_cast<int32_t>(bytes);
  OH_LOG_Print(LOG_APP, LOG_INFO, LOG_DOMAIN, LOG_TAG,
               "encoder NV12 input layout: stride=%{public}d sliceHeight=%{public}d", stride, sliceHeight);
  layoutReady_.store(true, std::memory_order_release);
  return true;
}

void CameraStreamer::PumpPendingFrame() {
  FreeInput input{};
  std::vector<uint8_t> frame;
  {
    std::lock_guard<std::mutex> lk(pendingMu_);
    if (!running_.load() || !hasPending_ || freeInputs_.empty() ||
        !layoutReady_.load(std::memory_order_acquire)) return;
    input = freeInputs_.front();
    freeInputs_.erase(freeInputs_.begin());
    hasPending_ = false;
    frame.swap(pendingFrame_);
  }
  if (!PushFrame(input, frame.data(), frame.size())) {
    std::lock_guard<std::mutex> lk(pendingMu_);
    if (running_.load()) freeInputs_.push_back(input);
  }
  std::lock_guard<std::mutex> lk(pendingMu_);
  if (!hasPending_ && pendingFrame_.capacity() < frame.capacity()) pendingFrame_.swap(frame);
}

void CameraStreamer::FeedNv12(const uint8_t* nv12, size_t size) {
  FreeInput input{};
  {
    std::lock_guard<std::mutex> lk(pendingMu_);
    if (!running_.load()) return;
    if (freeInputs_.empty() || !layoutReady_.load(std::memory_order_acquire)) {
      // Keep only the newest frame until the codec offers an index.
      pendingFrame_.assign(nv12, nv12 + size);
      hasPending_ = true;
      pendingCv_.notify_all();
      return;
    }
    input = freeInputs_.front();
    freeInputs_.erase(freeInputs_.begin());
    hasPending_ = false;
  }
  if (!PushFrame(input, nv12, size)) {
    std::lock_guard<std::mutex> lk(pendingMu_);
    if (running_.load()) freeInputs_.push_back(input);
  }
}

// Called without pendingMu_ from the codec callback or the frame producer.
bool CameraStreamer::PushFrame(const FreeInput& input, const uint8_t* frame, size_t size) {
  if (!running_.load() || !encoder_ || !layoutReady_.load(std::memory_order_acquire)) return false;
  const size_t packedY = static_cast<size_t>(encW_) * encH_;
  if (!frame || size != packedY + packedY / 2) {
    Fail("Invalid packed NV12 frame", AV_ERR_INVALID_VAL);
    return false;
  }
  uint8_t* addr = OH_AVBuffer_GetAddr(input.buffer);
  if (!addr || OH_AVBuffer_GetCapacity(input.buffer) < inputBytes_) {
    Fail("Encoder input buffer too small or inaccessible", AV_ERR_INVALID_VAL);
    return false;
  }
  if (size == static_cast<size_t>(inputBytes_)) {
    memcpy(addr, frame, size);
  } else {
    memset(addr, 0, inputBytes_);
    for (int row = 0; row < encH_; ++row) {
      memcpy(addr + row * inputStride_, frame + row * encW_, encW_);
    }
    for (int row = 0; row < encH_ / 2; ++row) {
      memcpy(addr + inputUvOffset_ + row * inputStride_, frame + packedY + row * encW_, encW_);
    }
  }
  OH_AVCodecBufferAttr attr{};
  attr.size = inputBytes_;
  attr.pts = std::chrono::duration_cast<std::chrono::microseconds>(
                 std::chrono::steady_clock::now().time_since_epoch())
                 .count();
  attr.flags = AVCODEC_BUFFER_FLAGS_NONE;
  auto err = OH_AVBuffer_SetBufferAttr(input.buffer, &attr);
  if (err != AV_ERR_OK) {
    Fail("Set encoder input attributes", err);
    return false;
  }
  err = OH_VideoEncoder_PushInputBuffer(encoder_, input.index);
  if (err != AV_ERR_OK) {
    Fail("Push encoder input", err);
    return false;
  }
  return true;
}

void CameraStreamer::OnNewOutputBuffer(OH_AVCodec* codec, uint32_t index, OH_AVBuffer* buffer,
                                       void* userData) {
  auto self = static_cast<CameraStreamer*>(userData);
  OH_AVCodecBufferAttr attr{};
  OH_AVBuffer_GetBufferAttr(buffer, &attr);
  if (self->running_.load() && !(attr.flags & AVCODEC_BUFFER_FLAGS_EOS) && attr.size > 0) {
    FrameSink sink;
    {
      std::lock_guard<std::mutex> lk(self->stateMu_);
      sink = self->sink_;
    }
    if (sink) {
      sink(OH_AVBuffer_GetAddr(buffer), static_cast<size_t>(attr.size), attr.pts);
    }
  }
  OH_VideoEncoder_FreeOutputBuffer(codec, index);
}

void CameraStreamer::Cleanup() {
  {
    // Producers and codec callbacks check running_ under this lock.
    std::lock_guard<std::mutex> lk(pendingMu_);
    running_ = false;
  }
  {
    std::lock_guard<std::mutex> lk(stateMu_);
    sink_ = nullptr;
    onError_ = nullptr;
  }
  bufferInput_ = false;
  videoFpsAvailable_ = false;
  pendingCv_.notify_all();
  // Tear the producer down first: stop the camera preview outputs and the
  // capture session BEFORE stopping the OSD pipeline. The OSD consumer
  // surface must not be unmapped/destroyed while the camera is still pushing
  // frames into it (in-flight FlushBuffer/ReuseBuffer on the queue during
  // teardown was the ClearMapCache SIGSEGV). The OSD path feeds the encoder
  // in buffer mode, so the encoder is independent of the camera surface.
  if (previewUi_ != nullptr) {
    OH_PreviewOutput_Stop(previewUi_);
    OH_PreviewOutput_Release(previewUi_);
    previewUi_ = nullptr;
  }
  if (preview_ != nullptr) {
    OH_PreviewOutput_Stop(preview_);
    OH_PreviewOutput_Release(preview_);
    preview_ = nullptr;
  }
  if (session_ != nullptr) {
    OH_CaptureSession_Release(session_);
    session_ = nullptr;
  }
  if (input_ != nullptr) {
    OH_CameraInput_Release(input_);
    input_ = nullptr;
  }
  if (manager_ != nullptr) {
    OH_Camera_DeleteCameraManager(manager_);
    manager_ = nullptr;
  }
  if (dual_) dual_->Stop();  // Both producers off; the primary worker may still be in Composite.
  if (osd_ != nullptr) {
    osd_->Stop();
    osd_.reset();
  }
  dual_.reset();  // The primary hook has now drained and cannot touch this object again.
  if (encoder_ != nullptr) {
    OH_VideoEncoder_Stop(encoder_);
    OH_VideoEncoder_Destroy(encoder_);
    encoder_ = nullptr;
  }
  if (window_) OH_NativeWindow_DestroyNativeWindow(window_);
  window_ = nullptr;
  encW_ = encH_ = 0;
  // Producer and codec callbacks have stopped. Neither an unconsumed NV12
  // frame nor a queued input index belongs to the next encoder.
  std::lock_guard<std::mutex> lk(pendingMu_);
  layoutReady_.store(false, std::memory_order_release);
  inputStride_ = 0;
  inputUvOffset_ = 0;
  inputBytes_ = 0;
  hasPending_ = false;
  pendingFrame_.clear();
  freeInputs_.clear();
}

bool CameraStreamer::Start(int width, int height, int bitrate, const char* mimeType,
                           bool frontCamera, int iFrameIntervalMs,
                           uint64_t previewSurfaceId, bool osdEnabled, FrameSink sink,
                           ErrorSink onError, const std::string& deviceId,
                           const std::string& encoderName, int avcProfile,
                           CaptureOrientation orientation, Camera_Connection connection) {
  if (running_.load() || !orientation.Valid()) return false;
  RunConfig config;
  config.orientation = orientation;
  config.width = width;
  config.height = height;
  config.bitrate = bitrate;
  config.iFrameMs = iFrameIntervalMs > 0 ? iFrameIntervalMs : 2000;
  config.mime = mimeType ? mimeType : "video/avc";
  config.connection = connection;
  config.front = connection == CAMERA_CONNECTION_BUILT_IN && frontCamera;
  config.deviceId = deviceId;
  config.encoderName = encoderName;
  config.avcProfile = avcProfile;
  config.osd = osdEnabled;
  config.previewId = previewSurfaceId ? previewSurfaceId : config_.previewId;
  return StartRun(config, std::move(sink), std::move(onError), true);
}

Camera_ErrorCode CameraStreamer::ConfigureOutputs(const Camera_Profile& profile,
                                                 uint64_t surfaceId, uint64_t uiSurfaceId) {
  auto err = OH_CaptureSession_BeginConfig(session_);
  if (err != CAMERA_OK) return err;
  if (preview_) {
    // The lens reported zero correction. Replace the temporary pixel input
    // with the encoder surface before any preview output has started.
    err = OH_CaptureSession_RemovePreviewOutput(session_, preview_);
    if (err != CAMERA_OK) return err;
    OH_PreviewOutput_Release(preview_);
    preview_ = nullptr;
  } else {
    err = OH_CaptureSession_AddInput(session_, input_);
    if (err != CAMERA_OK) return err;
  }
  auto addOutput = [&](uint64_t id, Camera_PreviewOutput** out) -> Camera_ErrorCode {
    auto result = OH_CameraManager_CreatePreviewOutput(manager_, &profile, std::to_string(id).c_str(), out);
    if (result != CAMERA_OK) return result;
    if (!*out) return CAMERA_INVALID_ARGUMENT;
    return OH_CaptureSession_AddPreviewOutput(session_, *out);
  };
  err = addOutput(surfaceId, &preview_);
  if (err == CAMERA_OK && uiSurfaceId) err = addOutput(uiSurfaceId, &previewUi_);
  if (err == CAMERA_OK) err = OH_CaptureSession_CommitConfig(session_);
  return err;
}

Camera_ErrorCode CameraStreamer::ConfigureUsbOutput(const Camera_Profile& profile, uint64_t surfaceId,
                                                   bool supportsVideo, bool supportsDefault) {
  if (!supportsVideo) return ConfigureOutputs(profile, surfaceId, 0);
  auto err = OH_CaptureSession_SetSessionMode(session_, NORMAL_VIDEO);
  if (err == CAMERA_OK) err = ConfigureOutputs(profile, surfaceId, 0);
  if (err == CAMERA_OK) {
    videoFpsAvailable_ = true;
    return CAMERA_OK;
  }
  // Only retry a rejected configuration if this exact profile is also
  // advertised for the default session. Never reopen or select another input.
  if (!supportsDefault || (err != CAMERA_INVALID_ARGUMENT && err != CAMERA_OPERATION_NOT_ALLOWED &&
                           err != CAMERA_UNRESOLVED_CONFLICTS_WITH_CURRENT_CONFIGURATIONS)) return err;
  if (preview_) {
    OH_PreviewOutput_Release(preview_);
    preview_ = nullptr;
  }
  OH_CaptureSession_Release(session_);
  session_ = nullptr;
  err = OH_CameraManager_CreateCaptureSession(manager_, &session_);
  if (err != CAMERA_OK) return err;
  if (!session_) return CAMERA_INVALID_ARGUMENT;
  return ConfigureOutputs(profile, surfaceId, 0);
}

bool CameraStreamer::StartRun(RunConfig config, FrameSink sink, ErrorSink onError,
                              bool allowOsdFallback) {
  {
    std::lock_guard<std::mutex> lk(stateMu_);
    sink_ = std::move(sink);
    onError_ = std::move(onError);
  }
  const int width = config.width, height = config.height;
  running_ = true;

  const bool useDual = config.dualLayout != 0;
  const bool singleCamera = !useDual && !config.externalInput;
  const bool usb = config.connection == CAMERA_CONNECTION_USB_PLUGIN;
  Camera_ErrorCode err = CAMERA_OK;
  if (singleCamera) err = OH_Camera_GetCameraManager(&manager_);
  CameraProfiles lists(manager_);
  auto fail = [&](const std::string& step, int code) {
    Fail(step, code);
    lists.Free();  // SDK lists must be freed before Cleanup releases manager_.
    Cleanup();
    return false;
  };
  Camera_Profile profile{};
  CaptureOrientation pixels = config.orientation;
  bool probeEncoderSurface = false;
  bool requestCbr = false;
  if (!CheckEncoderChoice(config.mime, config.encoderName, config.avcProfile, config.bitrate, requestCbr)) {
    return fail("Unsupported encoder, bitrate or AVC profile", CAMERA_INVALID_ARGUMENT);
  }
  if (singleCamera) {
    if (err != CAMERA_OK || !manager_) return fail("GetCameraManager", err);
    const char* step = nullptr;
    err = lists.Load(config.front, step, config.deviceId, config.connection);
    if (err != CAMERA_OK) return fail(step, err);
    const Camera_Profile* exact = lists.Exact(width, height);
    if (!exact) return fail("Unsupported preview resolution " + std::to_string(width) + "x" +
                            std::to_string(height), CAMERA_INVALID_ARGUMENT);
    profile = *exact;
    config.deviceId = lists.Device()->cameraId;
    err = OH_CameraManager_CreateCameraInput(manager_, lists.Device(), &input_);
    if (err != CAMERA_OK || !input_) return fail("CreateCameraInput", err);
    const bool supportsVideo = lists.SupportsVideoPreview(profile);
    const bool supportsDefault = usb && lists.SupportsDefaultPreview(profile);
    lists.Free();
    err = OH_CameraInput_Open(input_);
    if (err != CAMERA_OK) return fail("CameraInputOpen (permission?)", err);
    err = OH_CameraManager_CreateCaptureSession(manager_, &session_);
    if (err != CAMERA_OK || !session_) return fail("CreateCaptureSession", err);
    videoFpsAvailable_ = !usb && supportsVideo && OH_CaptureSession_SetSessionMode(session_, NORMAL_VIDEO) == CAMERA_OK;
    const bool queryRotation = pixels.rotation == CaptureRotation::Auto && config.autoRotation == CaptureRotation::Auto;
    if (usb || queryRotation) {
      // CameraKit can resolve the actual lens only after its output is bound.
      // This same surface receives the frames if they need to be rotated.
      osd_ = std::make_unique<OsdPipeline>();
      const uint64_t preparedSurface = osd_->PrepareCameraSurface();
      if (preparedSurface) {
        err = usb ? ConfigureUsbOutput(profile, preparedSurface, supportsVideo, supportsDefault)
                  : ConfigureOutputs(profile, preparedSurface, 0);
        if (err != CAMERA_OK) return fail("CaptureSessionConfig", err);
        if (queryRotation) {
          config.autoRotation = LensPreviewRotation(preview_);
          if (usb && config.autoRotation == CaptureRotation::Auto) config.autoRotation = CaptureRotation::Deg0;
        }
      } else {
        if (usb || pixels.mirror || (config.osd && !allowOsdFallback)) return fail("Prepare camera surface", CAMERA_INVALID_ARGUMENT);
        // A device that cannot allocate a CPU surface can still stream an
        // upright frame directly. Check its actual output before publishing.
        probeEncoderSurface = true;
        pixels.rotation = CaptureRotation::Deg0;
        config.osd = false;
        osd_.reset();
      }
    }
  }
  if (pixels.rotation == CaptureRotation::Auto) pixels.rotation = config.autoRotation;
  encoder_ = config.encoderName.empty() ? OH_VideoEncoder_CreateByMime(config.mime.c_str()) :
      OH_VideoEncoder_CreateByName(config.encoderName.c_str());
  if (!encoder_) return fail("CreateVideoEncoder", 0);
  OH_AVCodecCallback cb{};
  cb.onError = OnError;
  cb.onStreamChanged = OnStreamChanged;
  cb.onNeedInputBuffer = OnNeedInputBuffer;
  cb.onNewOutputBuffer = OnNewOutputBuffer;
  OH_AVErrCode aerr = OH_VideoEncoder_RegisterCallback(encoder_, cb, this);
  if (aerr != AV_ERR_OK) return fail("EncoderRegisterCallback", aerr);
  // Pick the input path before configuring the encoder: the buffer (OSD) path
  // must declare its pixel format, the surface path must not (the format then
  // travels on the surface buffers, and an explicit buffer format makes the
  // codec expect CPU input instead). The OSD pipeline only touches the camera,
  // so starting it here is independent of the encoder configuration below.
  uint64_t cameraSurfaceId = 0;
  // A fixed 0 also owns the preview so CameraKit cannot apply its display
  // transform there. If the lens query fails, Auto can use the UI transform.
  const bool needsAutoCorrection = pixels.rotation == CaptureRotation::Auto
      ? config.previewId != 0 : pixels.rotation != CaptureRotation::Deg0;
  const bool requirePixels = usb || config.orientation.RequiresPixels() || needsAutoCorrection;
  auto feed = [this](const uint8_t* nv12, size_t size) { FeedNv12(nv12, size); };
  if (config.externalInput && (requirePixels || config.osd)) {
    // UVC has already decoded the pixels. Use the same compositor and preview
    // as CameraKit without acquiring another input surface.
    osd_ = std::make_unique<OsdPipeline>();
    if (!osd_->StartExternal(width, height, config.previewId, feed, {}, pixels)) {
      return fail("Start UVC preview", CAMERA_INVALID_ARGUMENT);
    }
  } else if (config.osd || useDual || requirePixels) {
    if (!osd_) osd_ = std::make_unique<OsdPipeline>();
    if (useDual) {
      dual_ = std::make_unique<DualCameraCapture>();
      osd_->SetPreOverlay([capture = dual_.get()](uint8_t* frame, size_t bytes, int w, int h) {
        return capture->Composite(frame, bytes, w, h);
      });
    }
    bool ok = osd_->Start(
        width, height, config.previewId,
        &cameraSurfaceId,
        feed,
        [](const std::string& err) {
          OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG, "osd: %{public}s",
                       err.c_str());
        }, pixels);
    if (ok && cameraSurfaceId != 0) {
      if (!allowOsdFallback && config.previewId && !osd_->SetUiSurface(config.previewId)) {
        return fail("Restore OSD preview", CAMERA_INVALID_ARGUMENT);
      }
      OH_LOG_Print(LOG_APP, LOG_INFO, LOG_DOMAIN, LOG_TAG,
                   "OSD CPU pipeline active, buffer-mode encoder rot=%{public}d "
                   "out=%{public}dx%{public}d (camera surface %{public}llu)",
                   osd_->rotation(), osd_->OutWidth(), osd_->OutHeight(),
                   static_cast<unsigned long long>(cameraSurfaceId));
    } else {
      if (useDual || requirePixels || !allowOsdFallback) return fail("Start OSD pipeline", CAMERA_INVALID_ARGUMENT);
      config.osd = false;  // Preserve the actual path on later reconfiguration.
      OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG,
                   "OSD pipeline init failed, streaming without OSD");
      osd_->ClearUiSurface();
      cameraSurfaceId = 0;
    }
  }
  int encW = width;
  int encH = height;
  if (cameraSurfaceId != 0 || (config.externalInput && osd_)) {
    // Rotated output: 90/270 swaps the encoder dimensions.
    encW = osd_->OutWidth();
    encH = osd_->OutHeight();
  }
  encW_ = encW;
  encH_ = encH;
  OH_AVFormat* format = OH_AVFormat_Create();
  if (!format) return fail("CreateEncoderFormat", 0);
  OH_AVFormat_SetIntValue(format, OH_MD_KEY_WIDTH, encW);
  OH_AVFormat_SetIntValue(format, OH_MD_KEY_HEIGHT, encH);
  // The SDK bitrate key is int64_t; I-frame interval is int32 milliseconds.
  if (!OH_AVFormat_SetLongValue(format, OH_MD_KEY_BITRATE, config.bitrate) ||
      !OH_AVFormat_SetIntValue(format, OH_MD_KEY_I_FRAME_INTERVAL, config.iFrameMs) ||
      (requestCbr && !OH_AVFormat_SetIntValue(format, OH_MD_KEY_VIDEO_ENCODE_BITRATE_MODE, BITRATE_MODE_CBR)) ||
      (config.avcProfile >= 0 && !OH_AVFormat_SetIntValue(format, OH_MD_KEY_PROFILE, config.avcProfile))) {
    OH_AVFormat_Destroy(format);
    return fail("Set encoder options", CAMERA_INVALID_ARGUMENT);
  }
  // Rate control follows the chosen capture range; 30 when the device default is used.
  OH_AVFormat_SetDoubleValue(format, OH_MD_KEY_FRAME_RATE,
                             config.fpsMax > 0 ? static_cast<double>(config.fpsMax) : 30.0);
  const bool bufferMode = cameraSurfaceId != 0 || config.externalInput;
  if (bufferMode && !OH_AVFormat_SetIntValue(format, OH_MD_KEY_PIXEL_FORMAT, AV_PIXEL_FORMAT_NV12)) {
    OH_AVFormat_Destroy(format);
    return fail("Set encoder NV12 input", AV_ERR_INVALID_VAL);
  }
  aerr = OH_VideoEncoder_Configure(encoder_, format);
  OH_AVFormat_Destroy(format);
  if (aerr != AV_ERR_OK) return fail("EncoderConfigure", aerr);
  if (!bufferMode) {
    // Surface mode: camera renders into the encoder's producer surface.
    aerr = OH_VideoEncoder_GetSurface(encoder_, &window_);
    if (aerr != AV_ERR_OK || window_ == nullptr) return fail("EncoderGetSurface", aerr);
  }
  aerr = OH_VideoEncoder_Prepare(encoder_);
  if (aerr != AV_ERR_OK) return fail("EncoderPrepare", aerr);
  if (singleCamera && (!preview_ || !cameraSurfaceId)) {
    uint64_t target = cameraSurfaceId;
    if (!target && (OH_NativeWindow_GetSurfaceId(window_, &target) != 0 || !target)) {
      return fail("Encoder surface id", CAMERA_INVALID_ARGUMENT);
    }
    err = ConfigureOutputs(profile, target, cameraSurfaceId ? 0 : config.previewId);
    if (err != CAMERA_OK) return fail("CaptureSessionConfig", err);
    if (probeEncoderSurface) {
      const auto angle = LensPreviewRotation(preview_);
      if (angle != CaptureRotation::Deg0 && angle != CaptureRotation::Auto) {
        return fail("Camera rotation needs a pixel surface", CAMERA_INVALID_ARGUMENT);
      }
      config.autoRotation = CaptureRotation::Deg0;
    }
    if (!cameraSurfaceId) osd_.reset();  // Old output released its surface.
  }
  bufferInput_ = bufferMode;
  if (useDual) {
    // Overlapping cameras cannot be inferred from two single-camera profiles.
    // The dual owner opens both sessions using the pair's concurrent plan.
    if (!dual_->Start(config.dualPlan, config.dualLayout, cameraSurfaceId, osd_->rotation())) {
      return fail("Start concurrent cameras", CAMERA_INVALID_ARGUMENT);
    }
    // Do not publish a dual stream until both cameras have produced a frame;
    // a lens that never starts is rolled back instead of shown as half-black.
    constexpr auto timeout = std::chrono::milliseconds(3000);
    const auto deadline = std::chrono::steady_clock::now() + timeout;
    if (!dual_->WaitForComposite(timeout)) {
      return fail("No composite from concurrent cameras", CAMERA_INVALID_ARGUMENT);
    }
    // Composite signals before OSD draws. Do not consume an input callback
    // until at least the first finished frame has actually reached the slot.
    std::unique_lock<std::mutex> lk(pendingMu_);
    if (!pendingCv_.wait_until(lk, deadline, [this] { return hasPending_; })) {
      lk.unlock();
      return fail("No composite delivered to encoder input", CAMERA_INVALID_ARGUMENT);
    }
  }
  if (formatSink_) formatSink_(encW, encH);
  aerr = OH_VideoEncoder_Start(encoder_);
  if (aerr != AV_ERR_OK) return fail("EncoderStart", aerr);
  // The codec reports its real stride and slice height only after it is running.
  if (bufferMode) {
    if (!ReadInputLayout()) return fail("Invalid encoder NV12 layout", AV_ERR_INVALID_VAL);
    PumpPendingFrame();
  }
  if (!singleCamera) {
    config_ = std::move(config);
    return true;
  }
  err = OH_PreviewOutput_Start(preview_);
  if (err != CAMERA_OK) return fail("PreviewOutputStart", err);
  if (previewUi_) {
    err = OH_PreviewOutput_Start(previewUi_);
    if (err != CAMERA_OK) return fail("UI preview start", err);
  }
  // Also latch the fallback from an unavailable lens query. A late preview
  // or an encoder rebuild must keep the geometry of the current stream.
  if (pixels.rotation == CaptureRotation::Auto) {
    config.autoRotation = osd_ ? static_cast<CaptureRotation>(osd_->rotation()) : CaptureRotation::Deg0;
  }
  config_ = std::move(config);  // Commit only after all outputs started.
  ApplyCaptureControls();
  OH_LOG_Print(LOG_APP, LOG_INFO, LOG_DOMAIN, LOG_TAG,
               "camera streaming %{public}ux%{public}u -> encoder %{public}dx%{public}d",
               profile.size.width, profile.size.height, encW, encH);
  return true;
}

bool CameraStreamer::RequestKeyFrame() {
  if (!IsRunning() || !encoder_) return false;
  OH_AVFormat* format = OH_AVFormat_Create();
  if (!format) return false;
  const bool accepted = OH_AVFormat_SetIntValue(format, OH_MD_KEY_REQUEST_I_FRAME, 1) &&
                        OH_VideoEncoder_SetParameter(encoder_, format) == AV_ERR_OK;
  OH_AVFormat_Destroy(format);
  return accepted;
}

bool CameraStreamer::SetTorch(bool on) {
  if (manager_ == nullptr || IsUsb()) return false;
  Camera_ErrorCode err =
      OH_CameraManager_SetTorchMode(manager_, on ? Camera_TorchMode(1) : Camera_TorchMode(0));
  if (err != CAMERA_OK) {
    LogErr("SetTorchMode", err);
    return false;
  }
  return true;
}

std::vector<std::pair<int, int>> CameraStreamer::AvailableResolutions() const {
  if (!IsRunning() || DualLayout()) return {};
  CameraProfiles profiles(manager_);
  const char* step = nullptr;
  if (profiles.Load(config_.front, step, config_.deviceId, config_.connection) != CAMERA_OK) return {};
  return profiles.Resolutions();
}

CameraStreamer::ResizeResult CameraStreamer::ChangeResolution(int width, int height) {
  if (!IsRunning()) return ResizeResult::Stopped;
  if (DualLayout()) return ResizeResult::Rejected;
  if (width == config_.width && height == config_.height) return ResizeResult::Unchanged;
  {
    CameraProfiles profiles(manager_);
    const char* step = nullptr;
    if (profiles.Load(config_.front, step, config_.deviceId, config_.connection) != CAMERA_OK ||
        !profiles.Exact(width, height)) return ResizeResult::Rejected;
  }
  RunConfig next = config_;
  next.width = width;
  next.height = height;
  return ReplaceRun(next);
}

CameraStreamer::ResizeResult CameraStreamer::SetDualLayout(int layout, const DualCameraPlan* plan) {
  if (!IsRunning()) return ResizeResult::Stopped;
  if (IsUsb() || layout < 0 || layout > 3) return ResizeResult::Rejected;
  RunConfig next = config_;
  if (layout == 0) {
    if (!config_.dualLayout) return ResizeResult::Unchanged;
    next.dualPlan = {};
  } else {
    if (!plan && config_.dualLayout) plan = &config_.dualPlan;
    if (!plan || plan->primaryId.empty() || plan->primaryId != config_.deviceId ||
        plan->width != config_.width || plan->height != config_.height ||
        plan->secondaryId.empty() || plan->primaryId == plan->secondaryId ||
        plan->primaryType < 0 || plan->primaryType > 1 ||
        plan->secondaryType < 0 || plan->secondaryType > 1 ||
        plan->secondaryWidth <= 0 || plan->secondaryHeight <= 0 ||
        ((plan->secondaryWidth | plan->secondaryHeight) & 1)) return ResizeResult::Rejected;
    const auto& prev = config_.dualPlan;
    if (layout == config_.dualLayout && plan->secondaryId == prev.secondaryId &&
        plan->primaryType == prev.primaryType && plan->secondaryType == prev.secondaryType &&
        plan->secondaryWidth == prev.secondaryWidth && plan->secondaryHeight == prev.secondaryHeight) {
      return ResizeResult::Unchanged;
    }
    next.dualPlan = *plan;
  }
  next.dualLayout = layout;  // Keep single-camera osd, codec settings and latest preview id.
  return ReplaceRun(next);
}

CameraStreamer::ResizeResult CameraStreamer::ReplaceRun(const RunConfig& next) {
  const RunConfig previous = config_;
  FrameSink sink;
  ErrorSink onError;
  {
    std::lock_guard<std::mutex> lk(stateMu_);
    sink = sink_;
    onError = onError_;
  }
  Stop();
  if (StartRun(next, sink, onError, false)) return ResizeResult::Changed;
  if (StartRun(previous, sink, onError, false)) return ResizeResult::Restored;
  // Concurrency can disappear altogether (e.g. one lens became unavailable).
  // If both dual layouts failed, try the pinned primary on its original path.
  if (next.dualLayout && previous.dualLayout && next.dualLayout != previous.dualLayout) {
    RunConfig single = previous;
    single.dualLayout = 0;
    single.dualPlan = {};
    if (StartRun(single, sink, onError, false)) return ResizeResult::Restored;
  }
  return ResizeResult::Stopped;
}

bool CameraStreamer::SwitchFacing() {
  if (!IsRunning() || IsUsb() || DualLayout()) return false;
  RunConfig next = config_;
  next.front = !next.front;
  next.autoRotation = CaptureRotation::Auto;
  {
    CameraProfiles profiles(manager_);
    const char* step = nullptr;
    if (profiles.Load(next.front, step) != CAMERA_OK || !profiles.Exact(next.width, next.height)) {
      return false;
    }
    next.deviceId = profiles.Device()->cameraId;
  }
  return ReplaceRun(next) == ResizeResult::Changed;
}

bool CameraStreamer::Restart() {
  return IsRunning() && ReplaceRun(config_) != ResizeResult::Stopped;
}

bool CameraStreamer::AttachPreview(uint64_t surfaceId) {
  if (surfaceId == 0) {
    config_.previewId = 0;
    if (osd_) osd_->ClearUiSurface();
    return true;
  }
  if (osd_ != nullptr) {
    // OSD mode: the pipeline owns the local preview and adopts surfaces live
    // (switching pages destroys and recreates the XComponent), so no camera
    // restart is needed here. Keep the id pending so a later start without OSD
    // re-attaches the camera output to the same surface.
    if (!osd_->SetUiSurface(surfaceId)) return false;
    config_.previewId = surfaceId;
    return true;
  }
  if (previewUi_ && config_.previewId == surfaceId) return true;
  if (!IsRunning()) {
    config_.previewId = surfaceId;
    return true;
  }
  // A live BeginConfig/CommitConfig reconfig breaks the encoder's surface
  // producer (frames stop). Restart the whole camera with both surfaces
  // configured in one pass instead.
  RunConfig next = config_;
  next.previewId = surfaceId;
  return ReplaceRun(next) == ResizeResult::Changed;
}

void CameraStreamer::Stop() {
  if (!running_.exchange(false)) return;
  Cleanup();
  OH_LOG_Print(LOG_APP, LOG_INFO, LOG_DOMAIN, LOG_TAG, "camera streaming stopped");
}

}  // namespace ipcam
