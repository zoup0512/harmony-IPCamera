// Built by camera_resize_test.py. Replace hardware only; compile both actual control implementations.
#include <algorithm>
#include <cassert>
#include <cstdint>
#include <functional>
#include <future>
#include <string>
#include <utility>
#include <vector>

#define OH_LOG_Print(...) ((void)0)
#define IPCAMERA_MEDIA_TIME_H
namespace ipcam { using TimestampUs = int64_t; }
using Size = std::pair<int,int>;
using Sizes = std::vector<Size>;
using Camera_ErrorCode = int;
using Camera_TorchMode = int;
enum { CAMERA_OK, CAMERA_INVALID_ARGUMENT, CAMERA_POSITION_BACK, CAMERA_POSITION_FRONT,
       CAMERA_POSITION_UNSPECIFIED, CAMERA_FORMAT_YUV_420_SP, CAMERA_OPERATION_NOT_ALLOWED,
       CAMERA_UNRESOLVED_CONFLICTS_WITH_CURRENT_CONFIGURATIONS };
enum Camera_Connection { CAMERA_CONNECTION_BUILT_IN, CAMERA_CONNECTION_USB_PLUGIN, CAMERA_CONNECTION_REMOTE };
struct Camera_Manager {};
struct Camera_Input { uint32_t mountDegrees; };
enum Camera_FocusMode { FOCUS_MODE_MANUAL, FOCUS_MODE_CONTINUOUS_AUTO, FOCUS_MODE_AUTO, FOCUS_MODE_LOCKED };
enum Camera_SceneMode { NORMAL_VIDEO, NORMAL_PHOTO };
struct Camera_CaptureSession {
  Camera_FocusMode active = FOCUS_MODE_CONTINUOUS_AUTO;
  bool video = false, configuring = false, committed = false;
  Camera_Input* input = nullptr;
};
struct Camera_Point { double x,y; };
static bool rejectFocus;
static Camera_Point lastPoint{};
int OH_CaptureSession_IsFocusModeSupported(Camera_CaptureSession*,Camera_FocusMode mode,bool* supported) {
  *supported = mode == FOCUS_MODE_AUTO || mode == FOCUS_MODE_CONTINUOUS_AUTO; return 0;
}
int OH_CaptureSession_GetFocusMode(Camera_CaptureSession* s,Camera_FocusMode* mode) { *mode=s->active; return 0; }
int OH_CaptureSession_SetFocusMode(Camera_CaptureSession* s,Camera_FocusMode mode) {
  if (rejectFocus) return 1;
  s->active=mode; return 0;
}
int OH_CaptureSession_SetFocusPoint(Camera_CaptureSession*,Camera_Point p) {
  if (rejectFocus) return 1;
  lastPoint=p; return 0;
}
struct Camera_PreviewOutput { std::string id; bool video = false; Camera_CaptureSession* owner = nullptr; };
struct Camera_Profile { int format; struct { uint32_t width, height; } size; };
struct Camera_Device {
  const char* cameraId;
  int cameraPosition;
  uint32_t mountDegrees = 0;
  Camera_Connection connectionType = CAMERA_CONNECTION_BUILT_IN;
};
struct Camera_OutputCapability { Camera_Profile** previewProfiles; unsigned previewProfilesSize; };
struct Camera_FrameRateRange { unsigned min,max; };
static Camera_Profile hd{CAMERA_FORMAT_YUV_420_SP,{1280,720}}, sd{CAMERA_FORMAT_YUV_420_SP,{640,480}},
    fhd{CAMERA_FORMAT_YUV_420_SP,{1920,1080}}, odd{CAMERA_FORMAT_YUV_420_SP,{333,222}}, hdr{99,{4000,3000}};
