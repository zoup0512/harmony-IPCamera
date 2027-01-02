import { common } from '@kit.AbilityKit';
import { BusinessError, commonEventManager, usbManager } from '@kit.BasicServicesKit';
import { camera } from '@kit.CameraKit';

export interface UsbLens {
  key: string;
  name: string;
  cameraId: string;
}

interface UsbAddress {
  name: string;
  busNum: number;
  devAddress: number;
  vendorId: number;
  productId: number;
}

interface Attachment {
  lens: UsbLens;
  device?: UsbAddress;
}

// Device addresses and CameraKit IDs may be reused immediately after a detach.
let nextConnection: number = 0;

function sameDevice(a: UsbAddress, b: usbManager.USBDevice): boolean {
  return a.name === b.name && a.busNum === b.busNum && a.devAddress === b.devAddress &&
    a.vendorId === b.vendorId && a.productId === b.productId;
}

function directDevices(): usbManager.USBDevice[] {
  if (!canIUse('SystemCapability.USB.USBManager')) return [];
  const devices = usbManager.getDevices();
  return devices.filter((d) => d.name.length > 0 &&
    devices.filter((other) => other.name === d.name).length === 1 &&
    d.configs.some((config) => config.interfaces.some((iface) =>
      iface.clazz === 0x0E && iface.subClass === 2 && iface.endpoints.some((ep) =>
        (ep.address & 0x80) !== 0 && (ep.attributes & 3) === 1))));
}

function cameraIds(manager: camera.CameraManager): string[] {
  const devices = manager.getSupportedCameras();
  return devices.filter((d) => d.connectionType === camera.ConnectionType.CAMERA_CONNECTION_USB_PLUGIN &&
    d.cameraId.length > 0 && devices.filter((other) => other.cameraId === d.cameraId).length === 1)
    .map((d) => d.cameraId);
}

function matchesRemoval(device: UsbAddress, data: string): boolean {
  if (device.name === data) return true;
  try {
    const removed = JSON.parse(data) as usbManager.USBDevice;
    return device.name === removed.name ||
      (device.busNum === removed.busNum && device.devAddress === removed.devAddress);
  } catch (_) {
    return false;
  }
}

export class UsbLenses {
  private manager?: camera.CameraManager;
  private subscriber?: commonEventManager.CommonEventSubscriber;
  private timer: number = -1;
  private changed?: (lenses: UsbLens[]) => void;
  private attached: Attachment[] = [];
  private pendingKey: string = '';

  start(ctx: common.UIAbilityContext, changed: (lenses: UsbLens[]) => void): void {
    this.stop();
    this.changed = changed;
    try {
      this.manager = camera.getCameraManager(ctx);
      this.manager.on('cameraStatus', this.cameraEvent);
    } catch (_) {}
    try {
      const subscriber = commonEventManager.createSubscriberSync({
        events: [commonEventManager.Support.COMMON_EVENT_USB_DEVICE_ATTACHED,
          commonEventManager.Support.COMMON_EVENT_USB_DEVICE_DETACHED]
      });
      this.subscriber = subscriber;
      commonEventManager.subscribe(subscriber, (error: BusinessError, event: commonEventManager.CommonEventData) => {
        if (error || !event || subscriber !== this.subscriber) return;
        if (event.event === commonEventManager.Support.COMMON_EVENT_USB_DEVICE_DETACHED) {
          const removed = this.attached.find((a) => a.device && matchesRemoval(a.device, event.data ?? ''));
          // Some versions of the event omit the device. Invalidate a pending
          // permission result in that case, but don't interrupt another feed.
          this.refreshAfterRemoval(removed?.lens.key ?? this.pendingKey);
        } else {
          this.refresh();
        }
      });
    } catch (_) {}
    this.timer = setInterval(() => this.refresh(), 2000);
    this.refresh();
  }

  stop(): void {
    this.changed = undefined;
    this.attached = [];
    this.pendingKey = '';
    if (this.timer >= 0) clearInterval(this.timer);
    this.timer = -1;
    try {
      this.manager?.off('cameraStatus', this.cameraEvent);
    } catch (_) {}
    this.manager = undefined;
    try {
      if (this.subscriber) commonEventManager.unsubscribe(this.subscriber);
    } catch (_) {}
    this.subscriber = undefined;
  }

