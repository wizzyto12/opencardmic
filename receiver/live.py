"""Live audio relay for OpenCardMic (stdlib only).

The phone pushes the card's live Opus packets over a WebSocket. The server spools them to disk as they
arrive, relays them raw to any number of consumers (a WebSocket of packets, or a chunked Ogg Opus HTTP
stream) and, when the session ends, saves the stream as an Ogg Opus file. No decoding, no providers.

Spool layout: <data>/.opencardmic/live/<session id>/packets.bin holds records of `u32 seq (BE) + 80-byte
packet` (seq is the phone's packet counter, so a gap is a jump in seq), and audio.ogg appears once the
session is finalized. The spool is the source of truth; SQLite (catalog.live_sessions) holds metadata.
"""
from __future__ import annotations

import base64
import hashlib
import json
import logging
import os
import re
import select
import shutil
import socket
import struct
import threading
import time
import uuid
from collections import deque
from datetime import datetime

log = logging.getLogger("opencardmic.live")

OGG = None  # injected by server.py: ogg_page, opus_head, opus_tags, packet_samples_48k, fsync_dir

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB5DC85B11"
PACKET_BYTES = 80
RECORD = 4 + PACKET_BYTES
DEFAULT_TOC = 0xBC
LIVE_BASE_RE = re.compile(r"[0-9]{8}_[0-9]{6}")
HOOKS = None  # injected by server.py: parse_call_meta(raw), name_taken(name), publish(session)
SESSION_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
CARD_NAME_RE = re.compile(r"^[0-9]{8}_[0-9]{6}\.asr$")
SERIAL_RE = re.compile(r"^[A-Za-z0-9._-]{1,64}$")
OGG_SERIAL = 0x4C495645
SPOOL = "packets.bin"
AUDIO = "audio.ogg"
ASR_FILE = "recording.asr"


class Limits:
    """Tunable limits; one module-level instance so tests can shorten the timers."""
    max_session_sec = 6 * 3600
    max_rate_x = 4.0
    rate_burst_sec = 30.0
    max_frame_packets = 500
    max_gap_packets = 180_000
    resume_window = 60.0
    idle_timeout = 60.0
    ping_interval = 20.0
    start_timeout = 10.0
    max_ingest = 16
    consumer_write_timeout = 15.0
    consumer_sndbuf = 256 * 1024
    max_lag_packets = 6000
    retention_days = 7.0
    purge_interval = 3600.0
    publish_retries = 12
    publish_retry_base = 5.0
    publish_retry_max = 300.0
    max_streams_total = 64
    max_streams_per_consumer = 8
    fsync_interval = 1.0
    persist_interval = 5.0
    janitor_interval = 0.5
    evict_after = 120.0


L = Limits()


class LiveError(Exception):
    def __init__(self, code, detail=""):
        super().__init__(code)
        self.code, self.detail = code, detail


class WsClosed(Exception):
    def __init__(self, code=1006, reason=""):
        super().__init__(code)
        self.code, self.reason = code, reason


class WsProtocol(Exception):
    def __init__(self, code, reason=""):
        super().__init__(code)
        self.code, self.reason = code, reason


# ===========================================================================
# WebSocket (RFC 6455, server side, just what the relay needs)
# ===========================================================================
def ws_accept_key(key: str) -> str:
    return base64.b64encode(hashlib.sha1((key + WS_GUID).encode()).digest()).decode()


