const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { stripTypeScriptTypes } = require('node:module');
const vm = require('node:vm');

const source = readFileSync(join(__dirname, '../entry/src/main/ets/util/UsbLenses.ets'), 'utf8')
  .replace(/^import .*$/gm, '').replaceAll('export ', '');
const program = stripTypeScriptTypes(source + '\nnew UsbLenses()');
const uvc = (address, attributes = 5) => ({
  name: '1-' + address, productName: 'GENERAL - UVC ', busNum: 1, devAddress: address,
  vendorId: 0x1902, productId: 0x3232,
  configs: [{ interfaces: [
    { clazz: 1, subClass: 2, endpoints: [] },
    { clazz: 14, subClass: 2, endpoints: [{ address: 0x83, attributes }] }
  ] }]
});
const CameraStatus = { CAMERA_STATUS_APPEAR: 0, CAMERA_STATUS_DISAPPEAR: 1, CAMERA_STATUS_UNAVAILABLE: 3 };
const usbCamera = cameraId => ({ cameraId, connectionType: 1 });

function rig(devices = [uvc(2)], cameras = []) {
  const s = { devices, cameras, changes: 0, lenses: [], granted: false, opened: 0, closed: 0, requests: 0 };
  const usbManager = {
    getDevices() { if (s.scanError) throw Error('service unavailable'); return s.devices; },
    hasRight() { return s.granted; },
    async requestRight() { s.requests++; s.granted = true; return true; },
    connectDevice(d) { s.opened++; return { busNum: d.busNum, devAddress: d.devAddress }; },
    getRawDescriptor() { return new Uint8Array([18, 1]); },
    getFileDescriptor() { return s.fd ?? 59; },
    closePipe() { s.closed++; }
  };
  const manager = {
    getSupportedCameras() { return s.cameras; },
    on(type, fn) { s.cameraEvent = fn; },
    off(type, fn) { assert.equal(s.cameraEvent, fn); delete s.cameraEvent; }
  };
  const commonEventManager = {
    Support: { COMMON_EVENT_USB_DEVICE_ATTACHED: 'attach', COMMON_EVENT_USB_DEVICE_DETACHED: 'detach' },
    createSubscriberSync() { return {}; },
    subscribe(sub, listener) { s.usbEvent = listener; },
    unsubscribe() { delete s.usbEvent; }
  };
  s.catalog = vm.runInNewContext(program, {
    usbManager, commonEventManager, canIUse: () => true,
    camera: { getCameraManager: () => manager, CameraStatus, ConnectionType: { CAMERA_CONNECTION_USB_PLUGIN: 1 } },
    setInterval(fn) { s.tick = fn; return 1; },
    clearInterval() { delete s.tick; }
  });
  s.start = () => s.catalog.start({}, lenses => { s.changes++; s.lenses = Array.from(lenses); });
  s.start();
  s.usbManager = usbManager;
  return s;
}

test('only unique ISO IN video streams or CameraKit USB IDs are selectable, without opening anything', () => {
  const s = rig([uvc(2), uvc(3, 2), uvc(4), uvc(4)],
    [usbCamera('1-2'), usbCamera('kit'), usbCamera('collision'), { cameraId: 'collision', connectionType: 0 },
      { cameraId: 'remote', connectionType: 2 }]);
  assert.deepEqual(s.lenses.map(l => l.cameraId), ['', 'kit']);
  assert.equal(s.lenses[0].name, 'GENERAL - UVC');
  assert.equal(s.opened, 0);
  assert.equal(s.requests, 0);
});

test('duplicate product names remain distinguishable and stable across reordering and transient scans', () => {
  const s = rig([uvc(2), uvc(3)]);
  assert.notEqual(s.lenses[0].name, s.lenses[1].name);
  const [first, second] = s.lenses;
  s.devices.reverse();
  s.tick();
  s.scanError = true;
  s.tick();
  assert.equal(s.changes, 1);
  s.scanError = false;
  s.devices = [uvc(3)];
  s.usbEvent(null, { event: 'detach', data: JSON.stringify(uvc(2)) });
  assert.equal(s.catalog.current(first.key), false);
  assert.deepEqual(s.lenses, [second]);
  s.devices.push(uvc(2));
  s.usbEvent(null, { event: 'attach' });
  assert.notEqual(s.lenses[1].key, first.key);
  assert.notEqual(s.lenses[1].name, second.name);
});

test('a late USB permission result cannot open a replacement, even with a reused bus address', async () => {
  for (const event of ['detach', 'anonymous', 'stop', 'poll']) {
    const s = rig();
    const [first] = s.lenses;
    const permission = Promise.withResolvers();
    s.usbManager.requestRight = () => permission.promise;
    const waiting = s.catalog.authorize(first);
    if (event === 'stop') {
      const oldEvent = s.usbEvent;
      s.catalog.stop();
      assert.equal(s.tick, undefined);
      assert.equal(s.cameraEvent, undefined);
      assert.equal(s.usbEvent, undefined);
      s.start();
      const [next] = s.lenses;
      oldEvent(null, { event: 'detach', data: '1-2' });
      assert.equal(s.catalog.current(next.key), true);
    } else if (event === 'poll') {
      s.devices = [];
      s.tick();
      s.devices = [uvc(2)];
      s.tick();
    } else {
      s.usbEvent(null, { event: 'detach', data: event === 'anonymous' ? '' : '1-2' });
    }
    s.granted = true;
    permission.resolve(true);
    assert.equal(await waiting, false);
    assert.equal(s.catalog.open(first, () => true), false);
    assert.equal(s.opened, 0);
  }
});

test('CameraKit unavailable is not removal, but a real disappearance invalidates the previous key', () => {
  const camera = usbCamera('usb');
  const s = rig([], [camera]);
  const [first] = s.lenses;
  s.cameraEvent(null, { camera, status: CameraStatus.CAMERA_STATUS_UNAVAILABLE });
  assert.equal(s.catalog.current(first.key), true);
  s.cameraEvent(null, { camera, status: CameraStatus.CAMERA_STATUS_DISAPPEAR });
  assert.equal(s.catalog.current(first.key), false);
  assert.notEqual(first.key, s.lenses[0].key);
});

test('open revalidates access, releases the pipe on every path and rejects positive SDK errors', async () => {
  const s = rig();
  const [first] = s.lenses;
  assert.equal(s.catalog.open(first, () => true), false);
  assert.equal(await s.catalog.authorize(first), true);
  assert.equal(s.catalog.open(first, (fd, bytes) => fd === 59 && bytes[0] === 18 && s.closed === 0), true);
  assert.equal(s.catalog.open(first, () => { throw Error('native start'); }), false);
  s.fd = 88080488;
  assert.equal(s.catalog.open(first, () => true), false);
  assert.equal(s.closed, 3);
  s.devices[0].productId++;
  assert.equal(s.catalog.open(first, () => true), false);
  assert.equal(s.opened, 3);
});