static Camera_Profile *rear[]{&hd,&odd,nullptr,&sd,&hdr,&hd}, *front[]{&fhd,&hd}, *secondary[]{&fhd};
static std::vector<Camera_Device> devices{{"wide",CAMERA_POSITION_BACK},{"tele",CAMERA_POSITION_BACK},{"selfie",CAMERA_POSITION_FRONT}};
static std::string opened, ui;
static int outstandingLists, commitsToFail, osdStartsToFail, uiStartsToFail, windows, cameraOpens;
static bool enumerateFails;
static bool hasVideoScene = true, defaultAvailable = true, fullVideoAvailable = true, rejectVideoMode;
static int fullVideoQueries, activePreviews;
int OH_Camera_GetCameraManager(Camera_Manager** m) { *m=new Camera_Manager; return 0; }
void OH_Camera_DeleteCameraManager(Camera_Manager* m) { assert(!outstandingLists); delete m; }
int OH_CameraManager_GetSupportedCameras(Camera_Manager*,Camera_Device** d,uint32_t* n) {
  if (enumerateFails) return 1;
  *d=devices.data(); *n=static_cast<uint32_t>(devices.size()); ++outstandingLists; return 0;
}
void OH_CameraManager_DeleteSupportedCameras(Camera_Manager*,Camera_Device*,unsigned) { --outstandingLists; }
int OH_CameraManager_GetSupportedCameraOutputCapability(Camera_Manager*,const Camera_Device* d,Camera_OutputCapability** c) {
  if (!defaultAvailable) return CAMERA_INVALID_ARGUMENT;
  ++outstandingLists;
  std::string id=d->cameraId;
  *c=new Camera_OutputCapability(id=="wide" || d->connectionType==CAMERA_CONNECTION_USB_PLUGIN ? Camera_OutputCapability{rear,6} :
                                id=="selfie" ? Camera_OutputCapability{front,2} : Camera_OutputCapability{secondary,1});
  return 0;
}
int OH_CameraManager_GetSupportedSceneModes(Camera_Device* d, Camera_SceneMode** modes, uint32_t* count) {
  assert(d->connectionType == CAMERA_CONNECTION_USB_PLUGIN);
  *modes = new Camera_SceneMode[2]{NORMAL_PHOTO, NORMAL_VIDEO};
  *count = hasVideoScene ? 2 : 1;
  ++outstandingLists;
  return CAMERA_OK;
}
void OH_CameraManager_DeleteSceneModes(Camera_Manager*, Camera_SceneMode* modes) {
  delete[] modes;
  --outstandingLists;
}
int OH_CameraManager_GetSupportedFullCameraOutputCapabilityWithSceneMode(
    Camera_Manager*, const Camera_Device* d, Camera_SceneMode mode, Camera_OutputCapability** c) {
  assert(d->connectionType == CAMERA_CONNECTION_USB_PLUGIN && hasVideoScene && mode == NORMAL_VIDEO);
  ++fullVideoQueries;
  if (!fullVideoAvailable) return CAMERA_INVALID_ARGUMENT;
  static Camera_Profile* video[]{&hd, &hdr, nullptr, &fhd, &odd};
  *c = new Camera_OutputCapability{video, 5};
  ++outstandingLists;
  return CAMERA_OK;
}
void OH_CameraManager_DeleteSupportedCameraOutputCapability(Camera_Manager*,Camera_OutputCapability* c) { --outstandingLists; delete c; }
static bool videoProfileAvailable = true;
int OH_CameraManager_GetSupportedCameraOutputCapabilityWithSceneMode(Camera_Manager* m, const Camera_Device* d,
    Camera_SceneMode mode, Camera_OutputCapability** c) {
  assert(mode == NORMAL_VIDEO);
  if (!videoProfileAvailable) return CAMERA_INVALID_ARGUMENT;
  return OH_CameraManager_GetSupportedCameraOutputCapability(m,d,c);
}
int OH_CameraManager_CreateCameraInput(Camera_Manager*,const Camera_Device* d,Camera_Input** p) {
  opened=d->cameraId; *p=new Camera_Input{d->mountDegrees}; return CAMERA_OK;
}
int OH_CameraInput_Open(Camera_Input*) { ++cameraOpens; return CAMERA_OK; }
void OH_CameraInput_Release(Camera_Input* p) { delete p; }
int OH_CameraManager_CreateCaptureSession(Camera_Manager*,Camera_CaptureSession** s) { *s=new Camera_CaptureSession; return 0; }
int OH_CaptureSession_SetSessionMode(Camera_CaptureSession* s, Camera_SceneMode mode) {
  assert(!s->configuring && mode == NORMAL_VIDEO);
  if (rejectVideoMode) return CAMERA_OPERATION_NOT_ALLOWED;
  s->video = true;
  return CAMERA_OK;
}
int OH_CaptureSession_BeginConfig(Camera_CaptureSession* s) {
  assert(!s->configuring); s->configuring=true; s->committed=false; return CAMERA_OK;
}
int OH_CaptureSession_AddInput(Camera_CaptureSession* s,Camera_Input* input) { s->input=input; return CAMERA_OK; }
int OH_CaptureSession_AddPreviewOutput(Camera_CaptureSession* s,Camera_PreviewOutput* p) {
  assert(s->configuring && !p->owner); p->video=s->video; p->owner=s; return CAMERA_OK;
}
int OH_CaptureSession_RemovePreviewOutput(Camera_CaptureSession* s,Camera_PreviewOutput* p) {
  assert(s->configuring && p->owner==s); p->owner=nullptr; return CAMERA_OK;
}
int OH_CaptureSession_CommitConfig(Camera_CaptureSession* s) {
  assert(s->configuring);
  if (commitsToFail) { --commitsToFail; return CAMERA_INVALID_ARGUMENT; }
  s->committed=true; s->configuring=false; return CAMERA_OK;
}
void OH_CaptureSession_Release(Camera_CaptureSession* s) { delete s; }
int OH_CameraManager_CreatePreviewOutput(Camera_Manager*,const Camera_Profile*,const char* id,Camera_PreviewOutput** p) {
  ++activePreviews;
  *p=new Camera_PreviewOutput{id}; return 0;
}
int OH_PreviewOutput_Start(Camera_PreviewOutput* p) {
  if (p->id!="1" && p->id!="2") { ui=p->id; if (uiStartsToFail) { --uiStartsToFail; return 1; } }
  return 0;
}
enum Camera_ImageRotation : int {};
static int rotationQueries;
static bool rotationUnknown;
static std::string rotationSurface;
int OH_PreviewOutput_GetPreviewRotationWithoutDisplayRotation(Camera_PreviewOutput* output,Camera_ImageRotation* angle) {
  assert(output->owner && output->owner->committed && output->owner->input);
  rotationSurface=output->id;
  ++rotationQueries;
  if (rotationUnknown) return CAMERA_INVALID_ARGUMENT;
  *angle=static_cast<Camera_ImageRotation>(output->owner->input->mountDegrees); return CAMERA_OK;
}
void OH_PreviewOutput_Stop(Camera_PreviewOutput*) {}
void OH_PreviewOutput_Release(Camera_PreviewOutput* p) { --activePreviews; delete p; }
int OH_CameraManager_SetTorchMode(Camera_Manager*,int) { return 0; }
static Camera_FrameRateRange activeRate{15,30};
int OH_PreviewOutput_GetSupportedFrameRates(Camera_PreviewOutput*,Camera_FrameRateRange** r,uint32_t* n) {
  static Camera_FrameRateRange rates[]={{1,30},{60,60},{0,80},{1,30}};
  *r=rates; *n=4; ++outstandingLists; return 0;
}
void OH_PreviewOutput_DeleteFrameRates(Camera_PreviewOutput*,Camera_FrameRateRange*) { --outstandingLists; }
int OH_PreviewOutput_GetActiveFrameRate(Camera_PreviewOutput*,Camera_FrameRateRange* r) { *r=activeRate; return 0; }
int OH_PreviewOutput_SetFrameRate(Camera_PreviewOutput* p,int min,int max) {
  if (!p->video || (activeRate.min == unsigned(min) && activeRate.max == unsigned(max))) return CAMERA_INVALID_ARGUMENT;
  activeRate={unsigned(min),unsigned(max)};
  return CAMERA_OK;
}

struct OHNativeWindow {};
int OH_NativeWindow_GetSurfaceId(OHNativeWindow*,uint64_t* id) { *id=1; return 0; }
void OH_NativeWindow_DestroyNativeWindow(OHNativeWindow* w) { delete w; --windows; }
using OH_AVErrCode=int;
enum { AV_ERR_OK, AVCODEC_BUFFER_FLAGS_EOS, AVCODEC_BUFFER_FLAGS_NONE, OH_MD_KEY_WIDTH,
       OH_MD_KEY_HEIGHT, OH_MD_KEY_BITRATE, OH_MD_KEY_VIDEO_ENCODE_BITRATE_MODE, BITRATE_MODE_CBR,
       OH_MD_KEY_FRAME_RATE, OH_MD_KEY_I_FRAME_INTERVAL, OH_MD_KEY_PIXEL_FORMAT, AV_PIXEL_FORMAT_NV12, OH_MD_KEY_PROFILE,
       OH_MD_KEY_VIDEO_STRIDE, OH_MD_KEY_VIDEO_SLICE_HEIGHT, OH_MD_KEY_REQUEST_I_FRAME, AV_ERR_INVALID_VAL };