def _unmask(data: bytes, mask: bytes) -> bytes:
    n = len(data)
    if not n:
        return b""
    m = (mask * (n // 4 + 1))[:n]
    return (int.from_bytes(data, "big") ^ int.from_bytes(m, "big")).to_bytes(n, "big")


def _valid_close_code(code: int) -> bool:
    return 1000 <= code <= 1003 or 1007 <= code <= 1014 or 3000 <= code <= 4999


class WebSocket:
    """Framing over an upgraded socket. One thread calls recv(); send_* may be called from any thread.
    Client frames must be masked; fragmented messages are reassembled."""

    def __init__(self, sock, max_message=1 << 16, write_timeout=None):
        self.sock = sock
        self.max_message = max_message
        self.buf = bytearray()
        self.wlock = threading.Lock()
        self.closed = False
        self.close_sent = False
        self.last_rx = time.monotonic()
        self._frag_op = None
        self._frag = bytearray()
        sock.settimeout(write_timeout)

    def _send(self, op: int, payload: bytes = b"") -> None:
        n = len(payload)
        if n < 126:
            head = bytes([0x80 | op, n])
        elif n < 1 << 16:
            head = bytes([0x80 | op, 126]) + struct.pack(">H", n)
        else:
            head = bytes([0x80 | op, 127]) + struct.pack(">Q", n)
        with self.wlock:
            if self.closed:
                raise WsClosed(1006, "closed")
            try:
                self.sock.sendall(head + payload)
            except (OSError, ValueError) as e:
                self.closed = True
                raise WsClosed(1006, f"send failed: {type(e).__name__}") from None

    def send_text(self, text: str) -> None:
        self._send(0x1, text.encode())

    def send_json(self, obj) -> None:
        self.send_text(json.dumps(obj, separators=(",", ":")))

    def send_binary(self, data: bytes) -> None:
        self._send(0x2, data)

    def ping(self) -> None:
        self._send(0x9, b"")

    def close(self, code=1000, reason="") -> None:
        """Send a close frame once and stop writing; never raises."""
        with self.wlock:
            if self.close_sent:
                return
            self.close_sent = True
            body = struct.pack(">H", code) + reason.encode()[:100]
            try:
                self.sock.sendall(bytes([0x88, len(body)]) + body)
            except OSError:
                pass
            self.closed = True
            try:
                self.sock.shutdown(socket.SHUT_WR)
            except OSError:
                pass

    def _parse(self):
        b = self.buf
        if len(b) < 2:
            return None
        fin, rsv, op = b[0] & 0x80, b[0] & 0x70, b[0] & 0x0F
        masked, ln = b[1] & 0x80, b[1] & 0x7F
        pos = 2
        if ln == 126:
            if len(b) < 4:
                return None
            ln, pos = struct.unpack(">H", bytes(b[2:4]))[0], 4
        elif ln == 127:
            if len(b) < 10:
                return None
            ln, pos = struct.unpack(">Q", bytes(b[2:10]))[0], 10
        if rsv or not masked:
            raise WsProtocol(1002, "client frames must be masked")
        if 3 <= op <= 7 or op > 0xA:
            raise WsProtocol(1002, "bad opcode")
        if ln > self.max_message:
            raise WsProtocol(1009, "frame too large")
        if op >= 8 and (ln > 125 or not fin):
            raise WsProtocol(1002, "bad control frame")
        need = pos + 4 + ln
        if len(b) < need:
            return None
        mask = bytes(b[pos:pos + 4])
        payload = _unmask(bytes(b[pos + 4:need]), mask)
        del b[:need]
        return fin, op, payload

    def recv(self, timeout):
        """None on timeout, else ('text'|'binary', bytes). Control frames are answered here.
        Raises WsClosed (peer closed or socket died) or WsProtocol."""
        deadline = time.monotonic() + max(0.0, timeout)
        while True:
            fr = self._parse()
            if fr is not None:
                fin, op, payload = fr
                self.last_rx = time.monotonic()
                if op == 0x9:
                    self._send(0xA, payload)
                    continue
                if op == 0xA:
                    continue
                if op == 0x8:
                    if len(payload) == 1:
                        raise WsProtocol(1002, "close payload of 1 byte")
                    code = struct.unpack(">H", payload[:2])[0] if len(payload) >= 2 else 1005
                    if len(payload) >= 2:
                        if not _valid_close_code(code):
                            raise WsProtocol(1002, "reserved close code")
                        try:
                            payload[2:].decode("utf-8")
                        except UnicodeDecodeError:
                            raise WsProtocol(1007, "close reason is not UTF-8") from None
                    self.close(code if len(payload) >= 2 else 1000)
                    raise WsClosed(code, "peer closed")
                if op == 0x0:
                    if self._frag_op is None:
                        raise WsProtocol(1002, "unexpected continuation")
                    self._frag += payload
                else:
                    if self._frag_op is not None:
                        raise WsProtocol(1002, "new message inside a fragmented one")
                    self._frag_op, self._frag = op, bytearray(payload)
                if len(self._frag) > self.max_message:
                    raise WsProtocol(1009, "message too large")
                if fin:
                    kind = "text" if self._frag_op == 1 else "binary"
                    data, self._frag_op, self._frag = bytes(self._frag), None, bytearray()
                    if kind == "text":
                        try:
                            data.decode("utf-8")
                        except UnicodeDecodeError:
                            raise WsProtocol(1007, "text frame is not UTF-8") from None
                    return kind, data
                continue
            left = max(0.0, deadline - time.monotonic())
            try:
                ready, _, _ = select.select([self.sock], [], [], left)
            except (OSError, ValueError):
                raise WsClosed(1006, "socket error") from None
            if not ready:
                return None
            try:
                chunk = self.sock.recv(1 << 16)
            except (BlockingIOError, InterruptedError):
                continue
            except OSError:
                raise WsClosed(1006, "socket error") from None
            if not chunk:
                raise WsClosed(1006, "eof")
            self.buf += chunk


def peer_gone(sock) -> bool:
    """True when the remote end has closed the connection (checked without consuming data)."""
    try:
        ready, _, _ = select.select([sock], [], [], 0)
        if not ready:
            return False
        return sock.recv(1, socket.MSG_PEEK) == b""
    except OSError:
        return True


# ===========================================================================
# Ogg Opus on top of the receiver's page helpers
# ===========================================================================
class OggOpusStream:
    """Incremental Ogg Opus muxer: headers(), pages(packets, eos), eos_page()."""

    def __init__(self, channels=2, input_rate=16000):
        self.channels, self.input_rate = channels, input_rate
        self.pageno = 2
        self.granule = 0

    def headers(self) -> bytes:
        return (OGG.ogg_page(OGG_SERIAL, 0, 0, 0x02, [OGG.opus_head(self.channels, 0, self.input_rate)])
                + OGG.ogg_page(OGG_SERIAL, 1, 0, 0x00, [OGG.opus_tags()]))

    def pages(self, packets, eos=False) -> bytes:
        groups, cur, segs = [], [], 0
        for p in packets:
            need = len(p) // 255 + 1
            if cur and (len(cur) >= 50 or segs + need > 255):
                groups.append(cur)
                cur, segs = [], 0
            cur.append(p)
            segs += need
        if cur:
            groups.append(cur)
        out = []
        for i, grp in enumerate(groups):
            self.granule += sum(OGG.packet_samples_48k(p) for p in grp)
            flags = 0x04 if eos and i == len(groups) - 1 else 0
            out.append(OGG.ogg_page(OGG_SERIAL, self.pageno, self.granule, flags, grp))
            self.pageno += 1
        return b"".join(out)

    def eos_page(self) -> bytes:
        page = OGG.ogg_page(OGG_SERIAL, self.pageno, self.granule, 0x04, [])
        self.pageno += 1
        return page


def fill_packet(toc: int) -> bytes:
    """80-byte Opus packet that decodes to silence. CELT frames (the card's TOC 0xBC): all-ones payload,
    which sets CELT's silence flag. SILK and hybrid frames: a code-3 packet whose single frame has zero
    length (padding fills the rest), which decoders conceal as a lost frame."""
    if (toc >> 3) >= 16:
        return bytes([toc & 0xFC]) + b"\xff" * 79
    return bytes([(toc & 0xFC) | 3, 0x81, 77]) + bytes(77)


def fill_lost(records, nxt, toc=DEFAULT_TOC):
    """[(seq, packet)] -> (packets with one concealment packet per lost seq, next expected seq, last TOC)."""
    out = []
    for seq, pkt in records:
        if seq > nxt:
            out.extend([fill_packet(toc)] * (seq - nxt))
        out.append(pkt)
        nxt, toc = seq + 1, pkt[0]
    return out, nxt, toc


def read_records(f, pos, n):
    f.seek(pos * RECORD)
    data = f.read(n * RECORD)
    return [(struct.unpack(">I", data[i:i + 4])[0], data[i + 4:i + RECORD])
            for i in range(0, len(data) - len(data) % RECORD, RECORD)]


def valid_packet(pkt) -> bool:
    try:
        OGG.packet_samples_48k(pkt)
        return True
    except ValueError:
        return False


def check_call(obj):
    """Validate call metadata with the same rules as the upload header. -> compact JSON text."""
    try:
        return HOOKS.parse_call_meta(json.dumps(obj))
    except (ValueError, TypeError):
        raise LiveError("bad_call_meta", "call must match the upload call-metadata object") from None


def recording_base(msg_name, started: str) -> str:
    """YYYYMMDD_HHMMSS for the recording: the phone's recording_name, else its started_at wall time."""
    if msg_name is not None:
        if not isinstance(msg_name, str):
            raise LiveError("bad_start", "recording_name must be YYYYMMDD_HHMMSS")
        base = msg_name[:-4] if msg_name.endswith(".asr") else msg_name
        try:
            if not LIVE_BASE_RE.fullmatch(base):
                raise ValueError
            datetime.strptime(base, "%Y%m%d_%H%M%S")
        except ValueError:
            raise LiveError("bad_start", "recording_name must be YYYYMMDD_HHMMSS") from None
        return base
    try:
        base = datetime.fromisoformat(started.replace("Z", "+00:00")).strftime("%Y%m%d_%H%M%S")
    except ValueError:
        base = ""
    return base if LIVE_BASE_RE.fullmatch(base) else time.strftime("%Y%m%d_%H%M%S")


def iso_now():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


# ===========================================================================
# Sessions
# ===========================================================================
class LiveSession:
    def __init__(self, hub, row):
        self.hub = hub
        self.id = row["id"]
        self.dir = os.path.join(hub.root, self.id)
        self.path = os.path.join(self.dir, SPOOL)
        self.cond = threading.Condition()
        self.n = row["n"]
        self.serial = row["device_serial"]
        self.started_at, self.created_at = row["started_at"], row["created_at"]
        self.updated_at = row["updated_at"]
        self.sample_rate, self.channels = row["sample_rate"], row["channels"]
        self.frame_ms, self.packet_bytes = row["frame_ms"], row["packet_bytes"]
        self.card_filename = row["card_filename"]
        self.recording_name, self.call_meta = row["recording_name"], row["call_meta"]
        self.published_at = row["published_at"]
        self.status, self.end_reason, self.ended_at = row["status"], row["end_reason"], row["ended_at"]
        self.gaps, self.gap_packets = row["gaps"], row["gap_packets"]
        self.duplicates, self.connections = row["duplicates"], row["connections"]
        self.file_state, self.file_size = row["file_state"], row["file_size"]
        self.file_sha256, self.file_error = row["file_sha256"], row["file_error"]
        self.finalized_at = row["finalized_at"]
        self.count, self.next_seq = self._scan_tail()
        self.closed = self.status == "ended" or self.file_state in ("ready", "empty", "failed")
        self.writer = None
        self.disconnected_at = None
        self.fh = None
        self.last_fsync = self.last_persist = self.last_used = time.monotonic()
        self.readers = 0
        self.deleted = row.get("deleted_at") is not None

    def add_reader(self, delta: int):
        with self.cond:
            self.readers += delta

    def _scan_tail(self):
        """(valid record count, next seq). After a crash the tail may be torn, zero-filled or out of
        order: walk back to the last record whose seq increases and whose packet is not all zeros."""
        try:
            n = os.path.getsize(self.path) // RECORD
        except OSError:
            return 0, 0
        zero = bytes(RECORD)
        with open(self.path, "rb") as f:
            def rec(i):
                f.seek(i * RECORD)
                return f.read(RECORD)

            while n > 0:
                last = rec(n - 1)
                if len(last) == RECORD and last != zero and last[4:] != zero[4:]:
                    seq = struct.unpack(">I", last[:4])[0]
                    if n == 1 or seq > struct.unpack(">I", rec(n - 2)[:4])[0]:
                        return n, seq + 1
                n -= 1
        return 0, 0

    def open_for_write(self):
        os.makedirs(self.dir, exist_ok=True)
        self.fh = os.fdopen(os.open(self.path, os.O_RDWR | os.O_CREAT, 0o640), "r+b")
        self.fh.truncate(self.count * RECORD)  # a torn last record from a crash is dropped
        self.fh.seek(0, os.SEEK_END)
        OGG.fsync_dir(self.dir)

    def append(self, seq: int, payload: bytes, writer=None) -> tuple:
        """Store the packets of one binary frame. -> (stored, duplicates, limit_hit). With `writer`, only
        the connection that owns the session may append (a superseded one gets LiveError)."""
        n = len(payload) // PACKET_BYTES
        with self.cond:
            if writer is not None and self.writer is not writer:
                raise LiveError("superseded", "a newer connection owns this session")
            exp = self.next_seq
            skip = gap = 0
            if seq > exp:
                gap = seq - exp
                if gap > L.max_gap_packets:
                    raise LiveError("bad_seq", f"gap of {gap} packets is too large")
            elif seq < exp:
                skip = min(n, exp - seq)
            keep = n - skip
            if keep <= 0:
                self.duplicates += n
                return 0, n, False
            first = seq + skip
            cap = int(L.max_session_sec * 1000 / self.frame_ms)
            if first >= cap:
                raise LiveError("session_too_long", "maximum session length reached")
            keep = min(keep, cap - first)
            if self.fh is None:
                self.open_for_write()
            self.fh.write(b"".join(
                struct.pack(">I", first + i) + payload[(skip + i) * PACKET_BYTES:(skip + i + 1) * PACKET_BYTES]
                for i in range(keep)))
            self.fh.flush()
            self.count += keep
            self.next_seq = first + keep
            self.duplicates += skip
            if gap:
                self.gaps += 1
                self.gap_packets += gap
            self.last_used = time.monotonic()
            self.cond.notify_all()
            limit_hit = self.next_seq >= cap
        now = time.monotonic()
        if now - self.last_fsync >= L.fsync_interval:
            self.sync()
        if now - self.last_persist >= L.persist_interval:
            self.hub.persist(self)
        return keep, skip, limit_hit

    def set_call(self, meta_json: str) -> bool:
        """Attach call metadata; the first value wins (like uploads)."""
        with self.cond:
            if self.call_meta:
                return False
            self.call_meta = meta_json
            return True

    def sync(self):
        self.last_fsync = time.monotonic()
        fh = self.fh
        if fh is not None:
            try:
                os.fsync(fh.fileno())
            except (OSError, ValueError):
                pass

    def close_file(self):
        with self.cond:
            fh, self.fh = self.fh, None
        if fh is not None:
            try:
                fh.flush()
                os.fsync(fh.fileno())
            except (OSError, ValueError):
                pass
            fh.close()

    def wait_for(self, pos: int, timeout: float):
        """Block until more than `pos` records exist, the session closes, or the timeout passes."""
        deadline = time.monotonic() + timeout
        with self.cond:
            while self.count <= pos and not self.closed:
                left = deadline - time.monotonic()
                if left <= 0:
                    break
                self.cond.wait(left)
            return self.count, self.closed

    def snapshot(self) -> dict:
        with self.cond:
            return {
                "id": self.id, "n": self.n, "device_serial": self.serial, "started_at": self.started_at,
                "created_at": self.created_at, "updated_at": self.updated_at, "status": self.status,
                "end_reason": self.end_reason, "ended_at": self.ended_at, "sample_rate": self.sample_rate,
                "channels": self.channels, "frame_ms": self.frame_ms, "packet_bytes": self.packet_bytes,
                "card_filename": self.card_filename, "recording_name": self.recording_name,
                "call_meta": self.call_meta, "published_at": self.published_at, "packets": self.count, "next_seq": self.next_seq,
                "gaps": self.gaps, "gap_packets": self.gap_packets, "duplicates": self.duplicates,
                "connections": self.connections, "file_state": self.file_state,
                "file_size": self.file_size, "file_sha256": self.file_sha256,
                "file_error": self.file_error, "finalized_at": self.finalized_at}


def session_json(row: dict) -> dict:
    """Public shape of a session, from a snapshot or a catalog row."""
    frame = row["frame_ms"] / 1000
    ready = row["file_state"] == "ready"
    return {
        "id": row["id"],
        "device_serial": row["device_serial"],
        "status": row["status"],
        "end_reason": row["end_reason"],
        "started_at": row["started_at"],
        "created_at": row["created_at"],
        "updated_at": row["updated_at"],
        "ended_at": row["ended_at"],
        "audio": {"codec": "opus", "sample_rate": row["sample_rate"], "channels": row["channels"],
                  "frame_ms": row["frame_ms"], "packet_bytes": row["packet_bytes"]},
        "card_filename": row["card_filename"],
        "recording": {"name": row["recording_name"], "published": row["published_at"] is not None},
        "packets": row["packets"],
        "next_seq": row["next_seq"],
        "duration_sec": round(row["next_seq"] * frame, 3),
        "received_sec": round(row["packets"] * frame, 3),
        "gaps": {"count": row["gaps"], "packets": row["gap_packets"],
                 "duration_sec": round(row["gap_packets"] * frame, 3)},
        "duplicate_packets": row["duplicates"],
        "connections": row["connections"],
        "file": {"state": row["file_state"],
                 "size": row["file_size"] if ready else None,
                 "sha256": row["file_sha256"] if ready else None,
                 "error": row["file_error"]},
    }


class LiveHub:
    """Session registry, janitor (resume timeouts, persistence, eviction) and finalizer thread."""

    def __init__(self, catalog, data_dir, state_dir=".opencardmic"):
        self.cat = catalog
        self.root = os.path.join(data_dir, state_dir, "live")
        os.makedirs(self.root, exist_ok=True)
        self.mu = threading.RLock()
        self.sessions: dict[str, LiveSession] = {}
        self.ingest = 0
        self.streams = {"total": 0, "by": {}}
        self.waiters = {"total": 0, "by": {}}
        self.stopped = threading.Event()
        self.fq = deque()
        self.fcv = threading.Condition()
        self.fbusy = None
        self.threads = []
        self.retries = {}
        self.last_purge = time.monotonic()

    def start(self):
        self.recover()
        if L.retention_days:
            self.purge_expired()
        for target, name in ((self._janitor, "live-janitor"), (self._finalizer, "live-finalizer")):
            t = threading.Thread(target=target, name=name, daemon=True)
            t.start()
            self.threads.append(t)

    def stop(self):
        self.stopped.set()
        with self.fcv:
            self.fcv.notify_all()
        for t in self.threads:
            t.join(5)
        with self.mu:
            sessions = list(self.sessions.values())
        for s in sessions:
            w = s.writer
            if w is not None:
                w.close(1001, "server stopping")
            s.close_file()

    def recover(self):
        """After a restart a live session is interrupted (it may resume within the window) and
        anything not finalized yet is queued."""
        for row in self.cat.live_open():
            s = self._load(row)
            with s.cond:
                if s.status == "live":
                    s.status, s.end_reason = "interrupted", "server_restart"
                if s.status == "interrupted" and not s.closed:
                    s.disconnected_at = time.monotonic()
            self.persist(s)
            if s.status == "ended" and s.file_state in ("none", "pending"):
                self._close_and_queue(s)
            elif s.file_state == "ready" and s.published_at is None:
                with self.fcv:
                    self.fq.append(s.id)
                    self.fcv.notify_all()

    def _load(self, row) -> LiveSession:
        with self.mu:
            s = self.sessions.get(row["id"])
            if s is None:
                s = self.sessions[row["id"]] = LiveSession(self, row)
            return s

    def get(self, sid):
        with self.mu:
            s = self.sessions.get(sid)
        if s is not None:
            return s
        row = self.cat.live_get(sid)
        return self._load(row) if row else None

    def snapshot_rows(self, rows):
        out = []
        for r in rows:
            with self.mu:
                s = self.sessions.get(r["id"])
            out.append(s.snapshot() if s is not None else r)
        return out

    def persist(self, s: LiveSession):
        s.last_persist = time.monotonic()
        snap = s.snapshot()
        try:
            self.cat.live_update(
                s.id, status=snap["status"], end_reason=snap["end_reason"], ended_at=snap["ended_at"],
                card_filename=snap["card_filename"], recording_name=snap["recording_name"],
                call_meta=snap["call_meta"], published_at=snap["published_at"], packets=snap["packets"], next_seq=snap["next_seq"],
                gaps=snap["gaps"], gap_packets=snap["gap_packets"], duplicates=snap["duplicates"],
                connections=snap["connections"], file_state=snap["file_state"],
                file_size=snap["file_size"], file_sha256=snap["file_sha256"],
                file_error=snap["file_error"], finalized_at=snap["finalized_at"])
        except Exception:
            log.exception("persisting live session %s failed", s.id)

    def open(self, msg: dict, ws) -> tuple:
        """Validate a `start` message, then create or resume the session. -> (session, resumed)."""
        try:
            sid = str(uuid.UUID(str(msg.get("session_id", ""))))
        except ValueError:
            raise LiveError("bad_start", "session_id must be a UUID") from None
        serial = msg.get("device_serial")
        if not isinstance(serial, str) or not SERIAL_RE.match(serial):
            raise LiveError("bad_start", "device_serial missing or invalid")
        started = msg.get("started_at")
        try:
            if not isinstance(started, str) or len(started) > 40:
                raise ValueError
            datetime.fromisoformat(started.replace("Z", "+00:00"))
        except ValueError:
            raise LiveError("bad_start", "started_at must be an ISO 8601 timestamp") from None
        for key, val in (("codec", "opus"), ("sample_rate", 16000), ("channels", 2), ("frame_ms", 20),
                         ("packet_bytes", PACKET_BYTES)):
            if msg.get(key) != val or isinstance(msg.get(key), bool):
                raise LiveError("unsupported", f"{key} must be {val!r}")
        card = msg.get("card_filename")
        if card is not None and (not isinstance(card, str) or not CARD_NAME_RE.match(card)):
            raise LiveError("bad_start", "card_filename must look like YYYYMMDD_HHMMSS.asr")
        call = check_call(msg["call"]) if msg.get("call") is not None else None
        base = recording_base(msg.get("recording_name"), started)

        with self.mu:
            row = self.cat.live_get(sid)
            resumed = row is not None
            if not resumed:
                if self.ingest >= L.max_ingest:
                    raise LiveError("busy", "too many live sessions")
                row = self.cat.live_create(sid, serial, started, 16000, 2, 20, PACKET_BYTES, card,
                                           self._reserve_name(base), call)
            s = self._load(row)
            with s.cond:
                if resumed:
                    if s.deleted:
                        raise LiveError("session_gone", "this session was deleted")
                    if s.status == "ended":
                        raise LiveError("session_ended", "this session has ended")
                    if s.closed:
                        raise LiveError("session_finalized", "the resume window passed; start a new session")
                    if s.serial != serial:
                        raise LiveError("serial_mismatch", "session belongs to another device")
                    if s.writer is None and self.ingest >= L.max_ingest:
                        raise LiveError("busy", "too many live sessions")
                old = s.writer
                s.writer, s.status = ws, "live"
                s.disconnected_at, s.end_reason = None, None
                s.connections = s.connections + 1 if resumed else 1
                if card and not s.card_filename:
                    s.card_filename = card
                if call and not s.call_meta:
                    s.call_meta = call
                s.last_used = time.monotonic()
            if old is None:
                self.ingest += 1
        if old is not None:
            old.close(4009, "superseded by a newer connection")
        try:
            with s.cond:
                if s.fh is None:
                    s.open_for_write()
        except OSError as e:
            self.release(s, ws, False, "server_error")
            raise LiveError("server_error", f"cannot open the spool: {e.strerror}") from None
        self.persist(s)
        return s, resumed

    def _reserve_name(self, base: str) -> str:
        """First free `<base>-live[N].asr`: unused by other live sessions, stored files and recordings.
        The `-live` marker keeps these apart from a card upload made in the same second."""
        for i in range(1, 1000):
            name = f"{base}-live{'' if i == 1 else i}.asr"
            if self.cat.live_get_by_name(name) is None and not HOOKS.name_taken(name):
                return name
        raise LiveError("busy", "no free recording name")

    def rename_recording(self, s: LiveSession) -> str:
        """Give a session whose name got taken meanwhile the next free one."""
        with self.mu:
            with s.cond:
                base = s.recording_name.split("-live")[0]
            name = self._reserve_name(base)
            with s.cond:
                s.recording_name = name
        self.persist(s)
        return name

    def release(self, s: LiveSession, ws, ended: bool, reason: str):
        """The ingest connection is gone. ended: the phone sent `end` (final); else interrupted."""
        with self.mu:
            with s.cond:
                if s.writer is not ws:
                    return  # a newer connection took the session over
                s.writer = None
                s.last_used = time.monotonic()
                if ended:
                    s.status, s.end_reason, s.ended_at = "ended", reason, iso_now()
                else:
                    s.status, s.end_reason = "interrupted", reason
                    s.disconnected_at = time.monotonic()
            self.ingest = max(0, self.ingest - 1)
        s.sync()
        self.persist(s)
        if ended:
            self._close_and_queue(s)

    def _close_and_queue(self, s: LiveSession, require_timeout=False):
        """Close a session whose connection is gone and queue it for finalization. With require_timeout
        the resume window is checked again inside the same critical section that closes the session, so a
        resume that arrived meanwhile wins."""
        with s.cond:
            if s.writer is not None or s.closed:
                return
            if require_timeout and not (
                    s.status == "interrupted" and s.disconnected_at is not None
                    and time.monotonic() - s.disconnected_at >= L.resume_window):
                return
            s.closed = True
            s.file_state = "pending"
            s.cond.notify_all()
        s.close_file()
        self.persist(s)
        with self.fcv:
            if s.id not in self.fq and self.fbusy != s.id:
                self.fq.append(s.id)
            self.fcv.notify_all()

    def _janitor(self):
        while not self.stopped.wait(L.janitor_interval):
            try:
                now = time.monotonic()
                with self.mu:
                    sessions = list(self.sessions.values())
                for s in sessions:
                    with s.cond:
                        timed_out = (s.status == "interrupted" and not s.closed and s.writer is None
                                     and s.disconnected_at is not None
                                     and now - s.disconnected_at >= L.resume_window)
                        attached = s.writer is not None
                    if timed_out:
                        self._close_and_queue(s, require_timeout=True)
                    elif attached and now - s.last_persist >= L.persist_interval:
                        self.persist(s)
                    elif (s.closed and s.file_state in ("ready", "empty", "failed") and s.readers == 0
                          and s.writer is None and now - s.last_used > L.evict_after):
                        with self.mu:
                            if s.readers == 0 and s.writer is None:
                                self.sessions.pop(s.id, None)
                self._requeue_due_retries(now)
                if L.retention_days and time.monotonic() - self.last_purge >= L.purge_interval:
                    self.purge_expired()
            except Exception:
                log.exception("live janitor failed")

    def _finalizer(self):
        while not self.stopped.is_set():
            with self.fcv:
                while not self.fq and not self.stopped.is_set():
                    self.fcv.wait(0.5)
                if self.stopped.is_set():
                    return
                sid = self.fq.popleft()
                self.fbusy = sid
            try:
                s = self.get(sid)
                if s is not None:
                    self.finalize(s)
            except Exception:
                log.exception("finalizing live session %s failed", sid)
            finally:
                with self.fcv:
                    self.fbusy = None
                    self.fcv.notify_all()

    def wait_finalized(self, timeout=30.0) -> bool:
        deadline = time.monotonic() + timeout
        with self.fcv:
            while self.fq or self.fbusy:
                left = deadline - time.monotonic()
                if left <= 0:
                    return False
                self.fcv.wait(min(left, 0.2))
        return True

    def finalize(self, s: LiveSession):
        """Build audio.ogg and recording.asr from the spool (lost packets concealed), then publish the
        recording once. A closed session never reopens, so this runs once per session."""
        with s.cond:
            if not s.closed or s.writer is not None:
                return
            total, built = s.count, s.file_state == "ready"
        if not built:
            out = os.path.join(s.dir, AUDIO)
            tmp, asr_tmp = out + ".part", os.path.join(s.dir, ASR_FILE + ".part")
            try:
                if total == 0:
                    result = {"file_state": "empty"}
                else:
                    size, sha, stats = self._write_audio(s, total, tmp, asr_tmp)
                    os.replace(asr_tmp, os.path.join(s.dir, ASR_FILE))
                    os.replace(tmp, out)
                    OGG.fsync_dir(s.dir)
                    result = {"file_state": "ready", "file_size": size, "file_sha256": sha, **stats}
            except Exception as e:
                log.exception("building audio for live session %s failed", s.id)
                result = {"file_state": "failed", "file_error": f"{type(e).__name__}: {e}"}
                for leftover in (tmp, asr_tmp):
                    try:
                        os.unlink(leftover)
                    except OSError:
                        pass
            with s.cond:
                s.file_state = result["file_state"]
                s.file_size = result.get("file_size")
                s.file_sha256 = result.get("file_sha256")
                s.file_error = result.get("file_error")
                s.finalized_at = iso_now()
                if "gaps" in result:
                    s.gaps, s.gap_packets = result["gaps"], result["gap_packets"]
                s.cond.notify_all()
            self.persist(s)
        if s.file_state == "ready" and s.published_at is None and HOOKS is not None:
            try:
                done = HOOKS.publish(s)
            except Exception:
                log.exception("publishing live session %s failed", s.id)
                self._schedule_retry(s.id)
                return
            self.retries.pop(s.id, None)
            if done:
                self.persist(s)
                try:
                    os.unlink(os.path.join(s.dir, ASR_FILE))
                except OSError:
                    pass

    def _schedule_retry(self, sid: str):
        attempt = self.retries.get(sid, (0, 0))[0] + 1
        if attempt > L.publish_retries:
            log.error("giving up publishing live session %s until the next restart", sid)
            self.retries.pop(sid, None)
            return
        delay = min(L.publish_retry_max, L.publish_retry_base * 2 ** (attempt - 1))
        self.retries[sid] = (attempt, time.monotonic() + delay)

    def _requeue_due_retries(self, now):
        due = [sid for sid, (_, at) in list(self.retries.items()) if at <= now]
        for sid in due:
            self.retries[sid] = (self.retries[sid][0], float("inf"))
            with self.fcv:
                if sid not in self.fq and self.fbusy != sid:
                    self.fq.append(sid)
                self.fcv.notify_all()

    def discard(self, sid: str):
        """The recording made from this session was deleted by the phone: drop the spool, the saved
        Ogg and any open streams' source; the live endpoints answer 410 from now on."""
        s = self.get(sid)
        if s is None:
            return
        with s.cond:
            s.deleted, s.closed = True, True
            s.file_state, s.file_size, s.file_sha256 = "expired", None, None
            s.cond.notify_all()
        s.close_file()
        self.cat.live_mark_deleted(sid)
        self.persist(s)
        shutil.rmtree(s.dir, ignore_errors=True)

    def purge_expired(self):
        """Delete the spool of sessions published (or finalized without audio) more than retention_days ago.
        The metadata row stays; its file state becomes `expired`."""
        self.last_purge = time.monotonic()
        if not L.retention_days:
            return 0
        cutoff = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - L.retention_days * 86400))
        n = 0
        for row in self.cat.live_expired(cutoff):
            sid = row["id"]
            with self.mu:
                s = self.sessions.get(sid)
            if s is not None:
                with s.cond:
                    if s.readers or s.writer is not None or not s.closed:
                        continue
                    s.file_state, s.file_size, s.file_sha256 = "expired", None, None
                self.persist(s)
            else:
                self.cat.live_update(sid, file_state="expired", file_size=None, file_sha256=None)
            shutil.rmtree(os.path.join(self.root, sid), ignore_errors=True)
            n += 1
        return n

    def _write_audio(self, s, total, tmp, asr_tmp):
        muxer = OggOpusStream(s.channels, s.sample_rate)
        h = hashlib.sha256()
        size = gaps = lost = nxt = 0
        with open(s.path, "rb") as src, open(tmp, "wb") as dst, open(asr_tmp, "wb") as asr:
            def put(b):
                nonlocal size
                dst.write(b)
                h.update(b)
                size += len(b)

            put(muxer.headers())
            pos = fnxt = 0
            ftoc = DEFAULT_TOC
            wrote_eos = False
            while pos < total:
                recs = read_records(src, pos, min(500, total - pos))
                if not recs:
                    break
                pos += len(recs)
                good = [(seq, p) for seq, p in recs if valid_packet(p)]
                for seq, _ in good:
                    if seq > nxt:
                        gaps += 1
                        lost += seq - nxt
                    nxt = seq + 1
                packets, fnxt, ftoc = fill_lost(good, fnxt, ftoc)
                last = pos >= total
                if packets:
                    asr.write(b"".join(packets))
                    put(muxer.pages(packets, eos=last))
                    wrote_eos = wrote_eos or last
            if not wrote_eos:
                put(muxer.eos_page())
            for f in (dst, asr):
                f.flush()
                os.fsync(f.fileno())
        return size, h.hexdigest(), {"gaps": gaps, "gap_packets": lost}

    def acquire(self, table, key, per_key, total):
        with self.mu:
            if table["total"] >= total or table["by"].get(key, 0) >= per_key:
                return False
            table["total"] += 1
            table["by"][key] = table["by"].get(key, 0) + 1
            return True

    def release_slot(self, table, key):
        with self.mu:
            table["total"] -= 1
            n = table["by"].get(key, 0) - 1
            if n > 0:
                table["by"][key] = n
            else:
                table["by"].pop(key, None)


