import { abilityAccessCtrl, common } from '@kit.AbilityKit';
import { BusinessError, usbManager } from '@kit.BasicServicesKit';
import { camera } from '@kit.CameraKit';
import { CameraResolution, parseCameraResolutions, selectCameraResolution } from '../model/CameraCapabilities';
import { CameraProbeStatus, RtspServer } from '../model/RtspServer';
import { HmListRow } from './HmListRow';
import { HM_SUCCESS, HM_TEXT, HM_TEXT_SECONDARY, HmBanner, hmCard, hmDangerButton,
  hmPrimaryButton, hmSecondaryButton } from './HarmonyTheme';

function videoDevices(): usbManager.USBDevice[] | undefined {
  try {
    if (!canIUse('SystemCapability.USB.USBManager')) return undefined;
    return usbManager.getDevices().filter((device) => device.configs.some((config) =>
      config.interfaces.some((iface) => iface.clazz === 0x0E)));
  } catch (_) {
    return undefined;
  }
}

function hasVideoStream(device: usbManager.USBDevice): boolean {
  return device.configs.some((config) =>
    config.interfaces.some((iface) => iface.clazz === 0x0E && iface.subClass === 2));
}

@Component
export struct UsbCameraDiagnostics {
  @Require server?: RtspServer;
  @Require requestCameraPermission: () => Promise<boolean> = () => Promise.resolve(false);
  onActiveChange: (active: boolean) => void = () => {};
  @State private ids: string[] = [];
  @State private selected: string = '';
  @State private sizes: CameraResolution[] = [];
  @State private selectedSize: CameraResolution | undefined = undefined;
  @State private busCount: number = -1;
  @State private devices: usbManager.USBDevice[] = [];
  @State private source: string = 'usb';
  @State private granted: boolean = false;
  @State private pending: boolean = false;
  @State private status: CameraProbeStatus = { phase: 'idle', frames: 0, firstFrameMs: 0, error: '' };
  @State private notice: ResourceStr = '';
  private manager?: camera.CameraManager;
  private visible: boolean = false;
  private ticket: number = 0;
  private pollId: number = -1;

  aboutToAppear(): void {
    this.visible = true;
    this.refresh();
  }

  aboutToDisappear(): void {
    this.visible = false;
    this.ticket++;
    this.clearPoll();
    try {
      this.manager?.off('cameraStatus', this.onCameraStatus);
    } catch (_) {}
    this.manager = undefined;
    this.server?.stopCameraProbe();
  }

  private onCameraStatus = (error: BusinessError, event: camera.CameraStatusInfo): void => {
    if (!this.visible || error || !event || (this.source !== 'usb' && (this.pending || this.active()))) return;
    const id = event.camera.cameraId;
    // Opening the input ourselves also emits UNAVAILABLE.
    if (this.pending && id === this.selected && event.status === camera.CameraStatus.CAMERA_STATUS_APPEAR) {
      this.disconnected();
    }
    if (event.status === camera.CameraStatus.CAMERA_STATUS_DISAPPEAR && id === this.selected) {
      if (this.pending || this.active()) this.disconnected();
      this.choose('');
    }
    if (!this.active() && !this.pending) this.refresh();
  };

  private usbIds(): string[] {
    if (!this.manager) return [];
    const devices = this.manager.getSupportedCameras();
    return devices.filter((device: camera.CameraDevice) =>
      device.connectionType === camera.ConnectionType.CAMERA_CONNECTION_USB_PLUGIN &&
      device.cameraId.length > 0 &&
      devices.filter((d: camera.CameraDevice) => d.cameraId === device.cameraId).length === 1)
      .map((device: camera.CameraDevice) => device.cameraId);
  }

