#!/usr/bin/env python3
"""Linux/WSL: python3 tests/rtmp_publisher_loopback_test.py [--client <fixture>]. Loopback only."""
import argparse
import io
import os
from pathlib import Path
import select
import socket
import struct
import subprocess
import tempfile

TESTS = Path(__file__).resolve().parent
CPP = TESTS.parent / 'entry/src/main/cpp'
SID = 0x01020304  # exercises LE wire encoding and all four media-stream ID bytes


def text(s):
    b = s.encode()
    return b'\x02' + len(b).to_bytes(2, 'big') + b


def num(n):
    return b'\0' + struct.pack('>d', n)


def info(code, level='status'):
    fields = {'level': level, 'code': code, 'description': 'secret-key _error NetStream.Publish.Start'}
    return b'\x03' + b''.join(text(k)[1:] + text(v) for k, v in fields.items()) + b'\0\0\x09'


def cmd(name, tx, value):
    return text(name) + num(tx) + b'\x05' + value


def wire(body, *, typ=20, cs=3, sid=0, chunk=16, fmt=0):
    header = bytes([cs | (fmt << 6)]) + b'\0\0\0' + len(body).to_bytes(3, 'big') + bytes([typ])
    if fmt == 0:
        header += sid.to_bytes(4, 'little')
    return header + bytes([192 + cs]).join(body[i:i + chunk] for i in range(0, len(body), chunk))


def exact(sock, n):
    data = bytearray()
    while len(data) < n:
        piece = sock.recv(n - len(data))
        assert piece, 'unexpected EOF'
        data.extend(piece)
    return bytes(data)


def message(sock, with_timestamp=False):  # fixture messages fit in a single chunk
    hdr = exact(sock, 12)
    assert hdr[0] >> 6 == 0
    stamp = int.from_bytes(hdr[1:4], 'big')
    if stamp == 0xffffff:
        stamp = int.from_bytes(exact(sock, 4), 'big')
    msg = hdr[7], int.from_bytes(hdr[8:12], 'little'), exact(sock, int.from_bytes(hdr[4:7], 'big'))
    return (*msg, stamp) if with_timestamp else msg


def quiet(sock):
    assert not select.select([sock], [], [], 0.035)[0], 'client advanced before correct confirmation'


def metadata(body):
    data = io.BytesIO(body)
    prefix = text('@setDataFrame') + text('onMetaData') + b'\x08'
    assert data.read(len(prefix)) == prefix
    count = int.from_bytes(data.read(4), 'big')

    def string():
        length = struct.unpack('>H', data.read(2))[0]
        return data.read(length).decode()

    fields = {}
    for _ in range(count):
        key = string()
        kind = data.read(1)
        assert key and key not in fields
        if kind == b'\0':
            fields[key] = struct.unpack('>d', data.read(8))[0]
        elif kind == b'\x01':
            fields[key] = bool(struct.unpack('B', data.read(1))[0])
        else:
            assert kind == b'\x02', (key, kind)
            fields[key] = string()
    assert data.read() == b'\0\0\x09', 'incorrect AMF array count or terminator'
    return fields


def exercise_media(sock, process, video_only):
    from http_flv_test import IDR, PPS, SILENCE, SPS, adts, predicted

    def send(track, ms, payload):
        process.stdin.write(f'{track} {1000000 + ms*1000} {payload.hex()}\n')
        process.stdin.flush()

    def media(typ, ms):
        t, sid, payload, stamp = message(sock, with_timestamp=True)
        assert (t, sid, stamp) == (typ, SID, ms), (t, sid, stamp)
        return payload

    initial = metadata(media(18, 0))
    assert (initial['width'], initial['height'], initial['videocodecid']) == (1280, 720, 7)
    assert not {'audiocodecid', 'audiosamplerate', 'audiochannels'} & initial.keys()
    mono = adts(4)  # 44.1 kHz AAC-LC
    send('a', -500, mono)  # Discarded audio must not establish the stream's time base.
    send('v', 0, SPS + PPS + IDR)
    assert media(9, 0).startswith(b'\x17\x00')
    assert media(9, 0).startswith(b'\x17\x01')
    send('a', 10, mono[:-1])  # truncated frame
    send('a', 11, mono + b'\0')  # trailing bytes
    send('a', 12, mono[:6] + bytes([mono[6] | 1]) + mono[7:])  # multiple raw data blocks
    send('v', 40, predicted(1))
    assert media(9, 40).startswith(b'\x27\x01')
    if video_only:
        return

    def audio_change(ms, packet, rate, channels, asc, raw):
        send('a', ms, packet)
        updated = metadata(media(18, ms))
        assert (updated['width'], updated['height'], updated['videocodecid']) == (1280, 720, 7)
        assert (updated['audiocodecid'], updated['audiosamplerate'], updated['audiochannels']) == (10, rate, channels)
        assert media(8, ms) == b'\xaf\x00' + asc
        assert media(8, ms) == b'\xaf\x01' + raw

    audio_change(100, mono, 44100, 1, b'\x12\x08', SILENCE)
    # The previous raw packet has already crossed the socket, so this frame
    # necessarily reaches a different SenderLoop batch.
    send('a', 123, mono)
    assert media(8, 123) == b'\xaf\x01' + SILENCE
    stereo = bytes.fromhex('ff f1 4c 80 01 bf fc 21 10 04 60 8c 1c')  # 48 kHz stereo silence
    audio_change(150, stereo, 48000, 2, b'\x11\x90', stereo[7:])