# ===========================================================================
# Phone ingest connection
# ===========================================================================
def _json_msg(data: bytes):
    try:
        msg = json.loads(data.decode())
    except UnicodeDecodeError:
        raise LiveError("bad_message", "text frame is not valid UTF-8") from None
    except ValueError:
        raise LiveError("bad_message", "text frame is not valid JSON") from None
    if not isinstance(msg, dict):
        raise LiveError("bad_message", "message must be a JSON object")
    if not isinstance(msg.get("type"), str):
        raise LiveError("bad_message", "message needs a string `type`")
    return msg


def run_ingest(hub: LiveHub, ws: WebSocket) -> None:
    """Serve one phone connection until it ends or drops. Never raises."""
    s = None
    ended, reason = False, "connection_lost"
    try:
        first = ws.recv(L.start_timeout)
        if first is None:
            raise LiveError("start_timeout", "send `start` first")
        if first[0] != "text":
            raise LiveError("bad_message", "the first frame must be a `start` text frame")
        msg = _json_msg(first[1])
        if msg["type"] != "start":
            raise LiveError("bad_message", "the first message must be `start`")
        s, resumed = hub.open(msg, ws)
        with s.cond:
            ready_seq = s.next_seq
        ws.send_json({"type": "ready", "session_id": s.id, "resumed": resumed, "next_seq": ready_seq,
                      "recording_name": s.recording_name,
                      "limits": {"max_session_sec": L.max_session_sec,
                                 "max_frame_packets": L.max_frame_packets}})
        t_conn = last_rx = time.monotonic()
        received = 0
        while True:
            item = ws.recv(min(L.ping_interval, L.idle_timeout))
            now = time.monotonic()
            if item is None:
                if now - max(last_rx, ws.last_rx) > L.idle_timeout:
                    reason = "idle_timeout"
                    ws.close(1001, "idle")
                    break
                ws.ping()
                continue
            last_rx = now
            kind, data = item
            if kind == "binary":
                if len(data) < 4 + PACKET_BYTES or (len(data) - 4) % PACKET_BYTES:
                    raise LiveError("bad_packet_size",
                                    f"binary frames are u32 seq + N x {PACKET_BYTES}-byte packets")
                n = (len(data) - 4) // PACKET_BYTES
                if n > L.max_frame_packets:
                    raise LiveError("bad_frame", f"at most {L.max_frame_packets} packets per frame")
                received += n
                allowed = L.max_rate_x * (1000 / s.frame_ms) * (now - t_conn + L.rate_burst_sec)
                if received > allowed:
                    raise LiveError("rate_limited", "sending faster than real time allows")
                _, _, limit_hit = s.append(struct.unpack(">I", data[:4])[0], data[4:], ws)
                if limit_hit:
                    ended, reason = True, "limit"
                    break
                continue
            m = _json_msg(data)
            t = m["type"]
            if t == "end":
                if m.get("call") is not None:
                    s.set_call(check_call(m["call"]))
                r = m.get("reason", "ended")
                ended = True
                reason = r[:64] if isinstance(r, str) and r else "ended"
                break
            if t == "meta":
                card = m.get("card_filename")
                if card is not None and (not isinstance(card, str) or not CARD_NAME_RE.match(card)):
                    raise LiveError("bad_meta", "card_filename must look like YYYYMMDD_HHMMSS.asr")
                with s.cond:
                    if s.writer is not ws:
                        raise LiveError("superseded", "a newer connection owns this session")
                    if card:
                        s.card_filename = card
                if m.get("call") is not None:
                    s.set_call(check_call(m["call"]))
                hub.persist(s)
                continue
            if t == "start":
                raise LiveError("bad_message", "session already started")
            raise LiveError("bad_message", f"unknown message type {t!r}")
    except LiveError as e:
        reason = e.code
        if e.code != "superseded":
            try:
                ws.send_json({"type": "error", "code": e.code, "detail": e.detail})
            except WsClosed:
                pass
            ws.close(1008, e.code)
        ended = e.code in ("session_too_long",)
    except WsProtocol as e:
        reason = "protocol_error"
        ws.close(e.code, e.reason)
    except WsClosed:
        pass
    except Exception:
        log.exception("live ingest failed")
        reason = "server_error"
        ws.close(1011, "server error")
    finally:
        if s is not None:
            hub.release(s, ws, ended, reason)
            if ended:
                try:
                    snap = s.snapshot()
                    ws.send_json({"type": "ended", "reason": reason, "packets": snap["packets"],
                                  "next_seq": snap["next_seq"], "gaps": snap["gaps"]})
                except WsClosed:
                    pass
        ws.close(1000, "bye")


