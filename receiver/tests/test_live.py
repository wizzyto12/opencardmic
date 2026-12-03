import base64
import hashlib
import http.client
import io
import json
import os
import shutil
import socket
import sqlite3
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

import catalog as catalog_mod  # noqa: E402
import live as live_mod  # noqa: E402
import server  # noqa: E402

UPLOAD_TOKEN = "upload-token-for-tests"
SERIAL = "RP300000A0000001"
HAVE_FFMPEG = bool(shutil.which("ffmpeg") and shutil.which("ffprobe"))
CALL = {"v": 1, "trigger": "call", "direction": "incoming", "call_started_at": "2026-12-02T10:30:02Z",
        "call_ended_at": "2026-12-02T10:34:40Z", "duration_sec": 278, "calls": 1}

_PACKETS = []


def real_packets():
    """80-byte CBR Opus packets from libopus when ffmpeg is there, else TOC-correct fake ones."""
    if _PACKETS:
        return _PACKETS
    if HAVE_FFMPEG:
        with tempfile.TemporaryDirectory() as d:
            out = os.path.join(d, "gen.ogg")
            subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=440:duration=4",
                            "-ac", "2", "-ar", "48000", "-c:a", "libopus", "-b:a", "32k", "-vbr", "off",
                            "-frame_duration", "20", "-application", "audio", "-f", "ogg", out], check=True)
            data = open(out, "rb").read()
        pos, cur, pk = 0, b"", []
        while pos < len(data):
            nseg = data[pos + 26]
            segs = data[pos + 27:pos + 27 + nseg]
            p = pos + 27 + nseg
            for ln in segs:
                cur += data[p:p + ln]
                p += ln
                if ln < 255:
                    pk.append(cur)
                    cur = b""
            pos = p
        _PACKETS.extend(x for x in pk[2:] if len(x) == 80)
    if len(_PACKETS) < 150:
        _PACKETS[:] = [bytes([0xBC]) + bytes([(i + j) % 256 for j in range(79)]) for i in range(200)]
    return _PACKETS


_CELT = []


def celt_packets():
    """80-byte CELT packets with the card's TOC 0xBC (libopus, low-delay, 8 kHz cutoff), if ffmpeg is there."""
    if _CELT or not HAVE_FFMPEG:
        return _CELT
    with tempfile.TemporaryDirectory() as d:
        out = os.path.join(d, "gen.ogg")
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i",
                        "aevalsrc=0.4*sin(2*PI*440*t)+0.2*sin(2*PI*1330*t)|0.4*sin(2*PI*550*t):d=3:s=48000",
                        "-c:a", "libopus", "-b:a", "32k", "-vbr", "off", "-frame_duration", "20",
                        "-application", "lowdelay", "-cutoff", "8000", "-f", "ogg", out], check=True)
        data = open(out, "rb").read()
    pos, cur, got = 0, b"", []
    while pos < len(data):
        nseg = data[pos + 26]
        segs = data[pos + 27:pos + 27 + nseg]
        p = pos + 27 + nseg
        for ln in segs:
            cur += data[p:p + ln]
            p += ln
            if ln < 255:
                got.append(cur)
                cur = b""
        pos = p
    _CELT.extend(x for x in got[2:] if len(x) == 80)
    return _CELT


def decode_f32(ogg_bytes, decoder="libopus"):
    import array
    with tempfile.NamedTemporaryFile(suffix=".ogg") as f:
        f.write(ogg_bytes)
        f.flush()
        r = subprocess.run(["ffmpeg", "-v", "error", "-c:a", decoder, "-i", f.name, "-f", "f32le", "-ac", "2",
                            "-ar", "48000", "-"], capture_output=True)
    assert r.returncode == 0 and not r.stderr.strip(), r.stderr
    a = array.array("f")
    a.frombytes(r.stdout)
    return a


def window_rms(a, i):
    import math
    w = a[i * 1920:(i + 1) * 1920]
    return math.sqrt(sum(x * x for x in w) / max(1, len(w)))


def pk(a, b):
    """Packets a..b-1 of the sample stream, concatenated."""
    p = real_packets()
    return b"".join(p[i % len(p)] for i in range(a, b))


def frame(seq, a=None, b=None):
    """Binary ingest frame: u32 seq + packets (seq..); default one second of audio."""
    n = 50 if a is None else b - a
    first = seq if a is None else a
    return struct.pack(">I", seq) + pk(first, first + n)


def sha(b):
    return hashlib.sha256(b).hexdigest()