def scenario(client, mode, ipv6=False):
    with socket.socket(socket.AF_INET6 if ipv6 else socket.AF_INET, socket.SOCK_STREAM) as listener:
        listener.bind(('::1' if ipv6 else '127.0.0.1', 0))
        listener.listen(1)
        listener.settimeout(4)
        scheme = 'rtmps' if mode == 'tls' else 'rtmp'
        base = f"{scheme}://{'[::1]' if ipv6 else '127.0.0.1'}:{listener.getsockname()[1]}/live"
        process = subprocess.Popen([str(client), base + '/secret-key?token=secret'],
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        try:
            def finished(reason):
                out, _ = process.communicate(input='stop\n', timeout=3)
                assert process.returncode == 0 and reason in out and 'secret' not in out, (mode, out)
                assert 'publishing' not in out, (mode, out)

            if mode == 'tls':
                finished('startup failed: RTMPS transport unavailable')
                quiet(listener)
                return
            with listener.accept()[0] as sock:
                sock.settimeout(4)
                c1 = exact(sock, 1537)
                assert c1[0] == 3
                s1 = bytes(range(256)) * 6
                sock.sendall(b'\x03' + s1)
                assert exact(sock, 1536) == s1  # S2 may wait for C2
                sock.sendall(c1[1:])
                assert message(sock) == (1, 0, (60000).to_bytes(4, 'big'))
                typ, sid, body = message(sock)
                assert (typ, sid) == (20, 0) and body.startswith(text('connect') + num(1)) and text(base) in body
                sock.sendall(wire((16).to_bytes(4, 'big'), typ=1, cs=2))
                sock.sendall(wire(cmd('_error', 99, info('NetConnection.Connect.Rejected', 'error'))))
                quiet(sock)
                if mode == 'denied':
                    sock.sendall(wire(cmd('_error', 1, info('NetConnection.Connect.Rejected', 'error'))))
                    finished('startup failed: server rejected:')
                    return
                if mode == 'eof':
                    sock.shutdown(socket.SHUT_RDWR)
                    finished('startup failed: server closed connection')
                    return
                result = wire(cmd('_result', 1, info('NetConnection.Connect.Success')))
                for i in range(0, len(result), 7):
                    sock.sendall(result[i:i + 7])
                assert message(sock) == (20, 0, text('createStream') + num(2) + b'\x05')
                sock.sendall(wire(cmd('_result', 9, num(1))))
                quiet(sock)
                if mode == 'bad-id':
                    sock.sendall(wire(cmd('_result', 2, num(1.5))))
                    finished('invalid createStream stream ID')
                    return
                # Exercise negotiated acknowledgement windows and ping during setup.
                sock.sendall(wire(b'\0\0\0\x01', typ=5, cs=2))
                assert message(sock)[:2] == (3, 0)
                sock.sendall(wire((1 << 24).to_bytes(4, 'big'), typ=5, cs=2) + wire(b'\0\x06abcd', typ=4, cs=2))
                assert message(sock) == (4, 0, b'\0\x07abcd')
                sock.sendall(wire(cmd('_result', 2, num(SID))))
                assert message(sock) == (20, SID, cmd('publish', 0, text('secret-key?token=secret') + text('live')))
                sock.sendall(wire(cmd('onStatus', 0, info('NetStream.Publish.Start')), sid=1))
                quiet(sock)
                if mode == 'timeout':
                    out, _ = process.communicate(timeout=12)
                    assert process.returncode == 0 and out.strip() == 'startup failed: operation timed out', out
                    return
                if mode == 'bad-key':
                    sock.sendall(wire(cmd('onStatus', 0, info('NetStream.Publish.BadName', 'error')), sid=SID))
                    finished('startup failed: server rejected:')
                    return
                status = wire(cmd('onStatus', 0, info('NetStream.Publish.Start')), sid=SID)
                # Compressed header inherits the real stream ID across the handoff;
                # split its header over startup/runtime. Rejection must not leak text.
                later = wire(cmd('onStatus', 0, info('NetStream.Publish.Denied', 'error')), fmt=1)
                sock.sendall(status + (b'' if mode == 'lost' else later[:3]))
                exercise_media(sock, process, video_only=(mode == 'lost'))
                if mode == 'lost':
                    sock.shutdown(socket.SHUT_WR)
                    expect = 'connection lost: server closed connection'
                else:
                    sock.sendall(later[3:])
                    expect = 'connection lost: server rejected: NetStream.Publish.Denied'
                assert sock.recv(1) == b''
                out, _ = process.communicate(input='stop\n', timeout=3)
                assert process.returncode == 0 and out.splitlines() == ['publishing', expect], (mode, out)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--client', type=Path, help='already built rtmp_publisher_host')
    args = ap.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        build = Path(tmp)
        exe = args.client
        if not exe:
            (build / 'hilog').mkdir()
            (build / 'hilog/log.h').write_text('#define OH_LOG_Print(...) ((void)0)\n')
            exe = build / 'publisher'
            subprocess.run([os.getenv('CXX', 'c++'), '-std=c++17', '-pthread', '-I', str(build), '-I', str(CPP),
                            str(TESTS / 'rtmp_publisher_host.cpp'), str(CPP / 'rtmp_publisher.cpp'), '-o', str(exe)], check=True)
        for mode in ('tls', 'denied', 'bad-id', 'bad-key', 'eof', 'lost', 'success', 'timeout'):
            scenario(exe.resolve(), mode)
            print('PASS IPv4', mode, flush=True)
        scenario(exe.resolve(), 'success', ipv6=True)
        print('PASS IPv6 success')


if __name__ == '__main__':
    main()
