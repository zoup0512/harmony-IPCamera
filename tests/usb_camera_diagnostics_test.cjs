// Execute the ArkTS component and resolution helpers without ArkUI or hardware.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { stripTypeScriptTypes } = require('node:module');
const vm = require('node:vm');

const read = file => readFileSync(join(__dirname, '../entry/src/main/ets', file), 'utf8');
const helpers = read('model/CameraCapabilities.ets').replaceAll('export ', '');
const component = read('components/UsbCameraDiagnostics.ets');
const logic = component.slice(component.indexOf('function videoDevices'), component.indexOf('  build()'))
  .replace(/@Component\s+export struct/, 'class').replace(/@(State|Require) /g, '');
const program = stripTypeScriptTypes(helpers + '\n' + logic + '\n}\nnew UsbCameraDiagnostics()');
const usb = { cameraId: 'external', connectionType: 1 };
const builtin = { cameraId: 'rear', connectionType: 0 };
const CameraStatus = { CAMERA_STATUS_APPEAR: 0, CAMERA_STATUS_DISAPPEAR: 1, CAMERA_STATUS_UNAVAILABLE: 3 };

function rig(devices = [builtin, usb], granted = true, usbManager) {
  const state = { devices, granted, requests: 0, starts: [], stops: 0, phase: 'idle' };
  const manager = {
    getSupportedCameras: () => state.devices,
    on(type, listener) { state[type] = listener; },
    off(type, listener) { if (state[type] === listener) delete state[type]; }
  };
  const panel = vm.runInNewContext(program, {
    camera: { CameraStatus, ConnectionType: { CAMERA_CONNECTION_USB_PLUGIN: 1 }, getCameraManager: () => manager },
    abilityAccessCtrl: { createAtManager: () => ({ checkAccessTokenSync: () => state.granted ? 0 : -1 }) },
    $r: key => key, canIUse: () => !!usbManager, usbManager,
    setInterval(fn) { state.tick = fn; return 1; },
    clearInterval(id) { if (id === 1) delete state.tick; }
  });
  panel.getUIContext = () => ({ getHostContext: () => ({ applicationInfo: { accessTokenId: 42 } }) });
  panel.requestCameraPermission = async () => { state.requests++; return state.granted; };
  panel.onActiveChange = active => { state.active = active; };
  panel.server = {
    usbCameraResolutions: () => '[{"width":640,"height":480},{"width":1280,"height":720}]',
    startCameraProbe(...args) { state.starts.push(args); state.phase = 'running'; return true; },
    stopCameraProbe() { state.stops++; state.phase = 'idle'; },
    cameraProbeStatus: () => ({ phase: state.phase, frames: 12, firstFrameMs: 45, error: '' })
  };
  panel.aboutToAppear();
  return { panel, state };
}

test('missing, built-in, remote and ambiguous IDs cannot start a USB probe', async () => {
  for (const devices of [[], [builtin, { cameraId: 'remote', connectionType: 2 }], [usb, { ...usb }]]) {
    const { panel, state } = rig(devices);
    assert.equal(panel.ids.length, 0);
    await panel.requestUsb();
    assert.deepEqual(state.starts, []);
  }
});

test('granting access just lists modes; an explicit test opens the chosen mode until the panel closes', async () => {
  const { panel, state } = rig([usb], false);
  panel.requestCameraPermission = async () => { state.granted = true; return true; };
  await panel.requestUsb();
  assert.deepEqual(state.starts, []);
  panel.sizeMenu()[0].action();
  await panel.requestUsb();
  assert.deepEqual(state.starts, [[false, usb.cameraId, 640, 480]]);
  panel.aboutToDisappear();
  assert.equal(state.stops, 1);
  assert.equal(state.tick, undefined);
  assert.equal(state.cameraStatus, undefined);
});

test('an old permission result cannot open a reattached camera with the same ID or outlive the panel', async () => {
  for (const leave of [false, true]) {
    const { panel, state } = rig();
    const permission = Promise.withResolvers();
    panel.requestCameraPermission = () => permission.promise;
    const pending = panel.requestUsb();
    assert.equal(panel.pending, true);
    if (leave) {
      panel.aboutToDisappear();
    } else {
      state.devices = [builtin];
      state.cameraStatus(null, { camera: usb, status: CameraStatus.CAMERA_STATUS_DISAPPEAR });
      state.devices = [builtin, { ...usb }];
      state.cameraStatus(null, { camera: usb, status: CameraStatus.CAMERA_STATUS_APPEAR });
      assert.equal(panel.selected, usb.cameraId);
    }
    permission.resolve(true);
    await pending;
    assert.deepEqual(state.starts, []);
  }
});