enum { AVC_PROFILE_BASELINE=0, AVC_PROFILE_HIGH=4, AVC_PROFILE_MAIN=8 };
enum { OH_AVCODEC_TYPE_VIDEO_ENCODER };
struct OH_AVCapability { const char* name; bool hardware; };
struct OH_AVRange { int minVal,maxVal; };
static OH_AVCapability hw{"hw.enc",true}, sw{"sw.enc",false}, secure{"secure",true}, hevc{"hw.hevc",true};
OH_AVCapability** OH_AVCodec_GetCapabilityList(int type,uint32_t* count) {
  static OH_AVCapability* all[]{nullptr,&hw,&sw,&hw,&secure,&hevc};
  assert(type==OH_AVCODEC_TYPE_VIDEO_ENCODER); *count=6; return all;
}
bool OH_AVCapability_IsSecure(OH_AVCapability* cap) { return cap==&secure; }
bool OH_AVCapability_CheckMimeType(OH_AVCapability* cap,const char* mime) {
  return std::string(mime)==(cap==&hevc?"video/hevc":"video/avc");
}
OH_AVCapability* OH_AVCodec_GetCapability(const char*,bool enc) { assert(enc); return &hw; }
bool OH_AVCapability_IsHardware(OH_AVCapability* c) { return c->hardware; }
const char* OH_AVCapability_GetName(OH_AVCapability* c) { return c->name; }
int OH_AVCapability_GetSupportedProfiles(OH_AVCapability* c,const int32_t** p,uint32_t* n) {
  static int32_t h[]{AVC_PROFILE_BASELINE,AVC_PROFILE_HIGH,AVC_PROFILE_HIGH,123}, s[]{AVC_PROFILE_MAIN};
  *p=c==&hw?h:s; *n=c==&hw?4:1; return 0;
}
int OH_AVCapability_GetEncoderBitrateRange(OH_AVCapability*,OH_AVRange* r) { *r={1000,8000000}; return 0; }
bool OH_AVCapability_IsEncoderBitrateModeSupported(OH_AVCapability* c,int mode) { return c==&hw && mode==BITRATE_MODE_CBR; }
struct OH_AVFormat { int value[OH_MD_KEY_REQUEST_I_FRAME + 1]{}; };
static int outstandingFormats;
OH_AVFormat* OH_AVFormat_Create() { ++outstandingFormats; return new OH_AVFormat; }
void OH_AVFormat_Destroy(OH_AVFormat* f) { --outstandingFormats; delete f; }
bool OH_AVFormat_SetIntValue(OH_AVFormat* f,int k,int v) { assert(k!=OH_MD_KEY_BITRATE); f->value[k]=v; return true; }
bool OH_AVFormat_GetIntValue(OH_AVFormat* f,int k,int32_t* v) {
  *v=f->value[k];
  return *v != 0;
}
bool OH_AVFormat_SetLongValue(OH_AVFormat* f,int k,int64_t v) { assert(k==OH_MD_KEY_BITRATE); f->value[k]=int(v); return true; }
void OH_AVFormat_SetDoubleValue(OH_AVFormat* f,int k,double v) { f->value[k]=int(v); }
struct OH_AVCodecBufferAttr { int flags=0,size=1; int64_t pts=1; };
struct OH_AVBuffer {
  std::vector<uint8_t> bytes = std::vector<uint8_t>(48);
  int32_t capacity = 48;
  OH_AVCodecBufferAttr attr;
};
uint8_t* OH_AVBuffer_GetAddr(OH_AVBuffer* b) { return b->bytes.data(); }
int OH_AVBuffer_GetCapacity(OH_AVBuffer* b) { return b->capacity; }
void OH_AVBuffer_GetBufferAttr(OH_AVBuffer* b,OH_AVCodecBufferAttr* a) { *a=b->attr; }
static bool rejectAttribute;
int OH_AVBuffer_SetBufferAttr(OH_AVBuffer* b,const OH_AVCodecBufferAttr* a) {
  if (rejectAttribute) return AV_ERR_INVALID_VAL;
  b->attr=*a;
  return AV_ERR_OK;
}
struct OH_AVCodec;
struct OH_AVCodecCallback {
  void (*onError)(OH_AVCodec*,int32_t,void*);
  void (*onStreamChanged)(OH_AVCodec*,OH_AVFormat*,void*);
  void (*onNeedInputBuffer)(OH_AVCodec*,uint32_t,OH_AVBuffer*,void*);
  void (*onNewOutputBuffer)(OH_AVCodec*,uint32_t,OH_AVBuffer*,void*);
};
struct OH_AVCodec { OH_AVCodecCallback cb; void* ctx; std::string mime; OH_AVFormat fmt; bool prepared=false; bool started=false; };
static OH_AVCodec* live;
static std::string expectedMime;
static bool expectedOsd;
static std::function<bool(uint8_t*,size_t,int,int)> dualMockHook;
static bool dualProducers, compositeReady;
static int starts, destroys, pushed;
static Sizes formats;
OH_AVCodec* OH_VideoEncoder_CreateByMime(const char* mime) { assert(!live); live=new OH_AVCodec{}; live->mime=mime; return live; }
static std::string namedEncoder;
OH_AVCodec* OH_VideoEncoder_CreateByName(const char* name) {
  namedEncoder=name; return OH_VideoEncoder_CreateByMime(expectedMime.c_str());
}
int OH_VideoEncoder_RegisterCallback(OH_AVCodec* c,OH_AVCodecCallback cb,void* ctx) { c->cb=cb; c->ctx=ctx; return 0; }
int OH_VideoEncoder_Configure(OH_AVCodec* c,OH_AVFormat* f) { c->fmt=*f; return 0; }
int OH_VideoEncoder_GetSurface(OH_AVCodec* c,OHNativeWindow** w) { assert(!c->prepared); *w=new OHNativeWindow; ++windows; return 0; }
int OH_VideoEncoder_Prepare(OH_AVCodec* c) { c->prepared=true; return 0; }
static Size inputLayout;
static bool noDescription, rejectPush, rejectKeyFrame;
static int keyRequests;
static OH_AVBuffer firstInput;
OH_AVFormat* OH_VideoEncoder_GetInputDescription(OH_AVCodec* c) {
  assert(c->prepared && c->fmt.value[OH_MD_KEY_PIXEL_FORMAT]==AV_PIXEL_FORMAT_NV12);
  if (noDescription) return nullptr;
  OH_AVFormat* format=OH_AVFormat_Create();
  format->value[OH_MD_KEY_WIDTH]=c->fmt.value[OH_MD_KEY_WIDTH];
  format->value[OH_MD_KEY_HEIGHT]=c->fmt.value[OH_MD_KEY_HEIGHT];
  format->value[OH_MD_KEY_PIXEL_FORMAT]=c->fmt.value[OH_MD_KEY_PIXEL_FORMAT];
  // Some vendors populate the input layout only while the codec is running.
  if (!c->started) return format;
  const Size layout = inputLayout == Size{} ? Size{c->fmt.value[OH_MD_KEY_WIDTH],c->fmt.value[OH_MD_KEY_HEIGHT]} : inputLayout;
  format->value[OH_MD_KEY_VIDEO_STRIDE]=layout.first;
  format->value[OH_MD_KEY_VIDEO_SLICE_HEIGHT]=layout.second;
  return format;
}
int OH_VideoEncoder_SetParameter(OH_AVCodec* c,OH_AVFormat* f) {
  assert(c==live && c->prepared && f->value[OH_MD_KEY_REQUEST_I_FRAME]==1);
  ++keyRequests;
  return rejectKeyFrame ? AV_ERR_INVALID_VAL : AV_ERR_OK;
}
int OH_VideoEncoder_PushInputBuffer(OH_AVCodec*,unsigned) {
  if (rejectPush) return AV_ERR_INVALID_VAL;
  ++pushed;
  return AV_ERR_OK;
}
void OH_VideoEncoder_FreeOutputBuffer(OH_AVCodec*,unsigned) {}
static std::future<void> waitingInput;
void OH_VideoEncoder_Stop(OH_AVCodec*) { if (waitingInput.valid()) waitingInput.get(); }
void OH_VideoEncoder_Destroy(OH_AVCodec* c) { ++destroys; assert(c==live); live=nullptr; delete c; }
int OH_VideoEncoder_Start(OH_AVCodec* c) {
  ++starts;
  c->started=true;
  assert(formats.size()==static_cast<size_t>(starts));
  assert(formats.back()==Size(c->fmt.value[OH_MD_KEY_WIDTH],c->fmt.value[OH_MD_KEY_HEIGHT]));
  assert(c->mime==expectedMime && c->fmt.value[OH_MD_KEY_BITRATE]==1876000 && c->fmt.value[OH_MD_KEY_I_FRAME_INTERVAL]==1234);
  assert((c->fmt.value[OH_MD_KEY_PIXEL_FORMAT]==AV_PIXEL_FORMAT_NV12)==(expectedOsd || dualMockHook));
  assert(c->fmt.value[OH_MD_KEY_FRAME_RATE]==30 && c->fmt.value[OH_MD_KEY_VIDEO_ENCODE_BITRATE_MODE]==BITRATE_MODE_CBR);
  // Codec-owned input buffers outlive the callback; a queued index may be filled later.
  OH_AVBuffer& b=firstInput;
  b=OH_AVBuffer{};
  if (expectedOsd || dualMockHook) {
    const Size layout = inputLayout == Size{} ? formats.back() : inputLayout;
    const int64_t bytes = static_cast<int64_t>(layout.first) * layout.second * 3 / 2;
    b.capacity = bytes > 0 && bytes <= 16 * 1024 * 1024 ? static_cast<int32_t>(bytes) : 0;
    if (b.capacity > 0) b.bytes.assign(b.capacity, 0xcc);
  }
  if (dualMockHook) {
    assert(compositeReady && dualProducers);
    // The layout is read after Start returns; the composite frame waits meanwhile.
    const int before=pushed;
    c->cb.onNeedInputBuffer(c,0,&b,c->ctx);
    assert(pushed==before && b.bytes[0]==0xcc);
  } else if (expectedOsd) {
    // Before the camera has delivered a frame the index is queued, not pushed or lost.
    int before=pushed; c->cb.onNeedInputBuffer(c,0,&b,c->ctx); assert(pushed==before);
  }
  OH_AVBuffer out;
  out.bytes[0]=static_cast<uint8_t>(starts);  // epoch marker, NOT a decodable bitstream
  c->cb.onNewOutputBuffer(c,0,&out,c->ctx);
  return 0;
}