# ===========================================================================
# Consumer streams
# ===========================================================================
def _group(records, max_packets=100):
    """Contiguous-seq runs as (first seq, concatenated packets)."""
    out, first, buf, n = [], None, [], 0
    for seq, pkt in records:
        if buf and seq == first + n and n < max_packets:
            buf.append(pkt)
            n += 1
        else:
            if buf:
                out.append((first, b"".join(buf)))
            first, buf, n = seq, [pkt], 1
    if buf:
        out.append((first, b"".join(buf)))
    return out


def _start_pos(s: LiveSession, from_start: bool) -> int:
    with s.cond:
        return 0 if from_start else s.count


def stream_ws(hub: LiveHub, s: LiveSession, ws: WebSocket, from_start: bool, active=lambda: True) -> None:
    """Relay raw packets to a consumer WebSocket: binary frames are u32 seq (BE) + N x 80-byte packets."""
    s.add_reader(1)
    try:
        pos = _start_pos(s, from_start)
        snap = s.snapshot()
        ws.send_json({"type": "hello", "session_id": s.id, "status": snap["status"],
                      "from": "start" if from_start else "live", "start_index": pos,
                      "audio": {"codec": "opus", "sample_rate": s.sample_rate, "channels": s.channels,
                                "frame_ms": s.frame_ms, "packet_bytes": PACKET_BYTES},
                      "frame": "u32 seq (BE) + N x 80-byte packets"})
        last_ping = time.monotonic()
        with open(s.path, "rb") if os.path.exists(s.path) else _NullFile() as f:
            while True:
                try:
                    ws.recv(0)
                except WsProtocol as e:
                    ws.close(e.code, e.reason)
                    return
                if not active():
                    ws.close(4001, "consumer revoked")
                    return
                count, closed = s.wait_for(pos, min(1.0, L.ping_interval))
                if count > pos:
                    if not from_start and count - pos > L.max_lag_packets:
                        ws.close(4008, "too slow")
                        return
                    recs = read_records(f, pos, min(count - pos, 200))
                    pos += len(recs)
                    for first, blob in _group(recs):
                        ws.send_binary(struct.pack(">I", first) + blob)
                    last_ping = time.monotonic()
                    continue
                if closed:
                    break
                if time.monotonic() - last_ping >= L.ping_interval:
                    ws.ping()
                    last_ping = time.monotonic()
        snap = s.snapshot()
        ws.send_json({"type": "end", "status": snap["status"], "end_reason": snap["end_reason"],
                      "packets": snap["packets"], "next_seq": snap["next_seq"]})
        ws.close(1000, "session closed")
    except WsClosed:
        pass
    finally:
        s.add_reader(-1)
        ws.close(1000, "bye")