  private cameraEvent = (error: BusinessError, event: camera.CameraStatusInfo): void => {
    if (error || !event || !this.changed) return;
    if (event.status === camera.CameraStatus.CAMERA_STATUS_DISAPPEAR) {
      const removed = this.attached.find((a) => a.lens.cameraId && a.lens.cameraId === event.camera.cameraId);
      this.refreshAfterRemoval(removed?.lens.key ?? '');
    } else if (event.status === camera.CameraStatus.CAMERA_STATUS_APPEAR) {
      this.refresh();
    }
  };

  private refreshAfterRemoval(key: string): void {
    if (key) {
      this.attached = this.attached.filter((a) => a.lens.key !== key);
      if (this.changed) this.changed(this.attached.map((a) => a.lens));
    }
    this.refresh();
  }

  refresh(): void {
    if (!this.changed) return;
    // A transient service error isn't a detach. Retain the last successful
    // snapshot from that subsystem; authorization/open always re-enumerate.
    let direct = this.attached.filter((a) => !!a.device);
    let cameras = this.attached.filter((a) => !a.device);
    try {
      const devices = directDevices();
      direct = direct.filter((a) => devices.some((d) => !!a.device && sameDevice(a.device, d)));
      for (const device of devices) {
        if (direct.some((a) => a.device?.name === device.name)) continue;
        const label = device.productName.trim() || 'USB';
        const lens = this.createLens(direct, label, '');
        const address: UsbAddress = { name: device.name, busNum: device.busNum, devAddress: device.devAddress,
          vendorId: device.vendorId, productId: device.productId };
        direct.push({ lens, device: address });
      }
    } catch (_) {}
    if (this.manager) {
      try {
        const ids = cameraIds(this.manager);
        cameras = cameras.filter((a) => ids.includes(a.lens.cameraId));
        for (const id of ids) {
          if (cameras.some((a) => a.lens.cameraId === id)) continue;
          cameras.push({ lens: this.createLens(cameras, 'USB · CameraKit', id) });
        }
      } catch (_) {}
    }
    // USB Manager and CameraKit do not guarantee matching identifiers.
    // Never pair cameras by list position, count, or model name.
    const next = direct.concat(cameras.filter((a) => !direct.some((d) => d.device?.name === a.lens.cameraId)));
    if (next.length === this.attached.length && next.every((a, i) => a.lens.key === this.attached[i].lens.key)) return;
    this.attached = next;
    this.changed(next.map((a) => a.lens));
  }

  private createLens(others: Attachment[], label: string, cameraId: string): UsbLens {
    let name = label;
    let suffix = 1;
    while (others.some((a) => a.lens.name === name)) name = `${label} · ${++suffix}`;
    return { key: `usb-${++nextConnection}`, name, cameraId };
  }

  current(key: string): boolean {
    return this.attached.some((a) => a.lens.key === key);
  }

  private deviceFor(lens: UsbLens): usbManager.USBDevice | undefined {
    const selected = this.attached.find((a) => a.lens.key === lens.key)?.device;
    if (!selected || lens.cameraId) return undefined;
    return directDevices().find((d) => sameDevice(selected, d));
  }

  async authorize(lens: UsbLens): Promise<boolean> {
    try {
      const device = this.deviceFor(lens);
      if (!device) return false;
      this.pendingKey = lens.key;
      if (!usbManager.hasRight(device.name) && !(await usbManager.requestRight(device.name))) return false;
      return !!this.deviceFor(lens) && usbManager.hasRight(device.name);
    } catch (_) {
      return false;
    } finally {
      if (this.pendingKey === lens.key) this.pendingKey = '';
    }
  }

  open(lens: UsbLens, use: (fd: number, raw: Uint8Array) => boolean): boolean {
    let pipe: usbManager.USBDevicePipe | undefined;
    try {
      const device = this.deviceFor(lens);
      if (!device || !usbManager.hasRight(device.name)) return false;
      pipe = usbManager.connectDevice(device);
      if (pipe.busNum !== device.busNum || pipe.devAddress !== device.devAddress) return false;
      const raw = usbManager.getRawDescriptor(pipe);
      const fd = usbManager.getFileDescriptor(pipe);
      if (!raw?.length || fd <= 0 || fd === 88080486 || fd === 88080488) return false;
      return use(fd, raw);
    } catch (_) {
      return false;
    } finally {
      // The native worker duplicates the descriptor before the callback returns.
      try {
        if (pipe) usbManager.closePipe(pipe);
      } catch (_) {}
    }
  }
}