#include "capture_orientation.h"
#define IPCAMERA_OSD_PIPELINE_H
namespace ipcam {
struct OsdPipeline {
  using Sink=std::function<void(const uint8_t*,size_t)>;
  static inline Sink feed;
  static inline int lastRotation;
  static inline bool pixelSurfaceAvailable=true;
  int w=0,h=0,angle=0;
  uint64_t PrepareCameraSurface() { return pixelSurfaceAvailable ? 2 : 0; }
  bool Start(int width,int height,uint64_t id,uint64_t* surface,Sink sink,std::function<void(const std::string&)>,
             CaptureOrientation orientation = {}) {
    if (osdStartsToFail) { --osdStartsToFail; return false; }
    angle=orientation.Resolve(id ? 90 : 0); lastRotation=angle;
    w=angle%180?height:width; h=angle%180?width:height;
    ui=std::to_string(id); *surface=2; feed=sink; return true;
  }
  bool StartExternal(int width, int height, uint64_t id, Sink sink, std::function<void(const std::string&)> error,
                     CaptureOrientation orientation) {
    uint64_t unused = 0;
    return Start(width, height, id, &unused, sink, error, orientation);
  }
  int rotation() const { return angle; } int OutWidth() const { return w; } int OutHeight() const { return h; }
  bool SetUiSurface(uint64_t id) { ui=std::to_string(id); return true; }
  void SetPreOverlay(decltype(dualMockHook) cb) { assert(!feed); dualMockHook=std::move(cb); }
  void ClearUiSurface() { ui.clear(); }
  void Stop() { assert(!dualProducers); feed=nullptr; dualMockHook={}; }
};
}
#include "camera_streamer.cpp"
#include "camera_capabilities.cpp"
#include "camera_dual_integration_cases.h"