class _NullFile:
    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False

    def seek(self, *a):
        pass

    def read(self, *a):
        return b""


def _chunk(data: bytes) -> bytes:
    return b"%x\r\n" % len(data) + data + b"\r\n"


def stream_ogg(hub: LiveHub, s: LiveSession, sock, from_start: bool, active=lambda: True) -> None:
    """Chunked Ogg Opus body for an already sent response header. Raises OSError when the client is gone
    or too slow; the caller just drops the connection."""
    s.add_reader(1)
    try:
        pos = _start_pos(s, from_start)
        muxer = OggOpusStream(s.channels, s.sample_rate)
        sock.sendall(_chunk(muxer.headers()))
        nxt = 0 if from_start else None
        toc = DEFAULT_TOC
        with open(s.path, "rb") if os.path.exists(s.path) else _NullFile() as f:
            while True:
                if not active():
                    raise OSError("consumer revoked")
                count, closed = s.wait_for(pos, 1.0)
                if count > pos:
                    if not from_start and count - pos > L.max_lag_packets:
                        raise OSError("consumer too slow")
                    raw = read_records(f, pos, min(count - pos, 200))
                    pos += len(raw)
                    recs = [(q, p) for q, p in raw if valid_packet(p)]
                    if recs:
                        if nxt is None:
                            nxt = recs[0][0]
                        packets, nxt, toc = fill_lost(recs, nxt, toc)
                        sock.sendall(_chunk(muxer.pages(packets)))
                    continue
                if closed:
                    break
                if peer_gone(sock):
                    raise OSError("client closed")
        sock.sendall(_chunk(muxer.eos_page()) + b"0\r\n\r\n")
    finally:
        s.add_reader(-1)