test('USB prefers 720p, tolerates self-occupation, and stops on removal even if the event is lost', async () => {
  for (const sendEvent of [true, false]) {
    const { panel, state } = rig();
    assert.equal(state.requests, 0);
    await panel.requestUsb();
    assert.deepEqual(state.starts, [[false, usb.cameraId, 1280, 720]]);
    state.cameraStatus(null, { camera: usb, status: CameraStatus.CAMERA_STATUS_UNAVAILABLE });
    state.tick();
    assert.equal(panel.status.frames, 12);
    assert.equal(state.stops, 0);
    state.devices = [builtin];
    if (sendEvent) state.cameraStatus(null, { camera: usb, status: CameraStatus.CAMERA_STATUS_DISAPPEAR });
    else state.tick();
    assert.equal(state.stops, 1);
    state.tick();
    assert.equal(state.tick, undefined);
    assert.equal(panel.selected, '');
    assert.equal(state.starts.length, 1);
  }
});

test('color bars need no permission or USB camera; leaving stops the probe, timer and listener', () => {
  const { panel, state } = rig([], false);
  panel.start(true, '', 640, 480);
  state.tick();
  assert.deepEqual(state.starts, [[true, '', 640, 480]]);
  assert.equal(state.requests, 0);
  assert.equal(state.stops, 0);
  panel.aboutToDisappear();
  assert.equal(state.stops, 1);
  assert.equal(state.tick, undefined);
  assert.equal(state.cameraStatus, undefined);
});

function uvcRig() {
  const device = { name: '1-3', busNum: 1, devAddress: 3, vendorId: 0x1902, productId: 0x3232,
    configs: [{ interfaces: [{ clazz: 14, subClass: 2 }] }] };
  const descriptor = new Uint8Array(401);
  const manager = {
    devices: [device], allowed: false, opened: 0, closed: 0,
    getDevices() { return this.devices; },
    hasRight() { return this.allowed; },
    async requestRight() { this.allowed = true; return true; },
    connectDevice(d) { assert.equal(d, device); this.opened++; return d; },
    getRawDescriptor() { return descriptor; },
    getFileDescriptor() { return 59; },
    closePipe(d) { assert.equal(d, device); this.closed++; }
  };
  const { panel, state } = rig([builtin], false, manager);
  panel.server.startUvcProbe = (fd, raw) => {
    assert.equal(manager.closed, 0);
    assert.equal(raw, descriptor);
    state.starts.push(fd);
    state.phase = 'running';
    return true;
  };
  return { panel, state, manager, device };
}

test('direct capture runs independently of CameraKit and releases the borrowed USB pipe', async () => {
  const { panel, state, manager, device } = uvcRig();
  assert.equal(panel.devices[0], device);
  await panel.requestUvc(device);
  assert.equal(manager.closed, 1);
  assert.deepEqual(state.starts, [59]);
  assert.equal(state.requests, 0);
  state.tick();
  assert.equal(panel.source, 'uvc');
  assert.equal(state.stops, 0);
  assert.equal(state.active, true);
  panel.aboutToDisappear();
  assert.equal(state.stops, 1);
  assert.equal(state.active, false);
});

test('USB denial, cancellation and a changed device invalidate a pending start', async () => {
  for (const outcome of ['deny', 'stop', 'leave', 'change']) {
    const { panel, state, manager, device } = uvcRig();
    const permission = Promise.withResolvers();
    manager.requestRight = () => permission.promise;
    const waiting = panel.requestUvc(device);
    if (outcome === 'stop') panel.stop();
    if (outcome === 'leave') panel.aboutToDisappear();
    if (outcome === 'change') manager.devices = [{ ...device, devAddress: 4 }];
    manager.allowed = outcome !== 'deny';
    permission.resolve(manager.allowed);
    await waiting;
    assert.equal(manager.opened, 0);
    assert.deepEqual(state.starts, []);
    assert.equal(state.tick, undefined);
  }
});

test('descriptor and start errors close the USB pipe without starting a timer', async () => {
  for (const failure of ['descriptor', 'service', 'busy']) {
    const { panel, manager, device, state } = uvcRig();
    if (failure === 'descriptor') manager.getRawDescriptor = () => { throw Error('read'); };
    if (failure === 'service') manager.getFileDescriptor = () => 88080488;
    if (failure === 'busy') panel.server.startUvcProbe = () => false;
    await panel.requestUvc(device);
    assert.equal(manager.closed, 1);
    assert.equal(panel.pending, false);
    assert.ok(panel.notice);
    assert.equal(state.tick, undefined);
  }
});