static void TestUsbCamera() {
  using namespace ipcam;
  using Result = CameraStreamer::ResizeResult;
  constexpr auto usb = CAMERA_CONNECTION_USB_PLUGIN;
  devices = {{"usb-back", CAMERA_POSITION_BACK, 0, usb},
             {"usb-front", CAMERA_POSITION_FRONT, 0, usb},
             {"usb-a", CAMERA_POSITION_UNSPECIFIED, 0, usb},
             {"remote", CAMERA_POSITION_BACK, 0, CAMERA_CONNECTION_REMOTE},
             {"wide", CAMERA_POSITION_BACK}, {"selfie", CAMERA_POSITION_FRONT}};
  const std::string builtins = R"([{"id":"wide","front":false},{"id":"selfie","front":true}])";
  assert(CameraDevicesJson() == builtins);
  assert(CameraResolutionsJson(false) == R"([{"width":1280,"height":720},{"width":640,"height":480}])");
  assert(CameraResolutionsJson(true, "usb-front") == "[]");
  assert(CameraResolutionsJson(false, "usb-back") == "[]");
  assert(CameraResolutionsJson(false, "remote", CAMERA_CONNECTION_REMOTE) == "[]");
  assert(CameraResolutionsJson(false, "wide", usb) == "[]");
  assert(CameraResolutionsJson(false, "", usb) == "[]");
  assert(CameraResolutionsJson(false, "usb-a", usb) ==
         R"([{"width":1280,"height":720},{"width":1920,"height":1080},{"width":640,"height":480}])");
  CameraStreamer camera;
  expectedMime = "video/avc";
  expectedOsd = true;
  camera.SetVideoFormatCallback([](int w, int h) { formats.emplace_back(w, h); });
  auto start = [&](const std::string& id, Size size = {1280, 720}, CaptureRotation rotation = CaptureRotation::Deg0) {
    return camera.Start(size.first, size.second, 1876000, "video/avc", false, 1234, 74, false,
                        {}, {}, id, {}, -1, {rotation, false}, usb);
  };
  assert(!start("") && !start("remote") && !start("missing") && !start("wide"));
  devices.push_back(devices[2]);
  assert(!start("usb-a") && CameraResolutionsJson(false, "usb-a", usb) == "[]");
  devices.back().connectionType = CAMERA_CONNECTION_BUILT_IN;
  assert(!start("usb-a"));
  devices.pop_back();
  assert(!cameraOpens && !outstandingLists);

  for (const auto* id : {"usb-front", "usb-back", "usb-a"}) {
    assert(start(id) && camera.IsUsb() && opened == id && camera.DeviceId() == id);
    assert(activePreviews == 1 && ui == "74" && !windows);
    assert(camera.SetCaptureFps(1, 30) && !camera.SetTorch(true) && !camera.SwitchFacing());
    const DualCameraPlan plan{id, "selfie", 0, 1, 1280, 720, 1280, 720};
    assert(camera.SetDualLayout(1, &plan) == Result::Rejected && !dualAttempts);
    camera.Stop();
    assert(!camera.IsUsb() && !activePreviews && !outstandingLists);
  }

  // A fixed upright correction and Auto both use a single pixel surface.
  rotationUnknown = true;
  assert(start("usb-a", {1280, 720}, CaptureRotation::Auto));
  assert(OsdPipeline::lastRotation == 0 && rotationSurface == "2" && activePreviews == 1);
  const int before = starts;
  assert(camera.AttachPreview(91) && ui == "91" && starts == before);
  std::swap(devices[0], devices[2]);
  assert(camera.AvailableResolutions() == Sizes({{1280, 720}, {1920, 1080}, {640, 480}}));
  assert(camera.ChangeResolution(640, 480) == Result::Changed && opened == "usb-a");
  assert(!camera.SetCaptureFps(1, 30));  // Only the default scene has this profile.
  assert(camera.ChangeResolution(1920, 1080) == Result::Changed && opened == "usb-a");
  assert(camera.SetCaptureFps(1, 30) && camera.Restart() && opened == "usb-a");
  devices[0].cameraId = "usb-new";
  const int previousOpens = cameraOpens;
  assert(camera.AvailableResolutions().empty() && camera.ChangeResolution(640, 480) == Result::Rejected);
  assert(!camera.Restart() && !camera.IsRunning() && cameraOpens == previousOpens);
  assert(!start("usb-a") && start("usb-new"));
  devices.erase(devices.begin());
  assert(!camera.Restart() && cameraOpens == previousOpens + 1);
  assert(!live && !outstandingLists && !activePreviews);
}

static void TestUsbScenes() {
  using namespace ipcam;
  const auto usb = CAMERA_CONNECTION_USB_PLUGIN;
  devices = {{"external", CAMERA_POSITION_UNSPECIFIED, 0, usb}};
  expectedMime = "video/avc";
  expectedOsd = true;
  CameraStreamer camera;
  camera.SetVideoFormatCallback([](int w, int h) { formats.emplace_back(w, h); });
  auto start = [&](int width, int height) {
    return camera.Start(width, height, 1876000, "video/avc", false, 1234, 0, false,
                        {}, {}, "external", {}, -1, {CaptureRotation::Deg0, false}, usb);
  };
  hasVideoScene = false;
  assert(start(1280, 720) && !camera.SetCaptureFps(1, 30) && !fullVideoQueries);
  camera.Stop();
  hasVideoScene = true;
  fullVideoAvailable = false;
  assert(start(1280, 720) && !camera.SetCaptureFps(1, 30) && fullVideoQueries == 1);
  camera.Stop();
  fullVideoAvailable = true;
  defaultAvailable = false;
  assert(start(1920, 1080) && camera.SetCaptureFps(1, 30));
  camera.Stop();
  defaultAvailable = true;
  // A video-only size must never leak into a default session.
  rejectVideoMode = true;
  assert(!start(1920, 1080) && !live && !activePreviews);
  assert(start(1280, 720) && !camera.SetCaptureFps(1, 30));
  camera.Stop();
  rejectVideoMode = false;
  commitsToFail = 1;
  assert(!start(1920, 1080) && !live && !activePreviews);
  commitsToFail = 1;
  assert(start(1280, 720) && !camera.SetCaptureFps(1, 30) && activePreviews == 1);
  camera.Stop();
  osdStartsToFail = 1;
  assert(!start(1280, 720));
  OsdPipeline::pixelSurfaceAvailable = false;
  assert(!start(1280, 720) && !live && !windows && !activePreviews && !outstandingLists);
}

