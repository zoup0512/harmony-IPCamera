import { wifiManager } from '@kit.ConnectivityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { abilityAccessCtrl, autoStartupManager, common, Permissions, wantAgent } from '@kit.AbilityKit';
import { BusinessError, batteryInfo, pasteboard } from '@kit.BasicServicesKit';
import { geoLocationManager } from '@kit.LocationKit';
import { notificationManager } from '@kit.NotificationKit';
import { preferences } from '@kit.ArkData';
import { image } from '@kit.ImageKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { router, window } from '@kit.ArkUI';
import { ViewerCounts } from 'libstreaming.so';
import { HttpOptions, OsdConfig, RtspEvent, RtspServer, RtspStartConfig } from '../model/RtspServer';

import { CameraResolution, CaptureFpsRange, CaptureFpsInfo, parseCameraResolutions,
  selectCameraResolution, parseCaptureFps, CameraDeviceOption, EncoderOption, FocusInfo, CodecTuning,
  parseCameraDevices, parseEncoderOptions, parseFocusInfo, codecTuningKey, parseCodecTuning, resolveCameraBitrate } from '../model/CameraCapabilities';
import { DualCameraPlan, queryDualCamera } from '../util/DualCamera';
import { leaseBindings, leaseCredentials } from '../model/IgdLease';
import { lanServiceAnnouncements } from '../model/LanServiceAnnouncements';
import { defaultOsdFont, OsdFontOptions, osdChargeSource, osdRestartRequired } from '../util/OsdSettings';
import { RecordingOwnership, RecordingControls, RecordingSettings } from '../util/RecordingOptions';
import { RecordingDownloads } from '../util/RecordingDownloads';
import { deliveryMotionSnapshotPath, onDeliveryCompleted } from '../util/DeliveryService';
import { HM_BG, HM_BRAND, HM_BRAND_TINT, HM_CARD, HM_DIVIDER, HM_FILL, HM_ICON_BUTTON, HM_MASK, HM_ON_BRAND,
  HM_POPUP, HM_ROW_MIN_HEIGHT, HM_SUCCESS, HM_TEXT, HM_TEXT_SECONDARY, HM_TEXT_TERTIARY, HM_TITLE_BAR_HEIGHT,
  HM_WARNING, HM_WARNING_TINT, HmFootnote, HmGroupTitle, hmCard, hmDangerButton, hmInput, hmPrimaryButton,
  hmSecondaryButton, hmSelect } from '../components/HarmonyTheme';
import { OsdFontSettings } from '../components/OsdFontSettings';
import { MicProfilePicker } from '../components/MicProfilePicker';
import { CameraProfilePicker } from '../components/CameraProfilePicker';
import { UsbCameraDiagnostics } from '../components/UsbCameraDiagnostics';
import { LensPickerSheet } from '../components/LensPickerSheet';
import { UsbLens, UsbLenses } from '../util/UsbLenses';

import { MotionRecordingGate } from '../util/MotionRecordingGate';
import { canPublish } from '../util/RtmpProfiles';
import { RtmpPhase, RtmpRetryController } from '../util/RtmpRetryController';

// Preview chrome sits on the camera image, so it keeps a light-on-dark palette in both color modes.
const INK = '#FFFFFF';
const MUTED = '#B3FFFFFF';
const SCRIM = '#99000000';
const CONTROL = '#33FFFFFF';
const LIVE = '#E84026';
const ONLINE = '#5BC85B';
const ARMED = '#FFB020';
const BRAND = '#317AF7';
const TAG: string = 'IPCameraIndex';
const DOMAIN: number = 0xC010;
const BUNDLE_NAME: string = 'com.shenyaocn.harmony.ipcamera';

const LEGACY_RESOLUTIONS: string[] = ['640x480', '1280x720', '1920x1080'];
const BITRATES: string[] = ['1 Mbps', '2 Mbps', '4 Mbps'];
const CODECS: string[] = ['H.264', 'H.265'];
const FACING: ResourceStr[] = [$r('app.string.srv_rear'), $r('app.string.srv_front')];
const OSD_POSITIONS: ResourceStr[] = [$r('app.string.srv_tl'), $r('app.string.srv_tr'), $r('app.string.srv_bl'), $r('app.string.srv_br')];
const OSD_FONT_STYLES: ResourceStr[] = [$r('app.string.srv_normal'), $r('app.string.srv_bold'), $r('app.string.srv_italic'), $r('app.string.srv_bold_italic')];

// Continuous tasks belong to the ability, not a particular instance of this page.
// A new page must not start its task until the previous page has finished stopping it.
let audioTaskQueue: Promise<void> = Promise.resolve();
let screenTaskQueue: Promise<void> = Promise.resolve();

// A concrete adapter avoids method-bearing object literals in ArkTS component initializers.
class PageRecordingControls implements RecordingControls {
  micRunning: () => boolean;
  micGeneration: () => number;
  startMic: () => boolean;
  stopMic: () => void;
  startRecord: (path: string, opts: RecordingSettings) => boolean;
  stopRecord: () => boolean;
  constructor(mic: () => boolean, generation: () => number, startMic: () => boolean, stopMic: () => void,
    start: (path: string, opts: RecordingSettings) => boolean, stop: () => boolean) {
    this.micRunning = mic; this.micGeneration = generation; this.startMic = startMic; this.stopMic = stopMic;
    this.startRecord = start; this.stopRecord = stop;
  }
}

type ServicePanel = 'preview' | 'settings' | 'capture' | 'addresses' | 'share' | 'publish' | 'diagnostics';
type PreferenceGroup = 'root' | 'camera' | 'encoder' | 'audio' | 'overlay' | 'record' | 'storage' | 'network' | 'startup';
type ActionKind = 'normal' | 'emphasis' | 'danger';
type UsbStage = 'idle' | 'opening' | 'preview' | 'local' | 'publishing' | 'running' | 'lost';

const NO_VIEWERS: ViewerCounts = { rtsp: 0, mjpeg: 0, flv: 0, opus: 0 };

interface ServicePageParams {
  section?: string;
  coldAutoStart?: boolean;
}

interface Settings {
  resolution: number;
  bitrate: number;
  codec: number;
  facing: number;
  port: number;
  path: string;
  user: string;
  password: string;
  rtmpUrl: string;
  httpPort: number;
  motionTimeout: number;
  keyframeInterval: number;
}

function toSelectOptions(arr: ResourceStr[]): SelectOption[] {
  const out: SelectOption[] = [];
  arr.forEach((v: ResourceStr) => {
    const o: SelectOption = { value: v };
    out.push(o);
  });
  return out;
}

// Android uses a 5-digit numeric field with a port validator. 0 means invalid here.
function settingsPort(text: string): number {
  const v = text.trim();
  if (!/^[0-9]{1,5}$/.test(v)) return 0;
  const port = Number(v);
  return port >= 1 && port <= 65535 ? port : 0;
}