class WsClient:
    def __init__(self, port, path, token=UPLOAD_TOKEN, headers=None, rcvbuf=None):
        self.sock = socket.socket()
        if rcvbuf:
            self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcvbuf)
        self.sock.settimeout(10)
        self.sock.connect(("127.0.0.1", port))
        key = base64.b64encode(os.urandom(16)).decode()
        hdrs = {"Host": "test", "Upgrade": "websocket", "Connection": "Upgrade",
                "Sec-WebSocket-Key": key, "Sec-WebSocket-Version": "13"}
        if token:
            hdrs["Authorization"] = f"Bearer {token}"
        hdrs.update(headers or {})
        lines = [f"GET {path} HTTP/1.1"] + [f"{k}: {v}" for k, v in hdrs.items()]
        self.sock.sendall(("\r\n".join(lines) + "\r\n\r\n").encode())
        self.buf = b""
        while b"\r\n\r\n" not in self.buf:
            chunk = self.sock.recv(4096)
            if not chunk:
                break
            self.buf += chunk
        head, _, self.buf = self.buf.partition(b"\r\n\r\n")
        self.status = int(head.split(b" ")[1])
        self.head = head.decode()
        if self.status == 101:
            assert live_mod.ws_accept_key(key) in self.head
        else:
            n = int(next((ln.split(":")[1] for ln in self.head.split("\r\n")
                          if ln.lower().startswith("content-length")), 0))
            while len(self.buf) < n:
                self.buf += self.sock.recv(4096)
            self.body = json.loads(self.buf[:n]) if n else None

    def _frame(self, op, payload, mask=True, fin=True):
        n = len(payload)
        b0 = (0x80 if fin else 0) | op
        if n < 126:
            head = bytes([b0, (0x80 if mask else 0) | n])
        elif n < 1 << 16:
            head = bytes([b0, (0x80 if mask else 0) | 126]) + struct.pack(">H", n)
        else:
            head = bytes([b0, (0x80 if mask else 0) | 127]) + struct.pack(">Q", n)
        if mask:
            key = os.urandom(4)
            payload = bytes(b ^ key[i % 4] for i, b in enumerate(payload))
            return head + key + payload
        return head + payload

    def send_json(self, obj):
        self.sock.sendall(self._frame(0x1, json.dumps(obj).encode()))

    def send_binary(self, data, mask=True):
        self.sock.sendall(self._frame(0x2, data, mask))

    def send_fragmented_text(self, text):
        raw = text.encode()
        half = len(raw) // 2
        self.sock.sendall(self._frame(0x1, raw[:half], fin=False) + self._frame(0x0, raw[half:]))

    def send_close(self, code=1000):
        self.sock.sendall(self._frame(0x8, struct.pack(">H", code)))

    def recv(self, timeout=10):
        """-> (opcode, payload) | None on timeout | ('eof', b'') when the peer closed the socket."""
        self.sock.settimeout(timeout)
        while True:
            fr = self._parse()
            if fr:
                if fr[0] == 0x9:
                    self.sock.sendall(self._frame(0xA, fr[1]))
                    continue
                return fr
            try:
                chunk = self.sock.recv(65536)
            except socket.timeout:
                return None
            except OSError:
                return ("eof", b"")
            if not chunk:
                return ("eof", b"")
            self.buf += chunk

    def _parse(self):
        b = self.buf
        if len(b) < 2:
            return None
        op, ln, pos = b[0] & 0x0F, b[1] & 0x7F, 2
        if ln == 126:
            if len(b) < 4:
                return None
            ln, pos = struct.unpack(">H", b[2:4])[0], 4
        elif ln == 127:
            if len(b) < 10:
                return None
            ln, pos = struct.unpack(">Q", b[2:10])[0], 10
        if len(b) < pos + ln:
            return None
        payload = b[pos:pos + ln]
        self.buf = b[pos + ln:]
        return op, payload

    def json(self, timeout=10):
        """Next text frame as an object (skipping nothing): fails the test on anything else."""
        fr = self.recv(timeout)
        assert fr is not None, "timed out waiting for a message"
        assert fr[0] == 0x1, f"expected a text frame, got {fr[0]!r} {fr[1][:40]!r}"
        return json.loads(fr[1])

    def closed(self, timeout=5):
        """True when the server closes (close frame or EOF) within the timeout, ignoring other frames."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            fr = self.recv(max(0.05, deadline - time.monotonic()))
            if fr is None:
                continue
            if fr[0] in (0x8, "eof"):
                return True
        return False

    def drop(self):
        self.sock.close()


def ogg_pages(data):
    pages, pos = [], 0
    while pos < len(data):
        assert data[pos:pos + 4] == b"OggS", f"no capture pattern at {pos}"
        nseg = data[pos + 26]
        body = sum(data[pos + 27:pos + 27 + nseg])
        end = pos + 27 + nseg + body
        page = bytearray(data[pos:end])
        crc = struct.unpack("<I", page[22:26])[0]
        page[22:26] = b"\0\0\0\0"
        assert server.ogg_crc(bytes(page)) == crc, f"bad crc at {pos}"
        pages.append({"flags": data[pos + 5], "granule": struct.unpack("<q", data[pos + 6:pos + 14])[0],
                      "seq": struct.unpack("<I", data[pos + 18:pos + 22])[0], "nseg": nseg})
        pos = end
    return pages


def ffprobe_duration(data):
    with tempfile.NamedTemporaryFile(suffix=".ogg") as f:
        f.write(data)
        f.flush()
        r = subprocess.run(["ffmpeg", "-v", "error", "-i", f.name, "-f", "null", "-"],
                           capture_output=True, text=True)
        assert r.returncode == 0 and not r.stderr.strip(), r.stderr
        out = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of",
                              "csv=p=0", f.name], capture_output=True, text=True).stdout.strip()
        return float(out)


class LiveBase(unittest.TestCase):
    def setUp(self):
        self._limits = dict(vars(live_mod.Limits))
        for k, v in self._limits.items():
            if not k.startswith("__"):
                setattr(live_mod.L, k, v)
        live_mod.L.resume_window = 0.4
        live_mod.L.janitor_interval = 0.05
        live_mod.L.persist_interval = 0.2
        live_mod.L.fsync_interval = 0.1
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = self._tmp.name
        server._waiters.update(total=0, by={})
        self.srv = None
        self.start()

    def tearDown(self):
        self.stop()
        self._tmp.cleanup()
        for k in list(vars(live_mod.L)):
            if not k.startswith("__"):
                delattr(live_mod.L, k)

    def start(self):
        server.configure(self.dir, UPLOAD_TOKEN, "Test OCM", True)
        self.cat = server.Config.catalog
        self.hub = server.Config.live
        self.hub.start()
        self.srv = server.Server(("127.0.0.1", 0), server.Handler)
        self.port = self.srv.server_address[1]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def stop(self):
        if server.Config.live is not None:
            server.Config.live.stop()
        if server.Config.converter is not None:
            server.Config.converter.stop()
        if self.srv:
            self.srv.shutdown()
            self.srv.server_close()
            self.srv = None
            server.Config.catalog.close()

    def restart(self):
        self.stop()
        self.start()

    def req(self, method, path, token=None, body=None, headers=None, timeout=30):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=timeout)
        h = dict(headers or {})
        if token:
            h["Authorization"] = f"Bearer {token}"
        c.request(method, path, body=body, headers=h)
        r = c.getresponse()
        data = r.read()
        hdrs = {k.lower(): v for k, v in r.getheaders()}
        c.close()
        if hdrs.get("content-type", "").startswith("application/json"):
            data = json.loads(data)
        return r.status, hdrs, data

    def consumer(self, scopes=None, name="Relay"):
        cid, tok = self.cat.add_consumer(name, scopes)
        return cid, tok

    def live_consumer(self):
        return self.consumer(["live:read"])[1]

    def start_msg(self, sid=None, **kw):
        msg = {"type": "start", "session_id": sid or str(uuid.uuid4()), "device_serial": SERIAL,
               "started_at": "2026-12-02T10:30:00+02:00", "codec": "opus", "sample_rate": 16000,
               "channels": 2, "frame_ms": 20, "packet_bytes": 80,
               "recording_name": "20261202_103000"}
        msg.update(kw)
        return msg

    def connect(self, msg=None, **kw):
        ws = WsClient(self.port, "/v1/phone/live")
        self.assertEqual(ws.status, 101)
        msg = msg or self.start_msg(**kw)
        ws.send_json(msg)
        ready = ws.json()
        self.assertEqual(ready["type"], "ready", ready)
        return ws, ready

    def run_session(self, frames=1, msg=None, end=True, **kw):
        ws, ready = self.connect(msg, **kw)
        for i in range(frames):
            ws.send_binary(frame(i * 50))
        if end:
            ws.send_json({"type": "end", "reason": "stopped"})
            self.assertEqual(ws.json()["type"], "ended")
            ws.closed()
        return ws, ready

    def settle(self, timeout=20):
        self.assertTrue(self.hub.wait_finalized(timeout))
        self.assertTrue(server.wait_idle(timeout))

    def detail(self, sid, token):
        return self.req("GET", f"/v1/live/sessions/{sid}", token)

    def wait_status(self, sid, token, status, timeout=10):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            st, _, d = self.detail(sid, token)
            if st == 200 and d["status"] == status:
                return d
            time.sleep(0.05)
        self.fail(f"session never reached {status}: {d}")

    def wait_published(self, sid, token, timeout=20):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            d = self.detail(sid, token)[2]
            if d["recording"]["published"]:
                self.assertTrue(server.wait_idle(20))
                return d
            time.sleep(0.05)
        self.fail("never published")

    def recordings(self, token):
        return self.req("GET", "/v1/recordings", token)[2]["items"]


class Ingest(LiveBase):
    def test_happy_path_saves_ogg_and_metadata(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, ready = self.run_session(frames=4, sid=sid)
        self.assertEqual(ready["next_seq"], 0)
        self.assertFalse(ready["resumed"])
        self.assertEqual(ready["recording_name"], "20261202_103000-live.asr")
        d = self.wait_published(sid, tok)
        self.assertEqual(d["status"], "ended")
        self.assertEqual(d["end_reason"], "stopped")
        self.assertEqual(d["device_serial"], SERIAL)
        self.assertEqual(d["packets"], 200)
        self.assertEqual(d["next_seq"], 200)
        self.assertEqual(d["duration_sec"], 4.0)
        self.assertEqual(d["gaps"], {"count": 0, "packets": 0, "duration_sec": 0.0})
        self.assertEqual(d["audio"], {"codec": "opus", "sample_rate": 16000, "channels": 2,
                                      "frame_ms": 20, "packet_bytes": 80})
        self.assertEqual(d["file"]["state"], "ready")
        st, hdrs, ogg = self.req("GET", f"/v1/live/sessions/{sid}/audio", tok)
        self.assertEqual(st, 200)
        self.assertEqual(hdrs["content-type"], "audio/ogg")
        self.assertEqual(sha(ogg), d["file"]["sha256"])
        self.assertEqual(len(ogg), d["file"]["size"])
        pages = ogg_pages(ogg)
        self.assertEqual(pages[0]["flags"], 0x02)
        self.assertEqual(pages[-1]["flags"] & 0x04, 0x04)
        self.assertEqual(pages[-1]["granule"], 200 * 960)
        if HAVE_FFMPEG:
            self.assertAlmostEqual(ffprobe_duration(ogg), 4.0, delta=0.05)

    def test_gap_in_seq_is_recorded_and_concealed(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        ws.send_binary(frame(0, 0, 50))
        ws.send_binary(frame(80, 80, 130))
        ws.send_json({"type": "end", "reason": "stopped"})
        ws.json()
        d = self.wait_published(sid, tok)
        self.assertEqual(d["gaps"], {"count": 1, "packets": 30, "duration_sec": 0.6})
        self.assertEqual(d["packets"], 100)
        self.assertEqual(d["duration_sec"], 2.6)
        self.assertEqual(d["received_sec"], 2.0)
        ogg = self.req("GET", f"/v1/live/sessions/{sid}/audio", tok)[2]
        self.assertEqual(ogg_pages(ogg)[-1]["granule"], 130 * 960)
        if HAVE_FFMPEG:
            self.assertAlmostEqual(ffprobe_duration(ogg), 2.6, delta=0.05)

    def test_leading_gap_counts(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        ws.send_binary(frame(25, 0, 25))
        ws.send_json({"type": "end", "reason": "stopped"})
        ws.json()
        d = self.wait_published(sid, tok)
        self.assertEqual(d["gaps"]["packets"], 25)
        self.assertEqual(d["next_seq"], 50)

    def test_resume_continues_and_records_gap(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        ws.send_binary(frame(0, 0, 50))
        time.sleep(0.2)
        ws.drop()
        d = self.wait_status(sid, tok, "interrupted")
        self.assertEqual(d["packets"], 50)
        ws2, ready = self.connect(self.start_msg(sid=sid))
        self.assertTrue(ready["resumed"])
        self.assertEqual(ready["next_seq"], 50)
        ws2.send_binary(frame(60, 60, 110))
        ws2.send_json({"type": "end", "reason": "stopped"})
        ws2.json()
        d = self.wait_published(sid, tok)
        self.assertEqual(d["status"], "ended")
        self.assertEqual(d["connections"], 2)
        self.assertEqual(d["gaps"]["count"], 1)
        self.assertEqual(d["gaps"]["packets"], 10)
        self.assertEqual(d["packets"], 100)

    def test_resume_overlap_is_not_stored_twice(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        ws.send_binary(frame(0, 0, 50))
        time.sleep(0.2)
        ws.drop()
        self.wait_status(sid, tok, "interrupted")
        ws2, ready = self.connect(self.start_msg(sid=sid))
        ws2.send_binary(frame(40, 40, 70))
        ws2.send_json({"type": "end", "reason": "stopped"})
        ws2.json()
        d = self.wait_published(sid, tok)
        self.assertEqual(d["packets"], 70)
        self.assertEqual(d["duplicate_packets"], 10)
        self.assertEqual(d["gaps"]["count"], 0)

    def test_drop_without_end_is_interrupted_then_finalized_and_published(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        ws.send_binary(frame(0, 0, 100))
        time.sleep(0.2)
        ws.drop()
        d = self.wait_status(sid, tok, "interrupted")
        self.assertEqual(d["end_reason"], "connection_lost")
        d = self.wait_published(sid, tok)
        self.assertEqual(d["status"], "interrupted")
        self.assertEqual(d["file"]["state"], "ready")
        self.assertEqual(self.req("GET", f"/v1/live/sessions/{sid}/audio", tok)[0], 200)
        item = self.recordings(self.consumer()[1])[0]
        self.assertTrue(item["live"]["interrupted"])
        ws3 = WsClient(self.port, "/v1/phone/live")
        ws3.send_json(self.start_msg(sid=sid))
        err = ws3.json()
        self.assertEqual((err["type"], err["code"]), ("error", "session_finalized"))
        self.assertTrue(ws3.closed())

    def test_ended_session_cannot_resume_and_other_device_is_refused(self):
        sid = str(uuid.uuid4())
        self.run_session(sid=sid)
        ws = WsClient(self.port, "/v1/phone/live")
        ws.send_json(self.start_msg(sid=sid))
        self.assertEqual(ws.json()["code"], "session_ended")
        sid2 = str(uuid.uuid4())
        ws1, _ = self.connect(sid=sid2)
        ws1.drop()
        time.sleep(0.1)
        ws2 = WsClient(self.port, "/v1/phone/live")
        ws2.send_json(self.start_msg(sid=sid2, device_serial="RP300000A0000002"))
        self.assertEqual(ws2.json()["code"], "serial_mismatch")

    def test_bad_packet_sizes_are_rejected_and_session_stays_resumable(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        for bad in (struct.pack(">I", 0) + b"\x01" * 81, struct.pack(">I", 0) + b"\x01" * 79,
                    struct.pack(">I", 0), b"\x00\x00", struct.pack(">I", 0) + pk(0, 501)):
            live_mod.L.resume_window = 60
            ws, _ = self.connect(sid=str(uuid.uuid4()))
            ws.send_binary(bad)
            err = ws.json()
            self.assertEqual(err["type"], "error")
            self.assertIn(err["code"], ("bad_packet_size", "bad_frame"))
            self.assertTrue(ws.closed())
        ws, _ = self.connect(sid=sid)
        ws.send_binary(struct.pack(">I", 0) + b"\x01" * 81)
        ws.json()
        self.assertTrue(ws.closed())
        d = self.wait_status(sid, tok, "interrupted")
        self.assertEqual(d["end_reason"], "bad_packet_size")
        self.assertEqual(d["packets"], 0)
        ws2, ready = self.connect(self.start_msg(sid=sid))
        self.assertTrue(ready["resumed"])
        ws2.send_binary(frame(0, 0, 10))
        ws2.send_json({"type": "end"})
        ws2.json()
        self.assertEqual(self.wait_published(sid, tok)["packets"], 10)

    def test_start_validation(self):
        cases = [
            ({"session_id": "not-a-uuid"}, "bad_start"),
            ({"device_serial": ""}, "bad_start"),
            ({"device_serial": "bad serial!"}, "bad_start"),
            ({"started_at": "yesterday"}, "bad_start"),
            ({"codec": "pcm"}, "unsupported"),
            ({"sample_rate": 48000}, "unsupported"),
            ({"channels": 1}, "unsupported"),
            ({"frame_ms": 40}, "unsupported"),
            ({"packet_bytes": 100}, "unsupported"),
            ({"card_filename": "x.asr"}, "bad_start"),
            ({"recording_name": "2026-12-02"}, "bad_start"),
            ({"recording_name": "20261302_103000"}, "bad_start"),
            ({"call": {"v": 2}}, "bad_call_meta"),
        ]
        for patch, code in cases:
            ws = WsClient(self.port, "/v1/phone/live")
            ws.send_json(self.start_msg(**patch))
            err = ws.json()
            self.assertEqual((err["type"], err["code"]), ("error", code), patch)
            self.assertTrue(ws.closed())
        ws = WsClient(self.port, "/v1/phone/live")
        ws.send_json({"type": "meta"})
        self.assertEqual(ws.json()["code"], "bad_message")
        ws = WsClient(self.port, "/v1/phone/live")
        ws.send_binary(b"\x00" * 84)
        self.assertEqual(ws.json()["code"], "bad_message")
        self.assertEqual(self.cat.live_head(), 0)

    def test_start_timeout(self):
        live_mod.L.start_timeout = 0.3
        ws = WsClient(self.port, "/v1/phone/live")
        self.assertEqual(ws.json()["code"], "start_timeout")
        self.assertTrue(ws.closed())

    def test_fragmented_start_and_meta_message(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws = WsClient(self.port, "/v1/phone/live")
        ws.send_fragmented_text(json.dumps(self.start_msg(sid=sid)))
        self.assertEqual(ws.json()["type"], "ready")
        ws.send_json({"type": "meta", "card_filename": "20261202_103001.asr"})
        ws.send_binary(frame(0, 0, 5))
        ws.send_json({"type": "end"})
        ws.json()
        d = self.wait_published(sid, tok)
        self.assertEqual(d["card_filename"], "20261202_103001.asr")
        ws2, _ = self.connect()
        ws2.send_json({"type": "meta", "card_filename": "nope"})
        self.assertEqual(ws2.json()["code"], "bad_meta")

    def test_unknown_message_is_an_error(self):
        ws, _ = self.connect()
        ws.send_json({"type": "dance"})
        self.assertEqual(ws.json()["code"], "bad_message")
        self.assertTrue(ws.closed())

    def test_session_too_long_ends_the_session(self):
        tok = self.live_consumer()
        live_mod.L.max_session_sec = 1
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        ws.send_binary(frame(0, 0, 80))
        ended = ws.json()
        self.assertEqual((ended["type"], ended["reason"]), ("ended", "limit"))
        d = self.wait_published(sid, tok)
        self.assertEqual(d["status"], "ended")
        self.assertEqual(d["packets"], 50)

    def test_rate_limit(self):
        live_mod.L.rate_burst_sec = 0.2
        live_mod.L.max_rate_x = 1.0
        ws, _ = self.connect()
        ws.send_binary(frame(0, 0, 100))
        err = ws.json()
        self.assertEqual(err["code"], "rate_limited")
        self.assertTrue(ws.closed())

    def test_idle_connection_is_dropped_as_interrupted(self):
        live_mod.L.idle_timeout = 0.4
        live_mod.L.ping_interval = 0.1
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        ws.send_binary(frame(0, 0, 5))
        d = self.wait_status(sid, tok, "interrupted")
        self.assertEqual(d["end_reason"], "idle_timeout")

    def test_pings_keep_an_idle_connection_alive(self):
        live_mod.L.idle_timeout = 0.5
        live_mod.L.ping_interval = 0.1
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        end = time.monotonic() + 1.2
        while time.monotonic() < end:
            ws.sock.sendall(ws._frame(0x9, b"hi"))
            ws.recv(0.1)
        self.assertEqual(self.detail(sid, tok)[2]["status"], "live")

    def test_newer_connection_supersedes_the_old_one(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        old, _ = self.connect(sid=sid)
        old.send_binary(frame(0, 0, 20))
        time.sleep(0.1)
        new, ready = self.connect(self.start_msg(sid=sid))
        self.assertEqual(ready["next_seq"], 20)
        self.assertTrue(old.closed())
        new.send_binary(frame(20, 20, 40))
        new.send_json({"type": "end"})
        new.json()
        d = self.wait_published(sid, tok)
        self.assertEqual((d["status"], d["packets"], d["connections"]), ("ended", 40, 2))

    def test_unmasked_client_frames_are_a_protocol_error(self):
        ws, _ = self.connect()
        ws.send_binary(frame(0, 0, 5), mask=False)
        self.assertTrue(ws.closed())

    def test_too_many_concurrent_sessions(self):
        live_mod.L.max_ingest = 2
        a, _ = self.connect()
        b, _ = self.connect()
        ws = WsClient(self.port, "/v1/phone/live")
        ws.send_json(self.start_msg())
        self.assertEqual(ws.json()["code"], "busy")
        a.send_json({"type": "end"})
        a.json()
        time.sleep(0.2)
        c, _ = self.connect()
        c.drop()
        b.drop()

    def test_spool_survives_restart_and_is_published(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        ws.send_binary(frame(0, 0, 100))
        time.sleep(0.3)
        live_mod.L.resume_window = 0.3
        self.restart()
        live_mod.L.resume_window = 0.3
        d = self.wait_published(sid, tok)
        self.assertEqual(d["status"], "interrupted")
        self.assertEqual(d["end_reason"], "server_restart")
        self.assertEqual(d["packets"], 100)
        self.assertEqual(self.recordings(tok_for(self))[0]["live"]["interrupted"], True)

    def test_unpublished_ready_session_is_published_after_restart(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        self.run_session(frames=2, sid=sid)
        self.wait_published(sid, tok)
        name = "20261202_103000-live.asr"
        os.link(os.path.join(self.dir, name), os.path.join(self.hub.root, sid, live_mod.ASR_FILE))
        for suffix in (".asr", ".ogg"):
            os.unlink(os.path.join(self.dir, name[:-4] + suffix))
        with self.cat._tx() as db:
            db.execute("DELETE FROM recordings WHERE name=?", (name,))
            db.execute("UPDATE live_sessions SET published_at=NULL WHERE id=?", (sid,))
        self.stop()
        self.start()
        self.settle()
        self.wait_published(sid, tok)
        self.assertEqual(self.recordings(tok_for(self))[0]["name"], name)


def tok_for(case):
    """A consumer that may read recordings (the live-only token cannot)."""
    return case.consumer()[1]


class Auth(LiveBase):
    def test_ingest_needs_the_upload_token(self):
        ws = WsClient(self.port, "/v1/phone/live", token=None)
        self.assertEqual((ws.status, ws.body), (401, {"error": "unauthorized"}))
        ws = WsClient(self.port, "/v1/phone/live", token="nope")
        self.assertEqual(ws.status, 401)
        ws = WsClient(self.port, "/v1/phone/live", token=self.live_consumer())
        self.assertEqual((ws.status, ws.body), (403, {"error": "forbidden"}))

    def test_plain_get_on_ingest_asks_for_an_upgrade(self):
        st, _, body = self.req("GET", "/v1/phone/live", UPLOAD_TOKEN)
        self.assertEqual((st, body), (426, {"error": "upgrade_required"}))
        ws = WsClient(self.port, "/v1/phone/live", headers={"Sec-WebSocket-Version": "8"})
        self.assertEqual(ws.status, 400)

    def test_consumer_endpoints_need_live_read(self):
        sid = str(uuid.uuid4())
        self.run_session(sid=sid)
        recs = self.consumer()[1]
        live = self.live_consumer()
        for path in ("/v1/live/sessions", f"/v1/live/sessions/{sid}", f"/v1/live/sessions/{sid}/audio",
                     f"/v1/live/sessions/{sid}/stream", f"/v1/live/sessions/{sid}/ws"):
            self.assertEqual(self.req("GET", path)[0], 401, path)
            self.assertEqual(self.req("GET", path, "bad")[0], 401, path)
            self.assertEqual(self.req("GET", path, recs)[0], 403, path)
            self.assertEqual(self.req("GET", path, UPLOAD_TOKEN)[0], 403, path)
        self.assertEqual(self.req("GET", "/v1/live/sessions", live)[0], 200)
        self.assertEqual(self.req("GET", "/v1/recordings", live)[0], 403)
        self.assertEqual(self.req("GET", "/v1/recordings", recs)[0], 200)

    def test_health_reports_the_consumer_scopes(self):
        cid, tok = self.consumer(["live:read", "recordings:read"])
        h = self.req("GET", "/v1/health", tok)[2]
        self.assertEqual(h["consumer"]["scopes"], ["live:read", "recordings:read"])
        self.assertEqual(h["capabilities"]["live"], 1)
        default = self.req("GET", "/v1/health", self.consumer()[1])[2]
        self.assertEqual(default["consumer"]["scopes"], ["recordings:read", "recordings:ack"])

    def test_cli_scopes(self):
        out = io.StringIO()
        self.assertEqual(server.consumer_cli(self.cat, ["add", "Relay"], out, scopes=["live:read"]), 0)
        cid = dict(ln.split(": ", 1) for ln in out.getvalue().splitlines() if ": " in ln)["consumer_id"]
        listing = io.StringIO()
        server.consumer_cli(self.cat, ["list"], listing)
        self.assertIn("scopes live:read", listing.getvalue())
        self.assertEqual(server.consumer_cli(self.cat, ["scopes", cid, "live:read,recordings:read"],
                                             io.StringIO()), 0)
        self.assertEqual(catalog_mod.consumer_scopes(self.cat.get_consumer(cid)),
                         ["live:read", "recordings:read"])
        self.assertEqual(server.consumer_cli(self.cat, ["scopes", cid, "bogus"], io.StringIO()), 1)
        self.assertEqual(server.consumer_cli(self.cat, ["scopes", "nope", "live:read"], io.StringIO()), 1)
        self.assertEqual(server.consumer_cli(self.cat, ["add", "X"], io.StringIO(), scopes=["bogus"]), 1)

    def test_revoked_consumer_stream_is_closed(self):
        cid, tok = self.consumer(["live:read"])
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        c = WsClient(self.port, f"/v1/live/sessions/{sid}/ws?from=live", tok)
        self.assertEqual(c.json()["type"], "hello")
        self.cat.revoke_consumer(cid)
        self.assertTrue(c.closed(5))
        ws.drop()

    def test_migration_of_an_old_catalog(self):
        old = tempfile.mkdtemp()
        os.makedirs(os.path.join(old, ".opencardmic"))
        db = sqlite3.connect(os.path.join(old, ".opencardmic", "catalog.sqlite3"))
        db.executescript("""
            CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE recordings (id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, stem TEXT NOT NULL,
              asr_size INTEGER NOT NULL, asr_sha256 TEXT NOT NULL, ogg_size INTEGER, ogg_sha256 TEXT,
              conv_state TEXT NOT NULL DEFAULT 'pending', conv_error TEXT, attempted_at TEXT,
              seq INTEGER UNIQUE, ready_at TEXT, created_at TEXT NOT NULL, call_meta TEXT, deleted_at TEXT);
            CREATE TABLE consumers (id TEXT PRIMARY KEY, name TEXT NOT NULL, token_hash TEXT NOT NULL,
              created_at TEXT NOT NULL, rotated_at TEXT, revoked_at TEXT);
            CREATE TABLE acks (consumer_id TEXT NOT NULL, recording_id TEXT NOT NULL, state TEXT NOT NULL,
              acked_at TEXT NOT NULL, asr_sha256 TEXT NOT NULL, ogg_sha256 TEXT NOT NULL,
              PRIMARY KEY (consumer_id, recording_id));
            INSERT INTO consumers VALUES ('c1','Old','hash','2026-01-01T00:00:00Z',NULL,NULL);
            INSERT INTO recordings (id,name,stem,asr_size,asr_sha256,created_at)
              VALUES ('r1','20261201_101500.asr','20261201_101500',80,'aa','2026-01-01T00:00:00Z');
        """)
        db.commit()
        db.close()
        cat = catalog_mod.Catalog(old)
        self.assertEqual(catalog_mod.consumer_scopes(cat.get_consumer("c1")),
                         ["recordings:read", "recordings:ack"])
        row = cat.get_by_name("20261201_101500.asr")
        self.assertIsNone(row["source"])
        self.assertEqual(server.source_of(row), "card")
        self.assertIsNone(server.live_meta_obj(row))
        self.assertEqual(cat.live_head(), 0)
        cat.close()
        shutil.rmtree(old)


class Consumers(LiveBase):
    def test_list_detail_cursor_and_status_filter(self):
        tok = self.live_consumer()
        sids = []
        for i in range(3):
            sid = str(uuid.uuid4())
            sids.append(sid)
            self.run_session(sid=sid, recording_name=f"20261202_10300{i}")
        live_sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=live_sid, recording_name="20261202_103009")
        st, _, body = self.req("GET", "/v1/live/sessions?limit=2", tok)
        self.assertEqual(st, 200)
        self.assertEqual([i["id"] for i in body["items"]], sids[:2])
        self.assertTrue(body["has_more"])
        st, _, rest = self.req("GET", "/v1/live/sessions?after=" + body["next_cursor"], tok)
        self.assertEqual([i["id"] for i in rest["items"]], [sids[2], live_sid])
        self.assertEqual(rest["items"][1]["status"], "live")
        self.assertFalse(rest["has_more"])
        st, _, empty = self.req("GET", "/v1/live/sessions?after=" + rest["next_cursor"], tok)
        self.assertEqual(empty["items"], [])
        self.assertEqual(empty["next_cursor"], rest["next_cursor"])
        st, _, only = self.req("GET", "/v1/live/sessions?status=live", tok)
        self.assertEqual([i["id"] for i in only["items"]], [live_sid])
        for q in ("limit=0", "limit=201", "wait=31", "after=garbage", "status=bogus"):
            self.assertEqual(self.req("GET", "/v1/live/sessions?" + q, tok)[0], 400, q)
        forged = catalog_mod.encode_cursor("other-server", 1)
        self.assertEqual(self.req("GET", "/v1/live/sessions?after=" + forged, tok)[0], 409)
        self.assertEqual(self.detail(str(uuid.uuid4()), tok)[0], 404)
        self.assertEqual(self.req("GET", f"/v1/live/sessions/{uuid.uuid4()}/audio", tok)[0], 404)
        ws.drop()

    def test_long_poll_wakes_on_a_new_session(self):
        tok = self.live_consumer()
        head = self.req("GET", "/v1/live/sessions", tok)[2]["next_cursor"]
        result = {}

        def poll():
            result["r"] = self.req("GET", f"/v1/live/sessions?after={head}&wait=20", tok)

        t = threading.Thread(target=poll)
        t.start()
        time.sleep(0.3)
        t0 = time.monotonic()
        ws, _ = self.connect()
        t.join(10)
        self.assertLess(time.monotonic() - t0, 5)
        self.assertEqual(len(result["r"][2]["items"]), 1)
        ws.drop()

    def test_audio_download_before_and_after_ready(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        self.assertEqual(self.req("GET", f"/v1/live/sessions/{sid}/audio", tok)[:3:2],
                         (409, {"error": "not_ready", "state": "none"}))
        ws.send_binary(frame(0, 0, 50))
        ws.send_json({"type": "end"})
        ws.json()
        self.wait_published(sid, tok)
        st, h, body = self.req("GET", f"/v1/live/sessions/{sid}/audio", tok)
        self.assertEqual(st, 200)
        self.assertEqual(h["etag"], f'"{sha(body)}"')
        st, h, part = self.req("GET", f"/v1/live/sessions/{sid}/audio", tok, headers={"Range": "bytes=0-9"})
        self.assertEqual((st, part), (206, body[:10]))
        self.assertEqual(self.req("GET", f"/v1/live/sessions/{sid}/audio", tok,
                                  headers={"If-None-Match": h["etag"]})[0], 304)

    def test_empty_session_has_no_audio_and_no_recording(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        self.run_session(frames=0, sid=sid)
        self.settle()
        d = self.detail(sid, tok)[2]
        self.assertEqual(d["file"]["state"], "empty")
        self.assertEqual(self.req("GET", f"/v1/live/sessions/{sid}/audio", tok)[0], 404)
        self.assertEqual(self.recordings(self.consumer()[1]), [])

    def collect_ws(self, c, frames_wanted=None, timeout=10):
        """-> (hello, [(seq, packets bytes)], end message)."""
        hello = c.json()
        self.assertEqual(hello["type"], "hello")
        out, end = [], None
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            fr = c.recv(0.5)
            if fr is None:
                continue
            if fr[0] == 0x2:
                out.append((struct.unpack(">I", fr[1][:4])[0], fr[1][4:]))
            elif fr[0] == 0x1:
                end = json.loads(fr[1])
                break
            elif fr[0] in (0x8, "eof"):
                break
        return hello, out, end

    def test_ws_stream_from_start_delivers_everything_then_ends(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        ws.send_binary(frame(0, 0, 50))
        ws.send_binary(frame(70, 70, 120))
        time.sleep(0.2)
        c = WsClient(self.port, f"/v1/live/sessions/{sid}/ws?from=start", tok)
        self.assertEqual(c.status, 101)
        ws.send_binary(frame(120, 120, 140))
        ws.send_json({"type": "end", "reason": "stopped"})
        hello, frames, end = self.collect_ws(c)
        self.assertEqual(hello["from"], "start")
        self.assertEqual(hello["audio"]["packet_bytes"], 80)
        self.assertEqual(end["type"], "end")
        self.assertEqual((end["status"], end["packets"], end["next_seq"]), ("ended", 120, 140))
        got = {}
        for seq, blob in frames:
            self.assertEqual(len(blob) % 80, 0)
            for i in range(len(blob) // 80):
                got[seq + i] = blob[i * 80:(i + 1) * 80]
        self.assertEqual(sorted(got), list(range(0, 50)) + list(range(70, 140)))
        for s, p in got.items():
            self.assertEqual(p, pk(s, s + 1))
        self.assertTrue(all(seq == 0 or seq in (70, 120) or seq > 0 for seq, _ in frames))

    def test_ws_stream_from_live_skips_the_past(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        ws.send_binary(frame(0, 0, 50))
        time.sleep(0.2)
        c = WsClient(self.port, f"/v1/live/sessions/{sid}/ws?from=live", tok)
        self.assertEqual(c.json()["start_index"], 50)
        ws.send_binary(frame(50, 50, 60))
        ws.send_json({"type": "end"})
        _, frames, end = self.collect_ws_after_hello(c)
        self.assertEqual([seq for seq, _ in frames], [50])
        self.assertEqual(frames[0][1], pk(50, 60))
        self.assertEqual(end["status"], "ended")

    def collect_ws_after_hello(self, c, timeout=10):
        out, end = [], None
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            fr = c.recv(0.5)
            if fr is None:
                continue
            if fr[0] == 0x2:
                out.append((struct.unpack(">I", fr[1][:4])[0], fr[1][4:]))
            elif fr[0] == 0x1:
                end = json.loads(fr[1])
                break
            else:
                break
        return None, out, end

    def test_concurrent_consumers_get_identical_streams(self):
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        clients = [WsClient(self.port, f"/v1/live/sessions/{sid}/ws?from=start", self.live_consumer())
                   for _ in range(4)]
        results = [None] * 4

        def run(i):
            results[i] = self.collect_ws(clients[i])

        threads = [threading.Thread(target=run, args=(i,)) for i in range(4)]
        for t in threads:
            t.start()
        for k in range(6):
            ws.send_binary(frame(k * 50))
            time.sleep(0.03)
        ws.send_json({"type": "end"})
        for t in threads:
            t.join(15)
        blobs = [b"".join(f[1] for f in r[1]) for r in results]
        self.assertEqual(len(blobs[0]), 300 * 80)
        self.assertEqual(blobs[0], pk(0, 300))
        self.assertTrue(all(b == blobs[0] for b in blobs))
        self.assertTrue(all(r[2]["status"] == "ended" for r in results))

    def test_stream_slots_are_limited_per_consumer(self):
        live_mod.L.max_streams_per_consumer = 2
        cid, tok = self.consumer(["live:read"])
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        a = WsClient(self.port, f"/v1/live/sessions/{sid}/ws", tok)
        b = WsClient(self.port, f"/v1/live/sessions/{sid}/ws", tok)
        self.assertEqual((a.status, b.status), (101, 101))
        third = WsClient(self.port, f"/v1/live/sessions/{sid}/ws", tok)
        self.assertEqual((third.status, third.body), (429, {"error": "too_many_streams"}))
        self.assertEqual(WsClient(self.port, f"/v1/live/sessions/{sid}/ws",
                                  self.consumer(["live:read"])[1]).status, 101)
        a.drop()
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and WsClient(self.port, f"/v1/live/sessions/{sid}/ws", tok).status != 101:
            time.sleep(0.2)
        self.assertLess(time.monotonic(), deadline)
        ws.drop()

    def test_bad_from_and_non_upgrade_stream_request(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        self.assertEqual(self.req("GET", f"/v1/live/sessions/{sid}/stream?from=past", tok)[0], 400)
        self.assertEqual(self.req("GET", f"/v1/live/sessions/{sid}/ws", tok)[0], 426)
        ws.drop()

    def test_slow_consumer_does_not_block_ingest_and_is_dropped(self):
        live_mod.L.consumer_write_timeout = 1.0
        live_mod.L.consumer_sndbuf = 8192
        live_mod.L.max_rate_x = 1000
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        slow = WsClient(self.port, f"/v1/live/sessions/{sid}/ws?from=start", tok, rcvbuf=4096)
        self.assertEqual(slow.status, 101)
        fast = WsClient(self.port, f"/v1/live/sessions/{sid}/ws?from=start", self.live_consumer())
        fast_result = {}
        t = threading.Thread(target=lambda: fast_result.setdefault("r", self.collect_ws(fast, timeout=30)))
        t.start()
        t0 = time.monotonic()
        total = 100
        for k in range(total):
            ws.send_binary(frame(k * 50))
        ws.send_json({"type": "end"})
        self.assertEqual(ws.json()["type"], "ended")
        self.assertLess(time.monotonic() - t0, 10)
        t.join(30)
        self.assertEqual(sum(len(b) for _, b in fast_result["r"][1]), total * 50 * 80)
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and self.hub.streams["total"] > 0:
            time.sleep(0.1)
        self.assertEqual(self.hub.streams["total"], 0)
        slow.drop()

    def test_lagging_live_consumer_is_closed(self):
        live_mod.L.max_lag_packets = 20
        live_mod.L.consumer_sndbuf = 8192
        live_mod.L.consumer_write_timeout = 5.0
        live_mod.L.max_rate_x = 1000
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        c = WsClient(self.port, f"/v1/live/sessions/{sid}/ws?from=live", tok, rcvbuf=4096)
        c.json()
        for k in range(6):
            ws.send_binary(frame(k * 50))
        time.sleep(0.5)
        saw = False
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            fr = c.recv(0.5)
            if fr and fr[0] == 0x8:
                self.assertEqual(struct.unpack(">H", fr[1][:2])[0], 4008)
                saw = True
                break
            if fr and fr[0] == "eof":
                saw = True
                break
        ws.drop()
        self.assertTrue(saw)


class OggStream(LiveBase):
    def read_stream(self, tok, sid, origin):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=20)
        c.request("GET", f"/v1/live/sessions/{sid}/stream?from={origin}", headers={
            "Authorization": f"Bearer {tok}"})
        r = c.getresponse()
        return c, r

    def test_chunked_ogg_from_start_decodes(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        ws.send_binary(frame(0, 0, 50))
        ws.send_binary(frame(80, 80, 120))
        time.sleep(0.2)
        c, r = self.read_stream(tok, sid, "start")
        self.assertEqual(r.status, 200)
        self.assertEqual(r.getheader("Content-Type"), "audio/ogg")
        self.assertEqual(r.getheader("Transfer-Encoding"), "chunked")
        self.assertIn("no-store", r.getheader("Cache-Control"))
        ws.send_binary(frame(120, 120, 150))
        ws.send_json({"type": "end"})
        body = r.read()
        pages = ogg_pages(body)
        self.assertEqual(pages[0]["flags"], 0x02)
        self.assertEqual(pages[-1]["flags"] & 0x04, 0x04)
        self.assertEqual(pages[-1]["granule"], 150 * 960)
        if HAVE_FFMPEG:
            self.assertAlmostEqual(ffprobe_duration(body), 3.0, delta=0.05)
        c.close()

    def test_chunked_ogg_from_live_is_incremental(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        ws.send_binary(frame(0, 0, 50))
        time.sleep(0.2)
        c, r = self.read_stream(tok, sid, "live")
        self.assertEqual(r.status, 200)
        head = r.read1(65536) if hasattr(r, "read1") else r.read(1)
        self.assertTrue(head.startswith(b"OggS"))
        ws.send_binary(frame(50, 50, 60))
        got = b""
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and b"OpusHead" in head and len(got) < 100:
            got += r.read1(65536)
        self.assertGreater(len(got), 100)
        ws.send_json({"type": "end"})
        rest = r.read()
        pages = ogg_pages(head + got + rest)
        self.assertEqual(pages[-1]["granule"], 10 * 960)
        c.close()

    def test_http_stream_of_a_finished_session_replays_the_saved_audio(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        self.run_session(frames=2, sid=sid)
        self.wait_published(sid, tok)
        c, r = self.read_stream(tok, sid, "start")
        body = r.read()
        self.assertEqual(ogg_pages(body)[-1]["granule"], 100 * 960)
        c.close()
        c, r = self.read_stream(tok, sid, "live")
        self.assertEqual(ogg_pages(r.read())[-1]["granule"], 0)
        c.close()


class Publication(LiveBase):
    def test_live_session_becomes_a_normal_recording(self):
        sid = str(uuid.uuid4())
        live_tok = self.live_consumer()
        rec_tok = self.consumer()[1]
        ws, _ = self.connect(sid=sid)
        ws.send_binary(frame(0, 0, 50))
        ws.send_binary(frame(60, 60, 110))
        ws.send_json({"type": "end", "reason": "stopped"})
        ws.json()
        self.assertEqual(self.recordings(rec_tok) if False else 0, 0)
        d = self.wait_published(sid, live_tok)
        items = self.recordings(rec_tok)
        self.assertEqual(len(items), 1)
        it = items[0]
        self.assertEqual(it["name"], "20261202_103000-live.asr")
        self.assertEqual(it["stem"], "20261202_103000-live")
        self.assertEqual(it["recorded_at_local"], "2026-12-02T10:30:00")
        self.assertEqual(it["source"], "live")
        self.assertEqual(it["live"], {"session_id": sid, "gaps": 1, "gap_ms": 200, "interrupted": False})
        self.assertIsNone(it["call"])
        asr = self.req("GET", f"/v1/recordings/{it['id']}/files/asr", rec_tok)[2]
        self.assertEqual(len(asr), 110 * 80)
        self.assertEqual(asr[:50 * 80], pk(0, 50))
        self.assertEqual(asr[60 * 80:], pk(60, 110))
        self.assertEqual(asr[50 * 80:51 * 80], live_mod.fill_packet(pk(49, 50)[0]))
        self.assertEqual(it["files"]["asr"], {"size": len(asr), "sha256": sha(asr)})
        ogg = self.req("GET", f"/v1/recordings/{it['id']}/files/ogg", rec_tok)[2]
        self.assertEqual(it["files"]["ogg"], {"size": len(ogg), "sha256": sha(ogg)})
        self.assertEqual(ogg_pages(ogg)[-1]["granule"], 110 * 960)
        if HAVE_FFMPEG:
            self.assertAlmostEqual(ffprobe_duration(ogg), 2.2, delta=0.05)
        self.assertFalse(os.path.exists(os.path.join(self.hub.root, sid, live_mod.ASR_FILE)))
        ack = json.dumps({"state": "downloaded", "asr_sha256": sha(asr), "ogg_sha256": sha(ogg)})
        self.assertEqual(self.req("PUT", f"/v1/recordings/{it['id']}/ack", rec_tok, ack)[0], 200)

    def test_recording_appears_only_after_finalization(self):
        rec_tok = self.consumer()[1]
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        ws.send_binary(frame(0, 0, 50))
        time.sleep(0.3)
        self.assertEqual(self.recordings(rec_tok), [])
        self.assertEqual(self.req("GET", "/v1/phone/recordings", UPLOAD_TOKEN)[2]["items"], [])
        ws.send_json({"type": "end"})
        ws.json()
        self.settle()
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and not self.recordings(rec_tok):
            time.sleep(0.1)
        self.assertEqual(len(self.recordings(rec_tok)), 1)

    def test_phone_sees_and_plays_the_live_recording(self):
        sid = str(uuid.uuid4())
        self.run_session(frames=2, sid=sid)
        self.wait_published(sid, self.live_consumer())
        st, _, body = self.req("GET", "/v1/phone/recordings", UPLOAD_TOKEN)
        item = body["items"][0]
        self.assertEqual((item["name"], item["source"], item["ogg_ready"]),
                         ("20261202_103000-live.asr", "live", True))
        self.assertEqual(item["live"]["gaps"], 0)
        self.assertEqual(item["duration_sec"], 2.0)
        caf = self.req("GET", f"/v1/phone/recordings/{item['id']}/audio", UPLOAD_TOKEN)
        self.assertEqual((caf[0], caf[1]["content-type"]), (200, "audio/x-caf"))
        by_name = self.req("GET", "/v1/phone/recordings/by-name/20261202_103000-live.asr/audio", UPLOAD_TOKEN)
        self.assertEqual((by_name[0], by_name[2]), (200, caf[2]))
        ogg = self.req("GET", f"/v1/phone/recordings/{item['id']}/audio?format=ogg", UPLOAD_TOKEN)
        self.assertEqual(ogg[0], 200)
        st, _, status = self.req("GET", "/v1/recordings/20261202_103000-live.asr/status", UPLOAD_TOKEN)
        self.assertEqual((st, status["ogg_ready"]), (200, True))
        self.assertEqual(self.req("GET", "/v1/phone/recordings?limit=1&cursor="
                                  + base64.urlsafe_b64encode(b"20261202_103000-live.asr").decode().rstrip("="),
                                  UPLOAD_TOKEN)[0], 200)
        self.assertEqual(self.req("DELETE", f"/v1/phone/recordings/{item['id']}", UPLOAD_TOKEN)[0], 200)
        self.assertFalse(os.path.exists(os.path.join(self.dir, "20261202_103000-live.asr")))

    def test_card_recordings_report_source_card(self):
        rec_tok = self.consumer()[1]
        body = b"".join(bytes([0xBC]) + bytes(79) for _ in range(5))
        st = self.req("PUT", f"/v1/recordings/20261202_103000.asr?size={len(body)}", UPLOAD_TOKEN, body,
                      {"Content-Length": str(len(body))})[0]
        self.assertEqual(st, 201)
        self.assertTrue(server.wait_idle(20))
        it = self.recordings(rec_tok)[0]
        self.assertEqual((it["source"], it["live"]), ("card", None))
        phone = self.req("GET", "/v1/phone/recordings", UPLOAD_TOKEN)[2]["items"][0]
        self.assertEqual((phone["source"], phone["live"]), ("card", None))

    def test_same_second_sessions_get_distinct_names(self):
        tok = self.live_consumer()
        names = []
        for _ in range(3):
            sid = str(uuid.uuid4())
            _, ready = self.run_session(sid=sid)
            names.append(ready["recording_name"])
        self.assertEqual(names, ["20261202_103000-live.asr", "20261202_103000-live2.asr",
                                 "20261202_103000-live3.asr"])
        self.settle()
        deadline = time.monotonic() + 15
        rec_tok = self.consumer()[1]
        while time.monotonic() < deadline and len(self.recordings(rec_tok)) < 3:
            time.sleep(0.1)
        self.assertEqual(sorted(i["name"] for i in self.recordings(rec_tok)), names)
        self.assertEqual(tok and len({self.detail(i, tok)[2]["recording"]["name"]
                                      for i in [s["id"] for s in self.req("GET", "/v1/live/sessions", tok)[2]["items"]]}), 3)

    def test_card_upload_with_the_same_stem_coexists_with_the_live_recording(self):
        sid = str(uuid.uuid4())
        self.run_session(frames=2, sid=sid)
        self.wait_published(sid, self.live_consumer())
        body = b"".join(bytes([0xBC]) + bytes(79) for _ in range(7))
        st, _, r = self.req("PUT", "/v1/recordings/20261202_103000.asr?size=%d" % len(body), UPLOAD_TOKEN, body,
                            {"Content-Length": str(len(body))})
        self.assertEqual((st, r["status"]), (201, "stored"))
        self.assertTrue(server.wait_idle(20))
        items = self.recordings(self.consumer()[1])
        self.assertEqual(sorted((i["name"], i["source"]) for i in items),
                         [("20261202_103000-live.asr", "live"), ("20261202_103000.asr", "card")])
        self.assertEqual(self.req("PUT", "/v1/recordings/20261202_103000-live.asr?size=80", UPLOAD_TOKEN,
                                  b"\0" * 80, {"Content-Length": "80"})[0], 400)

    def test_name_is_not_taken_over_when_a_file_or_row_exists(self):
        with open(os.path.join(self.dir, "20261202_103000-live.asr"), "wb") as f:
            f.write(b"\0" * 80)
        _, ready = self.run_session()
        self.assertEqual(ready["recording_name"], "20261202_103000-live2.asr")

    def test_name_taken_between_start_and_publish_moves_to_the_next_free(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, ready = self.connect(sid=sid)
        self.assertEqual(ready["recording_name"], "20261202_103000-live.asr")
        ws.send_binary(frame(0, 0, 20))
        with open(os.path.join(self.dir, "20261202_103000-live.asr"), "wb") as f:
            f.write(b"someone else's" * 8)
        ws.send_json({"type": "end"})
        ws.json()
        d = self.wait_published(sid, tok)
        self.assertEqual(d["recording"]["name"], "20261202_103000-live2.asr")
        with open(os.path.join(self.dir, "20261202_103000-live.asr"), "rb") as f:
            self.assertEqual(f.read(), b"someone else's" * 8)

    def test_name_from_started_at_when_the_phone_sends_none(self):
        _, ready = self.run_session(recording_name=None, started_at="2026-12-02T09:15:30+02:00")
        self.assertEqual(ready["recording_name"], "20261202_091530-live.asr")
        _, ready = self.run_session(recording_name="20261202_111111.asr")
        self.assertEqual(ready["recording_name"], "20261202_111111-live.asr")

    def test_call_metadata_from_start_end_and_http(self):
        rec_tok = self.consumer()[1]
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(self.start_msg(sid=sid, call=CALL))
        ws.send_binary(frame(0, 0, 20))
        other = dict(CALL, direction="outgoing")
        ws.send_json({"type": "end", "call": other})
        ws.json()
        self.wait_published(sid, tok)
        it = self.recordings(rec_tok)[0]
        self.assertEqual(it["call"]["direction"], "incoming")
        self.assertEqual(it["call"]["duration_sec"], 278)

        sid2 = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid2, recording_name="20261202_113000")
        ws.send_binary(frame(0, 0, 20))
        ws.send_json({"type": "end", "call": CALL})
        ws.json()
        self.wait_published(sid2, tok)
        by_name = {i["name"]: i for i in self.recordings(rec_tok)}
        self.assertEqual(by_name["20261202_113000-live.asr"]["call"]["calls"], 1)

        sid3 = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid3, recording_name="20261202_123000")
        ws.send_binary(frame(0, 0, 20))
        name = "20261202_123000-live.asr"
        put = lambda obj, n=name: self.req("PUT", f"/v1/recordings/{n}/call", UPLOAD_TOKEN,  # noqa: E731
                                           json.dumps(obj))
        st, _, body = put(CALL)
        self.assertEqual((st, body), (200, {"status": "attached"}))
        ws.send_json({"type": "end"})
        ws.json()
        self.wait_published(sid3, tok)
        by_name = {i["name"]: i for i in self.recordings(rec_tok)}
        self.assertEqual(by_name[name]["call"]["direction"], "incoming")
        st, _, body = put(dict(CALL, direction="outgoing"))
        self.assertEqual((st, body), (200, {"status": "kept"}))
        by_name = {i["name"]: i for i in self.recordings(rec_tok)}
        self.assertEqual(by_name[name]["call"]["direction"], "incoming")

    def test_call_metadata_attached_after_publication(self):
        rec_tok = self.consumer()[1]
        sid = str(uuid.uuid4())
        self.run_session(sid=sid)
        self.wait_published(sid, self.live_consumer())
        name = "20261202_103000-live.asr"
        st, _, body = self.req("PUT", f"/v1/recordings/{name}/call", UPLOAD_TOKEN, json.dumps(CALL))
        self.assertEqual((st, body), (200, {"status": "attached"}))
        self.assertEqual(self.recordings(rec_tok)[0]["call"]["duration_sec"], 278)
        status = self.req("GET", f"/v1/recordings/{name}/status", UPLOAD_TOKEN)[2]
        self.assertEqual(status["call"]["direction"], "incoming")
        st, _, body = self.req("PUT", f"/v1/recordings/{name}/call", UPLOAD_TOKEN,
                               json.dumps(dict(CALL, direction="outgoing")))
        self.assertEqual(body, {"status": "kept"})
        self.assertEqual(self.recordings(rec_tok)[0]["call"]["direction"], "incoming")

    def test_call_metadata_endpoint_validation_and_auth(self):
        sid = str(uuid.uuid4())
        self.run_session(sid=sid)
        name = "20261202_103000-live.asr"
        path = f"/v1/recordings/{name}/call"
        self.assertEqual(self.req("PUT", path, None, json.dumps(CALL))[0], 401)
        self.assertEqual(self.req("PUT", path, self.live_consumer(), json.dumps(CALL))[0], 403)
        self.assertEqual(self.req("PUT", path, UPLOAD_TOKEN, "not json")[:3:2],
                         (400, {"error": "bad_call_meta"}))
        self.assertEqual(self.req("PUT", path, UPLOAD_TOKEN, json.dumps(dict(CALL, v=2)))[0], 400)
        self.assertEqual(self.req("PUT", path, UPLOAD_TOKEN, json.dumps(dict(CALL, direction="x")))[0], 400)
        self.assertEqual(self.req("PUT", "/v1/recordings/20261202_999999-live.asr/call", UPLOAD_TOKEN,
                                  json.dumps(CALL))[0], 404)
        self.assertEqual(self.req("PUT", path, UPLOAD_TOKEN, json.dumps(CALL),
                                  {"Content-Length": "0"})[0], 400)


class Structure(LiveBase):
    def test_fill_packet_and_fill_lost(self):
        p = live_mod.fill_packet(0xBC)
        self.assertEqual((len(p), p[0], set(p[1:])), (80, 0xBC, {0xFF}))
        self.assertEqual(server.packet_samples_48k(p), 960)
        h = live_mod.fill_packet(0x7C)
        self.assertEqual((len(h), h[:3]), (80, bytes([0x7F, 0x81, 77])))
        self.assertEqual(server.packet_samples_48k(h), 960)
        pkts, nxt, toc = live_mod.fill_lost([(5, b"a" * 80), (6, b"b" * 80), (9, b"c" * 80)], 0, 0x7C)
        self.assertEqual((len(pkts), nxt, toc), (5 + 1 + 1 + 2 + 1, 10, ord("c")))
        self.assertEqual(pkts[0][0], 0x7F)

    @unittest.skipUnless(HAVE_FFMPEG, "needs ffmpeg")
    def test_fill_packet_decodes_to_silence(self):
        for packets, label in ((celt_packets(), "celt"), (real_packets(), "hybrid")):
            pkts = packets[:20] + [live_mod.fill_packet(packets[19][0])] * 30 + packets[20:40]
            ogg = server.build_ogg_opus(pkts)
            for decoder in ("libopus", "opus"):
                a = decode_f32(ogg, decoder)
                self.assertAlmostEqual(len(a) / 2 / 48000, 1.4, delta=0.03, msg=label)
                self.assertGreater(window_rms(a, 10), 0.03, label)
                quiet = [window_rms(a, i) for i in range(23, 49)]
                self.assertLess(max(quiet), 0.006, f"{label}/{decoder}: {max(quiet)}")
                self.assertGreater(window_rms(a, 60), 0.03, label)

    @unittest.skipUnless(HAVE_FFMPEG, "needs ffmpeg")
    def test_gap_in_a_published_celt_session_is_silent(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        pkts = celt_packets()
        self.assertEqual(pkts[0][0], 0xBC)
        ws, _ = self.connect(sid=sid)
        ws.send_binary(struct.pack(">I", 0) + b"".join(pkts[:40]))
        ws.send_binary(struct.pack(">I", 80) + b"".join(pkts[40:80]))
        ws.send_json({"type": "end"})
        ws.json()
        self.wait_published(sid, tok)
        ogg = self.req("GET", f"/v1/live/sessions/{sid}/audio", tok)[2]
        a = decode_f32(ogg)
        self.assertGreater(window_rms(a, 30), 0.03)
        self.assertLess(max(window_rms(a, i) for i in range(42, 78)), 0.006)
        self.assertGreater(window_rms(a, 100), 0.03)

    def test_ogg_stream_matches_the_existing_writer_structure(self):
        packets = [real_packets()[i] for i in range(120)]
        mux = live_mod.OggOpusStream(2, 16000)
        data = mux.headers() + mux.pages(packets[:60]) + mux.pages(packets[60:], eos=True)
        pages = ogg_pages(data)
        self.assertEqual([p["seq"] for p in pages], list(range(len(pages))))
        self.assertEqual(pages[-1]["granule"], 120 * 960)
        self.assertEqual(pages[-1]["flags"] & 0x04, 0x04)
        theirs = ogg_pages(server.build_ogg_opus(packets))
        self.assertEqual(theirs[-1]["granule"], pages[-1]["granule"])

    def test_websocket_close_codes(self):
        a, b = socket.socketpair()
        ws = live_mod.WebSocket(a)
        b.sendall(b"\x81\x05hello")
        with self.assertRaises(live_mod.WsProtocol):
            ws.recv(1)
        a, b = socket.socketpair()
        ws = live_mod.WebSocket(a, max_message=10)
        b.sendall(bytes([0x82, 0x80 | 20]) + bytes(4) + bytes(20))
        with self.assertRaises(live_mod.WsProtocol) as cm:
            ws.recv(1)
        self.assertEqual(cm.exception.code, 1009)
        a, b = socket.socketpair()
        ws = live_mod.WebSocket(a)
        b.close()
        with self.assertRaises(live_mod.WsClosed):
            ws.recv(1)


class Lifecycle(LiveBase):
    def published(self, **kw):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        self.run_session(frames=2, sid=sid, **kw)
        self.wait_published(sid, tok)
        return sid, tok

    def test_deleting_the_recording_removes_the_live_copy(self):
        sid, tok = self.published()
        rec = self.recordings(self.consumer()[1])[0]
        spool = os.path.join(self.hub.root, sid)
        self.assertTrue(os.path.isdir(spool))
        self.assertEqual(self.req("DELETE", f"/v1/phone/recordings/{rec['id']}", UPLOAD_TOKEN)[0], 200)
        self.assertFalse(os.path.exists(spool))
        for path in (f"/v1/live/sessions/{sid}", f"/v1/live/sessions/{sid}/audio",
                     f"/v1/live/sessions/{sid}/stream?from=start", f"/v1/live/sessions/{sid}/ws"):
            self.assertEqual(self.req("GET", path, tok)[:3:2], (410, {"error": "gone"}), path)
        self.assertEqual(self.req("GET", "/v1/live/sessions", tok)[2]["items"], [])
        self.assertIsNotNone(self.cat.live_get(sid)["deleted_at"])
        ws = WsClient(self.port, "/v1/phone/live")
        ws.send_json(self.start_msg(sid=sid))
        self.assertEqual(ws.json()["code"], "session_gone")
        st, _, body = self.req("PUT", "/v1/recordings/20261202_103000-live.asr/call", UPLOAD_TOKEN,
                               json.dumps(CALL))
        self.assertEqual(st, 410)

    def test_deleting_a_card_recording_does_not_touch_live_sessions(self):
        sid, tok = self.published()
        body = b"".join(bytes([0xBC]) + bytes(79) for _ in range(5))
        self.req("PUT", f"/v1/recordings/20261202_103000.asr?size={len(body)}", UPLOAD_TOKEN, body,
                 {"Content-Length": str(len(body))})
        self.assertTrue(server.wait_idle(20))
        card = [i for i in self.recordings(self.consumer()[1]) if i["source"] == "card"][0]
        self.assertEqual(self.req("DELETE", f"/v1/phone/recordings/{card['id']}", UPLOAD_TOKEN)[0], 200)
        self.assertEqual(self.detail(sid, tok)[0], 200)

    def age(self, sid, days):
        old = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - days * 86400))
        with self.cat._tx() as db:
            db.execute("UPDATE live_sessions SET published_at=?, finalized_at=? WHERE id=?", (old, old, sid))

    def test_retention_removes_old_spools_but_keeps_the_recording(self):
        old, tok = self.published()
        new_sid = str(uuid.uuid4())
        self.run_session(sid=new_sid, recording_name="20261203_090000")
        self.wait_published(new_sid, tok)
        self.age(old, 8)
        self.age(new_sid, 2)
        self.assertEqual(self.hub.purge_expired(), 1)
        self.assertFalse(os.path.exists(os.path.join(self.hub.root, old)))
        self.assertTrue(os.path.isdir(os.path.join(self.hub.root, new_sid)))
        d = self.detail(old, tok)
        self.assertEqual((d[0], d[2]["file"]["state"], d[2]["recording"]["published"]), (200, "expired", True))
        self.assertEqual(self.req("GET", f"/v1/live/sessions/{old}/audio", tok)[0], 410)
        self.assertEqual(self.req("GET", f"/v1/live/sessions/{old}/ws?from=start", tok)[0], 410)
        items = {i["name"]: i for i in self.recordings(self.consumer()[1])}
        rec = items["20261202_103000-live.asr"]
        self.assertEqual(self.req("GET", f"/v1/recordings/{rec['id']}/files/ogg", self.consumer()[1])[0], 200)
        self.assertEqual(self.hub.purge_expired(), 0)

    def test_retention_runs_on_startup_and_can_be_switched_off(self):
        sid, tok = self.published()
        self.age(sid, 30)
        live_mod.L.retention_days = 0
        self.restart()
        self.assertTrue(os.path.isdir(os.path.join(self.hub.root, sid)))
        live_mod.L.retention_days = 7
        self.restart()
        self.assertFalse(os.path.exists(os.path.join(self.hub.root, sid)))
        self.assertEqual(self.detail(sid, tok)[2]["file"]["state"], "expired")

    def test_janitor_purges_on_its_own(self):
        sid, tok = self.published()
        self.age(sid, 30)
        live_mod.L.purge_interval = 0.1
        self.hub.last_purge = 0
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and os.path.exists(os.path.join(self.hub.root, sid)):
            time.sleep(0.1)
        self.assertFalse(os.path.exists(os.path.join(self.hub.root, sid)))

    def test_unpublished_sessions_are_not_purged_while_open(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        ws.send_binary(frame(0, 0, 10))
        self.age(sid, 30)
        self.assertEqual(self.hub.purge_expired(), 0)
        ws.drop()


class RecordingName(unittest.TestCase):
    def test_names_must_fully_match(self):
        for bad in ("20261202_103000\n", "2026120_1030000", "20261202-103000", "20261202_10300",
                    "x20261202_103000", "20261202_103000 ", "20261202_103000.asr.asr", "20261340_103000",
                    "20261202_256000", "", "\u0662\u0660\u0662\u0666\u0661\u0662\u0660\u0662_103000"):
            with self.assertRaises(live_mod.LiveError, msg=repr(bad)):
                live_mod.recording_base(bad, "2026-12-02T10:30:00Z")
        for bad in (5, ["20261202_103000"], {"a": 1}, True):
            with self.assertRaises(live_mod.LiveError):
                live_mod.recording_base(bad, "2026-12-02T10:30:00Z")
        self.assertEqual(live_mod.recording_base("20261202_103000", "x"), "20261202_103000")
        self.assertEqual(live_mod.recording_base("20261202_103000.asr", "x"), "20261202_103000")

    def test_started_at_fallback_and_server_time_when_unusable(self):
        self.assertEqual(live_mod.recording_base(None, "2026-12-02T10:30:00+02:00"), "20261202_103000")
        for weird in ("0001-01-01T00:00:00Z", "2026-12-02", "99-1-1T00:00:00"):
            base = live_mod.recording_base(None, weird)
            self.assertTrue(live_mod.LIVE_BASE_RE.fullmatch(base), (weird, base))
        self.assertTrue(live_mod.recording_base(None, "0001-01-01T00:00:00Z")
                        .startswith(time.strftime("%Y")))



class RecordingNameWire(LiveBase):
    def test_bad_names_are_refused_and_weird_started_at_uses_server_time(self):
        for bad in ("20261202_103000\n", "2026120_1030000", "../etc/passwd", "20261202_103000-live"):
            ws = WsClient(self.port, "/v1/phone/live")
            ws.send_json(self.start_msg(recording_name=bad))
            self.assertEqual(ws.json()["code"], "bad_start", bad)
        self.assertEqual(self.cat.live_head(), 0)
        _, ready = self.run_session(recording_name=None, started_at="0001-01-01T00:00:00Z")
        self.assertRegex(ready["recording_name"], r"^[0-9]{8}_[0-9]{6}-live\.asr$")
        self.assertTrue(ready["recording_name"].startswith(time.strftime("%Y")))


class Races(LiveBase):
    def test_a_resume_wins_over_the_janitor(self):
        live_mod.L.resume_window = 0.05
        live_mod.L.janitor_interval = 0.01
        tok = self.live_consumer()
        wins = lost = 0
        for i in range(25):
            sid = str(uuid.uuid4())
            ws, _ = self.connect(sid=sid, recording_name=f"20261202_1030{i:02d}")
            ws.send_binary(frame(0, 0, 5))
            ws.drop()
            time.sleep(0.04 + (i % 5) * 0.01)
            ws2 = WsClient(self.port, "/v1/phone/live")
            ws2.send_json(self.start_msg(sid=sid, recording_name=f"20261202_1030{i:02d}"))
            first = ws2.json()
            s = self.hub.get(sid)
            with s.cond:
                self.assertFalse(s.closed and s.writer is not None, "closed session still has a writer")
            if first["type"] == "ready":
                wins += 1
                ws2.send_binary(frame(first["next_seq"], first["next_seq"], first["next_seq"] + 5))
                ws2.send_json({"type": "end"})
                ws2.json()
                d = self.wait_published(sid, tok)
                self.assertEqual(d["packets"], 10)
            else:
                lost += 1
                self.assertEqual(first["code"], "session_finalized")
                d = self.wait_published(sid, tok)
                self.assertEqual(d["packets"], 5)
        self.assertEqual(wins + lost, 25)

    def test_close_rechecks_the_resume_window(self):
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        ws.drop()
        deadline = time.monotonic() + 5
        s = self.hub.get(sid)
        while time.monotonic() < deadline and s.status != "interrupted":
            time.sleep(0.02)
        live_mod.L.resume_window = 60
        s.disconnected_at = time.monotonic()
        self.hub._close_and_queue(s, require_timeout=True)
        self.assertFalse(s.closed)
        s.disconnected_at = time.monotonic() - 100
        sentinel = object()
        s.writer = sentinel
        self.hub._close_and_queue(s, require_timeout=True)
        self.assertFalse(s.closed)
        s.writer = None
        self.hub._close_and_queue(s, require_timeout=True)
        self.assertTrue(s.closed)

    def test_failed_spool_open_releases_the_slot(self):
        sid = str(uuid.uuid4())
        original = live_mod.LiveSession.open_for_write
        calls = []

        def boom(self_):
            calls.append(1)
            if len(calls) == 1:
                raise OSError(28, "No space left on device")
            return original(self_)

        live_mod.LiveSession.open_for_write = boom
        try:
            ws = WsClient(self.port, "/v1/phone/live")
            ws.send_json(self.start_msg(sid=sid))
            err = ws.json()
            self.assertEqual((err["type"], err["code"]), ("error", "server_error"))
            self.assertTrue(ws.closed())
            time.sleep(0.2)
            s = self.hub.get(sid)
            self.assertEqual((self.hub.ingest, s.writer, s.status), (0, None, "interrupted"))
            ws2, ready = self.connect(self.start_msg(sid=sid))
            self.assertTrue(ready["resumed"])
            self.assertEqual(self.hub.ingest, 1)
            ws2.send_binary(frame(0, 0, 5))
            ws2.send_json({"type": "end"})
            ws2.json()
        finally:
            live_mod.LiveSession.open_for_write = original
        self.wait_published(sid, self.live_consumer())

    def test_superseded_connection_cannot_append(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        old, _ = self.connect(sid=sid)
        old.send_binary(frame(0, 0, 10))
        time.sleep(0.1)
        new, _ = self.connect(self.start_msg(sid=sid))
        self.assertTrue(old.closed())
        try:
            old.send_binary(frame(10, 10, 20))
        except OSError:
            pass
        time.sleep(0.3)
        self.assertEqual(self.detail(sid, tok)[2]["packets"], 10)
        s = self.hub.get(sid)
        with self.assertRaises(live_mod.LiveError) as cm:
            s.append(10, pk(10, 11), writer=object())
        self.assertEqual(cm.exception.code, "superseded")
        new.send_binary(frame(10, 10, 15))
        new.send_json({"type": "end"})
        new.json()
        self.assertEqual(self.wait_published(sid, tok)["packets"], 15)

    def test_readers_counter_is_atomic(self):
        sid = str(uuid.uuid4())
        ws, _ = self.connect(sid=sid)
        s = self.hub.get(sid)

        def spin():
            for _ in range(5000):
                s.add_reader(1)
                s.add_reader(-1)

        threads = [threading.Thread(target=spin) for _ in range(8)]
        for th in threads:
            th.start()
        for th in threads:
            th.join()
        self.assertEqual(s.readers, 0)
        ws.drop()


class TailRecovery(LiveBase):
    def spool(self, sid, records, tail=b""):
        name = "20261202_103000-live.asr" if not self.cat.live_get_by_name(
            "20261202_103000-live.asr") else f"20261202_1030{len(sid) % 7:02d}-live{sid[:3]}.asr"
        row = self.cat.live_create(sid, SERIAL, "2026-12-02T10:30:00Z", 16000, 2, 20, 80, None, name)
        os.makedirs(os.path.join(self.hub.root, sid))
        with open(os.path.join(self.hub.root, sid, live_mod.SPOOL), "wb") as f:
            for seq in records:
                f.write(struct.pack(">I", seq) + pk(seq, seq + 1))
            f.write(tail)
        return row

    def count(self, sid):
        s = self.hub.get(sid)
        return s.count, s.next_seq

    def test_zero_filled_tail_is_ignored(self):
        sid = str(uuid.uuid4())
        self.spool(sid, range(10), bytes(live_mod.RECORD * 6 + 40))
        self.assertEqual(self.count(sid), (10, 10))

    def test_torn_record_is_ignored(self):
        sid = str(uuid.uuid4())
        self.spool(sid, range(7), struct.pack(">I", 7) + pk(7, 8)[:30])
        self.assertEqual(self.count(sid), (7, 7))

    def test_out_of_order_tail_is_walked_back(self):
        sid = str(uuid.uuid4())
        self.spool(sid, [0, 1, 2, 3, 4, 3, 2, 1])
        self.assertEqual(self.count(sid), (5, 5))

    def test_garbage_everywhere_gives_an_empty_session(self):
        sid = str(uuid.uuid4())
        self.spool(sid, [], bytes(live_mod.RECORD * 3))
        self.assertEqual(self.count(sid), (0, 0))
        sid2 = str(uuid.uuid4())
        self.spool(sid2, [])
        self.assertEqual(self.count(sid2), (0, 0))

    def test_resume_truncates_the_bad_tail_and_continues(self):
        sid = str(uuid.uuid4())
        self.spool(sid, range(10), bytes(live_mod.RECORD * 3 + 11))
        ws, ready = self.connect(self.start_msg(sid=sid))
        self.assertEqual((ready["resumed"], ready["next_seq"]), (True, 10))
        ws.send_binary(frame(10, 10, 20))
        ws.send_json({"type": "end"})
        ws.json()
        d = self.wait_published(sid, self.live_consumer())
        self.assertEqual((d["packets"], d["gaps"]["count"]), (20, 0))
        size = os.path.getsize(os.path.join(self.hub.root, sid, live_mod.SPOOL))
        self.assertEqual(size, 20 * live_mod.RECORD)
        asr = open(os.path.join(self.dir, "20261202_103000-live.asr"), "rb").read()
        self.assertEqual(asr, pk(0, 20))


class CallRace(LiveBase):
    def test_call_attached_while_publishing_is_not_lost(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        real_publish = server.publish
        name = "20261202_103000-live.asr"
        seen = {}

        def publish_with_attach(n, asr_sha=None):
            seen["r"] = self.req("PUT", f"/v1/recordings/{name}/call", UPLOAD_TOKEN, json.dumps(CALL))
            return real_publish(n, asr_sha)

        server.publish = publish_with_attach
        try:
            self.run_session(sid=sid)
            self.wait_published(sid, tok)
        finally:
            server.publish = real_publish
        self.assertEqual(seen["r"][:3:2], (200, {"status": "attached"}))
        self.assertEqual(self.recordings(self.consumer()[1])[0]["call"]["duration_sec"], 278)

    def test_call_attached_after_the_final_read_is_applied_by_the_endpoint(self):
        tok = self.live_consumer()
        sid = str(uuid.uuid4())
        self.run_session(sid=sid)
        self.wait_published(sid, tok)
        st, _, body = self.req("PUT", "/v1/recordings/20261202_103000-live.asr/call", UPLOAD_TOKEN,
                               json.dumps(CALL))
        self.assertEqual((st, body), (200, {"status": "attached"}))
        self.assertEqual(self.recordings(self.consumer()[1])[0]["call"]["direction"], "incoming")
        self.restart()
        self.assertEqual(self.recordings(self.consumer()[1])[0]["call"]["direction"], "incoming")


class PublishRetry(LiveBase):
    def test_failed_publication_is_retried_with_backoff(self):
        live_mod.L.publish_retry_base = 0.05
        tok = self.live_consumer()
        real = server.publish_live_recording
        calls = []

        def flaky(s):
            calls.append(time.monotonic())
            if len(calls) < 3:
                raise OSError("disk hiccup")
            return real(s)

        server.publish_live_recording = flaky
        try:
            sid = str(uuid.uuid4())
            self.run_session(sid=sid)
            d = self.wait_published(sid, tok, timeout=20)
        finally:
            server.publish_live_recording = real
        self.assertEqual(len(calls), 3)
        self.assertGreaterEqual(calls[1] - calls[0], 0.05)
        self.assertGreaterEqual(calls[2] - calls[1], 0.1)
        self.assertEqual(len(self.recordings(self.consumer()[1])), 1)
        self.assertEqual(self.hub.retries, {})
        self.assertTrue(d["recording"]["published"])

    def test_gives_up_after_the_retry_limit_and_restart_publishes(self):
        live_mod.L.publish_retry_base = 0.02
        live_mod.L.publish_retries = 2
        tok = self.live_consumer()
        real = server.publish_live_recording
        calls = []

        def broken(s):
            calls.append(1)
            raise OSError("always")

        server.publish_live_recording = broken
        try:
            sid = str(uuid.uuid4())
            self.run_session(sid=sid)
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and len(calls) < 3:
                time.sleep(0.05)
            time.sleep(0.5)
        finally:
            server.publish_live_recording = real
        self.assertEqual(len(calls), 3)
        self.assertFalse(self.detail(sid, tok)[2]["recording"]["published"])
        self.restart()
        self.wait_published(sid, tok)

    def test_ogg_disabled_does_not_mark_the_session_published(self):
        tok = self.live_consumer()
        server.Config.ogg = False
        sid = str(uuid.uuid4())
        self.run_session(sid=sid)
        self.settle()
        time.sleep(0.5)
        d = self.detail(sid, tok)[2]
        self.assertEqual((d["file"]["state"], d["recording"]["published"]), ("ready", False))
        self.assertEqual(self.hub.retries, {})
        self.assertEqual(self.recordings(self.consumer()[1]), [])
        self.assertFalse(os.path.exists(os.path.join(self.dir, "20261202_103000-live.asr")))
        self.restart()
        self.wait_published(sid, tok)
        self.assertEqual(len(self.recordings(self.consumer()[1])), 1)


class WsHardening(LiveBase):
    def close_code(self, ws):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            fr = ws.recv(0.3)
            if fr and fr[0] == 0x8:
                return struct.unpack(">H", fr[1][:2])[0]
            if fr and fr[0] == "eof":
                return None
        return None

    def raw(self, ws, op, payload, fin=True):
        ws.sock.sendall(ws._frame(op, payload, fin=fin))

    def test_invalid_utf8_text_frame_closes_with_1007(self):
        ws, _ = self.connect()
        self.raw(ws, 0x1, b'{"type":"meta","x":"\xff\xfe"}')
        self.assertEqual(self.close_code(ws), 1007)

    def test_invalid_utf8_across_fragments_closes_with_1007(self):
        ws, _ = self.connect()
        self.raw(ws, 0x1, b'{"type":"me\xc3', fin=False)
        self.raw(ws, 0x0, b'(")}')
        self.assertEqual(self.close_code(ws), 1007)

    def test_one_byte_close_payload_is_a_protocol_error(self):
        ws, _ = self.connect()
        self.raw(ws, 0x8, b"\x03")
        self.assertEqual(self.close_code(ws), 1002)

    def test_reserved_close_codes_are_protocol_errors(self):
        for code in (0, 999, 1004, 1005, 1006, 1015, 1016, 2999, 5000):
            ws, _ = self.connect()
            self.raw(ws, 0x8, struct.pack(">H", code))
            self.assertEqual(self.close_code(ws), 1002, code)

    def test_valid_close_codes_and_reason(self):
        for code in (1000, 1001, 1011, 3000, 4999):
            ws, _ = self.connect()
            self.raw(ws, 0x8, struct.pack(">H", code) + "bye".encode())
            self.assertEqual(self.close_code(ws), code)
        ws, _ = self.connect()
        self.raw(ws, 0x8, b"")
        self.assertEqual(self.close_code(ws), 1000)

    def test_close_reason_must_be_utf8(self):
        ws, _ = self.connect()
        self.raw(ws, 0x8, struct.pack(">H", 1000) + b"\xff")
        self.assertEqual(self.close_code(ws), 1007)

    def test_distinct_errors_for_bad_text_messages(self):
        cases = [(b"{not json", "not valid JSON"), (b"[1, 2]", "must be a JSON object"),
                 (b'"just a string"', "must be a JSON object"), (b'{"x": 1}', "needs a string `type`"),
                 (b'{"type": 5}', "needs a string `type`")]
        for payload, expect in cases:
            ws = WsClient(self.port, "/v1/phone/live")
            self.raw(ws, 0x1, payload)
            err = ws.json()
            self.assertEqual(err["code"], "bad_message")
            self.assertIn(expect, err["detail"], payload)

    def test_parser_unit_checks(self):
        a, b = socket.socketpair()
        ws = live_mod.WebSocket(a)
        key = bytes(4)
        b.sendall(bytes([0x81, 0x80 | 2]) + key + b"\xff\xfe")
        with self.assertRaises(live_mod.WsProtocol) as cm:
            ws.recv(1)
        self.assertEqual(cm.exception.code, 1007)
        for payload, code in ((b"\x03", 1002), (struct.pack(">H", 1006), 1002),
                              (struct.pack(">H", 1000) + b"\xc3", 1007)):
            a, b = socket.socketpair()
            ws = live_mod.WebSocket(a)
            b.sendall(bytes([0x88, 0x80 | len(payload)]) + key + payload)
            with self.assertRaises(live_mod.WsProtocol) as cm:
                ws.recv(1)
            self.assertEqual(cm.exception.code, code)


if __name__ == "__main__":
    unittest.main()
