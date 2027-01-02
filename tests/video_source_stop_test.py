"""Host regression for the camera/pattern stop entry points and FLV cache lifetime."""
from pathlib import Path
import shutil
import tempfile
import unittest

from motion_state_test import CPP, compile_native, definition, run


HOST = r'''
#include <atomic>
#include <cassert>
#include <cstdlib>
#include <functional>
#include <utility>
#include "flv_stream.h"

namespace ipcam {
struct CameraStreamer {
  std::function<void()> drain;
  void Stop() { drain(); }
  void SetTorch(bool) {}
};
using TestPatternSource = CameraStreamer;
using UsbLiveSource = CameraStreamer;
}

struct VideoCache {
  bool ready = false;
  int disconnected = 0;
  void SetMotionEnabled(bool) {}
  void DisconnectVideoClients() { ++disconnected; }
  void ResetVideoInput() { ready = false; }
  void ResetVideoParams(bool) { ready = false; }
};

// @ENCODED_SIZE@
struct ServerHolder {
  std::mutex cameraMu, mediaControlMu;
  std::atomic<bool> torchOn{false}, videoIsH265{false}, webParamsInjected{false};
  // @INITIAL_SIZE@
  std::unique_ptr<ipcam::CameraStreamer> camera;
  std::unique_ptr<ipcam::UsbLiveSource> usbLive;
  bool usbSharing = false, usbRecordFailed = false;
  int stops = 0;
  void StopRtmpOutputs() {}
  bool StopRecorderOutput() { ++stops; return false; }
  std::unique_ptr<VideoCache> http = std::make_unique<VideoCache>();
  std::unique_ptr<ipcam::TestPatternSource> pattern;
  VideoCache server;
  std::unique_ptr<VideoCache> webStream = std::make_unique<VideoCache>();
  std::unique_ptr<VideoCache> snapshot = std::make_unique<VideoCache>();
  std::shared_ptr<ipcam::FlvStream> flv = std::make_shared<ipcam::FlvStream>();
  // @CONTROLS@
};

using napi_env = ServerHolder*;
using napi_value = ServerHolder*;
using napi_callback_info = void*;
void napi_get_cb_info(napi_env env, napi_callback_info, size_t*, napi_value* argv, void*, void*) {
  argv[0] = env;
}
ServerHolder* HolderFromArg(napi_env, napi_value value) { return value; }
void napi_get_undefined(napi_env, napi_value* value) { *value = nullptr; }
napi_value InvalidArgs(napi_env) { std::abort(); }
// @STOP_ENTRIES@

void CheckStop(bool useCamera) {
  using Flv = ipcam::FlvStream;
  ServerHolder holder;
  assert(!holder.encodedSize.load().width && !holder.encodedSize.load().height);
  auto& source = useCamera ? holder.camera : holder.pattern;
  source = std::make_unique<ipcam::CameraStreamer>();
  auto stop = useCamera ? RtspStopCamera : RtspStopTestPattern;
  auto stopOther = useCamera ? RtspStopTestPattern : RtspStopCamera;
  auto publish = [&] {
    const uint8_t config[]{0,0,1,0x67,0x42,0,0x0a,0,0,1,0x68,0xce};
    holder.flv->FeedVideo(config, sizeof(config), 0);
    holder.webParamsInjected = true;
    holder.server.ready = holder.webStream->ready = holder.snapshot->ready = true;
  };
  holder.encodedSize.store({1280,720});
  publish();
  std::shared_ptr<Flv::Reader> reader;
  assert(holder.flv->Open(reader) == Flv::OpenResult::Ok);
  stopOther(&holder, nullptr);
  assert(source && holder.encodedSize.load().width == 1280 && holder.server.ready);

  // A final callback during Stop must drain before any cache is cleared.
  int drains = 0;
  source->drain = [&] { ++drains; publish(); };
  stop(&holder, nullptr);
  assert(!source && drains == 1);
  assert(!holder.encodedSize.load().width && !holder.encodedSize.load().height);
  assert(!holder.webParamsInjected && !holder.server.ready);
  assert(!holder.webStream->ready && !holder.snapshot->ready);
  Flv::Tag tag{};
  bool audio = false;
  assert(holder.flv->Read(reader, tag, audio) == Flv::ReadResult::Closed);
  assert(holder.flv->Open(reader) == Flv::OpenResult::NotReady);
  publish();
  assert(holder.flv->Open(reader) == Flv::OpenResult::Ok);
}

void CheckUsbStop(bool published) {
  ServerHolder holder;
  holder.usbLive = std::make_unique<ipcam::UsbLiveSource>();
  holder.usbSharing = published;
  bool drained = false;
  holder.usbLive->drain = [&] {
    std::lock_guard<std::mutex> control(holder.mediaControlMu);
    assert(!holder.usbLive && !holder.stops);
    drained = true;
    holder.server.ready = published;
  };
  RtspStopCamera(&holder, nullptr);
  RtspStopCamera(&holder, nullptr);
  assert(drained && !holder.server.ready && !holder.usbSharing);
  assert(holder.server.disconnected == int(published) && holder.http->disconnected == int(published));
  assert(holder.stops == int(published) && holder.usbRecordFailed == published);
}

int main() {
  CheckStop(true);
  CheckStop(false);
  CheckUsbStop(true);
  CheckUsbStop(false);
}
'''


class VideoSourceStopTest(unittest.TestCase):
    def test_stop_clears_video_after_encoder_drain(self):
        napi = (CPP / 'napi_init.cpp').read_text(encoding='utf-8')
        source = HOST.replace('// @ENCODED_SIZE@', definition(napi, 'struct EncodedSize {') + ';')
        source = source.replace('// @INITIAL_SIZE@', definition(napi, 'std::atomic<EncodedSize> encodedSize') + ';')
        source = source.replace('// @CONTROLS@', '\n'.join(definition(napi, name) for name in (
            'void ResetVideoFormat(', 'void StopCameraOutput(', 'void FinishUsbOutput(', 'void StopUsbLive(')))
        source = source.replace('// @STOP_ENTRIES@', '\n'.join(definition(napi, name) for name in (
            'napi_value RtspStopCamera(', 'napi_value RtspStopTestPattern(')))
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            for name in ('flv_stream.h', 'codec_records.h'):
                shutil.copyfile(CPP / name, directory / name)
            (directory / 'media_time.h').write_text(
                'namespace ipcam { using TimestampUs = int64_t; constexpr TimestampUs kNoTimestampUs = -1; }\n')
            cpp = directory / 'video_stop.cpp'
            cpp.write_text(source, encoding='utf-8')
            run([str(compile_native(cpp, directory))], directory, timeout=10)


if __name__ == '__main__':
    unittest.main()