// Native OSD expects #RRGGBBAA. #RRGGBB is accepted as opaque. '' means invalid.
function osdColorValue(text: string): string {
  const v = text.trim();
  if (/^#[0-9A-Fa-f]{8}$/.test(v)) return v.toUpperCase();
  if (/^#[0-9A-Fa-f]{6}$/.test(v)) return `${v.toUpperCase()}FF`;
  return '';
}

function loadSettings(ctx: common.UIAbilityContext): Settings {
  const pref = preferences.getPreferencesSync(ctx, { name: 'ipcamSettings' });
  const s: Settings = {
    resolution: pref.getSync('resolution', 1) as number,
    bitrate: pref.getSync('bitrate', 1) as number,
    codec: pref.getSync('codec', 0) as number,
    facing: pref.getSync('facing', 0) as number,
    port: pref.getSync('port', 8554) as number,
    httpPort: pref.getSync('httpPort', 8081) as number,
    motionTimeout: Math.min(120, Math.max(10, pref.getSync('motionTimeout', 15) as number)),
    keyframeInterval: pref.getSync('keyframeInterval', 2) as number,
    path: pref.getSync('path', 'live') as string,
    user: pref.getSync('user', 'admin') as string,
    password: pref.getSync('password', 'admin') as string,
    rtmpUrl: pref.getSync('rtmpUrl', '') as string
  };
  if (s.resolution < 0 || s.resolution >= LEGACY_RESOLUTIONS.length) s.resolution = 1;
  if (s.bitrate < 0 || s.bitrate >= BITRATES.length) s.bitrate = 1;
  if (s.codec < 0 || s.codec >= CODECS.length) s.codec = 0;
  if (s.facing < 0 || s.facing >= FACING.length) s.facing = 0;
  return s;
}

@Entry
@Component
struct Index {
  @State running: boolean = false;
  @State patternRunning: boolean = false;
  @State captureRotation: number = -1;
  @State captureMirror: boolean = false;
  @State cameraRunning: boolean = false;
  @State lensPickerOpen: boolean = false;
  @State lensNotice: string = '';
  @State usbLenses: UsbLens[] = [];
  @State usbFound: string = '';
  @State usbSelected: boolean = false;
  @State usbStage: UsbStage = 'idle';
  @State usbKey: string = '';
  @State usbName: string = '';
  @State usbResult: string = '';
  @State usbIssue: string = '';
  @State usbWidth: number = 0;
  @State usbHeight: number = 0;
  @State usbFps: number = 0;
  @State usbRotation: number = 0;
  @State usbMirror: boolean = false;
  @State usbSizes: CameraResolution[] = [];
  private usbCatalog: UsbLenses = new UsbLenses();
  private usbPoll: number = -1;
  private foundTimer: number = -1;
  @State micRunning: boolean = false;
  @State rtmpState: RtmpPhase = 'idle';
  @State rtmpStatus: string = '';
  @State serviceNotice: string = '';
  private coldAutoPending: boolean = false;
  private rtmpPollTimerId: number = -1;
  @State recording: boolean = false;
  @State httpRunning: boolean = false;
  @State motionEnabled: boolean = false;
  @State motionRecording: boolean = false;
  @State httpPort: string = '8081';
  @State motionTimeout: string = '15';
  @State keyframeInterval: string = '2';
  @State clients: number = 0;
  @State viewerTotal: number = 0;
  @State logs: string[] = [];
  @State rtspUrl: string = '';
  @State resolutions: CameraResolution[] = [];
  @State cameraWidth: number = 1280;
  @State cameraHeight: number = 720;
  @State fpsInfo: CaptureFpsInfo = { ranges: [] };
  @State captureFpsRejected: boolean = false;
  private legacySize: string = '1280x720';
  private activeRtspConfig?: RtspStartConfig;
  @State devices: CameraDeviceOption[] = [];
  @State deviceId: string = '';
  @State encoders: EncoderOption[] = [];
  @State encoderName: string = '';
  @State avcProfile: number = -1;
  @State focusInfo: FocusInfo = { modes: [] };
  @State dualAvailable: boolean = false;
  @State dualLayout: number = 0;
  private activeDeviceId: string = '';
  private dualPlan?: DualCameraPlan;
  @State videoBitrate: string = '2000'; // kbit/s, zero uses automatic tuning.
  @State micRate: number = 48000;
  @State micChannels: number = 1;
  @State actualMicRate: number = 0;
  @State actualMicChannels: number = 0;
  private legacyIFrameMs: number = 2000;
  @State bitrateIdx: number = 1;
  @State codecIdx: number = 0;
  @State facingIdx: number = 0;
  @State port: string = '8554';
  @State streamPath: string = 'live';
  @State user: string = 'admin';
  @State password: string = 'admin';
  @State rtmpUrl: string = '';
  @State osdFont: OsdFontOptions = defaultOsdFont();
  @State osdEnabled: boolean = false;
  @State osdPositionIdx: number = 0;
  @State osdFontStyleIdx: number = 0;
  @State osdPadding: string = '1';
  @State osdColor: string = '#FFFFFFFF';
  private osdColorSaved: string = '#FFFFFFFF';  // last complete color sent to native
  @State osdShowTimestamp: boolean = true;
  @State osdShowDevName: boolean = true;
  @State osdShowBattery: boolean = true;
  @State osdShowGps: boolean = false;
  @State osdSpeedMph: boolean = false;
  @State osdCustomText: string = '';
  @State wmEnabled: boolean = false;
  @State wmPositionIdx: number = 0;
  @State wmPadding: string = '0';
  @State wmMaxArea: string = '10';
  @State osdSpeedUnitIdx: number = 0;
  @State segFourGb: boolean = true;
  @State segMinutes: string = '10';
  @State autoRtsp: boolean = false;
  @State autoRtmp: boolean = false;
  @State bootStatus: string = '';
  @State keepScreenOn: boolean = false;
  private probeActive: boolean = false;
  @State pageVisible: boolean = false;
  private ownedScreenWindow?: window.Window;
  @State camOnConnect: boolean = true;
  @State panel: ServicePanel = 'preview';
  @State settingsGroup: PreferenceGroup = 'root';
  @State overflowOpen: boolean = false;
  @State shareWeb: boolean = false;
  private enteredFromSettings: boolean = false;
  private exitConfirmed: boolean = false;
  @State cameraStarting: boolean = false;
  @State micStarting: boolean = false;
  @State httpUrl: string = '';
  private cameraGeneration: number = 0;
  private remoteSizeGeneration: number = 0;
  private remoteSizeTimerId: number = -1;
  private micGeneration: number = 0;
  private savedRtmpUrl: string = '';
  @State recordAudio: number = 1; // Silent / use an open mic / request mic for manual recording.
  @State recordVideo: number = 0;
  @State recordBitrateKbps: string = '4000';
  @State recordGopMs: string = '2000';
  @State allowLegacyVideoPassword: boolean = false;
  @State recordStarting: boolean = false;
  private recordTicket: number = 0;
  private recorder: RecordingOwnership = new RecordingOwnership(new PageRecordingControls(
    () => this.micRunning, () => this.micGeneration, () => this.startGrantedMic(++this.micGeneration),
    () => this.endMicSession(), (path: string, opts: RecordingSettings) => this.server.startRecord(path, opts),
    () => this.server.stopRecord()));
  private downloads: RecordingDownloads = new RecordingDownloads();
  @State copyDownloads: boolean = false;
  @State authorizingDownload: boolean = false;
  private copyGeneration: number = 0;
  private alertSnapshots: Set<string> = new Set();
  private copyPending: number = 0;
  private copyQueue: Promise<void> = Promise.resolve();
  private episodeStarted: boolean = false;
  private episodeGeneration: number = 0;
  private manualRecordTimerId: number = -1;
  private motionRecordGate: MotionRecordingGate = new MotionRecordingGate();
  private gpsGeneration: number = 0;
  private gpsPermissionPending: boolean = false;
  private keepAliveOn: boolean = false;
  private server: RtspServer = new RtspServer();
  private watermarkGeneration: number = 0;
  private gpsTimerId: number = -1;
  private batteryTimerId: number = -1;
  private publishIntent: number = 0;
  private stoppingPublisher: boolean = false;
  private publisher: RtmpRetryController = new RtmpRetryController({
    start: (url: string) => this.pageActive && this.pageVisible && this.running ?
      this.server.startRtmp(url) : Promise.resolve(false),
    stop: () => this.server.stopRtmp(),
    changed: (phase: RtmpPhase, retry: number, delayMs: number) => this.onPublisherChanged(phase, retry, delayMs)
  });
  private pageActive: boolean = false;
  private motionRecordPath: string = '';
  private motionTimerId: number = -1;
  private motionGeneration: number = 0;

  aboutToAppear(): void {
    this.pageActive = true;
    this.rtmpStatus = this.msg('srv_rtmp_idle');
    this.bootStatus = this.msg('srv_not_checked');
    const ctx = getContext(this) as common.UIAbilityContext;
    const s: Settings = loadSettings(ctx);
    this.legacySize = LEGACY_RESOLUTIONS[s.resolution];
    this.bitrateIdx = s.bitrate;
    this.codecIdx = s.codec;
    this.facingIdx = s.facing;
    const pref = preferences.getPreferencesSync(ctx, { name: 'ipcamSettings' });
    this.deviceId = pref.getSync(`cameraDevice_${this.facingIdx}`, '') as string;
    this.usbSelected = pref.getSync('cameraSource', 'builtin') === 'usb';
    const usbAngle = pref.getSync('usbRotation', 0) as number;
    this.usbRotation = [0, 90, 180, 270].includes(usbAngle) ? usbAngle : 0;
    this.usbMirror = pref.getSync('usbMirror', false) as boolean;
    const rotation = pref.getSync('captureRotation', -1) as number;
    this.captureRotation = [-1,0,90,180,270].includes(rotation) ? rotation : -1;
    this.captureMirror = pref.getSync('captureMirror', false) as boolean;
    const rate = pref.getSync('micRate', 48000) as number;
    this.micRate = [0, 8000, 12000, 16000, 22050, 24000, 32000, 44100, 48000].includes(rate) ? rate : 48000;
    this.micChannels = pref.getSync('micChannels', 1) === 2 ? 2 : 1;
    this.legacyIFrameMs = s.keyframeInterval * 1000;
    this.loadCodecSettings();
    this.loadPreferredSize();
    this.port = `${s.port}`;
    this.httpPort = `${s.httpPort}`;
    this.motionTimeout = `${s.motionTimeout}`;
    this.streamPath = s.path;
    this.user = s.user;
    this.password = s.password;
    this.rtmpUrl = s.rtmpUrl;
    this.savedRtmpUrl = s.rtmpUrl;
    const params = router.getParams() as ServicePageParams;
    this.enteredFromSettings = params?.section === 'settings';
    this.panel = this.enteredFromSettings ? 'settings' : 'preview';
    this.usbCatalog.start(ctx, (lenses: UsbLens[]) => this.onUsbLenses(lenses));
    this.recordVideo = pref.getSync('recordVideoMode', 0) as number;
    this.recordBitrateKbps = `${pref.getSync('recordBitrateKbps', '4000')}`;
    this.recordGopMs = `${pref.getSync('recordGopMs', '2000')}`;
    this.allowLegacyVideoPassword = pref.getSync('allowLegacyVideoPassword', false) as boolean;
    this.recordAudio = pref.getSync('recordAudioMode', 1) as number;
    this.coldAutoPending = params?.coldAutoStart === true;
    this.loadOsdSettings();
    this.updateCameraLabel();
    // Native chooses the direct or composited surface when the camera starts.
    this.applyOsd(false);
    this.refreshUrl();
    // Keep one registration across stop/start. A recorder's final close is posted asynchronously.
    if (!this.server.setArchiveCallback((path: string) => this.onArchiveClosed(ctx, path))) {
      this.appendLog(this.msg('srv_archive_events_failed'));
    }
    this.server.setStatusCallback((event: number, clients: number, detail: string) => {
      if (!this.pageActive) return;
      if (event === RtspEvent.CameraSizeChanged) {
        // A broadcast invalidates the snapshot; neither detail nor clients is session state.
        this.syncRemoteCameraSize();
        return;
      }
      let name: string = 'EVENT';
      if (event === RtspEvent.Connected) {
        name = 'CONNECT';
      } else if (event === RtspEvent.Disconnected) {
        name = 'DISCONNECT';
      } else if (event === RtspEvent.Playing) {
        name = 'PLAY';
      } else if (event === RtspEvent.Error) {
        name = 'ERROR';
      }
      this.clients = clients;
      if (event === RtspEvent.Connected || event === RtspEvent.Disconnected) this.refreshViewerCounts();
      if (event === RtspEvent.Connected && this.camOnConnect && this.running && !this.usbSelected && !this.lensPickerOpen &&
          !this.cameraRunning && !this.patternRunning) {
        // Android start_camera_on_connect: first client brings the camera up
        this.requestCameraStart();
      }
      if (event === RtspEvent.Error && detail.startsWith('rtmp:')) {
        this.publisher.nativeError(this.server.rtmpFailure(detail));
        return;
      }
      if (event === RtspEvent.Error && detail.startsWith('record:')) {
        this.syncRecordingState();
      }
      if (detail === 'MOTION detected' || detail === 'MOTION cleared') {
        // Status delivery is lossy; only the native-state timer controls recording.
        this.appendLog(detail);
      } else if (detail.startsWith('snapshot')) {
        if (detail.startsWith('snapshot saved ')) {
          const path = detail.substring('snapshot saved '.length);
          if (this.alertSnapshots.delete(path)) this.completeDelivery(path, ctx);
        }
        this.appendLog(detail);
      } else {
        this.appendLog(`${name} ${detail} (clients=${clients})`);
      }
    });
    this.appendLog(this.msg('srv_ready'));
  }

  reportProblem(message: string): void {
    this.serviceNotice = message;
    this.appendLog(message);
  }

  async coldAutoStart(): Promise<void> {
    const intent = this.publishIntent;
    const validTarget = canPublish(this.rtmpUrl.trim());
    if (this.autoRtsp || (this.autoRtmp && validTarget)) this.onStartServer();
    if (!this.autoRtmp || this.usbSelected) return;
    if (!validTarget) {
      this.reportProblem(this.msg('srv_auto_target'));
      return;
    }
    if (!this.running) { this.reportProblem(this.msg('srv_auto_service')); return; }
    if (this.codecIdx !== 0) { this.reportProblem(this.msg('srv_auto_avc')); return; }
    await this.requestCameraStart();
    if (!this.pageActive || intent !== this.publishIntent || !this.running) return;
    if (!this.cameraRunning) {
      this.reportProblem(this.msg('srv_auto_camera'));
      return;
    }
    this.onStartRtmp();
  }

  onPageShow(): void {
    this.pageActive = true;
    // Coming back to the page (foreground return, or back from Playback):
    // the system closes the camera device while the app is backgrounded
    // (privacy_service + camera_service CloseDevice), and nothing rebuilds
    // the capture session on the way in — without this restart the stream
    // and the preview stay frozen on the last frame.
    this.pageVisible = true;
    this.usbCatalog.refresh();
    if (this.usbPoll >= 0) this.pollUsb();
    if (this.running) this.refreshViewerCounts();
    const remoteChanged = this.syncRemoteCameraSize();
    this.startRemoteSizeTimer();
    if (!this.cameraRunning) this.refreshCameraSizesIfGranted();
    if (this.osdEnabled && this.osdShowGps) this.startGpsTimer(false);
    this.updateKeepScreenOn();
    const ctx = getContext(this) as common.UIAbilityContext;
    const pref = preferences.getPreferencesSync(ctx, { name: 'ipcamSettings' });
    const selected = pref.getSync('rtmpUrl', this.savedRtmpUrl) as string;
    if (selected !== this.savedRtmpUrl) {
      this.onStopRtmp();
      this.rtmpUrl = selected;
      this.savedRtmpUrl = selected;
    }
    this.syncRecordingState();
    if (this.coldAutoPending) {
      this.coldAutoPending = false;
      this.coldAutoStart();
    } else if (this.cameraRunning && !remoteChanged && !this.usbSelected) this.requestCameraStart(false, true);
  }

  openRtmpAddresses(): void {
    router.pushUrl({ url: 'pages/RtmpAddrs' }).catch(() => {
      this.appendLog(this.msg('srv_manage_failed'));
    });
  }

  onPageHide(): void {
    this.pageVisible = false;
    this.dismissLensPicker();
    this.clearUsbFound();
    if (this.usbStage === 'opening' || this.usbStage === 'preview' || this.usbStage === 'local') this.stopUsb();
    if (this.probeActive) {
      this.probeActive = false;
      this.server.stopCameraProbe();
    }
    if (this.cameraStarting) { this.cameraGeneration++; this.cameraStarting = false; }
    if (this.micStarting) { this.micGeneration++; this.micStarting = false; }
    if (this.recordStarting) this.releaseRecording();
    this.stopRemoteSizeTimer();
    if (this.rtmpState === 'waiting' || this.rtmpState === 'connecting') this.onStopRtmp();
    this.stopGpsTimer();  // No location polling while the page is hidden.
    this.updateKeepScreenOn();
  }

  updateKeepScreenOn(): void {
    const ctx = getContext(this) as common.UIAbilityContext;
    screenTaskQueue = screenTaskQueue.then(async () => {
      try {
        if (this.pageVisible && (this.keepScreenOn || this.probeActive)) {
          const win = await window.getLastWindow(ctx);
          if (!this.pageVisible || !(this.keepScreenOn || this.probeActive) || win.getWindowProperties().isKeepScreenOn) return;
          await win.setWindowKeepScreenOn(true);
          this.ownedScreenWindow = win;
        } else if (this.ownedScreenWindow) {
          // Restore only a flag enabled by this page, not a pre-existing window setting.
          await this.ownedScreenWindow.setWindowKeepScreenOn(false);
          this.ownedScreenWindow = undefined;
        }
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'setWindowKeepScreenOn failed');
      }
    });
  }

  aboutToDisappear(): void {
    this.pageActive = false;
    this.usbCatalog.stop();
    this.clearUsbFound();
    this.clearUsbTimer();
    // Retirement cancels unclaimed completions. Only an ordinary stop drains files to delivery.
    this.copyGeneration++;
    this.copyDownloads = false;
    this.downloads.disable();
    this.pageVisible = false;
    this.updateKeepScreenOn();
    this.watermarkGeneration++;
    this.stopGpsTimer();
    this.stopBatteryTimer();
    this.stopMotionMode('motion detection OFF (page closed)');
    this.stopRemoteSizeTimer();
    leaseBindings.stopAll();
    lanServiceAnnouncements(getContext(this)).stopAll();
    this.server.stopHttp();
    this.httpRunning = false;
    this.releaseRecording();
    this.recording = false;
    this.onStopRtmp();
    this.endMicSession();
    this.cameraGeneration++;
    this.cameraStarting = false;
    this.server.stopCamera();
    this.markLocalCameraBoundary();
    this.server.stopTestPattern();
    this.server.stop();
    this.server.clearArchiveCallback();
    this.alertSnapshots.clear();
    this.server.clearStatusCallback();
    this.stopManualRecordTimer();
  }

  saveSetting(key: string, value: preferences.ValueType): void {
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const pref = preferences.getPreferencesSync(ctx, { name: 'ipcamSettings' });
      pref.putSync(key, value);
      pref.flush();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'saveSetting failed');
    }
  }

  deviceIp(): string {
    try {
      const info: wifiManager.IpInfo = wifiManager.getIpInfo();
      const ip: number = info.ipAddress >>> 0;  // network-order (big-endian)
      if (ip !== 0) return `${(ip >>> 24) & 0xFF}.${(ip >>> 16) & 0xFF}.${(ip >>> 8) & 0xFF}.${ip & 0xFF}`;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'getIpInfo failed');
    }
    // Local Wi-Fi data only. A link-local scope belongs to this host and cannot be copied to a peer.
    try {
      const info = wifiManager.getIpv6Info();
      const address = [info.uniqueIpv6Address ?? '', info.globalIpv6Address, info.randomGlobalIpv6Address]
        .find((v: string) => !!v && v.includes(':') && /^[a-f0-9:]+$/i.test(v) && v !== '::' &&
          v !== '::1' && !/^fe[89ab]/i.test(v));
      if (address) return `[${address}]`;
    } catch (_) {}
    return '0.0.0.0';
  }

  refreshUrl(): void {
    const cfg: RtspStartConfig = this.activeRtspConfig ?? this.makeConfig();
    this.rtspUrl = `rtsp://${this.deviceIp()}:${cfg.port}/${cfg.path}`;
  }

  copyRtspAddress(withCredentials: boolean = false): void {
    const cfg: RtspStartConfig = this.activeRtspConfig ?? this.makeConfig();
    try {
      const auth = withCredentials && cfg.user ? `${encodeURIComponent(cfg.user)}:${encodeURIComponent(cfg.password)}@` : '';
      const address = `rtsp://${auth}${this.rtspUrl.substring(7)}`;
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, address);
      const property = data.getProperty(); property.shareOption = pasteboard.ShareOption.LOCALDEVICE;
      data.setProperty(property); pasteboard.getSystemPasteboard().setDataSync(data);
      this.getUIContext().getPromptAction().showToast({ message: this.msg(withCredentials ? 'srv_copied' : 'srv_copied_safe') });
    } catch (_) {
      this.appendLog(this.msg('srv_copy_url_failed'));
    }
  }

  timestamp(): string {
    const d: Date = new Date();
    const p = (n: number): string => (n < 10 ? '0' : '') + n;
    return `${p(d.getHours())}:${p(d.getMinutes())}:${p(d.getSeconds())}`;
  }

  msg(key: string, ...args: Array<string | number>): string {
    return getContext(this).resourceManager.getStringByNameSync(key, ...args);
  }

  appendLog(msg: string): void {
    this.logs = [`[${this.timestamp()}] ${msg}`, ...this.logs].slice(0, 200);
  }

  makeConfig(): RtspStartConfig {
    const cfg: RtspStartConfig = {
      port: settingsPort(this.port) || 8554,
      path: this.streamPath.trim() === '' ? 'live' : this.streamPath.trim(),
      user: this.user,
      password: this.password
    };
    return cfg;
  }

  async requestCapturePermission(permission: Permissions): Promise<boolean> {
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const manager = abilityAccessCtrl.createAtManager();
      if (manager.checkAccessTokenSync(ctx.applicationInfo.accessTokenId, permission) === 0) return true;
      const result = await manager.requestPermissionsFromUser(ctx, [permission]);
      if (result.authResults.length === 1 && result.authResults[0] === 0) return true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'capture permission request failed');
    }
    if (this.pageActive) {
      this.reportProblem(permission === 'ohos.permission.CAMERA' ? this.msg('srv_camera_perm') : this.msg('srv_mic_perm'));
    }
    return false;
  }

  async startKeepAlive(uiCtx: common.UIAbilityContext, generation: number): Promise<void> {
    if (this.keepAliveOn || generation !== this.micGeneration) return;
    try {
      await notificationManager.requestEnableNotification(uiCtx);
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(DOMAIN, TAG, 'notification auth: %{public}d %{public}s', e.code, e.message);
    }
    try {
      const info: wantAgent.WantAgentInfo = {
        wants: [{ bundleName: BUNDLE_NAME, abilityName: 'EntryAbility' }],
        operationType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      const agent = await wantAgent.getWantAgent(info);
      if (generation !== this.micGeneration || !this.micRunning) return;
      await backgroundTaskManager.startBackgroundRunning(uiCtx, backgroundTaskManager.BackgroundMode.AUDIO_RECORDING, agent);
      this.keepAliveOn = true;
      if (this.pageActive) this.appendLog('录音后台连续任务已启动');
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(DOMAIN, TAG, 'startBackgroundRunning: %{public}d %{public}s', e.code, e.message);
      if (this.pageActive) this.reportProblem(this.msg('srv_bg_error', e.code));
    }
  }

  async stopKeepAlive(uiCtx: common.UIAbilityContext): Promise<void> {
    if (!this.keepAliveOn) return;
    try {
      await backgroundTaskManager.stopBackgroundRunning(uiCtx);
      this.keepAliveOn = false;
      if (this.pageActive) this.appendLog('录音后台连续任务已停止');
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'stopBackgroundRunning failed');
    }
  }

  onStartServer(): void {
    const cfg = this.makeConfig();
    leaseBindings.stop('RTSP');
    const ok: boolean = this.server.start(cfg);
    this.activeRtspConfig = ok ? cfg : undefined;
    this.running = ok;
    this.refreshUrl();
    if (ok) {
      const port = this.server.boundV4Port(false);
      const authenticated = leaseCredentials(cfg.user, cfg.password) && port === cfg.port;
      leaseBindings.set('RTSP', port, authenticated, () => this.server.boundV4Port(false) === port);
      lanServiceAnnouncements(getContext(this)).rtsp.setBoundPort(cfg.port);
      this.serviceNotice = '';
      this.appendLog(this.msg('srv_rtsp_up', this.rtspUrl));
    } else this.reportProblem(this.msg('srv_start_failed'));
  }

  onStopServer(): void {
    this.dismissLensPicker();
    this.clearUsbTimer();
    this.usbStage = 'idle';
    this.usbKey = '';
    this.stopMotionMode('motion detection OFF (server stopped)');
    this.stopRemoteSizeTimer();
    leaseBindings.stopAll();
    lanServiceAnnouncements(getContext(this)).stopAll();
    this.server.stopHttp();
    this.httpRunning = false;
    const saved = this.releaseRecording();
    if (this.recording && !saved) this.reportProblem(this.msg('srv_record_interrupted'));
    this.recording = false;
    this.onStopRtmp();
    this.endMicSession();
    this.cameraGeneration++;
    this.cameraStarting = false;
    this.server.stopCamera();
    this.markLocalCameraBoundary();
    this.server.stopTestPattern();
    this.patternRunning = false;
    this.cameraRunning = false;
    this.activeDeviceId = '';
    this.refreshFps();
    this.micRunning = false;
    this.server.stop();
    // The writer has joined; native atomically claims paths so queued callbacks cannot deliver them twice.
    const ctx = getContext(this) as common.UIAbilityContext;
    this.server.takePendingArchives().forEach((path: string) => this.onArchiveClosed(ctx, path));
    this.alertSnapshots.clear();
    this.running = false;
    this.activeRtspConfig = undefined;
    this.refreshUrl();
    this.clients = 0;
    this.viewerTotal = 0;
    this.appendLog('server stopped');
    this.stopManualRecordTimer();
  }

  cameraChangeBusy(): boolean {
    return this.recordStarting || this.recording || this.motionRecording || this.rtmpState !== 'idle';
  }

  rejectBusyCameraChange(): boolean {
    if (!this.cameraChangeBusy()) return false;
    this.reportProblem(this.msg('srv_camera_busy'));
    return true;
  }

  clearUsbFound(): void {
    if (this.foundTimer >= 0) clearTimeout(this.foundTimer);
    this.foundTimer = -1;
    this.usbFound = '';
  }

  onUsbLenses(lenses: UsbLens[]): void {
    if (!this.pageActive) return;
    const added = lenses.find((v: UsbLens) => !this.usbLenses.some((old: UsbLens) => old.key === v.key));
    this.usbLenses = lenses;
    if (this.usbKey && !lenses.some((v: UsbLens) => v.key === this.usbKey)) {
      this.usbLost('disconnected');
      return;
    }
    if (!lenses.length) this.clearUsbFound();
    if (added && this.panel === 'preview' && !this.lensPickerOpen && this.usbStage !== 'opening') {
      this.clearUsbFound();
      this.usbFound = added.name;
      this.foundTimer = setTimeout(() => this.clearUsbFound(), 5500);
    }
  }

  openLensPicker(): void {
    if (this.cameraStarting || !this.pageVisible) return;
    this.clearUsbFound();
    this.lensNotice = '';
    this.lensPickerOpen = true;
    this.usbCatalog.refresh();
    this.devices = parseCameraDevices(this.server.cameraDevices());
  }

  dismissLensPicker(): void {
    if (!this.lensPickerOpen) return;
    this.cameraGeneration++;
    this.lensPickerOpen = false;
    this.cameraStarting = false;
    this.lensNotice = '';
  }

  // Keep the current producer live while requesting permission. A late grant
  // cannot reopen a dismissed sheet, an old attachment or a busy camera.
  prepareLensChange(proceed: () => void): void {
    if (!this.pageVisible || this.cameraStarting) return;
    if (this.recordStarting || this.rtmpState !== 'idle' || this.dualLayout || this.patternRunning) {
      this.lensNotice = this.msg(this.dualLayout ? 'lens_single_first' :
        this.patternRunning ? 'lens_pattern_first' : this.rtmpState !== 'idle' ? 'lens_stop_rtmp' : 'srv_camera_busy');
      return;
    }
    if (this.running) {
      const counts = this.refreshViewerCounts();
      if (counts.rtsp + counts.flv + counts.mjpeg > 0) {
        this.lensNotice = this.msg('lens_viewers_busy');
        return;
      }
    }
    if (!this.motionEnabled && !this.recording) { proceed(); return; }
    const generation = this.cameraGeneration;
    const motion = this.motionEnabled;
    this.getUIContext().showAlertDialog({
      title: motion ? $r('app.string.lens_motion_title') : $r('app.string.lens_record_title'),
      message: motion ? $r('app.string.lens_motion_stop') : $r('app.string.lens_record_stop'),
      primaryButton: { value: $r('app.string.srv_cancel'), action: () => {} },
      secondaryButton: { value: motion ? $r('app.string.srv_motion_stop') : $r('app.string.lens_save_stop'),
        action: () => {
          if (!this.pageVisible || generation !== this.cameraGeneration || !this.lensPickerOpen) return;
          if (motion) this.stopMotionMode(this.msg('srv_motion_stop'));
          else if (this.recording) {
            const saved = this.releaseRecording();
            this.recording = false;
            this.stopManualRecordTimer();
            if (!saved) { this.lensNotice = this.msg('srv_record_interrupted'); return; }
          }
          if (!this.cameraChangeBusy() && !this.motionEnabled) proceed();
        } }
    });
  }

  pickBuiltin(device: CameraDeviceOption): void {
    if (!this.usbSelected && device.front === (this.facingIdx === 1) &&
        (!device.id || device.id === (this.activeDeviceId || this.deviceId))) {
      this.dismissLensPicker();
      return;
    }
    this.prepareLensChange(() => {
      if (!this.usbSelected) {
        this.dismissLensPicker();
        if (device.id) this.selectDevice(device);
        else this.selectFacing(device.front ? 1 : 0);
        return;
      }
      const useBuiltin = () => {
        if (!this.lensPickerOpen || !this.pageVisible || this.cameraChangeBusy() || this.motionEnabled) return;
        this.dismissLensPicker();
        this.stopUsb();
        this.usbSelected = false;
        this.usbSizes = [];
        this.saveSetting('cameraSource', 'builtin');
        if (device.id) this.selectDevice(device);
        else this.selectFacing(device.front ? 1 : 0);
        this.updateCameraLabel();
        this.serviceNotice = '';
        this.openPanel('preview');
        if (this.running) this.requestCameraStart();
      };
      if (!this.running) { useBuiltin(); return; }
      this.getUIContext().showAlertDialog({ title: device.front ? $r('app.string.srv_front') : $r('app.string.srv_rear'),
        message: $r('app.string.lens_share_hint'),
        primaryButton: { value: $r('app.string.srv_cancel'), action: () => {} },
        secondaryButton: { value: $r('app.string.lens_share'), action: useBuiltin } });
    });
  }

  pickUsb(lens: UsbLens): void {
    if (this.usbKey === lens.key) { this.dismissLensPicker(); return; }
    this.prepareLensChange(() => this.requestUsbPreview(lens));
  }

  async requestUsbPreview(lens: UsbLens, size?: CameraResolution, angle: number = this.usbRotation,
    mirror: boolean = this.usbMirror): Promise<void> {
    if (!this.pageVisible || this.cameraStarting || !this.usbCatalog.current(lens.key)) return;
    const generation = ++this.cameraGeneration;
    this.lensNotice = '';
    this.cameraStarting = true;
    try {
      const allowed = lens.cameraId ? await this.requestCapturePermission('ohos.permission.CAMERA') :
        await this.usbCatalog.authorize(lens);
      if (generation !== this.cameraGeneration || !this.pageVisible || !this.pageActive) return;
      if (!allowed) { this.lensNotice = this.msg(lens.cameraId ? 'srv_camera_perm' : 'uvc_denied'); return; }
      if (!this.usbCatalog.current(lens.key)) { this.lensNotice = this.msg('usb_probe_changed'); return; }
      if (this.cameraChangeBusy() || this.motionEnabled || this.patternRunning) {
        this.lensNotice = this.msg('srv_camera_busy');
        return;
      }
      const start = (fd: number, raw: Uint8Array): boolean => {
        const sizes = parseCameraResolutions(lens.cameraId ? this.server.usbCameraResolutions(lens.cameraId) :
          this.server.usbLiveSizes(raw));
        if (!sizes.length) { this.lensNotice = this.msg('srv_no_sizes'); return false; }
        const pref = preferences.getPreferencesSync(getContext(this), { name: 'ipcamSettings' });
        const saved = (pref.getSync('usbResolution', '') as string).split('x');
        const preferred = sizes.find((s: CameraResolution) => s.width === Number(saved[0]) && s.height === Number(saved[1]));
        const mode = size ?? preferred ?? selectCameraResolution(sizes, lens.cameraId ? 1280 : 640, lens.cameraId ? 720 : 480);
        if (!mode || !sizes.some((s: CameraResolution) => s.width === mode.width && s.height === mode.height)) {
          this.lensNotice = this.msg('usb_probe_changed');
          return false;
        }
        if (this.running) {
          const clients = this.refreshViewerCounts();
          if (clients.rtsp + clients.flv + clients.mjpeg > 0) {
            this.lensNotice = this.msg('lens_viewers_busy');
            return false;
          }
        }
        if (this.cameraRunning || this.usbPoll >= 0) {
          this.clearUsbTimer();
          this.server.stopCamera();
          this.markLocalCameraBoundary();
          this.cameraRunning = false;
          this.activeDeviceId = '';
        }
        this.usbSelected = true;
        this.usbKey = '';
        this.usbStage = 'idle';
        this.saveSetting('cameraSource', 'usb');
        this.server.setOsdDeviceName(lens.name);
        if (!this.server.startUsbLive(fd, raw, lens.cameraId, mode.width, mode.height, angle, mirror)) return false;
        this.usbKey = lens.key;
        this.usbName = lens.name;
        this.usbSizes = sizes;
        this.usbRotation = angle;
        this.usbMirror = mirror;
        this.usbStage = 'opening';
        this.usbFps = 0;
        this.usbResult = '';
        this.serviceNotice = '';
        this.clearUsbFound();
        this.lensPickerOpen = false;
        this.openPanel('preview');
        this.usbPoll = setInterval(() => this.pollUsb(), 350);
        return true;
      };
      const started = lens.cameraId ? start(-1, new Uint8Array(0)) : this.usbCatalog.open(lens, start);
      if (!started && !this.lensNotice) this.lensNotice = this.msg('uvc_open_failed');
    } catch (_) {
      if (generation === this.cameraGeneration) this.lensNotice = this.msg('uvc_open_failed');
    } finally {
      if (generation === this.cameraGeneration && this.usbStage !== 'opening') {
        this.cameraStarting = false;
        if (!this.lensPickerOpen && this.lensNotice) this.reportProblem(this.lensNotice);
      }
    }
  }

  pollUsb(): void {
    if (this.usbPoll < 0 || !this.pageActive) return;
    const state = this.server.usbLiveStatus();
    if (state.phase === 'failed' || state.phase === 'idle') {
      this.usbLost(state.error || 'disconnected');
      return;
    }
    if (state.phase === 'starting') return;
    this.usbWidth = state.width;
    this.usbHeight = state.height;
    this.usbFps = state.fps;
    if (this.usbStage === 'opening' && state.phase === 'preview') {
      this.cameraStarting = false;
      this.usbStage = 'preview';
    } else if (this.usbStage === 'publishing' && state.phase === 'running') {
      this.cameraStarting = false;
      this.cameraRunning = true;
      this.usbStage = 'running';
      this.appendLog(`${this.usbName} · H.264 · ${state.encodedWidth}×${state.encodedHeight}`);
    }
  }

  acceptUsb(): void {
    if (this.usbStage !== 'preview' && this.usbStage !== 'local') return;
    if (!this.pageVisible || !this.usbCatalog.current(this.usbKey)) { this.usbLost('disconnected'); return; }
    if (this.running) {
      if (!this.server.publishUsbLive()) { this.usbLost('publish'); return; }
      this.cameraStarting = true;
      this.usbStage = 'publishing';
    } else {
      this.usbStage = 'local';
    }
    this.saveSetting('usbResolution', `${this.usbWidth}x${this.usbHeight}`);
    this.saveSetting('usbRotation', this.usbRotation);
    this.saveSetting('usbMirror', this.usbMirror);
  }

  clearUsbTimer(): void {
    if (this.usbPoll >= 0) clearInterval(this.usbPoll);
    this.usbPoll = -1;
  }

  stopUsb(): void {
    this.cameraGeneration++;
    this.clearUsbTimer();
    this.server.stopCamera();
    this.markLocalCameraBoundary();
    this.usbStage = 'idle';
    this.usbKey = '';
    this.cameraStarting = false;
    this.cameraRunning = false;
    this.activeDeviceId = '';
  }

  usbLost(reason: string): void {
    if (this.usbPoll < 0) return;
    this.clearUsbTimer();
    this.onStopRtmp();
    const writing = this.recording || this.motionRecording;
    const saved = this.releaseRecording();
    this.recording = false;
    this.motionRecording = false;
    this.motionRecordPath = '';
    this.stopManualRecordTimer();
    this.stopMotionMode(this.msg('srv_motion_stop'));
    this.stopUsb();
    this.lensPickerOpen = false;
    this.usbStage = 'lost';
    this.usbIssue = this.msg(reason.includes('disconnected') || reason.includes('(19)') ? 'lens_lost' : 'lens_stalled');
    this.usbResult = writing ? this.msg(saved ? 'lens_saved' : 'srv_record_interrupted') : '';
    this.serviceNotice = '';
    this.openPanel('preview');
    this.appendLog(`USB · ${reason}`);
  }

  editUsb(size: CameraResolution, rotation: number, mirror: boolean): void {
    const current = this.usbLenses.find((l: UsbLens) => l.key === this.usbKey);
    if (!current || this.cameraStarting || this.rejectBusyCameraChange()) return;
    if (this.motionEnabled) { this.reportProblem(this.msg('srv_camera_busy')); return; }
    if (size.width === this.usbWidth && size.height === this.usbHeight &&
      rotation === this.usbRotation && mirror === this.usbMirror) return;
    this.requestUsbPreview(current, size, rotation, mirror);
  }

  usbSizeLabels(): string[] {
    return this.usbSizes.map((s: CameraResolution) => `${s.width} × ${s.height}`);
  }

  usbSizeIndex(): number {
    return Math.max(0, this.usbSizes.findIndex((s: CameraResolution) =>
      s.width === this.usbWidth && s.height === this.usbHeight));
  }

  usbInfo(): string {
    const fps = this.usbFps > 0 ? ` · ${this.usbFps.toFixed(1)} fps` : '';
    return `${this.usbWidth} × ${this.usbHeight}${fps}`;
  }

  refreshLenses(): void {
    this.usbCatalog.refresh();
    this.lensNotice = this.usbLenses.length ? '' : this.msg('lens_no_usb');
  }

  // Per-keystroke field validation: show a notice while invalid, clear it once fixed. No log spam.
  fieldNotice(valid: boolean, key: string): void {
    const message = this.msg(key);
    if (!valid) this.serviceNotice = message;
    else if (this.serviceNotice === message) this.serviceNotice = '';
  }

  // While running, defer both the edit and persistence until permission is resolved.
  changeCameraSelection(apply: () => void, save: () => void): void {
    if (this.cameraRunning) {
      this.requestCameraStart(false, false, apply, save);
      return;
    }
    apply();
    save();
    this.updateCameraLabel();
    this.refreshCameraSizesIfGranted();
  }

  selectCodec(idx: number): void {
    if (idx === this.codecIdx || this.cameraStarting || this.rejectBusyCameraChange()) return;
    this.changeCameraSelection(() => {
      this.codecIdx = idx;
      this.loadCodecSettings();
    }, () => this.saveSetting('codec', idx));
  }

  async requestCameraStart(armMotion: boolean = false, resume: boolean = false,
    apply?: () => void, save?: () => void): Promise<void> {
    if (this.usbSelected) {
      if (!resume && !this.cameraStarting && this.pageVisible) this.openLensPicker();
      return;
    }
    if (!this.running || !this.pageActive || !this.pageVisible || this.cameraStarting) return;
    if (this.cameraChangeBusy() || this.motionEnabled) {
      if (!resume) this.reportProblem(this.msg('srv_camera_busy'));
      return;
    }
    this.cameraStarting = true;
    const generation = ++this.cameraGeneration;
    const granted = await this.requestCapturePermission('ohos.permission.CAMERA');
    if (generation !== this.cameraGeneration) return;
    this.cameraStarting = false;
    if (!granted) {
      if (this.cameraRunning) this.onStopCamera();
      return;
    }
    // A foreground repair is not a user request to start a failed remote session.
    if (resume && this.syncRemoteCameraSize()) return;
    if (this.cameraChangeBusy() || this.motionEnabled) return;
    const desiredLayout = this.cameraRunning ? this.dualLayout : 0;
    const oldFacing = this.facingIdx, oldId = this.deviceId, oldCodec = this.codecIdx;
    const oldWidth = this.cameraWidth, oldHeight = this.cameraHeight, oldSizes = this.resolutions;
    if (apply) apply();
    const supported = this.refreshCameraSizes();
    if (supported && !resume) this.markLocalCameraBoundary();
    if (!supported || !this.startCameraNow()) {
      this.facingIdx = oldFacing;
      this.deviceId = oldId;
      this.cameraWidth = oldWidth;
      this.cameraHeight = oldHeight;
      this.resolutions = oldSizes;
      if (this.codecIdx !== oldCodec) {
        this.codecIdx = oldCodec;
        this.loadCodecSettings();
      }
      // A rejected change leaves the previous producer running without advancing
      // the remote generation. A failed encoder start may have stopped it.
      if (supported) this.syncRemoteCameraSize(true);
      if (!supported) this.reportProblem(this.msg('srv_no_sizes'));
      else if (!this.cameraRunning && !this.patternRunning) this.reportProblem(this.msg('srv_camera_failed'));
      else if (!resume) this.reportProblem(this.msg('srv_camera_busy'));
      return;
    }
    this.cameraRunning = true;
    this.patternRunning = false;
    if (save) save();
    if (!this.activeDeviceId) this.updateCameraLabel();
    this.refreshFps();
    const pref = preferences.getPreferencesSync(getContext(this), { name: 'ipcamSettings' });
    const layout = pref.getSync(`dualLayout_${this.activeDeviceId}`, desiredLayout) as number;
    if (this.dualAvailable && Number.isInteger(layout) && layout >= 1 && layout <= 3) this.setDualLayout(layout);
    if (this.cameraRunning) this.restoreCaptureControls(pref);
    this.appendLog(this.cameraRunning
      ? `相机 · ${CODECS[this.codecIdx]} · ${this.cameraWidth}×${this.cameraHeight}`
      : this.msg('srv_camera_failed'));
    if (armMotion && this.cameraRunning && !this.motionEnabled) this.onToggleMotion();
  }

  // Local actions do not advance the native generation. Consume earlier remote changes
  // without applying them over the user's local start/stop when a queued broadcast arrives.
  markLocalCameraBoundary(): void {
    const state = this.server.cameraRemoteSizeState();
    if (state) this.remoteSizeGeneration = Math.max(this.remoteSizeGeneration, state.generation);
  }

  syncRemoteCameraSize(force: boolean = false): boolean {
    if (!this.pageActive || !this.running || this.cameraStarting || this.usbSelected) return false;
    const state = this.server.cameraRemoteSizeState();
    if (!state || state.generation < this.remoteSizeGeneration ||
      (!force && state.generation === this.remoteSizeGeneration)) return false;
    this.remoteSizeGeneration = state.generation;
    this.cameraRunning = state.running;
    this.patternRunning = state.pattern === true;
    const previousDevice = this.activeDeviceId;
    if (state.running) {
      if (state.front !== undefined && state.deviceId !== undefined &&
          (state.front !== (this.facingIdx === 1) || state.deviceId !== this.activeDeviceId)) {
        this.facingIdx = state.front ? 1 : 0;
        this.deviceId = state.deviceId;
        this.activeDeviceId = state.deviceId;
        this.updateCameraLabel();
        this.devices = parseCameraDevices(this.server.cameraDevices());
        this.resolutions = parseCameraResolutions(this.server.cameraResolutions(state.front, state.deviceId));
      }
      this.cameraWidth = state.width;
      this.cameraHeight = state.height;
      // Use capture pixels, not OSD/encoded dimensions. The picker needs a matching entry
      // even if this page's last enumeration was empty. Do not change the saved preference.
      if (!this.resolutions.some((s: CameraResolution) => s.width === state.width && s.height === state.height)) {
        const actual: CameraResolution = { width: state.width, height: state.height };
        this.resolutions = this.resolutions.concat([actual]);
      }
    } else {
      this.activeDeviceId = '';
      if (this.motionEnabled) this.stopMotionMode('相机未运行，移动侦测已停止');
    }
    // 0x0 means stopped, not a valid selection for the next local start.
    this.refreshFps();
    if (state.running && this.activeDeviceId !== previousDevice) {
      this.restoreCaptureControls(preferences.getPreferencesSync(getContext(this), { name: 'ipcamSettings' }));
    }
    return true;
  }

  startRemoteSizeTimer(): void {
    if (this.remoteSizeTimerId >= 0 || !this.httpRunning || !this.pageVisible) return;
    this.remoteSizeTimerId = setInterval(() => {
      if (this.httpRunning && this.pageVisible) {
        this.syncRemoteCameraSize();
        this.refreshViewerCounts();
      }
    }, 1000);
  }

  stopRemoteSizeTimer(): void {
    if (this.remoteSizeTimerId < 0) return;
    clearInterval(this.remoteSizeTimerId);
    this.remoteSizeTimerId = -1;
  }

  loadPreferredSize(): void {
    const ctx = getContext(this) as common.UIAbilityContext;
    const pref = preferences.getPreferencesSync(ctx, { name: 'ipcamSettings' });
    const size = (pref.getSync(this.sizePreference(), this.legacySize) as string).split('x');
    this.cameraWidth = parseInt(size[0]) || 1280;
    this.cameraHeight = parseInt(size[1]) || 720;
  }

  refreshCameraSizesIfGranted(): void {
    if (this.usbSelected) return;
    if (this.cameraRunning) return; // Keep the active capture selection when opening settings.
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      if (abilityAccessCtrl.createAtManager().checkAccessTokenSync(ctx.applicationInfo.accessTokenId,
        'ohos.permission.CAMERA') === 0) {
        this.refreshCameraSizes();
      } else {
        this.resolutions = [];
      }
    } catch (_) {
      this.resolutions = [];
    }
  }

  refreshCameraSizes(): boolean {
    this.devices = parseCameraDevices(this.server.cameraDevices());
    this.resolutions = parseCameraResolutions(this.server.cameraResolutions(this.facingIdx === 1, this.deviceId));
    const size = selectCameraResolution(this.resolutions, this.cameraWidth, this.cameraHeight);
    if (!size) return false;
    this.cameraWidth = size.width;
    this.cameraHeight = size.height;
    return true;
  }

  selectResolution(size: CameraResolution): void {
    if (this.dualLayout !== 0 || this.cameraStarting || this.rejectBusyCameraChange()) return;
    if (!this.resolutions.some((v: CameraResolution) => v.width === size.width && v.height === size.height)) return;
    this.changeCameraSelection(() => {
      this.cameraWidth = size.width;
      this.cameraHeight = size.height;
    }, () => this.saveSetting(this.sizePreference(), `${size.width}x${size.height}`));
  }

  selectFacing(idx: number): void {
    if (this.facingIdx === idx || this.dualLayout !== 0 || this.cameraStarting || this.rejectBusyCameraChange()) return;
    this.changeCameraSelection(() => {
      this.facingIdx = idx;
      const pref = preferences.getPreferencesSync(getContext(this), { name: 'ipcamSettings' });
      this.deviceId = pref.getSync(`cameraDevice_${idx}`, '') as string;
      this.loadPreferredSize();
    }, () => this.saveSetting('facing', idx));
  }

  sizePreference(): string {
    return this.deviceId ? `cameraSize_id_${this.deviceId}` : `cameraSize_${this.facingIdx}`;
  }

  updateCameraLabel(): void {
    this.server.setOsdDeviceName(this.deviceId || this.msg(this.facingIdx === 1 ? 'srv_front' : 'srv_rear'));
  }

  selectDevice(device: CameraDeviceOption): void {
    if (this.cameraStarting || this.dualLayout !== 0 || this.rejectBusyCameraChange() || (device.id !== '' &&
        !this.devices.some((d: CameraDeviceOption) => d.id === device.id && d.front === device.front))) return;
    this.changeCameraSelection(() => {
      if (device.id) this.facingIdx = device.front ? 1 : 0;
      this.deviceId = device.id;
      this.loadPreferredSize();
    }, () => {
      this.saveSetting('facing', this.facingIdx);
      this.saveSetting(`cameraDevice_${this.facingIdx}`, device.id);
    });
  }

  videoMime(): string { return this.codecIdx === 1 ? 'video/hevc' : 'video/avc'; }

  loadCodecSettings(): void {
    const mime = this.videoMime();
    const pref = preferences.getPreferencesSync(getContext(this), { name: 'ipcamSettings' });
    const tuning = parseCodecTuning(pref.getSync(codecTuningKey(mime), '') as string,
      (1 << this.bitrateIdx) * 1000000, this.legacyIFrameMs);
    this.videoBitrate = `${tuning.bitrate / 1000}`;
    this.keyframeInterval = `${tuning.iFrameMs / 1000}`;
    this.encoders = parseEncoderOptions(this.server.encoderOptions(mime));
    const savedEncoder = pref.getSync(`encoder_${mime}`, '') as string;
    const encoder = this.encoders.find((e: EncoderOption) => e.name === savedEncoder);
    this.encoderName = encoder?.name ?? '';
    const profile = pref.getSync('avcProfile', -1) as number;
    this.avcProfile = mime === 'video/avc' && encoder && encoder.profiles.includes(profile) ? profile : -1;
  }

  selectEncoder(v: EncoderOption): void {
    if (this.cameraRunning || this.cameraStarting || (v.name && !this.encoders.some((e: EncoderOption) => e.name === v.name))) return;
    this.encoderName = v.name; this.saveSetting(`encoder_${this.videoMime()}`, v.name);
    this.avcProfile = -1;
    if (this.codecIdx === 0) this.saveSetting('avcProfile', -1);
  }

  selectProfile(profile: number): void {
    const encoder = this.encoders.find((e: EncoderOption) => e.name === this.encoderName);
    if (this.cameraRunning || this.cameraStarting || this.codecIdx !== 0 || !encoder ||
        (profile !== -1 && !encoder.profiles.includes(profile))) return;
    this.avcProfile = profile; this.saveSetting('avcProfile', profile);
  }

  tuning(): CodecTuning {
    const tuning: CodecTuning = { bitrate: Number(this.videoBitrate) * 1000,
      iFrameMs: Number(this.keyframeInterval) * 1000 };
    return parseCodecTuning(JSON.stringify(tuning), (1 << this.bitrateIdx) * 1000000, this.legacyIFrameMs);
  }

  saveTuning(): void { this.saveSetting(codecTuningKey(this.videoMime()), JSON.stringify(this.tuning())); }

  setFocusMode(mode: number): void {
    if (!this.cameraRunning || this.cameraStarting || !this.focusInfo.modes.includes(mode)) return;
    const applied = this.server.cameraSetFocusMode(mode);
    this.focusInfo = parseFocusInfo(this.server.cameraFocusInfo());
    if (!applied) this.reportProblem(this.msg('srv_focus_failed'));
    else if (this.activeDeviceId && this.focusInfo.active === mode) this.saveSetting(`focus_${this.activeDeviceId}`, mode);
  }

  focusCenter(): void {
    if (this.cameraRunning && !this.cameraStarting && !this.server.cameraFocusAt(0.5, 0.5)) {
      this.reportProblem(this.msg('srv_focus_failed'));
    }
    if (this.cameraRunning) this.focusInfo = parseFocusInfo(this.server.cameraFocusInfo());
  }

  refreshFps(): void {
    this.captureFpsRejected = false;
    this.dualLayout = this.cameraRunning ? this.server.dualLayout() : 0;
    this.dualPlan = this.cameraRunning ? queryDualCamera(getContext(this), this.facingIdx === 1,
      this.cameraWidth, this.cameraHeight) : undefined;
    this.dualAvailable = !!this.dualPlan && this.dualPlan.primaryId === this.activeDeviceId;
    this.focusInfo = this.cameraRunning ? parseFocusInfo(this.server.cameraFocusInfo()) : { modes: [] };
    this.fpsInfo = this.cameraRunning ? parseCaptureFps(this.server.cameraCaptureFps()) : { ranges: [] };
  }

  restoreCaptureControls(pref: preferences.Preferences): void {
    if (!this.activeDeviceId) return;
    const focus = pref.getSync(`focus_${this.activeDeviceId}`, -1) as number;
    if (this.focusInfo.active !== focus && this.focusInfo.modes.includes(focus)) this.setFocusMode(focus);
    const saved = pref.getSync(this.fpsPreference(), '') as string;
    const range = this.fpsInfo.ranges.find((r: CaptureFpsRange) => `${r.min}-${r.max}` === saved);
    if (range && (this.fpsInfo.active?.min !== range.min || this.fpsInfo.active?.max !== range.max)) {
      this.selectCaptureFps(range, true);
    }
  }

  fpsPreference(): string { return `fps_${this.activeDeviceId}_${this.cameraWidth}x${this.cameraHeight}`; }

  selectCaptureFps(range: CaptureFpsRange, restoring: boolean = false): void {
    this.captureFpsRejected = false;
    if (!this.cameraRunning || this.cameraStarting) return;
    this.fpsInfo = parseCaptureFps(this.server.cameraCaptureFps());
    if (!this.fpsInfo.ranges.some((v: CaptureFpsRange) => v.min === range.min && v.max === range.max)) return;
    const applied = this.server.cameraSetCaptureFps(range.min, range.max);
    this.fpsInfo = parseCaptureFps(this.server.cameraCaptureFps());
    if (!applied) {
      this.captureFpsRejected = !restoring;
      this.appendLog(this.msg('srv_fps_failed'));
    } else if (!restoring && this.activeDeviceId && this.fpsInfo.active?.min === range.min && this.fpsInfo.active?.max === range.max) {
      this.saveSetting(this.fpsPreference(), `${range.min}-${range.max}`);
    }
  }

  setDualLayout(layout: number): void {
    if (!this.cameraRunning || this.cameraStarting || layout === this.dualLayout ||
        (layout !== 0 && !this.dualAvailable)) return;
    const status = this.server.setDualLayout(layout, this.dualPlan);
    if (status === 3) {
      this.cameraRunning = false;
      this.stopMotionMode(this.msg('srv_camera_lost'));
    }
    this.refreshFps();
    if (status === 0 && this.dualLayout === layout && this.activeDeviceId) this.saveSetting(`dualLayout_${this.activeDeviceId}`, layout);
    if (status !== 0) this.reportProblem(this.msg(status === 3 ? 'srv_camera_lost' :
      status === 2 ? 'srv_dual_restored' : 'srv_dual_busy'));
  }

  startCameraNow(): boolean {
    const tuning = this.tuning();
    const selected = this.encoders.find((e: EncoderOption) => e.name === this.encoderName);
    const bitrate = resolveCameraBitrate(tuning, this.cameraWidth, this.cameraHeight, selected, this.videoMime());
    const device = this.devices.find((d: CameraDeviceOption) => d.front === (this.facingIdx === 1));
    const id = this.deviceId || device?.id || '';
    const ok = this.server.startCamera(this.cameraWidth, this.cameraHeight, bitrate, this.videoMime(),
      this.facingIdx === 1, tuning.iFrameMs, id, this.encoderName, this.avcProfile, this.captureRotation, this.captureMirror);
    if (ok) this.activeDeviceId = id;
    if (ok && id) this.server.setOsdDeviceName(id);
    return ok;
  }

  onStopCamera(): void {
    if (this.rejectBusyCameraChange()) return;
    if (this.usbSelected) {
      this.stopMotionMode('motion detection OFF (USB stopped)');
      this.stopUsb();
      return;
    }
    this.cameraGeneration++;
    this.cameraStarting = false;
    this.stopMotionMode('motion detection OFF (camera stopped)');
    this.server.stopCamera();
    this.markLocalCameraBoundary();
    this.cameraRunning = false;
    this.activeDeviceId = '';
    this.refreshFps();
    this.appendLog('camera stopped');
  }

  async onStartMic(): Promise<void> {
    if (!this.running) {
      this.appendLog('start the server first');
      return;
    }
    if (this.micStarting || this.micRunning || !this.pageActive || !this.pageVisible) return;
    this.micStarting = true;
    const generation = ++this.micGeneration;
    const granted = await this.requestCapturePermission('ohos.permission.MICROPHONE');
    if (generation !== this.micGeneration) return;
    this.micStarting = false;
    if (!granted || !this.running || !this.pageVisible || !this.pageActive) return;
    this.startGrantedMic(generation);
  }

  startGrantedMic(generation: number): boolean {
    this.micRunning = this.server.startMic(this.micRate, this.micChannels);
    const fmt = this.server.micFormat();
    this.actualMicRate = fmt.sampleRate;
    this.actualMicChannels = fmt.channels;
    this.appendLog(this.micRunning ? this.msg('srv_mic_format', fmt.sampleRate, fmt.channels) : this.msg('srv_mic_failed'));
    if (this.micRunning) {
      const ctx = getContext(this) as common.UIAbilityContext;
      audioTaskQueue = audioTaskQueue.then(() => this.startKeepAlive(ctx, generation));
    }
    return this.micRunning;
  }

  endMicSession(): void {
    this.micGeneration++;
    this.micStarting = false;
    this.server.stopMic();
    this.actualMicRate = 0;
    this.actualMicChannels = 0;
    this.micRunning = false;
    const ctx = getContext(this) as common.UIAbilityContext;
    audioTaskQueue = audioTaskQueue.then(() => this.stopKeepAlive(ctx));
  }

  onStopMic(): void {
    this.endMicSession();
    this.appendLog(this.msg('srv_mic_stopped'));
  }

  onPublisherChanged(phase: RtmpPhase, retry: number, delayMs: number): void {
    if (this.rtmpPollTimerId >= 0) {
      clearInterval(this.rtmpPollTimerId);
      this.rtmpPollTimerId = -1;
    }
    if (!this.pageActive) return;
    this.rtmpState = phase;
    if ((phase === 'waiting' || phase === 'connecting') && (!this.pageVisible || !this.running)) {
      this.onStopRtmp();
      return;
    }
    if (phase === 'publishing') {
      this.rtmpStatus = this.msg('srv_publishing');
      this.rtmpPollTimerId = setInterval(() => {
        if (this.rtmpState !== 'publishing' || !this.pageActive) return;
        const error = this.server.rtmpFailure();
        if (error !== '') this.publisher.nativeError(error);
      }, 1000);
    } else if (phase === 'waiting') {
      this.rtmpStatus = this.msg('srv_rtmp_wait', Math.ceil(delayMs / 1000), retry);
    } else if (phase === 'connecting') {
      this.rtmpStatus = retry > 0 ? this.msg('srv_rtmp_retry', retry) : this.msg('srv_connecting');
    } else {
      this.rtmpStatus = this.stoppingPublisher ? this.msg('srv_rtmp_stopped') :
        this.msg(this.rtmpUrl.trim().startsWith('rtmps://') ? 'srv_tls_failed' : 'srv_rtmp_exhausted');
    }
    this.appendLog(`RTMP：${this.rtmpStatus}`);
  }

  videoSourceReady(): boolean {
    return !this.cameraStarting && (this.cameraRunning || this.patternRunning);
  }

  onStartRtmp(): void {
    if (!this.pageActive || !this.pageVisible) return;
    if (!this.running) { this.reportProblem(this.msg('srv_publish_requires_service')); return; }
    if (!this.videoSourceReady()) { this.reportProblem(this.msg('srv_video_required')); return; }
    const url = this.rtmpUrl.trim();
    if (!canPublish(url)) { this.reportProblem(this.msg('srv_bad_target')); return; }
    this.serviceNotice = '';
    this.publishIntent++;
    this.saveSetting('rtmpUrl', url);
    this.savedRtmpUrl = url;
    this.publisher.start(url);
  }

  onStopRtmp(): void {
    this.publishIntent++;
    this.stoppingPublisher = true;
    try { this.publisher.stop(); } finally { this.stoppingPublisher = false; }
  }

  stopManualRecordTimer(): void {
    if (this.manualRecordTimerId < 0) return;
    clearInterval(this.manualRecordTimerId);
    this.manualRecordTimerId = -1;
  }

  syncRecordingState(): void {
    if ((!this.recording && !this.motionRecording) || this.server.isRecording()) return;
    if (this.usbStage === 'running' && this.server.usbLiveStatus().phase === 'failed') {
      this.pollUsb();
      return;
    }
    // A delayed failure event from a previous file must never stop a newer writer.
    this.releaseRecording();
    this.motionRecording = false;
    this.motionRecordPath = '';
    this.recording = false;
    this.stopManualRecordTimer();
    this.reportProblem(this.msg('srv_record_interrupted'));
  }

  releaseRecording(): boolean {
    const ticket = this.recordTicket;
    this.recordTicket = 0;
    this.recordStarting = false;
    return this.recorder.stop(ticket);
  }

  recordingOptions(audio: boolean): RecordingSettings {
    const options: RecordingSettings = { includeAudio: audio, fourGbLimit: this.segFourGb,
      segmentMinutes: Number(this.segMinutes) };
    if (this.recordVideo === 1 || this.recordVideo === 2) {
      options.videoMime = this.recordVideo === 1 ? 'video/avc' : 'video/hevc';
      options.videoBitrate = Number(this.recordBitrateKbps) * 1000;
      options.gopMs = Number(this.recordGopMs);
    }
    return options;
  }

  validRecordingVideo(): boolean {
    if (this.recordVideo === 0) return true;
    const kbps = Number(this.recordBitrateKbps);
    const gopMs = Number(this.recordGopMs);
    if ((this.recordVideo === 1 || this.recordVideo === 2) && Number.isSafeInteger(kbps) &&
        kbps >= 250 && kbps <= 20000 && Number.isSafeInteger(gopMs) && gopMs >= 500 && gopMs <= 10000) return true;
    this.reportProblem(this.msg('srv_rec_invalid'));
    return false;
  }

  async onToggleRecord(): Promise<void> {
    if (this.recordStarting) { this.releaseRecording(); return; }
    if (this.recording) {
      this.syncRecordingState();
      if (!this.recording) return;
      const saved = this.releaseRecording();
      this.stopManualRecordTimer();
      this.recording = false;
      if (saved) this.appendLog(this.msg('srv_record_done'));
      else this.reportProblem(this.msg('srv_record_interrupted'));
      return;
    }
    if (!this.running || this.motionEnabled || !this.pageActive || !this.pageVisible || this.micStarting || !this.validRecordingVideo()) return;
    if (!this.videoSourceReady()) { this.reportProblem(this.msg('srv_video_required')); return; }
    const ticket = this.recorder.reserve();
    if (!ticket) return;
    this.recordTicket = ticket;
    this.recordStarting = true;
    const audio = this.recordAudio === 2 || (this.recordAudio === 1 && this.micRunning);
    try {
      if (audio && !this.micRunning && !(await this.requestCapturePermission('ohos.permission.MICROPHONE'))) return;
      if (this.recordTicket !== ticket || !this.running || !this.pageActive || !this.pageVisible || this.motionEnabled) return;
      if (!this.videoSourceReady()) { this.reportProblem(this.msg('srv_video_required')); return; }
      const ctx = getContext(this) as common.UIAbilityContext;
      this.recording = this.recorder.start(ticket, `${ctx.filesDir}/ipc_${this.motionTimestamp()}.mp4`, this.recordingOptions(audio));
      if (!this.recording) { this.reportProblem(this.msg('srv_record_failed')); return; }
      this.serviceNotice = '';
      this.manualRecordTimerId = setInterval(() => this.syncRecordingState(), 1000);
      this.appendLog(this.msg('srv_manual_active'));
    } finally {
      if (this.recordTicket === ticket) {
        this.recordStarting = false;
        if (!this.recording) this.releaseRecording();
      }
    }
  }

  async requestMotionSnapshot(generation: number): Promise<void> {
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const path = await deliveryMotionSnapshotPath(ctx, this.motionTimestamp());
      if (!path || !this.pageActive || !this.pageVisible || generation !== this.episodeGeneration || !this.motionEnabled ||
          !this.server.motionActive()) return;
      if (this.alertSnapshots.size >= 32) this.alertSnapshots.delete(Array.from(this.alertSnapshots)[0]);
      this.alertSnapshots.add(path);
      if (!this.server.takeSnapshot(path)) {
        this.alertSnapshots.delete(path); this.appendLog(this.msg('srv_snapshot_failed'));
      }
    } catch (_) { if (this.pageActive) this.appendLog(this.msg('srv_snapshot_failed')); }
  }

  async completeDelivery(path: string, ctx: common.UIAbilityContext): Promise<void> {
    try {
      const result = await onDeliveryCompleted(ctx, path);
      if (result && this.pageActive) this.appendLog(result);
    } catch (_) { if (this.pageActive) this.appendLog(this.msg('srv_delivery_failed')); }
  }

  onArchiveClosed(ctx: common.UIAbilityContext, path: string): void {
    if (!this.pageActive) return;
    this.completeDelivery(path, ctx);
    if (!this.copyDownloads) return;
    if (this.copyPending >= 8) { if (this.pageActive) this.reportProblem(this.msg('srv_copy_backlog')); return; }
    const generation = this.copyGeneration;
    this.copyPending++;
    this.copyQueue = this.copyQueue.then(async () => {
      try {
        if (this.pageActive && generation === this.copyGeneration && this.copyDownloads &&
            await this.downloads.copyCompleted(ctx, path) && this.pageActive) this.appendLog(this.msg('srv_copy_done'));
      } catch (_) { if (this.pageActive) this.reportProblem(this.msg('srv_copy_failed')); }
      finally { this.copyPending--; }
    });
  }

  async toggleDownloadCopies(): Promise<void> {
    if (this.authorizingDownload) return;
    this.copyGeneration++;
    if (this.copyDownloads) {
      this.downloads.disable(); this.copyDownloads = false; return;
    }
    this.authorizingDownload = true;
    try {
      const granted = await this.downloads.authorize(getContext(this) as common.UIAbilityContext);
      if (this.pageActive) this.copyDownloads = granted;
    } catch (_) { if (this.pageActive) this.reportProblem(this.msg('srv_download_denied')); }
    finally { this.authorizingDownload = false; }
  }

  onSnapshot(): void {
    if (!this.running) {
      this.appendLog('start the server first');
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    const ok: boolean = this.server.takeSnapshot(`${ctx.filesDir}/snapshot.bmp`);
    this.appendLog(ok ? 'snapshot decoding (BMP, files dir/snapshot.bmp)'
                      : 'snapshot failed to start');
  }

  configureLegacyVideoPassword(): void {
    if (this.allowLegacyVideoPassword) {
      this.allowLegacyVideoPassword = false; this.saveSetting('allowLegacyVideoPassword', false); return;
    }
    this.getUIContext().showAlertDialog({ title: $r('app.string.srv_legacy_title'),
      message: $r('app.string.srv_legacy_hint'),
      primaryButton: { value: $r('app.string.srv_cancel'), action: () => {} },
      secondaryButton: { value: $r('app.string.srv_enable'), action: () => {
        if (this.pageActive) { this.allowLegacyVideoPassword = true; this.saveSetting('allowLegacyVideoPassword', true); }
      } } });
  }

  onToggleHttp(): void {
    if (this.httpRunning) {
      this.stopRemoteSizeTimer();
      leaseBindings.stop('HTTP');
      lanServiceAnnouncements(getContext(this)).http.setBoundPort(0);
      this.server.stopHttp();
      this.httpRunning = false;
      this.refreshViewerCounts();
      this.syncRemoteCameraSize(); // Drain the last change even if its notification was lost.
      this.appendLog('web console stopped');
      return;
    }
    if (!this.running) {
      this.appendLog('start the server first');
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    if (!this.user.trim() || this.password.trim().length < 12 || this.password.trim().toLowerCase() === this.user.trim().toLowerCase() ||
        new Set(this.password.split('')).size < 4 || /^(admin|password|123456|qwerty)[0-9!@#$%]*$/i.test(this.password)) {
      this.reportProblem(this.msg('srv_http_password'));
      return;
    }
    const opts: HttpOptions = {
      port: settingsPort(this.httpPort) || 8081,
      user: this.user,
      password: this.password,
      allowLegacyVideoPassword: this.allowLegacyVideoPassword,
      filesDir: ctx.filesDir
    };
    leaseBindings.stop('HTTP');
    const ok: boolean = this.server.startHttp(opts);
    this.httpRunning = ok;
    if (ok) {
      const port = this.server.boundV4Port(true);
      const authenticated = !opts.allowLegacyVideoPassword && leaseCredentials(opts.user, opts.password) && port === opts.port;
      leaseBindings.set('HTTP', port, authenticated, () => this.server.boundV4Port(true) === port);
      lanServiceAnnouncements(getContext(this)).http.setBoundPort(opts.port);
      this.startRemoteSizeTimer();
    }
    this.httpUrl = ok ? `http://${this.deviceIp()}:${opts.port}` : '';
    this.appendLog(ok ? `web console on ${this.httpUrl}`
                      : 'web console failed');
  }

  onToggleMotion(): void {
    if (this.usbSelected && !this.cameraRunning && !this.motionEnabled) {
      this.reportProblem(this.msg('srv_video_required'));
      return;
    }
    if (this.motionEnabled) {
      this.stopMotionMode('motion detection OFF');
      return;
    }
    if (!this.pageVisible || !this.pageActive) return;
    // Android switches motion mode on by bringing the server up first
    // (BaseServerActivity.G0 -> R0). Detection and the auto recording both read
    // the encoded stream, and the encoders only emit their parameter sets at
    // stream start, so the server has to be up before anything can be written.
    if (!this.running) this.onStartServer();
    if (!this.running) {
      this.appendLog('motion detection needs the RTSP server (start failed)');
      return;
    }
    if (!this.cameraRunning) {
      this.requestCameraStart(true);
      return;
    }
    if (this.recording || this.recordStarting) {
      const saved = this.releaseRecording();
      this.recording = false;
      this.stopManualRecordTimer();
      if (saved) this.appendLog('manual recording stopped (motion detection takes over)');
      else this.reportProblem(this.msg('srv_record_interrupted'));
    }
    // Android clamps motion_timeout to 10-120 s (SeekBarPreference min/max).
    const timeout = Math.min(120, Math.max(10, parseInt(this.motionTimeout) || 15));
    this.motionTimeout = `${timeout}`;
    this.saveSetting('motionTimeout', timeout);
    this.motionRecordGate.rearm();
    this.motionEnabled = true;
    this.server.setMotion(true, timeout);
    this.startMotionTimer();
    this.appendLog(`motion detection ON (timeout=${timeout}s, arms in 10s, auto record MD/)`);
  }

  // Android timestamp shape for motion records: yyyy-MM-dd.HH.mm.ss.SSSS
  // (BaseServerActivity.F0 -> DCIM/IPCamera/MD/IPS_<date>.mp4).
  // Android clamps motion_timeout to 10-120 s (SeekBarPreference min/max).
  normalizeMotionTimeout(): void {
    const timeout = Math.min(120, Math.max(10, parseInt(this.motionTimeout) || 15));
    this.motionTimeout = `${timeout}`;
    this.saveSetting('motionTimeout', timeout);
    if (this.motionEnabled) this.server.setMotionTimeout(timeout);
  }

  motionTimestamp(): string {
    const d: Date = new Date();
    const p = (n: number, w: number): string => {
      let s = `${n}`;
      while (s.length < w) s = `0${s}`;
      return s;
    };
    return `${p(d.getFullYear(), 4)}-${p(d.getMonth() + 1, 2)}-${p(d.getDate(), 2)}.` +
           `${p(d.getHours(), 2)}.${p(d.getMinutes(), 2)}.${p(d.getSeconds(), 2)}.` +
           `${p(d.getMilliseconds(), 4)}`;
  }

  startMotionTimer(): void {
    this.stopMotionTimer();
    const generation = this.motionGeneration;
    this.motionTimerId = setInterval(() => {
      if (generation !== this.motionGeneration || !this.motionEnabled || !this.running) return;
      this.syncRecordingState();
      if (this.server.motionActive()) {
        if (!this.episodeStarted) {
          this.episodeStarted = true;
          if (this.pageVisible) this.requestMotionSnapshot(++this.episodeGeneration);
        }
        this.onMotionStart();
      } else {
        if (this.episodeStarted) { this.episodeGeneration++; this.motionRecordGate.rearm(); }
        this.episodeStarted = false;
        this.onMotionStop();
      }
    }, 250);
  }

  stopMotionTimer(): void {
    this.motionGeneration++;
    if (this.motionTimerId >= 0) {
      clearInterval(this.motionTimerId);
      this.motionTimerId = -1;
    }
  }

  onMotionStart(): void {
    if (!this.motionEnabled || !this.running || !this.pageActive ||
        !this.server.motionActive() || this.motionRecording) return;
    if (this.recording) {
      this.appendLog('motion: manual recording is running, auto record skipped');
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    if (!this.motionRecordGate.claim(this.pageVisible)) return;
    const dir = `${ctx.filesDir}/MD`;
    try {
      if (!fileIo.accessSync(dir)) fileIo.mkdirSync(dir, true);
    } catch (err) {
      this.reportProblem('motion: cannot create the MD folder');
      return;
    }
    if (!this.validRecordingVideo()) return;
    const stamp = this.motionTimestamp();
    const path = `${dir}/IPS_${stamp}.mp4`;
    const ticket = this.recorder.reserve();
    if (!ticket) return;
    this.recordTicket = ticket;
    // Never raise a permission prompt or open a microphone for a motion event.
    const ok: boolean = this.recorder.start(ticket, path, this.recordingOptions(this.micRunning && this.recordAudio !== 0));
    if (!ok) this.releaseRecording();
    this.motionRecording = ok;
    this.motionRecordPath = ok ? path : '';
    if (ok) this.appendLog(`motion record started (MD/IPS_${stamp}.mp4)`);
    else this.reportProblem(this.msg('srv_record_failed'));
  }

  onMotionStop(): void {
    this.syncRecordingState();
    if (!this.motionRecording) return;
    const name = this.motionRecordPath.substring(this.motionRecordPath.lastIndexOf('/') + 1);
    const saved = this.releaseRecording();
    this.motionRecording = false;
    this.motionRecordPath = '';
    if (saved) this.appendLog(`motion record stopped (MD/${name})`);
    else this.reportProblem(this.msg('srv_record_interrupted'));
  }

  // Leaving motion mode (server stop, page teardown, camera stop) closes the
  // auto recording instead of leaving the file open.
  stopMotionMode(reason: string): void {
    const wasEnabled = this.motionEnabled;
    this.episodeGeneration++;
    this.episodeStarted = false;
    this.motionEnabled = false;
    this.stopMotionTimer();
    try {
      this.onMotionStop();
    } finally {
      this.server.setMotion(false);
    }
    if (wasEnabled) this.appendLog(reason);
  }

  onStartPattern(): void {
    if (this.rejectBusyCameraChange()) return;
    if (this.usbSelected) {
      if (this.motionEnabled) { this.reportProblem(this.msg('srv_camera_busy')); return; }
      this.stopUsb();
    }
    if (!this.running) {
      this.appendLog('start the server first');
      return;
    }
    if (this.cameraRunning) {
      this.onStopCamera();
      this.appendLog('camera source replaced by test pattern');
    }
    const ok: boolean = this.server.startTestPattern(640, 480, 15, 1500000);
    this.patternRunning = ok;
    this.appendLog(ok ? 'test pattern (640x480@15 H.264) streaming'
                      : 'test pattern failed to start');
  }

  onStopPattern(): void {
    if (this.rejectBusyCameraChange()) return;
    this.server.stopTestPattern();
    this.patternRunning = false;
    this.appendLog('test pattern stopped');
  }

  async checkBootStart(): Promise<void> {
    try {
      const granted: boolean = await autoStartupManager.getAutoStartupStatusForSelf();
      if (this.pageActive) this.bootStatus = granted ? this.msg('srv_boot_ok') : this.msg('srv_boot_no');
    } catch (err) {
      if (this.pageActive) this.bootStatus = this.msg('srv_boot_unknown');
    }
  }

  // ---------- OSD (text overlay) ----------

  loadOsdSettings(): void {
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const pref = preferences.getPreferencesSync(ctx, { name: 'ipcamSettings' });
      this.osdFont = { fontSize: pref.getSync('osd_font_size', 0) as number,
        fontFamily: pref.getSync('text_font', '') as string, fontPath: pref.getSync('osd_font_path', '') as string };
      this.osdEnabled = pref.getSync('osdEnabled', false) as boolean;
      this.osdPositionIdx = pref.getSync('text_position', 0) as number;
      this.osdFontStyleIdx = pref.getSync('font_style', 0) as number;
      this.osdPadding = `${pref.getSync('osd_padding_int', 1) as number}`;
      this.osdColor = pref.getSync('text_color', '#FFFFFFFF') as string;
      this.osdColorSaved = osdColorValue(this.osdColor) || '#FFFFFFFF';
      this.osdShowTimestamp = pref.getSync('display_timestamp', true) as boolean;
      this.osdShowDevName = pref.getSync('display_dev_name', true) as boolean;
      this.osdShowBattery = pref.getSync('display_battery_info', true) as boolean;
      this.osdShowGps = pref.getSync('display_gps_location', false) as boolean;
      this.osdSpeedUnitIdx = pref.getSync('speed_unit', 0) as number;
      this.osdSpeedMph = this.osdSpeedUnitIdx === 1;
      this.osdCustomText = pref.getSync('text_custom', '') as string;
      this.wmEnabled = pref.getSync('watermark_overlay', false) as boolean;
      this.wmPositionIdx = pref.getSync('watermark_position', 0) as number;
      this.wmPadding = `${pref.getSync('watermark_padding_int', 0) as number}`;
      this.wmMaxArea = `${pref.getSync('watermark_max_area_occupied_int', 10) as number}`;
      const wmSrc = pref.getSync('watermark_src', '') as string;
      if (wmSrc !== '') {
        this.decodeWatermark(wmSrc);
      }
      this.segFourGb = pref.getSync('four_gb_limit', true) as boolean;
      this.segMinutes = `${pref.getSync('each_segment_length', 10) as number}`;
      this.autoRtsp = pref.getSync('auto_rtsp_after_turn_on', false) as boolean;
      this.autoRtmp = pref.getSync('auto_rtmp_after_turn_on', false) as boolean;
      this.keepScreenOn = pref.getSync('keepScreenOn', false) as boolean;
      this.camOnConnect = pref.getSync('start_camera_on_connect', true) as boolean;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'loadOsdSettings failed');
    }
  }

  buildOsdConfig(): OsdConfig {
    const cfg: OsdConfig = {
      enabled: this.osdEnabled,
      padding: parseInt(this.osdPadding) || 0,
      position: this.osdPositionIdx,
      fontStyle: this.osdFontStyleIdx,
      fontSize: this.osdFont.fontSize, fontFamily: this.osdFont.fontFamily, fontPath: this.osdFont.fontPath,
      color: osdColorValue(this.osdColor) || this.osdColorSaved,
      showTimestamp: this.osdShowTimestamp,
      showDevName: this.osdShowDevName,
      showBattery: this.osdShowBattery,
      showGps: this.osdShowGps,
      speedMph: this.osdSpeedMph,
      customText: this.osdCustomText,
      wmEnabled: this.wmEnabled,
      wmPadding: parseInt(this.wmPadding) || 0,
      wmMaxAreaPercent: parseInt(this.wmMaxArea) || 10,
      wmPosition: this.wmPositionIdx
    };
    return cfg;
  }

  // Only a user turning on the location overlay (or the overlay itself) may show
  // the permission dialog; other edits and page entry use an existing grant only.
  applyOsd(needCameraRestart: boolean, promptGps: boolean = false): void {
    this.server.setOsdConfig(this.buildOsdConfig());
    if (this.osdEnabled && this.osdShowBattery) {
      this.startBatteryTimer();
    } else {
      this.stopBatteryTimer();
    }
    if (this.osdShowGps && this.osdEnabled) {
      this.startGpsTimer(promptGps);
    } else {
      this.stopGpsTimer();
    }
    if (needCameraRestart && this.cameraRunning && !this.usbSelected) {
      // enabling/disabling switches the camera between the direct encoder
      // surface and the GL interception pipeline
      this.requestCameraStart();
    }
  }

  onToggleWatermark(on: boolean): void {
    const restart = osdRestartRequired(this.osdEnabled, this.wmEnabled, this.osdEnabled, on);
    if (restart && this.cameraRunning && this.rejectBusyCameraChange()) return;
    this.wmEnabled = on; this.saveSetting('watermark_overlay', on); this.applyOsd(restart);
  }

  onToggleOsd(on: boolean): void {
    const restart = osdRestartRequired(this.osdEnabled, this.wmEnabled, on, this.wmEnabled);
    if (restart && this.cameraRunning && this.rejectBusyCameraChange()) return;
    this.osdEnabled = on;
    this.saveSetting('osdEnabled', on);
    this.applyOsd(restart, on);
    this.appendLog(on ? 'OSD overlay ON (text baked into the stream)'
                      : 'OSD overlay OFF');
  }

  pushBattery(): void {
    try {
      const level = parseInt(`${batteryInfo.batterySOC}`);
      this.server.setOsdBattery(isNaN(level) ? -1 : level, osdChargeSource(batteryInfo.chargingStatus, batteryInfo.pluggedType));
    } catch (err) {
      this.server.setOsdBattery(-1, 0);
    }
  }

  startBatteryTimer(): void {
    if (this.batteryTimerId >= 0) return;
    this.pushBattery();
    this.batteryTimerId = setInterval(() => this.pushBattery(), 60000);
  }

  stopBatteryTimer(): void {
    if (this.batteryTimerId >= 0) {
      clearInterval(this.batteryTimerId);
      this.batteryTimerId = -1;
    }
  }

  async startGpsTimer(prompt: boolean = false): Promise<void> {
    if (this.gpsTimerId >= 0 || this.gpsPermissionPending) return;
    const ctx = getContext(this) as common.UIAbilityContext;
    const atManager = abilityAccessCtrl.createAtManager();
    const perms: Array<Permissions> = ['ohos.permission.APPROXIMATELY_LOCATION',
      'ohos.permission.LOCATION'];
    let alreadyGranted = false;
    try {
      // Approximate location is enough for the OSD position/speed readout.
      alreadyGranted = atManager.checkAccessTokenSync(ctx.applicationInfo.accessTokenId, perms[0]) === 0;
    } catch (_) {}
    // No grant and no explicit user action: show "GPS Waiting" without asking.
    if (!alreadyGranted && !prompt) return;
    const generation = ++this.gpsGeneration;
    if (alreadyGranted) {
      this.pollGps(generation);
      this.gpsTimerId = setInterval(() => this.pollGps(generation), 5000);
      return;
    }
    this.gpsPermissionPending = true;
    try {
      const result = await atManager.requestPermissionsFromUser(ctx, perms);
      if (generation !== this.gpsGeneration) return;
      let granted = result.authResults.length === perms.length;
      result.authResults.forEach((r: number) => {
        if (r !== 0) granted = false;
      });
      if (!granted) {
        this.appendLog('GPS permission denied (OSD shows "GPS Waiting")');
        return;
      }
    } catch (err) {
      if (this.pageActive) this.appendLog('GPS permission request failed');
      return;
    } finally {
      if (generation === this.gpsGeneration) this.gpsPermissionPending = false;
    }
    this.pollGps(generation);
    this.gpsTimerId = setInterval(() => this.pollGps(generation), 5000);
  }

  stopGpsTimer(): void {
    this.gpsGeneration++;
    this.gpsPermissionPending = false;
    if (this.gpsTimerId >= 0) {
      clearInterval(this.gpsTimerId);
      this.gpsTimerId = -1;
    }
    this.server.setOsdGps(0, 0, 0, false, this.osdSpeedMph);
  }

  async pollGps(generation: number): Promise<void> {
    try {
      const loc: geoLocationManager.Location =
        await geoLocationManager.getCurrentLocation();
      if (generation !== this.gpsGeneration) return;
      const speedKmh: number = (loc.speed ?? 0) * 3.6;
      this.server.setOsdGps(loc.latitude, loc.longitude, speedKmh, true, this.osdSpeedMph);
    } catch (err) {
      if (generation !== this.gpsGeneration) return;
      this.server.setOsdGps(0, 0, 0, false, this.osdSpeedMph);
    }
  }

  async onPickWatermark(): Promise<void> {
    try {
      const picker0 = new picker.PhotoViewPicker();
      const result = await picker0.select({
        MIMEType: picker.PhotoViewMIMETypes.IMAGE_TYPE,
        maxSelectNumber: 1
      });
      if (result.photoUris.length < 1) return;
      const ctx = getContext(this) as common.UIAbilityContext;
      const dest = `${ctx.filesDir}/osd_watermark_src`;
      const srcFile = fileIo.openSync(result.photoUris[0], fileIo.OpenMode.READ_ONLY);
      try { fileIo.copyFileSync(srcFile.fd, dest); } finally { fileIo.closeSync(srcFile); }
      this.saveSetting('watermark_src', dest);
      if (await this.decodeWatermark(dest)) this.appendLog('watermark loaded');
    } catch (err) {
      this.appendLog('watermark pick failed');
    }
  }

  async decodeWatermark(path: string): Promise<boolean> {
    const generation = ++this.watermarkGeneration;
    try {
      const src = image.createImageSource(path);
      try {
        const info = await src.getImageInfo();
        const scale = Math.min(1, 1280 / Math.max(info.size.width, info.size.height));
        const pm = await src.createPixelMap({ desiredPixelFormat: image.PixelMapFormat.RGBA_8888,
          desiredSize: { width: Math.max(1, Math.round(info.size.width * scale)),
            height: Math.max(1, Math.round(info.size.height * scale)) } });
        try {
          if (!this.pageActive || generation !== this.watermarkGeneration) return false;
          // Native copies the pixels. Subsequent text/style edits must not upload this map again.
          if (this.server.setOsdWatermark(pm)) return true;
        } finally { await pm.release(); }
      } finally { await src.release(); }
    } catch (_) {}
    if (this.pageActive) this.appendLog('watermark decode failed');
    return false;
  }

  refreshViewerCounts(): ViewerCounts {
    const counts: ViewerCounts = this.running ? this.server.viewerCounts() : NO_VIEWERS;
    this.viewerTotal = counts.mjpeg + counts.flv + counts.opus + counts.rtsp;
    return counts;
  }

  showViewerCounts(): void {
    // One native snapshot for both the title count and all four detail rows.
    const counts = this.refreshViewerCounts();
    this.getUIContext().showAlertDialog({ title: $r('app.string.svc_ui_clients', this.viewerTotal),
      message: `MJPEG: ${counts.mjpeg}
FLV: ${counts.flv}
OPUS: ${counts.opus}
RTSP: ${counts.rtsp}`,
      confirm: { value: $r('app.string.svc_ui_done'), action: () => {} } });
  }

  torchAvailable(): boolean {
    return !this.usbSelected && this.running && this.cameraRunning && !this.cameraStarting && !this.patternRunning && this.dualLayout === 0;
  }

  togglePreviewTorch(): void {
    if (!this.torchAvailable()) return;
    if (!this.server.toggleTorch()) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.svc_ui_torch_failed') });
    }
  }

  openPanel(panel: ServicePanel): void {
    this.overflowOpen = false;
    this.captureFpsRejected = false;
    this.settingsGroup = 'root';
    this.panel = panel;
    if (panel === 'share') this.shareWeb = false;
  }

  openPreference(group: PreferenceGroup): void {
    this.openPanel('settings');
    this.settingsGroup = group;
    if (group === 'camera') this.refreshCameraSizesIfGranted();
  }

  onBackPress(): boolean {
    if (this.lensPickerOpen) { this.dismissLensPicker(); return true; }
    if (this.usbStage === 'opening' || this.usbStage === 'preview' || this.usbStage === 'publishing') {
      this.stopUsb();
      this.openLensPicker();
      return true;
    }
    if (this.overflowOpen) { this.overflowOpen = false; return true; }
    if (this.panel === 'settings' && this.settingsGroup !== 'root') {
      this.settingsGroup = 'root'; return true;
    }
    if (this.panel === 'settings' && this.enteredFromSettings) return false;
    if (this.panel !== 'preview') { this.openPanel('preview'); return true; }
    if (this.exitConfirmed) return false;
    // Android BaseServerActivity.onBackPressed: leaving stops every service, so confirm first.
    this.getUIContext().showAlertDialog({ title: $r('app.string.svc_ui_exit_title'),
      message: $r('app.string.svc_ui_exit_prompt'),
      primaryButton: { value: $r('app.string.srv_cancel'), action: () => {} },
      secondaryButton: { value: $r('app.string.svc_ui_exit'), action: () => {
        if (!this.pageActive) return;
        this.exitConfirmed = true;
        router.back();
      } } });
    return true;
  }

  panelTitle(): Resource {
    switch (this.panel) {
      case 'capture': return $r('app.string.srv_capture');
      case 'addresses': return $r('app.string.srv_addresses');
      case 'share': return $r('app.string.svc_ui_share');
      case 'diagnostics': return $r('app.string.svc_ui_diagnostics');
      case 'publish': return $r('app.string.srv_rtmp');
      default:
        switch (this.settingsGroup) {
          case 'camera': return $r('app.string.svc_ui_camera');
          case 'encoder': return $r('app.string.svc_ui_encoder');
          case 'audio': return $r('app.string.srv_audio');
          case 'record': return $r('app.string.svc_ui_format');
          case 'storage': return $r('app.string.svc_ui_storage');
          case 'overlay': return $r('app.string.srv_overlay');
          case 'network': return $r('app.string.srv_network');
          case 'startup': return $r('app.string.srv_startup');
          default: return $r('app.string.srv_settings');
        }
    }
  }

  // ---------- Panel building blocks (HarmonyOS grouped-list style) ----------

  @Builder
  rowDivider() {
    Divider().color(HM_DIVIDER).strokeWidth(0.5)
  }

  @Builder
  action(label: () => ResourceStr, enabled: () => boolean, run: () => void, kind: () => ActionKind = () => 'normal') {
    Button(label()).attributeModifier(this.buttonStyle(kind())).width('100%').enabled(enabled()).onClick(run)
  }

  @Builder
  choice(label: Resource, choices: ResourceStr[], idx: () => number, change: (index: number) => void,
    divider: boolean = true) {
    Column() {
      Row({ space: 8 }) {
        Text(label).fontSize(16).fontWeight(FontWeight.Medium).fontColor(HM_TEXT).layoutWeight(1)
        Select(toSelectOptions(choices)).attributeModifier(hmSelect).constraintSize({ maxWidth: '58%' })
          .accessibilityText(label).selected(idx()).value(choices[idx()]).onSelect(change)
      }.width('100%').constraintSize({ minHeight: HM_ROW_MIN_HEIGHT })
      if (divider) { this.rowDivider() }
    }.width('100%')
  }

  @Builder
  toggle(label: Resource, value: () => boolean, change: (on: boolean) => void, divider: boolean = true) {
    Column() {
      Row({ space: 8 }) {
        Text(label).fontSize(16).fontWeight(FontWeight.Medium).fontColor(HM_TEXT).layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: value() }).selectedColor(HM_BRAND).accessibilityText(label).onChange(change)
      }.width('100%').constraintSize({ minHeight: HM_ROW_MIN_HEIGHT }).padding({ top: 4, bottom: 4 })
      if (divider) { this.rowDivider() }
    }.width('100%')
  }

  @Builder
  field(label: Resource, value: () => string, kind: InputType, change: (v: string) => void, divider: boolean = true) {
    Column() {
      Row({ space: 12 }) {
        Text(label).fontSize(16).fontWeight(FontWeight.Medium).fontColor(HM_TEXT).layoutWeight(1)
        TextInput({ text: value() }).width('46%').attributeModifier(hmInput).textAlign(TextAlign.End).type(kind)
          .accessibilityText(label).enableAutoFill(false).onChange(change)
      }.width('100%').constraintSize({ minHeight: HM_ROW_MIN_HEIGHT }).padding({ top: 8, bottom: 8 })
      if (divider) { this.rowDivider() }
    }.width('100%')
  }

  // A capture control in the style of a HarmonyOS control-center tile.
  @Builder
  tile(icon: Resource, title: Resource, state: () => ResourceStr, spoken: () => Resource, on: () => boolean,
    enabled: () => boolean, run: () => void) {
    Button({ type: ButtonType.Normal }) {
      Column({ space: 8 }) {
        Stack() {
          SymbolGlyph(icon).fontSize(22).fontColor([on() ? HM_ON_BRAND : HM_BRAND]).accessibilityLevel('no')
        }.width(40).height(40).borderRadius(20).backgroundColor(on() ? HM_BRAND : HM_BRAND_TINT)
        Text(title).fontSize(16).fontWeight(FontWeight.Medium).fontColor(HM_TEXT).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(state()).fontSize(12).fontColor(on() ? HM_BRAND : HM_TEXT_SECONDARY).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }.width('100%').alignItems(HorizontalAlign.Start).padding(16)
    }.width('48%').height('auto').margin({ bottom: 12 }).padding(0).borderRadius(20).backgroundColor(HM_CARD)
      .enabled(enabled()).accessibilityText(spoken()).onClick(run)
  }

  @Builder
  capturePanel() {
    Column() {
      HmFootnote($r('app.string.srv_capture_hint'))
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween }) {
        this.tile($r('sys.symbol.camera'), $r('app.string.svc_ui_tile_camera'),
          () => this.cameraStarting ? $r('app.string.srv_camera_starting') :
            (this.cameraRunning || this.usbStage === 'local' ? $r('app.string.svc_ui_on') : $r('app.string.svc_ui_off')),
          () => this.cameraStarting ? $r('app.string.srv_camera_starting') :
            (this.cameraRunning || this.usbStage === 'local' ? $r('app.string.srv_camera_stop') : $r('app.string.srv_camera_start')),
          () => this.cameraRunning || this.usbStage === 'local',
          () => (this.running || this.usbSelected) && !this.cameraStarting, () => {
            if (this.cameraRunning || this.usbStage === 'local') this.onStopCamera(); else this.requestCameraStart();
          })
        this.tile($r('sys.symbol.mic'), $r('app.string.svc_ui_tile_mic'),
          () => this.micStarting ? $r('app.string.srv_mic_starting') :
            (this.micRunning ? $r('app.string.svc_ui_on') : $r('app.string.svc_ui_off')),
          () => this.micStarting ? $r('app.string.srv_mic_starting') : (this.micRunning ? $r('app.string.srv_mic_stop') : $r('app.string.srv_mic_start')),
          () => this.micRunning, () => this.running && !this.micStarting && !this.recordStarting, () => {
            if (this.micRunning) this.onStopMic(); else this.onStartMic();
          })
        this.tile($r('sys.symbol.record_circle'), $r('app.string.svc_ui_tile_record'),
          () => this.recordStarting ? $r('app.string.srv_cancel_record') :
            (this.recording ? $r('app.string.srv_manual_active') : $r('app.string.svc_ui_off')),
          () => this.recordStarting ? $r('app.string.srv_cancel_record') : this.recording ? $r('app.string.srv_record_stop') : $r('app.string.srv_record_start'),
          () => this.recording, () => this.recordStarting || this.recording ||
            (this.running && this.videoSourceReady() && !this.motionEnabled), () => this.onToggleRecord())
        this.tile($r('sys.symbol.person_filled_viewfinder'), $r('app.string.svc_ui_tile_motion'),
          () => this.motionRecording ? $r('app.string.srv_motion_recording') :
            (this.motionEnabled ? $r('app.string.srv_motion_active') : $r('app.string.svc_ui_off')),
          () => this.motionEnabled ? $r('app.string.srv_motion_stop') : $r('app.string.srv_motion_start'),
          () => this.motionEnabled, () => !this.cameraStarting && (!this.usbSelected || this.cameraRunning), () => this.onToggleMotion())
        this.tile($r('sys.symbol.camera_aperture'), $r('app.string.srv_snapshot'), () => 'BMP',
          () => $r('app.string.srv_snapshot'), () => false, () => this.running && this.videoSourceReady(), () => this.onSnapshot())
      }.width('100%').margin({ top: 12 })
    }.width('100%')
  }

  @Builder
  addressPanel() {
    Column() {
      HmFootnote($r('app.string.srv_addresses_hint'))
      HmGroupTitle('RTSP')
      Column({ space: 12 }) {
        Text(this.rtspUrl).fontSize(16).fontColor(HM_TEXT).width('100%').copyOption(CopyOptions.LocalDevice)
          .wordBreak(WordBreak.BREAK_ALL)
        this.action(() => $r('app.string.srv_copy_safe'), () => true, () => this.copyRtspAddress(), () => 'emphasis')
        this.action(() => $r('app.string.srv_copy_url'), () => true, () => this.copyRtspAddress(true))
      }.attributeModifier(hmCard).padding(16)
      HmGroupTitle($r('app.string.svc_ui_web'))
      Column({ space: 12 }) {
        Row({ space: 8 }) {
          Circle().width(8).height(8).fill(this.httpRunning ? HM_SUCCESS : HM_TEXT_TERTIARY)
          Text(this.httpRunning ? this.httpUrl : $r('app.string.srv_web_idle')).fontSize(16)
            .fontColor(this.httpRunning ? HM_TEXT : HM_TEXT_SECONDARY).layoutWeight(1)
            .copyOption(CopyOptions.LocalDevice).wordBreak(WordBreak.BREAK_ALL)
        }.width('100%')
        this.action(() => this.httpRunning ? $r('app.string.srv_web_stop') : $r('app.string.srv_web_start'),
          () => this.running, () => this.onToggleHttp(), () => this.httpRunning ? 'danger' : 'normal')
      }.attributeModifier(hmCard).padding(16)
    }.width('100%')
  }

  @Builder
  sharePanel() {
    Column({ space: 16 }) {
      Text($r('app.string.svc_ui_qr_hint')).fontSize(14).fontColor(HM_TEXT_SECONDARY).textAlign(TextAlign.Center)
        .width('100%').padding({ left: 12, right: 12, top: 8 })
      if (this.httpRunning) {
        Row({ space: 2 }) {
          this.segment('RTSP', () => !this.shareWeb, () => { this.shareWeb = false; })
          this.segment('HTTP', () => this.shareWeb, () => { this.shareWeb = true; })
        }.padding(2).borderRadius(20).backgroundColor(HM_FILL).accessibilityGroup(true)
          .accessibilityText($r('app.string.svc_ui_protocol'))
      }
      Column({ space: 16 }) {
        QRCode(this.shareWeb && this.httpRunning ? this.httpUrl : this.rtspUrl)
          .width(216).height(216).constraintSize({ maxWidth: '100%' }).padding(12).borderRadius(16)
          .color('#000000').backgroundColor('#FFFFFF').accessibilityLevel('no')
        Text(this.shareWeb && this.httpRunning ? this.httpUrl : this.rtspUrl).fontColor(HM_TEXT).fontSize(16)
          .fontWeight(FontWeight.Medium).copyOption(CopyOptions.LocalDevice).textAlign(TextAlign.Center)
          .wordBreak(WordBreak.BREAK_ALL)
      }.attributeModifier(hmCard).padding(24).alignItems(HorizontalAlign.Center)
    }.width('100%').alignItems(HorizontalAlign.Center)
  }

  @Builder
  segment(label: string, selected: () => boolean, run: () => void) {
    Button(label, { type: ButtonType.Capsule }).width(96).height(36).fontSize(14).fontWeight(FontWeight.Medium)
      .fontColor(selected() ? HM_TEXT : HM_TEXT_SECONDARY).backgroundColor(selected() ? HM_CARD : Color.Transparent)
      .onClick(run)
  }

  @Builder
  publishPanel() {
    Column() {
      Column({ space: 12 }) {
        Row({ space: 8 }) {
          Circle().width(8).height(8).fill(this.rtmpState === 'publishing' ? HM_SUCCESS :
            (this.rtmpState === 'idle' ? HM_TEXT_TERTIARY : HM_WARNING))
          Text(this.rtmpStatus).fontSize(14).fontColor(HM_TEXT_SECONDARY).layoutWeight(1)
        }.width('100%').padding({ top: 4 })
        TextInput({ text: this.rtmpUrl, placeholder: $r('app.string.srv_rtmp_hint') }).attributeModifier(hmInput)
          .type(InputType.Password).enableAutoFill(false).onChange((v: string) => {
            if (this.rtmpUrl !== v) this.onStopRtmp();
            this.rtmpUrl = v;
          })
        this.action(() => this.rtmpState === 'idle' ? $r('app.string.srv_publish_start') :
          (this.rtmpState === 'publishing' ? $r('app.string.srv_publish_stop') : $r('app.string.srv_publish_cancel')),
          () => this.rtmpState !== 'idle' || (this.running && this.videoSourceReady()), () => {
            if (this.rtmpState === 'idle') this.onStartRtmp(); else this.onStopRtmp();
          }, () => this.rtmpState === 'idle' ? 'emphasis' : 'danger')
        if (this.running && !this.videoSourceReady()) { HmFootnote($r('app.string.srv_video_required')) }
        this.action(() => $r('app.string.srv_manage_targets'), () => true, () => this.openRtmpAddresses())
      }.attributeModifier(hmCard).padding(16).margin({ top: 8 })
    }.width('100%')
  }

  @Builder
  diagnosticsPanel() {
    Column() {
      HmGroupTitle($r('app.string.usb_probe_title'))
      if (this.pageVisible && !this.running && !this.httpRunning && !this.cameraStarting && !this.usbKey) {
        UsbCameraDiagnostics({ server: this.server,
          onActiveChange: (active: boolean) => {
            this.probeActive = active;
            this.updateKeepScreenOn();
          },
          requestCameraPermission: () => this.requestCapturePermission('ohos.permission.CAMERA') })
      } else {
        HmFootnote($r('app.string.usb_probe_stop_service'))
      }
      Column() {
        this.action(() => this.patternRunning ? $r('app.string.srv_pattern_stop') : $r('app.string.srv_pattern_start'),
          () => this.running && !this.cameraStarting, () => {
            if (this.patternRunning) this.onStopPattern(); else this.onStartPattern();
          })
      }.attributeModifier(hmCard).padding(16).margin({ top: 8 })
      HmGroupTitle($r('app.string.srv_log'))
      Column({ space: 6 }) {
        ForEach(this.logs, (item: string) => {
          Text(item).fontSize(12).fontFamily('monospace').fontColor(HM_TEXT_SECONDARY).width('100%')
            .wordBreak(WordBreak.BREAK_ALL)
        }, (item: string, idx: number) => `${idx}:${item}`)
      }.attributeModifier(hmCard).padding(16)
      HmFootnote($r('app.string.srv_log_hint'))
    }.width('100%')
  }

  @Builder
  preference(icon: Resource, title: Resource, summary: ResourceStr, run: () => void, divider: boolean = true) {
    Column() {
      Button({ type: ButtonType.Normal }) {
        Row({ space: 12 }) {
          Stack() {
            SymbolGlyph(icon).fontSize(18).fontColor([HM_BRAND]).accessibilityLevel('no')
          }.width(32).height(32).borderRadius(10).backgroundColor(HM_BRAND_TINT)
          Column({ space: 2 }) {
            Text(title).fontSize(16).fontWeight(FontWeight.Medium).fontColor(HM_TEXT)
            if (summary !== '') {
              Text(summary).fontSize(12).fontColor(HM_TEXT_SECONDARY).maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([HM_TEXT_TERTIARY]).accessibilityLevel('no')
        }.width('100%').constraintSize({ minHeight: HM_ROW_MIN_HEIGHT }).padding({ top: 8, bottom: 8 })
      }.width('100%').height('auto').padding(0).borderRadius(12).backgroundColor(Color.Transparent)
        .accessibilityText(title).onClick(run)
      if (divider) { Divider().color(HM_DIVIDER).strokeWidth(0.5).margin({ left: 44 }) }
    }.width('100%')
  }

  @Builder
  settingsHome() {
    HmGroupTitle($r('app.string.svc_ui_recording'))
    Column() {
      this.preference($r('sys.symbol.cloud'), $r('app.string.srv_cloud'), $r('app.string.svc_ui_cloud_hint'),
        () => router.pushUrl({ url: 'pages/CloudArchive' }))
      this.preference($r('sys.symbol.video'), $r('app.string.svc_ui_format'),
        this.recordVideo === 0 ? $r('app.string.srv_shared') : CODECS[this.recordVideo - 1], () => this.openPreference('record'))
      this.preference($r('sys.symbol.folder'), $r('app.string.svc_ui_storage'), $r('app.string.srv_download_hint'),
        () => this.openPreference('storage'), false)
    }.attributeModifier(hmCard)
    HmGroupTitle($r('app.string.svc_ui_motion_category'))
    Column() { this.motionPreferences() }.attributeModifier(hmCard)
    HmGroupTitle($r('app.string.svc_ui_viewer'))
    Column() {
      this.preference($r('sys.symbol.play_video'), $r('app.string.srv_view_live'), '', () => router.pushUrl({ url: 'pages/Player' }))
      this.preference($r('sys.symbol.play_circle'), $r('app.string.srv_playback'), '', () => router.pushUrl({ url: 'pages/Playback' }))
      this.preference($r('sys.symbol.magnifyingglass'), $r('app.string.srv_onvif'), '',
        () => router.pushUrl({ url: 'pages/OnvifScan' }), false)
    }.attributeModifier(hmCard)
    HmGroupTitle($r('app.string.svc_ui_server'))
    Column() {
      this.preference($r('sys.symbol.camera'), $r('app.string.svc_ui_camera'), $r('app.string.svc_ui_camera_hint'),
        () => this.openPreference('camera'))
      this.preference($r('sys.symbol.slider_horizontal_2'), $r('app.string.svc_ui_encoder'), this.usbSelected ? 'H.264' : CODECS[this.codecIdx],
        () => this.openPreference('encoder'))
      this.preference($r('sys.symbol.textformat'), $r('app.string.srv_overlay'), $r('app.string.svc_ui_overlay_hint'),
        () => this.openPreference('overlay'))
      this.preference($r('sys.symbol.mic'), $r('app.string.srv_audio'), '', () => this.openPreference('audio'))
      this.preference($r('sys.symbol.dot_radiowaves_left_and_right'), $r('app.string.srv_manage_targets'), '',
        () => this.openRtmpAddresses())
      this.preference($r('sys.symbol.power'), $r('app.string.srv_startup'), '', () => this.openPreference('startup'))
      this.preference($r('sys.symbol.lock'), $r('app.string.srv_network'), '', () => this.openPreference('network'))
      this.preference($r('sys.symbol.wifi_router'), $r('app.string.srv_lan'), $r('app.string.svc_ui_lan_hint'),
        () => router.pushUrl({ url: 'pages/LanServiceSettings' }), false)
    }.attributeModifier(hmCard)
    HmGroupTitle($r('app.string.srv_external'))
    Column() {
      this.preference($r('sys.symbol.envelope'), $r('app.string.addon_delivery_mail_title'), '',
        () => router.pushUrl({ url: 'pages/Delivery', params: { channel: 'mail' } }))
      this.preference($r('sys.symbol.folder'), $r('app.string.addon_delivery_ftp_title'), '',
        () => router.pushUrl({ url: 'pages/Delivery', params: { channel: 'ftp' } }), false)
    }.attributeModifier(hmCard)
  }

  @Builder
  audioSettings() {
    Column() {
      Column() {
        MicProfilePicker({ sampleRate: this.micRate, channels: this.micChannels, running: this.micRunning || this.micStarting,
          actualRate: this.actualMicRate, actualChannels: this.actualMicChannels,
          onSampleRate: (v: number) => { this.micRate = v; this.saveSetting('micRate', v); },
          onChannels: (v: number) => { this.micChannels = v; this.saveSetting('micChannels', v); } })
      }.attributeModifier(hmCard).margin({ top: 8 })
      HmFootnote($r('app.string.srv_audio_hint'))
    }.width('100%')
  }

  @Builder
  usbSettings() {
    if (this.usbKey && this.usbSizes.length) {
      this.choice($r('app.string.cap_size'), this.usbSizeLabels(), () => this.usbSizeIndex(),
        (idx: number) => this.editUsb(this.usbSizes[idx], this.usbRotation, this.usbMirror))
      this.choice($r('app.string.srv_rotation'), ['0°', '90°', '180°', '270°'], () => this.usbRotation / 90,
        (idx: number) => this.editUsb(this.usbSizes[this.usbSizeIndex()], idx * 90, this.usbMirror))
      this.toggle($r('app.string.srv_mirror'), () => this.usbMirror,
        (on: boolean) => this.editUsb(this.usbSizes[this.usbSizeIndex()], this.usbRotation, on), false)
    }
  }

  @Builder
  builtinSettings() {
        CameraProfilePicker({ resolutions: this.resolutions, selectedWidth: this.cameraWidth,
          selectedHeight: this.cameraHeight, cameraRunning: this.cameraRunning, fpsInfo: this.fpsInfo,
          onResolution: (size: CameraResolution) => this.selectResolution(size),
          onCaptureFps: (range: CaptureFpsRange) => this.selectCaptureFps(range), focusInfo: this.focusInfo,
          onFocusMode: (v: number) => this.setFocusMode(v), onFocusCenter: () => this.focusCenter() })
        if (this.captureFpsRejected) {
          HmFootnote($r('app.string.srv_fps_failed'))
        }
        if (this.dualAvailable || this.dualLayout !== 0) {
          this.choice($r('app.string.srv_dual'), [$r('app.string.srv_single'), $r('app.string.srv_pip'),
            $r('app.string.srv_side'), $r('app.string.srv_stack')], () => this.dualLayout,
            (idx: number) => this.setDualLayout(idx))
        }
        this.choice($r('app.string.srv_rotation'), [$r('app.string.srv_auto'), '0°', '90°', '180°', '270°'],
          () => [-1,0,90,180,270].indexOf(this.captureRotation), (idx: number) => {
            this.captureRotation = [-1,0,90,180,270][idx]; this.saveSetting('captureRotation', this.captureRotation);
          })
        this.toggle($r('app.string.srv_mirror'), () => this.captureMirror, (on: boolean) => {
          this.captureMirror = on; this.saveSetting('captureMirror', on);
        }, false)
  }

  @Builder
  videoSettings() {
    Column() {
      Column() {
        this.preference($r('sys.symbol.camera'), $r('app.string.cap_lens'),
          this.usbSelected ? (this.usbKey ? this.usbName : $r('app.string.lens_picker_usb')) : FACING[this.facingIdx],
          () => this.openLensPicker())
        if (this.usbSelected) { this.usbSettings() } else { this.builtinSettings() }
      }.attributeModifier(hmCard).margin({ top: 8 })
      if (this.usbSelected) {
        if (this.usbKey) {
          HmFootnote($r('app.string.lens_settings_hint', this.usbInfo()))
        }
        Column() {
          this.preference($r('sys.symbol.doc_plaintext'), $r('app.string.usb_probe_title'), '',
            () => this.openPanel('diagnostics'), false)
        }.attributeModifier(hmCard).margin({ top: 12 })
      } else {
        HmFootnote($r('app.string.srv_orientation_hint'))
      }
    }.width('100%').enabled(!this.cameraStarting)
  }

  @Builder
  encoderSettings() {
    Column() {
      Column() {
        this.choice($r('app.string.srv_codec'), CODECS, () => this.codecIdx, (idx: number) => this.selectCodec(idx))
        CameraProfilePicker({ encoderOnly: true, cameraRunning: this.cameraRunning, encoders: this.encoders,
          encoderName: this.encoderName, avcProfile: this.avcProfile, onEncoder: (v: EncoderOption) => this.selectEncoder(v),
          onAvcProfile: (v: number) => this.selectProfile(v) })
        this.field($r('app.string.srv_bitrate'), () => this.videoBitrate, InputType.Number, (v: string) => {
          this.videoBitrate = v; this.saveTuning();
        })
        this.field($r('app.string.srv_key_interval'), () => this.keyframeInterval, InputType.Number, (v: string) => {
          this.keyframeInterval = v; this.saveTuning();
        }, false)
      }.attributeModifier(hmCard).margin({ top: 8 })
      HmFootnote($r('app.string.srv_video_hint'))
    }.width('100%').enabled(!this.cameraStarting)
  }

  @Builder
  networkSettings() {
    Column() {
      Column() {
        this.field($r('app.string.srv_rtsp_port'), () => this.port, InputType.Number, (v: string) => {
          this.port = v;
          const port = settingsPort(v);
          this.fieldNotice(port > 0, 'srv_port_invalid');
          if (port) { this.saveSetting('port', port); this.refreshUrl(); }
        })
        this.field($r('app.string.srv_http_port'), () => this.httpPort, InputType.Number, (v: string) => {
          this.httpPort = v;
          const port = settingsPort(v);
          this.fieldNotice(port > 0, 'srv_port_invalid');
          if (port) this.saveSetting('httpPort', port);
        })
        this.field($r('app.string.srv_path'), () => this.streamPath, InputType.Normal, (v: string) => {
          this.streamPath = v; this.saveSetting('path', v); this.refreshUrl();
        })
        this.field($r('app.string.srv_user'), () => this.user, InputType.Normal, (v: string) => { this.user = v; this.saveSetting('user', v); })
        this.field($r('app.string.srv_password'), () => this.password, InputType.Password,
          (v: string) => { this.password = v; this.saveSetting('password', v); }, false)
      }.attributeModifier(hmCard).margin({ top: 8 })
      HmFootnote($r('app.string.srv_network_hint'))
      HmGroupTitle($r('app.string.svc_ui_legacy'))
      Column() {
        this.action(() => this.allowLegacyVideoPassword ? $r('app.string.srv_legacy_disable') : $r('app.string.srv_legacy_enable'),
          () => true, () => this.configureLegacyVideoPassword(), () => this.allowLegacyVideoPassword ? 'danger' : 'normal')
      }.attributeModifier(hmCard).padding(16)
      HmFootnote($r('app.string.srv_legacy_hint'))
    }.width('100%')
  }

  @Builder
  recordSettings() {
    Column() {
      Column() {
        this.choice($r('app.string.srv_record_video'), [$r('app.string.srv_shared'), 'H.264 / AVC', 'H.265 / HEVC'],
          () => this.recordVideo, (idx: number) => { this.recordVideo = idx; this.saveSetting('recordVideoMode', idx); })
        if (this.recordVideo !== 0) {
          this.field($r('app.string.srv_rec_bitrate'), () => this.recordBitrateKbps, InputType.Number, (v: string) => {
            this.recordBitrateKbps = v; this.saveSetting('recordBitrateKbps', v);
          })
          this.field($r('app.string.srv_rec_gop'), () => this.recordGopMs, InputType.Number, (v: string) => {
            this.recordGopMs = v; this.saveSetting('recordGopMs', v);
          })
        }
        this.choice($r('app.string.srv_record_audio'), [$r('app.string.srv_silent'), $r('app.string.srv_open_mic'),
          $r('app.string.srv_record_mic')], () => this.recordAudio,
          (idx: number) => { this.recordAudio = idx; this.saveSetting('recordAudioMode', idx); }, false)
      }.attributeModifier(hmCard).margin({ top: 8 })
      HmFootnote($r('app.string.srv_record_hint'))
      if (this.recordVideo !== 0) { HmFootnote($r('app.string.srv_reencode_hint')) }
      HmFootnote($r('app.string.srv_record_audio_hint'))
    }.width('100%')
  }

  @Builder
  motionPreferences() {
    this.toggle($r('app.string.srv_limit'), () => this.segFourGb, (on: boolean) => {
      this.segFourGb = on; this.saveSetting('four_gb_limit', on);
    })
    this.field($r('app.string.srv_segment'), () => this.segMinutes, InputType.Number, (v: string) => {
      // Android: up to 4 digits. An empty or non-numeric field keeps the saved length.
      this.segMinutes = v;
      if (/^[0-9]{1,4}$/.test(v.trim())) this.saveSetting('each_segment_length', Number(v.trim()));
    })
    Row({ space: 12 }) {
      Text($r('app.string.srv_motion_hold')).fontSize(16).fontWeight(FontWeight.Medium).fontColor(HM_TEXT).layoutWeight(1)
      TextInput({ text: this.motionTimeout }).width('46%').attributeModifier(hmInput).textAlign(TextAlign.End)
        .type(InputType.Number).accessibilityText($r('app.string.srv_motion_hold'))
        .onChange((v: string) => { this.motionTimeout = v; })
        .onSubmit(() => this.normalizeMotionTimeout()).onBlur(() => this.normalizeMotionTimeout())
    }.width('100%').constraintSize({ minHeight: HM_ROW_MIN_HEIGHT }).padding({ top: 8, bottom: 8 })
  }

  @Builder
  storageSettings() {
    Column() {
      Column() {
        this.action(() => this.copyDownloads ? $r('app.string.srv_download_off') : $r('app.string.srv_download_on'),
          () => !this.authorizingDownload, () => this.toggleDownloadCopies(), () => this.copyDownloads ? 'danger' : 'emphasis')
      }.attributeModifier(hmCard).padding(16).margin({ top: 8 })
      HmFootnote($r('app.string.srv_download_hint'))
    }.width('100%')
  }

  @Builder
  startupSettings() {
    Column() {
      Column() {
        this.toggle($r('app.string.srv_auto_rtsp'), () => this.autoRtsp, (on: boolean) => {
          this.autoRtsp = on; this.saveSetting('auto_rtsp_after_turn_on', on);
        })
        this.toggle($r('app.string.srv_auto_rtmp'), () => this.autoRtmp, (on: boolean) => {
          this.autoRtmp = on; this.saveSetting('auto_rtmp_after_turn_on', on);
        })
        this.toggle($r('app.string.srv_on_connect'), () => this.camOnConnect, (on: boolean) => {
          this.camOnConnect = on; this.saveSetting('start_camera_on_connect', on);
        })
        this.toggle($r('app.string.srv_keep_screen'), () => this.keepScreenOn, (on: boolean) => {
          this.keepScreenOn = on; this.saveSetting('keepScreenOn', on); this.updateKeepScreenOn();
        }, false)
      }.attributeModifier(hmCard).margin({ top: 8 })
      HmFootnote($r('app.string.srv_startup_hint'))
      Column({ space: 12 }) {
        Text($r('app.string.srv_boot_state', this.bootStatus)).fontSize(16).fontColor(HM_TEXT).width('100%')
        this.action(() => $r('app.string.srv_boot_query'), () => true, () => this.checkBootStart())
      }.attributeModifier(hmCard).padding(16).margin({ top: 20 })
    }.width('100%')
  }

  @Builder
  overlaySettings() {
    Column() {
      HmFootnote($r('app.string.srv_ov_hint'))
      HmGroupTitle($r('app.string.svc_ui_osd_text'))
      Column() {
        this.toggle($r('app.string.srv_text_on'), () => this.osdEnabled, (on: boolean) => this.onToggleOsd(on))
        this.choice($r('app.string.srv_text_pos'), OSD_POSITIONS, () => this.osdPositionIdx, (idx: number) => {
          this.osdPositionIdx = idx; this.saveSetting('text_position', idx); this.applyOsd(false);
        })
        this.choice($r('app.string.srv_style'), OSD_FONT_STYLES, () => this.osdFontStyleIdx, (idx: number) => {
          this.osdFontStyleIdx = idx; this.saveSetting('font_style', idx); this.applyOsd(false);
        })
        OsdFontSettings({ font: this.osdFont, onChange: (f: OsdFontOptions) => {
          this.osdFont = f; this.saveSetting('osd_font_size', f.fontSize); this.saveSetting('text_font', f.fontFamily);
          this.saveSetting('osd_font_path', f.fontPath); this.applyOsd(false);
        } })
        this.field($r('app.string.srv_text_pad'), () => this.osdPadding, InputType.Number, (v: string) => {
          this.osdPadding = v; this.saveSetting('osd_padding_int', parseInt(v) || 0); this.applyOsd(false);
        })
        this.field($r('app.string.srv_color'), () => this.osdColor, InputType.Normal, (v: string) => {
          this.osdColor = v;  // Keep the user's text while typing; save only a complete color.
          const color = osdColorValue(v);
          this.fieldNotice(!!color, 'srv_color_invalid');
          if (color) { this.osdColorSaved = color; this.saveSetting('text_color', color); this.applyOsd(false); }
        })
        this.field($r('app.string.srv_custom'), () => this.osdCustomText, InputType.Normal, (v: string) => {
          this.osdCustomText = v; this.saveSetting('text_custom', v); this.applyOsd(false);
        }, false)
      }.attributeModifier(hmCard)
      HmGroupTitle($r('app.string.svc_ui_osd_content'))
      Column() {
        this.toggle($r('app.string.srv_time'), () => this.osdShowTimestamp, (on: boolean) => {
          this.osdShowTimestamp = on; this.saveSetting('display_timestamp', on); this.applyOsd(false);
        })
        this.toggle($r('app.string.srv_device'), () => this.osdShowDevName, (on: boolean) => {
          this.osdShowDevName = on; this.saveSetting('display_dev_name', on); this.applyOsd(false);
        })
        this.toggle($r('app.string.srv_battery'), () => this.osdShowBattery, (on: boolean) => {
          this.osdShowBattery = on; this.saveSetting('display_battery_info', on); this.applyOsd(false);
        })
        this.toggle($r('app.string.srv_location'), () => this.osdShowGps, (on: boolean) => {
          this.osdShowGps = on; this.saveSetting('display_gps_location', on); this.applyOsd(false, on);
        })
        this.choice($r('app.string.srv_speed'), ['km/h', 'mph'], () => this.osdSpeedUnitIdx, (idx: number) => {
          this.osdSpeedUnitIdx = idx; this.osdSpeedMph = idx === 1; this.saveSetting('speed_unit', idx); this.applyOsd(false);
        }, false)
      }.attributeModifier(hmCard)
      HmGroupTitle($r('app.string.svc_ui_osd_watermark'))
      Column() {
        this.toggle($r('app.string.srv_wm_on'), () => this.wmEnabled, (on: boolean) => this.onToggleWatermark(on))
        this.choice($r('app.string.srv_wm_pos'), OSD_POSITIONS, () => this.wmPositionIdx, (idx: number) => {
          this.wmPositionIdx = idx; this.saveSetting('watermark_position', idx); this.applyOsd(false);
        })
        this.field($r('app.string.srv_wm_pad'), () => this.wmPadding, InputType.Number, (v: string) => {
          this.wmPadding = v; this.saveSetting('watermark_padding_int', parseInt(v) || 0); this.applyOsd(false);
        })
        this.field($r('app.string.srv_wm_area'), () => this.wmMaxArea, InputType.Number, (v: string) => {
          this.wmMaxArea = v; this.saveSetting('watermark_max_area_occupied_int', parseInt(v) || 10); this.applyOsd(false);
        }, false)
        Column() {
          this.action(() => $r('app.string.srv_wm_pick'), () => true, () => this.onPickWatermark())
        }.padding({ top: 4, bottom: 12 })
      }.attributeModifier(hmCard)
    }.width('100%')
  }

  // ---------- Preview chrome (drawn over the camera image) ----------

  // A translucent round control over the preview. Bundled PNG glyphs are white.
  @Builder
  toolIcon(icon: Resource, label: () => Resource, run: () => void, enabled: () => boolean = () => true,
    active: () => boolean = () => false) {
    Button({ type: ButtonType.Circle }) {
      Image(icon).width(24).height(24).objectFit(ImageFit.Contain).accessibilityLevel('no')
    }.width(HM_ICON_BUTTON).height(HM_ICON_BUTTON).padding(0).backgroundColor(active() ? BRAND : CONTROL)
      .accessibilityText(label()).enabled(enabled()).onClick(run)
  }

  @Builder
  mediaButton(icon: Resource, label: Resource, run: () => void) {
    Button({ type: ButtonType.Circle }) {
      SymbolGlyph(icon).fontSize(20).fontColor([INK]).accessibilityLevel('no')
    }.width(HM_ICON_BUTTON).height(HM_ICON_BUTTON).padding(0).backgroundColor(CONTROL)
      .accessibilityText(label).onClick(run)
  }

  // Bottom-sheet shortcut: a round glyph above a short label.
  @Builder
  quickAction(icon: Resource, label: () => ResourceStr, spoken: () => Resource, run: () => void,
    active: () => boolean = () => false) {
    Button({ type: ButtonType.Normal }) {
      Column({ space: 6 }) {
        Stack() {
          SymbolGlyph(icon).fontSize(22).fontColor([INK]).accessibilityLevel('no')
        }.width(48).height(48).borderRadius(24).backgroundColor(active() ? LIVE : CONTROL)
        Text(label()).fontSize(12).fontColor(INK).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }.width('100%')
    }.layoutWeight(1).height('auto').padding({ top: 4, bottom: 4 }).borderRadius(12)
      .backgroundColor(Color.Transparent).accessibilityText(spoken()).onClick(run)
  }

  @Builder
  usbPreview() {
    Column() {
      Row({ space: 8 }) {
        SymbolGlyph($r('sys.symbol.video')).fontSize(18).fontColor([INK])
        Text(this.usbStage === 'publishing' ? $r('app.string.lens_picker_usb') : $r('app.string.lens_private'))
          .fontColor(INK).fontSize(14).fontWeight(FontWeight.Medium)
      }.borderRadius(20).backgroundColor(SCRIM).padding({ left: 14, right: 14, top: 8, bottom: 8 })
        .margin({ top: 16 })
      Blank().layoutWeight(1)
      if (this.usbStage !== 'preview') {
        LoadingProgress().width(42).height(42).color(INK)
        Text(this.usbStage === 'publishing' ? $r('app.string.lens_publishing') : $r('app.string.lens_opening'))
          .fontSize(16).fontColor(INK).padding(10).borderRadius(16).backgroundColor(SCRIM)
        Blank().layoutWeight(1)
      }
      Column({ space: 12 }) {
        Row({ space: 12 }) {
          Text(this.usbName).fontSize(17).fontWeight(FontWeight.Medium).fontColor(HM_TEXT)
            .layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.usbStage === 'preview') {
            Text(this.usbInfo()).fontSize(13).fontColor(HM_TEXT_SECONDARY)
          }
        }.width('100%')
        if (this.usbStage === 'preview') {
          Text(this.running ? $r('app.string.lens_share_hint') : $r('app.string.lens_local_hint'))
            .fontSize(14).fontColor(HM_TEXT_SECONDARY).width('100%')
        }
        Row({ space: 12 }) {
          Button($r('app.string.srv_cancel')).attributeModifier(hmSecondaryButton).layoutWeight(1)
            .id('cancelUsbPreview').onClick(() => { this.stopUsb(); this.openLensPicker(); })
          if (this.usbStage === 'preview') {
            Button(this.running ? $r('app.string.lens_share') : $r('app.string.lens_use'))
              .id('acceptUsbPreview').attributeModifier(hmPrimaryButton).layoutWeight(1.7)
              .onClick(() => this.acceptUsb())
          }
        }.width('100%')
      }.padding({ top: 20, bottom: 24, left: 16, right: 16 }).width('100%').constraintSize({ maxWidth: 560 })
        .borderRadius({ topLeft: 24, topRight: 24 }).backgroundColor(HM_BG)
    }.width('100%').height('100%').backgroundColor(this.usbStage === 'opening' ? Color.Black : Color.Transparent)
  }

  @Builder
  usbLostPanel() {
    Column({ space: 10 }) {
      Stack() {
        SymbolGlyph($r('sys.symbol.exclamationmark_circle')).fontSize(28).fontColor([ARMED])
      }.width(56).height(56).borderRadius(28).backgroundColor('#33FFB020')
      Text(this.usbIssue).fontSize(20).fontWeight(FontWeight.Medium).fontColor(INK)
      if (this.usbResult) { Text(this.usbResult).fontSize(14).fontColor(MUTED).textAlign(TextAlign.Center) }
      Button($r('app.string.lens_rescan')).attributeModifier(hmPrimaryButton).id('rescanUsb')
        .onClick(() => { this.openLensPicker(); this.refreshLenses(); })
      Button($r('app.string.lens_other')).fontColor('#91BCFF').fontSize(15)
        .backgroundColor(Color.Transparent).onClick(() => this.openLensPicker())
    }.width('100%').padding(12)
  }

  @Builder
  sourceStatus() {
    if (this.usbFound !== '') {
      Button({ type: ButtonType.Normal }) {
        Row({ space: 12 }) {
          SymbolGlyph($r('sys.symbol.video')).fontSize(22).fontColor([INK])
          Column({ space: 2 }) {
            Text($r('app.string.lens_found')).fontSize(15).fontWeight(FontWeight.Medium).fontColor(INK)
            Text(this.usbFound).fontSize(13).fontColor(MUTED).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Text($r('app.string.lens_view')).fontSize(14).fontColor('#91BCFF')
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor([INK])
        }.width('100%').padding(14)
      }.width('92%').constraintSize({ maxWidth: 520 }).height('auto').padding(0).borderRadius(18)
        .backgroundColor('#F01D2026').margin({ bottom: 10 }).id('usbFound').onClick(() => this.openLensPicker())
    }
    if (this.cameraRunning || this.usbStage === 'local') {
      Row({ space: 10 }) {
        Button({ type: ButtonType.Capsule }) {
          Row({ space: 6 }) {
            Text(this.usbSelected ? this.usbInfo() : `${this.cameraWidth} × ${this.cameraHeight}`)
              .fontSize(13).fontColor(INK)
            SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(12).fontColor([MUTED])
          }.padding({ left: 12, right: 12 })
        }.height(40).padding(0).backgroundColor(SCRIM).id('activeLensSettings').onClick(() => this.openPreference('camera'))
        Blank().layoutWeight(1)
        if (this.usbStage === 'local') {
          Button($r('app.string.srv_camera_stop')).height(40).fontSize(14).fontColor(INK)
            .backgroundColor(SCRIM).onClick(() => this.stopUsb())
        } else if (!this.motionEnabled) {
          Button({ type: ButtonType.Circle }) {
            Stack() {
              Row().width(16).height(16).borderRadius(this.recording ? 3 : 8).backgroundColor(LIVE)
            }.width(32).height(32).borderWidth(2).borderColor(INK).borderRadius(16)
          }.width(44).height(44).backgroundColor(SCRIM).padding(0).id('previewRecord')
            .accessibilityText(this.recording ? $r('app.string.srv_record_stop') : $r('app.string.srv_record_start'))
            .enabled(!this.cameraStarting).onClick(() => this.onToggleRecord())
        }
      }.width('100%').constraintSize({ maxWidth: 560 }).padding({ left: 16, right: 16, bottom: 8 })
    }
  }

  @Builder
  previewChrome() {
    Column() {
      Row({ space: 5 }) {
        this.mediaButton($r('sys.symbol.arrow_left'), $r('app.string.svc_ui_back'),
          () => { if (!this.onBackPress()) router.back(); })
        Button({ type: ButtonType.Capsule }) {
          Row({ space: 5 }) {
            Image($r('app.media.svc_ui_switch_webcam')).width(19).height(19).objectFit(ImageFit.Contain).accessibilityLevel('no')
            Text(this.usbSelected ? 'USB' : FACING[this.facingIdx]).fontSize(14).fontColor(INK)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1).textAlign(TextAlign.Center)
            SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(12).fontColor([INK])
          }.width('100%').padding({ left: 9, right: 9 })
        }.height(40).width(this.usbSelected ? 108 : 96).flexShrink(1).id('lensPicker')
          .padding(0).backgroundColor(CONTROL).enabled(!this.cameraStarting)
          .accessibilityText($r('app.string.lens_picker_title')).onClick(() => this.openLensPicker())
        Blank().layoutWeight(1)
        this.toolIcon($r('app.media.svc_ui_motion_detection'), () => this.motionEnabled ? $r('app.string.srv_motion_stop') : $r('app.string.srv_motion_start'),
          () => this.onToggleMotion(), () => !this.cameraStarting && (!this.usbSelected || this.cameraRunning), () => this.motionEnabled)
        if (!this.usbSelected) {
          this.toolIcon($r('app.media.svc_ui_flash_on'), () => $r('app.string.svc_ui_torch'),
            () => this.togglePreviewTorch(), () => this.torchAvailable())
        }
        this.toolIcon($r('app.media.svc_ui_imagesize'), () => $r('app.string.svc_ui_size_fps'), () => this.openPreference('camera'))
        this.mediaButton($r('sys.symbol.dot_grid_2x2'), $r('app.string.svc_ui_more'), () => { this.overflowOpen = true; })
      }.width('100%').padding({ left: 10, right: 10, top: 8, bottom: 16 })
        .linearGradient({ angle: 180, colors: [['#99000000', 0], ['#00000000', 1]] })
      if (this.motionEnabled || this.recording) {
        Row({ space: 6 }) {
          Circle().width(8).height(8).fill(this.recording || this.motionRecording ? LIVE : ARMED)
          Text(this.recording ? $r('app.string.srv_manual_active') : this.motionRecording ?
            $r('app.string.srv_motion_recording') : $r('app.string.srv_motion_active')).fontSize(13).fontColor(INK)
        }.alignSelf(ItemAlign.Start).margin({ left: 16 }).padding({ left: 10, right: 12, top: 5, bottom: 5 })
          .borderRadius(14).backgroundColor(SCRIM)
      }
      Column({ space: 12 }) {
        if (this.usbStage === 'lost') {
          this.usbLostPanel()
        } else if (this.usbSelected && this.usbStage === 'idle' && !this.patternRunning) {
          SymbolGlyph($r('sys.symbol.video')).fontSize(34).fontColor([MUTED]).accessibilityLevel('no')
          Text($r('app.string.lens_waiting')).fontSize(16).fontColor(INK)
          Button($r('app.string.lens_picker_title')).attributeModifier(hmPrimaryButton).onClick(() => this.openLensPicker())
        } else if (!this.cameraRunning && this.usbStage !== 'local') {
          Stack() {
            SymbolGlyph(this.patternRunning ? $r('sys.symbol.rectangle_split_2x1') : $r('sys.symbol.camera_slash'))
              .fontSize(28).fontColor([MUTED]).accessibilityLevel('no')
          }.width(64).height(64).borderRadius(32).backgroundColor(CONTROL)
          Text(this.patternRunning ? $r('app.string.srv_pattern_preview') : $r('app.string.srv_no_preview'))
            .fontColor(INK).fontSize(16).textAlign(TextAlign.Center)
          if (this.running && !this.patternRunning) {
            Button(this.cameraStarting ? $r('app.string.srv_camera_starting') : $r('app.string.srv_camera_start'),
              { type: ButtonType.Capsule }).height(40).padding({ left: 24, right: 24 }).fontSize(16)
              .fontWeight(FontWeight.Medium).fontColor(INK).backgroundColor(BRAND)
              .enabled(!this.cameraStarting).onClick(() => this.requestCameraStart())
          }
        }
      }.layoutWeight(1).width('100%').justifyContent(FlexAlign.Center).clip(true)
      this.sourceStatus()
      Scroll() {
        Column({ space: 14 }) {
          Row({ space: 12 }) {
            Circle().width(10).height(10).fill(this.running ? ONLINE : MUTED)
            Column({ space: 2 }) {
              Text($r('app.string.srv_title')).fontSize(16).fontWeight(FontWeight.Medium).fontColor(INK)
              Text(this.usbStage === 'local' ? $r('app.string.lens_private') :
                this.running && this.usbStage === 'lost' ? $r('app.string.lens_waiting_service') :
                this.running ? $r('app.string.srv_rtsp_active') : $r('app.string.srv_rtsp_idle'))
                .fontSize(12).fontColor(MUTED)
            }.layoutWeight(1).alignItems(HorizontalAlign.Start)
            Button(this.usbStage === 'local' ? $r('app.string.lens_start_share') :
              this.running ? $r('app.string.srv_stop') : $r('app.string.srv_start'), { type: ButtonType.Capsule })
              .height(36).padding({ left: 16, right: 16 }).fontSize(14).fontWeight(FontWeight.Medium)
              .fontColor(INK).backgroundColor(this.running ? CONTROL : BRAND)
              .id('toggleLocalService').onClick(() => {
                if (this.usbStage === 'local') {
                  if (!this.running) this.onStartServer();
                  if (this.running) this.acceptUsb();
                } else if (this.running) this.onStopServer();
                else this.onStartServer();
              })
          }.width('100%')
          Button({ type: ButtonType.Normal }) {
            Row({ space: 10 }) {
              SymbolGlyph($r('sys.symbol.link')).fontSize(18).fontColor([MUTED]).accessibilityLevel('no')
              Column({ space: 2 }) {
                Text(this.rtspUrl).fontColor(INK).fontSize(14).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                if (this.httpRunning) {
                  Text(this.httpUrl).fontColor(MUTED).fontSize(12).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                }
              }.layoutWeight(1).alignItems(HorizontalAlign.Start)
              SymbolGlyph($r('sys.symbol.square_on_square_fill')).fontSize(16).fontColor([MUTED]).accessibilityLevel('no')
            }.width('100%').padding({ left: 12, right: 12, top: 10, bottom: 10 })
          }.width('100%').height('auto').padding(0).borderRadius(14).backgroundColor(CONTROL)
            .accessibilityText($r('app.string.svc_ui_tap_copy')).onClick(() => this.copyRtspAddress())
          if (this.serviceNotice !== '') {
            Row({ space: 8 }) {
              SymbolGlyph($r('sys.symbol.exclamationmark_circle')).fontSize(16).fontColor([INK]).accessibilityLevel('no')
              Text(this.serviceNotice).fontColor(INK).fontSize(13).layoutWeight(1)
            }.width('100%').padding(10).borderRadius(14).backgroundColor('#B3E84026').alignItems(VerticalAlign.Top)
          }
          Row() {
            this.quickAction($r('sys.symbol.dot_radiowaves_left_and_right'),
              () => this.rtmpState === 'idle' ? 'RTMP' : $r('app.string.svc_ui_rtmp_active'),
              () => $r('app.string.srv_rtmp'), () => this.openPanel('publish'), () => this.rtmpState !== 'idle')
            this.quickAction($r('sys.symbol.link'), () => $r('app.string.svc_ui_connect'),
              () => $r('app.string.srv_addresses'), () => this.openPanel('addresses'))
            this.quickAction($r('sys.symbol.qrcode'), () => $r('app.string.svc_ui_share'),
              () => $r('app.string.svc_ui_share'), () => this.openPanel('share'))
            this.quickAction($r('sys.symbol.person_2'), () => $r('app.string.svc_ui_clients', this.viewerTotal),
              () => $r('app.string.srv_clients', this.viewerTotal), () => this.showViewerCounts(), () => this.viewerTotal > 0)
          }.width('100%')
        }.width('100%').padding({ left: 16, right: 16, top: 16, bottom: 12 })
      }.width('100%').constraintSize({ maxWidth: 560, maxHeight: '55%' }).scrollBar(BarState.Off)
        .backgroundColor(SCRIM).borderRadius({ topLeft: 24, topRight: 24 })
    }.width('100%').height('100%').backgroundColor(this.cameraRunning || this.usbStage === 'local' ? Color.Transparent : '#000000')
      .enabled(!this.overflowOpen && !this.lensPickerOpen)
      .accessibilityLevel(this.overflowOpen || this.lensPickerOpen ? 'no-hide-descendants' : 'auto')
  }

  @Builder
  menuItem(icon: Resource, label: Resource, run: () => void) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 12 }) {
        SymbolGlyph(icon).fontSize(20).fontColor([HM_TEXT]).accessibilityLevel('no')
        Text(label).fontSize(16).fontColor(HM_TEXT).layoutWeight(1).maxLines(2)
      }.width('100%').padding({ left: 12, right: 12 }).constraintSize({ minHeight: 48 })
    }.width('100%').height('auto').padding(0).borderRadius(12).backgroundColor(Color.Transparent)
      .accessibilityText(label).onClick(run)
  }

  @Builder
  overflowMenu() {
    Stack({ alignContent: Alignment.TopEnd }) {
      Column().width('100%').height('100%').backgroundColor(HM_MASK)
        .accessibilityText($r('app.string.svc_ui_close_menu')).onClick(() => { this.overflowOpen = false; })
      Scroll() {
        Column() {
          this.menuItem($r('sys.symbol.record_circle'), $r('app.string.srv_capture'), () => this.openPanel('capture'))
          this.menuItem($r('sys.symbol.rectangle_ratio_16_to_9'), $r('app.string.svc_ui_size_fps'), () => this.openPreference('camera'))
          this.menuItem($r('sys.symbol.play_circle'), $r('app.string.srv_playback'), () => {
            this.overflowOpen = false; router.pushUrl({ url: 'pages/Playback' });
          })
          this.menuItem($r('sys.symbol.doc_plaintext'), $r('app.string.svc_ui_diagnostics'), () => this.openPanel('diagnostics'))
          this.menuItem($r('sys.symbol.gearshape'), $r('app.string.srv_settings'), () => this.openPanel('settings'))
        }.width('100%').padding(4)
      }.width(240).constraintSize({ maxWidth: '86%', maxHeight: '90%' }).margin({ top: 56, right: 16 })
        .backgroundColor(HM_POPUP).borderRadius(20).shadow(ShadowStyle.OUTER_DEFAULT_MD).scrollBar(BarState.Off)
    }.width('100%').height('100%')
  }

  @Builder
  panelLayer() {
    Column() {
      Row({ space: 12 }) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.arrow_left')).fontSize(20).fontColor([HM_TEXT]).accessibilityLevel('no')
        }.width(HM_ICON_BUTTON).height(HM_ICON_BUTTON).padding(0).backgroundColor(HM_FILL)
          .accessibilityText($r('app.string.svc_ui_back'))
          .onClick(() => { if (!this.onBackPress()) router.back(); })
        Text(this.panelTitle()).fontSize(20).fontWeight(FontWeight.Bold).fontColor(HM_TEXT).layoutWeight(1)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }.width('100%').height(HM_TITLE_BAR_HEIGHT).padding({ left: 16, right: 16 })
      Scroll() {
        Column() {
          if (this.serviceNotice !== '') {
            Row({ space: 8 }) {
              SymbolGlyph($r('sys.symbol.exclamationmark_circle')).fontSize(18).fontColor([HM_WARNING]).accessibilityLevel('no')
              Text(this.serviceNotice).fontSize(14).fontColor(HM_TEXT).layoutWeight(1)
            }.width('100%').padding(12).margin({ top: 8 }).borderRadius(16).backgroundColor(HM_WARNING_TINT)
              .alignItems(VerticalAlign.Top)
          }
          if (this.panel === 'settings' && this.settingsGroup === 'root') { this.settingsHome() }
          else if (this.panel === 'addresses') { this.addressPanel() }
          else if (this.panel === 'share') { this.sharePanel() }
          else if (this.panel === 'capture') { this.capturePanel() }
          else if (this.panel === 'publish') { this.publishPanel() }
          else if (this.panel === 'diagnostics') { this.diagnosticsPanel() }
          else if (this.settingsGroup === 'camera') { this.videoSettings() }
          else if (this.settingsGroup === 'encoder' && this.usbSelected) { HmFootnote($r('app.string.lens_avc')) }
          else if (this.settingsGroup === 'encoder') { this.encoderSettings() }
          else if (this.settingsGroup === 'overlay') { this.overlaySettings() }
          else if (this.settingsGroup === 'network') { this.networkSettings() }
          else if (this.settingsGroup === 'storage') { this.storageSettings() }
          else if (this.settingsGroup === 'record') { this.recordSettings() }
          else if (this.settingsGroup === 'audio') { this.audioSettings() }
          else if (this.settingsGroup === 'startup') { this.startupSettings() }
        }.width('100%').constraintSize({ maxWidth: 720 }).padding({ left: 16, right: 16, bottom: 32 })
      }.layoutWeight(1).width('100%').align(Alignment.Top).scrollBar(BarState.Auto).edgeEffect(EdgeEffect.Spring)
    }.width('100%').height('100%').backgroundColor(HM_BG)
  }

  buttonStyle(kind: ActionKind): AttributeModifier<ButtonAttribute> {
    if (kind === 'emphasis') return hmPrimaryButton;
    if (kind === 'danger') return hmDangerButton;
    return hmSecondaryButton;
  }

  build() {
    Stack() {
      // Native preview ownership belongs to this page, never to a panel, menu or scroll cell.
      XComponent({ id: 'cameraPreview', type: 'surface', libraryname: 'streaming' })
        .width('100%').height('100%').renderFit(RenderFit.RESIZE_CONTAIN).backgroundColor('#000000').accessibilityLevel('no')
      if (this.panel === 'preview') {
        if (this.usbStage === 'opening' || this.usbStage === 'preview' || this.usbStage === 'publishing') {
          this.usbPreview()
        } else {
          this.previewChrome()
        }
      } else { this.panelLayer() }
      if (this.overflowOpen) { this.overflowMenu() }
      if (this.lensPickerOpen) {
        LensPickerSheet({ devices: this.devices, lenses: this.usbLenses, facing: this.facingIdx,
          deviceId: this.activeDeviceId || this.deviceId, usbSelected: this.usbSelected,
          usbKey: this.usbKey, busy: this.cameraStarting, notice: this.lensNotice,
          onUsb: (lens: UsbLens) => this.pickUsb(lens),
          onBuiltin: (device: CameraDeviceOption) => this.pickBuiltin(device),
          onRefresh: () => this.refreshLenses(), onDismiss: () => this.dismissLensPicker() })
      }
    }.width('100%').height('100%').backgroundColor('#000000')
  }
}
