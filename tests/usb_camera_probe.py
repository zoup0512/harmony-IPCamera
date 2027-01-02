"""Scan a Harmony device. With --decode, verify the running P0 app over loopback.

python tests/usb_camera_probe.py --device HOST:PORT
python tests/usb_camera_probe.py --device HOST:PORT --decode usb
python tests/usb_camera_probe.py --device HOST:PORT --decode uvc
python tests/usb_camera_probe.py --device HOST:PORT --decode pattern --seconds 10
"""
import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import time

from device_stream_smoke import Failure, connection, require


PHONE_PORT = 18556
DEFAULT_SECONDS = {'usb': 600, 'uvc': 600, 'pattern': 10}
SDK = Path(os.environ.get('DEVECO_SDK_HOME', 'C:/Program Files/Huawei/DevEco Studio/sdk'))
HDC = SDK / 'default/openharmony/toolchains/hdc.exe'


def run(command, timeout=15):
    result = subprocess.run(command, capture_output=True, text=True, encoding='utf-8',
                            errors='replace', timeout=timeout, stdin=subprocess.DEVNULL)
    require(result.returncode == 0, f'{Path(command[0]).name} failed ({result.returncode})')
    return result.stdout.strip()


def cameras(dump):
    count = re.search(r'Number of Cameras:\s*\[(\d+)\]', dump)
    types = re.findall(r'Camera Connection Type:\s*\[([a-zA-Z0-9 _-]+)\]', dump)
    require(count and int(count[1]) == len(types), 'incomplete CameraService dump')
    return types


def usb_devices(dump):
    _, header, body = dump.partition('Usb Host all device list info:')
    require(header, 'missing UsbService host list')
    devices = []
    has_video = False
    for row in body.strip().splitlines():
        if not row.strip():
            continue
        prefix, _, payload = row.partition(':')
        require(prefix.strip().lower() == 'usb host list info', 'unexpected UsbService host row')
        try:
            device = json.loads(payload)
            vid, pid = device['vendorId'], device['productId']
            require(all(type(n) is int and 0 <= n <= 65535 for n in (vid, pid)), 'invalid VID/PID')
            classes = [i['clazz'] for c in device['configs'] for i in c['interfaces']]
        except (KeyError, TypeError, ValueError):
            raise Failure('incomplete USB device descriptor') from None
        video = ('yes' if 14 in classes else 'no') if classes else 'unknown'
        has_video = has_video or video == 'yes'
        devices.append(f'{vid:04x}:{pid:04x} video_interface={video}')
    return devices, has_video


def scan(hdc, *, direct=False):
    model = hdc('shell', 'param get const.product.model')
    api = hdc('shell', 'param get const.ohos.apiversion')
    require(re.fullmatch(r'[\w .+-]{1,64}', model) and api.isdecimal(), 'missing model or API')
    print(f'model={model} api={api}')
    types = []
    if not direct:
        types = cameras(hdc('shell', 'hidumper -s CameraService'))
        print(f'cameras={len(types)} connection={",".join(types)}')
    devices, has_video = usb_devices(hdc('shell', "hidumper -s UsbService -a 'usb_host -a'"))
    print('usb_host=' + (', '.join(devices) or 'empty'))
    ports = hdc('shell', "hidumper -s UsbService -a 'usb_port -a'")
    roles = re.findall(r'currentMode:\s*(\d+).*?currentPowerRole:\s*(\d+).*?currentDataRole:\s*(\d+)', ports)
    require('Usb Port device status:' in ports and roles, 'missing UsbService port status')
    for mode, power, data in roles:
        print(f'usb_port mode={mode} power_role={power} data_role={data}')
    return types, has_video


def check_loopback(listeners, port):
    hosts = set()
    for row in listeners.splitlines():
        fields = row.split()
        if len(fields) < 4 or fields[0].lower() not in ('tcp', 'tcp6'):
            continue
        # Windows netstat -an uses the local address in column 2, device netstat -lnt in 4.
        if fields[1].isdigit():
            if fields[-1] != 'LISTEN':
                continue
            local = fields[3]
        elif fields[2].endswith(':0'):
            local = fields[1]
        else:
            continue
        host, _, number = local.rpartition(':')
        if number == str(port):
            hosts.add(host.strip('[]'))
    require('127.0.0.1' in hosts and hosts <= {'127.0.0.1', '::1'},
            f'cannot verify exclusive loopback listener on port {port}')