static void TestCameraSettings() {
  using namespace ipcam;
  expectedMime="video/avc";
  CameraStreamer camera;
  camera.SetVideoFormatCallback([](int w,int h){formats.emplace_back(w,h);});
  assert(CameraDevicesJson()==R"([{"id":"wide","front":false},{"id":"tele","front":false},{"id":"selfie","front":true}])");
  devices[1].cameraId="t\"e\\l\n";
  assert(CameraDevicesJson().find(R"(t\"e\\l\u000a)")!=std::string::npos);
  devices[1].cameraId="tele";
  assert(CameraResolutionsJson(false,"tele")==R"([{"width":1920,"height":1080}])");
  assert(CameraResolutionsJson(true,"tele")=="[]" && CameraResolutionsJson(false,"gone")=="[]");
  assert(EncoderOptionsJson("video/avc")==R"([{"name":"hw.enc","hardware":true,"minBitrate":1000,"maxBitrate":8000000,"profiles":[0,4]},{"name":"sw.enc","hardware":false,"minBitrate":1000,"maxBitrate":8000000,"profiles":[8]}])");
  assert(EncoderOptionsJson("other")=="[]" && EncoderOptionsJson("video/hevc").find("sw.enc")==std::string::npos);
  bool cbr=true;
  assert(CheckEncoderChoice("video/avc","sw.enc",8,2000000,cbr) && !cbr);
  assert(!CheckEncoderChoice("video/hevc","hw.enc",0,2000000,cbr));
  assert(!CheckEncoderChoice("video/avc","",0,2000000,cbr));
  auto start=[&](std::string id,std::string name,int profile,int bitrate=1876000) {
    return camera.Start(1920,1080,bitrate,"video/avc",false,1234,0,false,
      [](const uint8_t*,size_t,int64_t){},[](const std::string&){},id,name,profile);
  };
  assert(!start("wide","hw.enc",4) && !start("tele","unavailable",4));
  assert(!start("tele","hw.enc",8) && !start("tele","hw.enc",4,9000000));
  assert(starts==0 && namedEncoder.empty() && !outstandingLists);
  assert(camera.FocusInfoJson()==R"({"modes":[]})" && !camera.SetFocusMode(2));
  assert(!camera.RequestKeyFrame() && !camera.GopMs() && camera.DeviceId().empty());
  assert(start("tele","hw.enc",4) && opened=="tele" && namedEncoder=="hw.enc");
  assert(!camera.IsFront() && camera.DeviceId()=="tele" && camera.GopMs()==1234);
  assert(camera.RequestKeyFrame() && keyRequests==1);
  rejectKeyFrame=true;
  assert(!camera.RequestKeyFrame() && keyRequests==2 && !outstandingFormats);
  rejectKeyFrame=false;
  assert(live->fmt.value[OH_MD_KEY_PROFILE]==AVC_PROFILE_HIGH);
  assert(camera.FocusInfoJson()==R"({"modes":[1,2],"active":1})");
  assert(!camera.FocusAt(.5,.5) && !camera.SetFocusMode(100) && !camera.SetFocusMode(0));
  rejectFocus=true; assert(!camera.SetFocusMode(2)); rejectFocus=false;
  assert(camera.SetFocusMode(2) && camera.FocusInfoJson()==R"({"modes":[1,2],"active":2})");
  assert(!camera.FocusAt(-.01,.5) && !camera.FocusAt(.5,std::numeric_limits<double>::quiet_NaN()));
  rejectFocus=true; assert(!camera.FocusAt(.5,.5)); rejectFocus=false;
  assert(camera.FocusAt(.25,.7) && lastPoint.x==.25 && lastPoint.y==.7);
  assert(camera.CaptureFpsJson()==R"({"ranges":[{"min":1,"max":30},{"min":60,"max":60}],"active":{"min":15,"max":30}})");
  assert(!camera.SetCaptureFps(120,120));
  assert(camera.SetCaptureFps(1,30) && activeRate.min==1 && activeRate.max==30);
  assert(camera.SetCaptureFps(60,60) && activeRate.min==60 && activeRate.max==60);
  assert(camera.SetCaptureFps(60,60) && camera.SetCaptureFps(1,30));
  // A rebuild opens a new session/output with device defaults; user choices are re-applied.
  activeRate={15,30};
  assert(camera.Restart() && activeRate.min==1 && activeRate.max==30);
  assert(camera.FocusInfoJson()==R"({"modes":[1,2],"active":2})");
  camera.Stop(); assert(!camera.FocusAt(.5,.5) && !outstandingLists && !live);
  assert(!camera.RequestKeyFrame() && keyRequests==2 && camera.DeviceId().empty());
  videoProfileAvailable=false;
  assert(start("tele","hw.enc",4));
  assert(camera.CaptureFpsJson()==R"({"ranges":[],"active":{"min":1,"max":30}})");
  assert(!camera.SetCaptureFps(60,60));
  camera.Stop();
}

static void TestPaddedInput() {
  using namespace ipcam;
  expectedMime="video/avc";
  expectedOsd=true;
  hd.size={8,4};
  devices[0].mountDegrees=90;  // 4x8 active picture, 6x10 storage.
  CameraStreamer camera;
  int errors=0;
  camera.SetVideoFormatCallback([](int w,int h){formats.emplace_back(w,h);});
  auto start=[&] {
    return camera.Start(8,4,1876000,"video/avc",false,1234,0,false,{},
                        [&](const std::string&){++errors;});
  };
  noDescription=true;
  assert(!start() && !live && !outstandingFormats);
  noDescription=false;
  for (auto layout : Sizes{{0,10},{6,0},{2,10},{6,6},{6,9},{65536,65536}}) {
    inputLayout=layout;
    assert(!start() && !live && !outstandingFormats);
  }
  // The codec exposes its input layout only after Start, so failed attempts
  // start and tear down an encoder before reporting the error.
  assert(starts==7 && destroys==7 && errors==7 && !outstandingLists);
  errors=0;
  inputLayout={6,10};
  assert(start() && camera.RequestKeyFrame() && keyRequests==1 && !outstandingFormats);
  assert(formats.back()==Size(4,8));
  uint8_t frame[48];
  for (int i=0;i<48;++i) frame[i]=static_cast<uint8_t>(i+1);
  auto feed=[&] { OsdPipeline::feed(frame,sizeof(frame)); };
  // Reject truncated input, signed capacity errors and buffers that only fit tightly packed NV12.
  OsdPipeline::feed(frame,47);
  firstInput.capacity=-1;
  feed();
  firstInput.capacity=48;
  feed();
  assert(!pushed && errors==3 && firstInput.bytes==std::vector<uint8_t>(90,0xcc));
  firstInput.capacity=90;
  rejectAttribute=true;
  feed();
  rejectAttribute=false;
  rejectPush=true;
  feed();
  rejectPush=false;
  assert(!pushed && errors==5);
  feed();
  assert(pushed==1 && firstInput.attr.size==90);
  std::vector<uint8_t> expected(90);
  for (int row=0;row<8;++row) std::copy_n(frame+4*row,4,expected.begin()+6*row);
  for (int row=0;row<4;++row) std::copy_n(frame+32+4*row,4,expected.begin()+60+6*row);
  assert(firstInput.bytes==expected);
  // Producer-first delivery must honor the same padding as an already queued index.
  feed();
  live->cb.onNeedInputBuffer(live,0,&firstInput,live->ctx);
  assert(pushed==2 && firstInput.bytes==expected);
  inputLayout={};
  assert(camera.Restart());
  feed();
  assert(pushed==3 && firstInput.attr.size==48 && std::equal(frame,frame+48,firstInput.bytes.begin()));
  camera.Stop();
  assert(!live && !outstandingFormats && !outstandingLists);
}