  private refresh(): void {
    const video = videoDevices();
    this.busCount = video?.length ?? -1;
    this.devices = video?.filter(hasVideoStream) ?? [];
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      this.granted = abilityAccessCtrl.createAtManager().checkAccessTokenSync(ctx.applicationInfo.accessTokenId,
        'ohos.permission.CAMERA') === 0;
      if (!this.manager) {
        const manager = camera.getCameraManager(ctx);
        manager.on('cameraStatus', this.onCameraStatus);
        this.manager = manager;
      }
      this.ids = this.usbIds();
      this.choose(this.ids.includes(this.selected) ? this.selected : this.ids[0] ?? '');
    } catch (_) {
      this.ids = [];
      this.choose('');
      if (this.granted) this.notice = $r('app.string.usb_probe_query_error');
    }
  }

  private choose(id: string): void {
    const previous = this.selected === id ? this.selectedSize : undefined;
    this.selected = id;
    this.sizes = id && this.granted && this.server ? parseCameraResolutions(this.server.usbCameraResolutions(id)) : [];
    const preferred = previous ?? this.sizes.find((s: CameraResolution) => s.width === 1280 && s.height === 720);
    this.selectedSize = selectCameraResolution(this.sizes, preferred?.width ?? 640, preferred?.height ?? 480);
  }

  private active(): boolean {
    return this.status.phase === 'starting' || this.status.phase === 'running' || this.status.phase === 'stopping';
  }

  private async requestUvc(device: usbManager.USBDevice): Promise<void> {
    if (!this.visible || this.pending || this.active()) return;
    this.notice = '';
    this.source = 'uvc';
    const request = ++this.ticket;
    this.pending = true;
    try {
      if (!usbManager.hasRight(device.name) && !(await usbManager.requestRight(device.name))) {
        if (this.ticket === request) this.notice = $r('app.string.uvc_denied');
        return;
      }
      if (!this.visible || this.ticket !== request) return;
      const current = usbManager.getDevices().find((d) => d.name === device.name && hasVideoStream(d) &&
        d.busNum === device.busNum && d.devAddress === device.devAddress &&
        d.vendorId === device.vendorId && d.productId === device.productId);
      if (!current || !usbManager.hasRight(current.name)) {
        this.notice = $r('app.string.usb_probe_changed');
        return;
      }
      const pipe = usbManager.connectDevice(current);
      try {
        const raw = usbManager.getRawDescriptor(pipe);
        const fd = usbManager.getFileDescriptor(pipe);
        // USB Manager also uses positive service error codes for this API.
        if (!raw || !raw.length || fd <= 0 || fd === 88080486 || fd === 88080488) {
          this.notice = $r('app.string.uvc_open_failed');
          return;
        }
        if (!this.server?.startUvcProbe(fd, raw)) {
          this.notice = $r('app.string.usb_probe_rejected');
          return;
        }
        this.watch();
      } finally {
        // The worker duplicates the authorized descriptor before returning.
        usbManager.closePipe(pipe);
      }
    } catch (e) {
      if (this.ticket === request) this.notice = 'UVC ' + (e as BusinessError).code + ' ' + (e as BusinessError).message;
    } finally {
      if (this.ticket === request) this.pending = false;
    }
  }

  private async requestUsb(): Promise<void> {
    if (!this.visible || this.pending || this.active()) return;
    this.notice = '';
    this.source = 'usb';
    const id = this.selected;
    const size = this.selectedSize;
    const request = ++this.ticket;
    this.pending = true;
    let allowed = false;
    try {
      allowed = await this.requestCameraPermission();
    } catch (_) {}
    if (!this.visible || request !== this.ticket) return;
    this.pending = false;
    this.refresh();
    if (!allowed || !this.granted) {
      this.notice = $r('app.string.srv_camera_perm');
      return;
    }
    // A permission-only tap never opens a device selected by the new enumeration.
    if (!id || !size) return;
    if (id !== this.selected || size.width !== this.selectedSize?.width || size.height !== this.selectedSize?.height) {
      this.notice = $r('app.string.usb_probe_changed');
      return;
    }
    this.start(false, id, size.width, size.height);
  }

  private start(pattern: boolean, id: string, width: number, height: number): void {
    if (!this.visible || this.pending || this.active()) return;
    this.notice = '';
    this.source = pattern ? 'pattern' : 'usb';
    if (!this.server?.startCameraProbe(pattern, id, width, height)) {
      this.notice = $r('app.string.usb_probe_rejected');
      return;
    }
    this.watch();
  }

  private watch(): void {
    this.status = { phase: 'starting', frames: 0, firstFrameMs: 0, error: '' };
    this.pollId = setInterval(() => this.poll(), 500);
    this.onActiveChange(true);
  }

  private poll(): void {
    if (!this.visible || !this.server) return;
    this.status = this.server.cameraProbeStatus();
    if (!this.active()) {
      this.clearPoll();
      this.refresh();
    } else if (this.source === 'usb' && this.status.phase !== 'stopping') {
      try {
        if (!this.usbIds().includes(this.selected)) this.disconnected();
      } catch (_) {
        // A transient query failure does not establish physical removal.
      }
    }
  }

  private clearPoll(): void {
    if (this.pollId < 0) return;
    clearInterval(this.pollId);
    this.pollId = -1;
    this.onActiveChange(false);
  }

  private disconnected(): void {
    this.notice = $r('app.string.usb_probe_changed');
    this.stop();
  }

  private stop(): void {
    this.ticket++;
    this.pending = false;
    if (!this.active() || this.status.phase === 'stopping') return;
    this.server?.stopCameraProbe();
    this.status.phase = 'stopping';
  }

  private lensMenu(): MenuElement[] {
    return this.ids.map((id: string): MenuElement => {
      return { value: `USB · ${id}`, action: () => {
        if (!this.active() && !this.pending && this.ids.includes(id)) this.choose(id);
      } };
    });
  }

  private sizeMenu(): MenuElement[] {
    const id = this.selected;
    return this.sizes.map((size: CameraResolution): MenuElement => {
      return { value: `${size.width} × ${size.height}`, action: () => {
        if (!this.active() && !this.pending && this.selected === id) this.selectedSize = size;
      } };
    });
  }

  build() {
    Column({ space: 10 }) {
      if (!this.active() || this.source === 'usb') {
        if (this.ids.length > 0) {
          HmListRow({ title: $r('app.string.cap_lens'), summary: `USB · ${this.selected}`,
            showArrow: !this.active() && !this.pending })
            .enabled(!this.active() && !this.pending).bindMenu(this.lensMenu())
          if (this.granted) {
            HmListRow({ title: $r('app.string.cap_size'),
              summary: this.selectedSize ? `${this.selectedSize.width} × ${this.selectedSize.height}` : $r('app.string.cap_no_sizes'),
              showArrow: !!this.selectedSize && !this.active() && !this.pending })
              .enabled(!!this.selectedSize && !this.active() && !this.pending).bindMenu(this.sizeMenu())
          }
        } else if (!this.devices.length) {
          Text($r('app.string.usb_probe_empty')).fontSize(15).fontColor(HM_TEXT).width('100%')
        }
        if (this.busCount >= 0) {
          Text($r('app.string.usb_probe_bus', this.busCount)).fontSize(14).fontColor(HM_TEXT_SECONDARY).width('100%')
        }
      }
      if (this.notice !== '') {
        HmBanner(this.notice)
      } else if (this.status.phase === 'failed') {
        HmBanner(this.status.error || $r('app.string.usb_probe_failed'))
      }
      if (this.active() || this.pending) {
        if (this.pending) {
          Text(this.source === 'uvc' ? $r('app.string.uvc_pending') : $r('app.string.usb_probe_pending'))
            .fontColor(HM_TEXT_SECONDARY)
        } else {
          if (this.status.description) {
            Text(this.status.description).fontSize(15).fontColor(HM_TEXT)
          }
          Text(this.status.phase === 'running' ? $r('app.string.usb_probe_running', this.status.frames,
            this.status.firstFrameMs) : this.status.phase === 'stopping' ? $r('app.string.usb_probe_stopping') :
            $r('app.string.usb_probe_starting')).fontSize(15)
            .fontColor(this.status.phase === 'running' ? HM_SUCCESS : HM_TEXT_SECONDARY)
          Text(`rtsp://127.0.0.1:18556/${this.source}`)
            .fontSize(14).fontColor(HM_TEXT).copyOption(CopyOptions.LocalDevice)
        }
        Button($r('app.string.usb_probe_stop')).id('usbProbeStop').attributeModifier(hmDangerButton)
          .width('100%').enabled(this.status.phase !== 'stopping').onClick(() => this.stop())
      } else {
        if (this.busCount > 0) {
          ForEach(this.devices, (device: usbManager.USBDevice) => {
            Button($r('app.string.uvc_start', this.devices.length > 1 ? device.name : device.productName || device.name))
              .id('uvcStart').attributeModifier(hmPrimaryButton).width('100%').onClick(() => this.requestUvc(device))
          }, (device: usbManager.USBDevice) => `${device.name}:${device.vendorId}:${device.productId}`)
        }
        if ((!this.granted && (this.ids.length > 0 || !this.devices.length)) || this.selectedSize) {
          Button(this.granted ? $r('app.string.usb_probe_start') : $r('app.string.usb_probe_allow'))
            .id('usbProbeStart').attributeModifier(hmPrimaryButton).width('100%').onClick(() => this.requestUsb())
        }
        Row({ space: 8 }) {
          Button($r('app.string.usb_probe_refresh')).attributeModifier(hmSecondaryButton).layoutWeight(1)
            .onClick(() => { this.notice = ''; this.refresh(); })
          Button($r('app.string.usb_probe_pattern')).id('usbProbePattern').attributeModifier(hmSecondaryButton)
            .layoutWeight(1).onClick(() => this.start(true, '', 640, 480))
        }.width('100%')
      }
    }.attributeModifier(hmCard).padding(12)
  }
}