@contextmanager
def forward(hdc, device):
    check_loopback(hdc('shell', 'netstat -lnt'), PHONE_PORT)
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    local, remote = f'tcp:{port}', f'tcp:{PHONE_PORT}'

    def mappings():
        rows = [line.split() for line in hdc('fport', 'ls').splitlines()]
        return [r for r in rows if len(r) >= 2 and r[1] == local]

    expected = [[device, local, remote, '[Forward]']]
    require(not mappings(), 'forward port already reserved')
    require('OK' in hdc('fport', local, remote), 'HDC forward creation failed')
    try:
        require(mappings() == expected, 'cannot verify HDC forward ownership')
        check_loopback(run(['netstat', '-an' if os.name == 'nt' else '-lnt']), port)
        yield port
    finally:
        if mappings() == expected:
            hdc('fport', 'rm', local, remote)
            require(mappings() != expected, f'failed to remove forward on {port}')


def decode(port, source, seconds):
    base = f'rtsp://127.0.0.1:{port}'
    for other in DEFAULT_SECONDS:
        if other == source:
            continue
        with connection(port, time.monotonic() + 5) as wire:
            wire.send(f'DESCRIBE {base}/{other} RTSP/1.0\r\nCSeq: 1\r\n\r\n')
            status, _ = wire.response('RTSP/1.0')
            require(status == 404, f'expected /{other} to be rejected, got RTSP {status}')
    print(f'Decoding /{source} for {seconds}s over RTSP/TCP', flush=True)
    start = time.monotonic()
    progress = run(['ffmpeg', '-hide_banner', '-loglevel', 'error', '-nostats', '-progress', 'pipe:1',
                    '-rtsp_transport', 'tcp', '-timeout', '7000000', '-i', f'{base}/{source}',
                    '-t', str(seconds), '-map', '0:v:0', '-fps_mode', 'passthrough', '-f', 'null', '-'],
                   timeout=seconds + 25)
    elapsed = time.monotonic() - start
    stats = dict(line.split('=', 1) for line in progress.splitlines() if '=' in line)
    frames = int(stats.get('frame', 0))
    duration = int(stats.get('out_time_us', 0)) / 1e6
    require(stats.get('progress') == 'end' and min(duration, elapsed) >= seconds - 0.25
            and frames >= max(2, seconds), f'incomplete decode: {duration:.2f}s, {frames} frames')
    return f'frames={frames} media_s={duration:.2f} wall_s={elapsed:.2f} fps={frames/duration:.2f}'


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--device', required=True, help='explicit HDC target')
    parser.add_argument('--hdc', default=HDC if HDC.is_file() else shutil.which('hdc'))
    parser.add_argument('--decode', choices=DEFAULT_SECONDS, help='usb: CameraKit, uvc: direct USB, default: scan only')
    parser.add_argument('--seconds', type=int, help='default: 600 for usb/uvc, 10 for the test pattern')
    args = parser.parse_args()
    if not args.hdc:
        parser.error('specify --hdc with the SDK executable path')
    if args.seconds is not None and (not args.decode or args.seconds < 1):
        parser.error('--seconds needs --decode and a positive duration')
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}', args.device) or args.device == 'any':
        parser.error('expected a single HDC target')

    def hdc(*command):
        return run([args.hdc, '-t', args.device, *command])

    types, has_video = scan(hdc, direct=args.decode == 'uvc')
    if args.decode:
        if args.decode == 'usb':
            require(any('usb' in kind.lower() for kind in types), 'CameraService has no USB camera')
        elif args.decode == 'uvc':
            require(has_video, 'UsbService has no USB video interface')
        seconds = args.seconds or DEFAULT_SECONDS[args.decode]
        with forward(hdc, args.device) as port:
            result = decode(port, args.decode, seconds)
        print(f'PASS {args.decode} {result}')


if __name__ == '__main__':
    try:
        main()
    except Failure as error:
        sys.exit(f'FAIL {error}')
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        sys.exit(f'FAIL {type(error).__name__} during probe')