static void TestCaptureOrientation() {
  using namespace ipcam;
  expectedMime="video/avc";
  CameraStreamer c;
  c.SetVideoFormatCallback([](int w,int h){formats.emplace_back(w,h);});
  auto start=[&](CaptureRotation r,bool mirror,bool text=false,uint64_t preview=74) {
    return c.Start(1280,720,1876000,"video/avc",false,1234,preview,text,{}, {}, {}, {}, -1,{r,mirror});
  };
  assert(!start(static_cast<CaptureRotation>(1),false) && !live);
  devices[0].mountDegrees=90;
  devices[2].mountDegrees=270;
  // Cold start without overlays or a UI surface must encode an upright stream.
  expectedOsd=true;
  assert(start(CaptureRotation::Auto,false,false,0) && c.Orientation()==0);
  assert(c.CaptureWidth()==1280 && c.CaptureHeight()==720 && formats.back()==Size(720,1280));
  assert(OsdPipeline::lastRotation==90 && cameraOpens==1 && starts==1);
  int firstStarts=starts;
  assert(c.AttachPreview(74) && starts==firstStarts && ui=="74");
  assert(c.SwitchFacing() && OsdPipeline::lastRotation==270 && c.Orientation()==0 && cameraOpens==2);
  assert(c.IsFront() && c.DeviceId()=="selfie");
  c.Stop();
  assert(start(CaptureRotation::Auto,false,true) && OsdPipeline::lastRotation==90 && c.Orientation()==0);
  c.Stop();
  const int autoQueries=rotationQueries;
  for (auto r : {CaptureRotation::Deg0,CaptureRotation::Deg90,CaptureRotation::Deg180,CaptureRotation::Deg270}) {
    const bool swapped=static_cast<int>(r)%180!=0;
    assert(start(r,false) && c.Orientation()==0 && c.CaptureWidth()==1280 && c.CaptureHeight()==720);
    assert(OsdPipeline::lastRotation==static_cast<int>(r));
    assert(formats.back()==(swapped?Size(720,1280):Size(1280,720)));
    assert(!start(CaptureRotation::Auto,false) && c.AttachPreview(75) && c.IsRunning());
    assert(c.ChangeResolution(640,480)==CameraStreamer::ResizeResult::Changed);
    assert(formats.back()==(swapped?Size(480,640):Size(640,480)) && c.Orientation()==0);
    c.Stop();
  }
  assert(rotationQueries==autoQueries);
  for (auto r : {CaptureRotation::Auto,CaptureRotation::Deg0}) {
    osdStartsToFail=1; int prev=starts;
    assert(!start(r,r==CaptureRotation::Auto) && !live && !c.IsRunning() && starts==prev);
  }
  osdStartsToFail=1;
  assert(!start(CaptureRotation::Auto,false) && !c.IsRunning() && !live);
  devices[0].mountDegrees=180;
  assert(start(CaptureRotation::Auto,false) && OsdPipeline::lastRotation==180);
  assert(formats.back()==Size(1280,720) && c.Orientation()==0);
  c.Stop();
  // An upright camera keeps the direct encoder surface and zero MP4 rotation,
  // even after recording with a different lens or fixed correction.
  devices[0].mountDegrees=0;
  expectedOsd=false;
  assert(start(CaptureRotation::Auto,false) && c.Orientation()==0 && formats.back()==Size(1280,720));
  c.Stop(); expectedOsd=true;
  assert(start(CaptureRotation::Auto,true) && c.Orientation()==0); c.Stop();
  // A newly opened headless camera with no orientation data must not pick up
  // the last correction from another camera or use it as MP4 metadata.
  CameraStreamer unknown;
  unknown.SetVideoFormatCallback([](int w,int h){formats.emplace_back(w,h);});
  expectedOsd=false;
  rotationUnknown=true;
  assert(unknown.Start(1280,720,1876000,"video/avc",true,1234,0,false,{},{}));
  assert(unknown.Orientation()==0 && formats.back()==Size(1280,720));
  const int headlessQueries=rotationQueries;
  assert(unknown.AttachPreview(74) && formats.back()==Size(1280,720));
  assert(unknown.ChangeResolution(1920,1080)==CameraStreamer::ResizeResult::Changed);
  assert(formats.back()==Size(1920,1080) && rotationQueries==headlessQueries);
  unknown.Stop();
  expectedOsd=true;
  assert(unknown.Start(1280,720,1876000,"video/avc",true,1234,74,false,{},{}));
  assert(rotationQueries==headlessQueries+1);
  assert(OsdPipeline::lastRotation==90 && unknown.Orientation()==0 && formats.back()==Size(720,1280));
  unknown.Stop();
}

static void TestEncoderSurfaceProbe() {
  using namespace ipcam;
  CameraStreamer camera;
  expectedMime="video/avc";
  OsdPipeline::pixelSurfaceAvailable=false;
  int frames=0, errors=0;
  camera.SetVideoFormatCallback([](int w,int h){ formats.emplace_back(w,h); });
  auto start=[&] {
    return camera.Start(1280,720,1876000,"video/avc",false,1234,74,false,
      [&](const uint8_t*,size_t,int64_t){ ++frames; }, [&](const std::string&){ ++errors; });
  };
  devices[0].mountDegrees=90;
  assert(!start() && rotationQueries==1 && rotationSurface=="1");
  assert(!camera.IsRunning() && !live && !starts && !frames && formats.empty() && errors==1);
  devices[0].mountDegrees=0;
  assert(start() && rotationQueries==2 && rotationSurface=="1" && camera.Orientation()==0);
  assert(starts==1 && frames==1 && formats.back()==Size(1280,720) && ui=="74");
  camera.Stop();
  assert(!live && !windows && !outstandingLists);
}

int main(int argc,char** argv) {
  assert(argc==2);
  if (std::string(argv[1])=="usb-camera") { TestUsbCamera(); return 0; }
  if (std::string(argv[1])=="usb-scenes") { TestUsbScenes(); return 0; }
  if (std::string(argv[1])=="padded-input") { TestPaddedInput(); return 0; }
  if (std::string(argv[1])=="encoder-surface-probe") { TestEncoderSurfaceProbe(); return 0; }
  if (std::string(argv[1])=="capture-orientation") { TestCaptureOrientation(); return 0; }
  if (std::string(argv[1])=="dual-surface" || std::string(argv[1])=="dual-osd") {
    TestDualIntegration(std::string(argv[1])=="dual-osd"); return 0;
  }
  if (std::string(argv[1])=="camera-settings") { TestCameraSettings(); return 0; }
  using Camera=ipcam::CameraStreamer;
  using Result=Camera::ResizeResult;
  Camera camera;
  expectedOsd=std::string(argv[1])=="osd-hevc";
  if (expectedOsd) for (auto& device : devices) device.mountDegrees=90;
  expectedMime=expectedOsd?"video/hevc":"video/avc";
  auto geometry=[&](int w,int h) { return expectedOsd?Size(h,w):Size(w,h); };
  int frames=0, errors=0;
  camera.SetVideoFormatCallback([&](int w,int h){ formats.emplace_back(w,h); });
  assert(camera.ChangeResolution(640,480)==Result::Stopped && camera.AvailableResolutions().empty());
  assert(camera.AttachPreview(74));
  assert(camera.Start(1280,720,1876000,expectedMime.c_str(),false,1234,0,expectedOsd,
    [&](const uint8_t* b,size_t n,int64_t){ assert(n==1 && b[0]==formats.size()); ++frames; },
    [&](const std::string&){ ++errors; }));
  Sizes rearSizes{{1280,720},{640,480}}, frontSizes{{1920,1080},{1280,720}};
  assert(camera.AvailableResolutions()==rearSizes && ui=="74");
  assert(ipcam::CameraResolutionsJson(false)=="[{\"width\":1280,\"height\":720},{\"width\":640,\"height\":480}]");
  std::swap(devices[0],devices[1]);  // same facing, different physical lens first now
  assert(camera.AvailableResolutions()==rearSizes);
  assert(camera.ChangeResolution(1280,720)==Result::Unchanged);
  assert(camera.ChangeResolution(333,222)==Result::Rejected);
  assert(camera.ChangeResolution(4000,3000)==Result::Rejected);
  assert(camera.ChangeResolution(1920,1080)==Result::Rejected);
  enumerateFails=true;
  assert(camera.AvailableResolutions().empty() && camera.ChangeResolution(640,480)==Result::Rejected);
  enumerateFails=false;
  assert(starts==1 && destroys==0 && errors==0 && frames==1);
  if (expectedOsd) {
    // The index queued during Start is filled by the first camera frame.
    const int byteCount=1280*720*3/2;
    std::vector<uint8_t> frame(byteCount,0x42);
    ipcam::OsdPipeline::feed(frame.data(),frame.size());
    assert(pushed==1 && firstInput.bytes==frame);
    static OH_AVBuffer b;
    b.capacity=byteCount;
    b.bytes.resize(byteCount);
    // A callback without a waiting frame returns immediately and keeps its index.
    live->cb.onNeedInputBuffer(live,0,&b,live->ctx); assert(pushed==1);
    ipcam::OsdPipeline::feed(frame.data(),frame.size()); assert(pushed==2 && b.attr.size==byteCount);
    // No free index: this raw frame waits, and must not survive the rebuild below.
    ipcam::OsdPipeline::feed(frame.data(),frame.size()); assert(pushed==2);
  }
  assert(camera.ChangeResolution(640,480)==Result::Changed);
  assert(camera.CaptureWidth()==640 && camera.CaptureHeight()==480 && formats.back()==geometry(640,480));
  assert(opened=="wide" && ui=="74" && starts==2);
  assert(!camera.SwitchFacing() && starts==2);  // front lacks 640x480
  assert(camera.AttachPreview(85));
  if (expectedOsd) osdStartsToFail=1; else uiStartsToFail=1;
  assert(camera.ChangeResolution(1280,720)==Result::Restored);
  assert(camera.CaptureWidth()==640 && formats.back()==geometry(640,480) && opened=="wide" && ui=="85");
  live->cb.onError(live,13,live->ctx); assert(errors==2);  // error callback survived rollback
  assert(camera.ChangeResolution(1280,720)==Result::Changed);
  std::swap(devices[0],devices[1]);
  commitsToFail=1;
  assert(!camera.SwitchFacing() && opened=="wide" && camera.AvailableResolutions()==rearSizes);
  assert(camera.SwitchFacing() && opened=="selfie" && camera.AvailableResolutions()==frontSizes);
  int oldStarts=starts;
  assert(camera.ChangeResolution(640,480)==Result::Rejected && starts==oldStarts);
  commitsToFail=1;  // Only the restored configuration may publish an encoder format.
  assert(camera.ChangeResolution(1920,1080)==Result::Restored);
  assert(starts==oldStarts+1 && formats.back()==geometry(1280,720));
  assert(opened=="selfie" && ui=="85" && camera.CaptureWidth()==1280 && camera.AvailableResolutions()==frontSizes);
  commitsToFail=2;
  assert(camera.ChangeResolution(1920,1080)==Result::Stopped && !camera.IsRunning());
  assert(camera.EncodedWidth()==0 && camera.EncodedHeight()==0 && camera.CaptureWidth()==0 && camera.CaptureHeight()==0);
  assert(camera.AvailableResolutions().empty() && frames==starts && !windows && !outstandingLists && !live);
}
