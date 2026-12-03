#!/usr/bin/env python3
"""OpenCardMic server: receives .asr recordings from the OpenCardMic iPhone app
and keeps them (plus a converted .ogg) in one folder.

Single file, Python 3.9+ standard library only.

  python3 server.py [--dir ./recordings] [--port 8791] [--public-url https://rec.example.com]
  python3 server.py qr        # print the pairing QR code and exit

See README.md for the API, pairing and HTTPS setup.
"""
from __future__ import annotations

import argparse
import base64
import errno
import hashlib
import hmac
import html
import ipaddress
import json
import logging
import os
import re
import secrets
import shutil
import socket
import stat
import struct
import sys
import threading
import time
from collections import deque
from dataclasses import dataclass
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, urlsplit

import catalog as catalog_mod
import firmware as firmware_mod
import live as live_mod
import phonelogs as phonelogs_mod
import sidestore as sidestore_mod

VERSION = "1.0.0"
API = 1

NAME_RE = re.compile(r"^[0-9]{8}_[0-9]{6}\.asr$")
DEFAULT_MAX_UPLOAD_MB = 95  # stays under Cloudflare Free/Pro's 100 MB request body limit
DEFAULT_READ_TIMEOUT = 60.0  # seconds a client may stay silent while sending a request
CHUNK = 256 * 1024
MAX_JSON = 4 * 1024 * 1024
STATE_DIR = ".opencardmic"

log = logging.getLogger("opencardmic")


class Config:
    dir = "./recordings"
    token = ""
    name = "OpenCardMic"
    ogg = True
    catalog = None
    max_waiters_per_consumer = 4
    max_waiters_global = 64
    max_body = DEFAULT_MAX_UPLOAD_MB * 1024 * 1024
    read_timeout = DEFAULT_READ_TIMEOUT
    converter = None
    live = None


# ===========================================================================
# Raw card file -> Ogg Opus (pure Python).
# ===========================================================================
DEFAULT_PACKET_SIZE = 80
INPUT_RATE = 16000
VENDOR = b"wisdomnote"

_FRAME_SAMPLES_48K = {
    "silk": (480, 960, 1920, 2880),
    "hybrid": (480, 960),
    "celt": (120, 240, 480, 960),
}


def split_packets(data: bytes, packet_size: int = DEFAULT_PACKET_SIZE) -> tuple[list[bytes], bytes]:
    """Return (full packets, leftover bytes shorter than packet_size)."""
    if packet_size <= 0:
        raise ValueError("packet_size must be positive")
    n = len(data) // packet_size
    packets = [data[i * packet_size:(i + 1) * packet_size] for i in range(n)]
    return packets, data[n * packet_size:]


@dataclass
class Toc:
    config: int
    stereo: bool
    code: int
    frames: int
    frame_samples_48k: int

    @property
    def samples_48k(self) -> int:
        return self.frames * self.frame_samples_48k

    @property
    def mode(self) -> str:
        return "silk" if self.config < 12 else "hybrid" if self.config < 16 else "celt"


def parse_toc(packet: bytes) -> Toc:
    if not packet:
        raise ValueError("empty packet")
    toc = packet[0]
    config, stereo, code = toc >> 3, bool((toc >> 2) & 1), toc & 3
    mode = "silk" if config < 12 else "hybrid" if config < 16 else "celt"
    fs = _FRAME_SAMPLES_48K[mode][config % 4 if mode != "hybrid" else config % 2]
    if code == 0:
        frames = 1
    elif code in (1, 2):
        frames = 2
    else:
        if len(packet) < 2:
            raise ValueError("code-3 packet without frame count byte")
        frames = packet[1] & 0x3F
    return Toc(config, stereo, code, frames, fs)


def packet_samples_48k(packet: bytes) -> int:
    n = parse_toc(packet).samples_48k
    if n <= 0 or n > 5760:
        raise ValueError(f"invalid packet duration {n} samples")
    return n


def _make_crc_table() -> list[int]:
    table = []
    for i in range(256):
        r = i << 24
        for _ in range(8):
            r = ((r << 1) ^ 0x04C11DB7) if r & 0x80000000 else (r << 1)
            r &= 0xFFFFFFFF
        table.append(r)
    return table


_CRC = _make_crc_table()


def ogg_crc(data: bytes) -> int:
    crc = 0
    for b in data:
        crc = ((crc << 8) & 0xFFFFFFFF) ^ _CRC[((crc >> 24) & 0xFF) ^ b]
    return crc


def _lacing(length: int) -> bytes:
    return bytes([255] * (length // 255) + [length % 255])


def ogg_page(serial: int, seq: int, granule: int, flags: int, packets: list[bytes]) -> bytes:
    segs = b"".join(_lacing(len(p)) for p in packets)
    if len(segs) > 255:
        raise ValueError("too many segments for one Ogg page")
    header = (b"OggS" + bytes([0, flags]) + struct.pack("<qIII", granule, serial, seq, 0)
              + bytes([len(segs)]) + segs)
    body = b"".join(packets)
    crc = ogg_crc(header + body)
    return header[:22] + struct.pack("<I", crc) + header[26:] + body


def opus_head(channels: int, pre_skip: int = 0, input_rate: int = INPUT_RATE) -> bytes:
    return b"OpusHead" + struct.pack("<BBHIhB", 1, channels, pre_skip, input_rate, 0, 0)


def opus_tags(vendor: bytes = VENDOR) -> bytes:
    return b"OpusTags" + struct.pack("<I", len(vendor)) + vendor + struct.pack("<I", 0)


def build_ogg_opus(packets: list[bytes], *, serial: int = 0x57444E54, pre_skip: int = 0,
                   max_packets_per_page: int = 50) -> bytes:
    """Build a complete Ogg Opus stream. Channels come from the first packet's TOC."""
    channels = 2 if packets and parse_toc(packets[0]).stereo else 1
    out = [ogg_page(serial, 0, 0, 0x02, [opus_head(channels, pre_skip)]),
           ogg_page(serial, 1, 0, 0x00, [opus_tags()])]
    seq, granule = 2, 0
    groups: list[list[bytes]] = []
    cur: list[bytes] = []
    segs = 0
    for p in packets:
        need = len(p) // 255 + 1
        if cur and (len(cur) >= max_packets_per_page or segs + need > 255):
            groups.append(cur)
            cur, segs = [], 0
        cur.append(p)
        segs += need
    if cur or not groups:
        groups.append(cur)
    for i, grp in enumerate(groups):
        granule += sum(packet_samples_48k(p) for p in grp)
        flags = 0x04 if i == len(groups) - 1 else 0x00
        out.append(ogg_page(serial, seq, granule, flags, grp))
        seq += 1
    return b"".join(out)


def raw_to_ogg(raw: bytes, packet_size: int = DEFAULT_PACKET_SIZE) -> tuple[bytes, int, int]:
    """Return (ogg bytes, packet count, leftover byte count)."""
    packets, leftover = split_packets(raw, packet_size)
    return build_ogg_opus(packets), len(packets), len(leftover)


def fsync_dir(path: str) -> None:
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


live_mod.OGG = type("Ogg", (), {
    "ogg_page": staticmethod(ogg_page), "opus_head": staticmethod(opus_head),
    "opus_tags": staticmethod(opus_tags), "packet_samples_48k": staticmethod(packet_samples_48k),
    "fsync_dir": staticmethod(fsync_dir)})


def convert_file_to_ogg(src: str, dst: str) -> tuple[int, int]:
    with open(src, "rb") as f:
        raw = f.read()
    ogg, n, left = raw_to_ogg(raw)
    if not ogg.startswith(b"OggS"):
        raise ValueError("conversion produced no Ogg data")
    tmp = dst + ".part"
    with open(tmp, "wb") as f:
        f.write(ogg)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, dst)
    fsync_dir(os.path.dirname(dst))
    return n, left


# ===========================================================================
# Raw card file -> CAF (Opus packets, phone playback).
# ===========================================================================
CAF_SUFFIX = ".caf"
CAF_ETAG_TAG = "caf1"
_LAYOUT_STEREO = (101 << 16) | 2
_LAYOUT_MONO = (100 << 16) | 1


def _caf_varint(n: int) -> bytes:
    out = [n & 0x7F]
    n >>= 7
    while n:
        out.append((n & 0x7F) | 0x80)
        n >>= 7
    return bytes(reversed(out))


def _caf_chunk(kind: bytes, body: bytes) -> bytes:
    return kind + struct.pack(">q", len(body)) + body


def build_caf_opus(packets: list[bytes]) -> bytes:
    """Opus packets in a Core Audio File (Core Audio decodes Opus from CAF on iOS 11+)."""
    if not packets:
        raise ValueError("no packets")
    tocs = [parse_toc(p) for p in packets]
    channels = 2 if tocs[0].stereo else 1
    sizes = {t.samples_48k for t in tocs}
    if any(t.stereo != tocs[0].stereo for t in tocs):
        raise ValueError("mixed channel counts")
    for t in tocs:
        if t.samples_48k <= 0 or t.samples_48k > 5760:
            raise ValueError("invalid packet duration")
    fixed = tocs[0].samples_48k if len(sizes) == 1 else 0
    desc = struct.pack(">dIIIIII", 48000.0, 0x6F707573, 0, 0, fixed, channels, 0)
    chan = struct.pack(">III", _LAYOUT_STEREO if channels == 2 else _LAYOUT_MONO, 0, 0)
    table = b"".join(_caf_varint(len(p)) + (b"" if fixed else _caf_varint(t.samples_48k))
                     for p, t in zip(packets, tocs))
    frames = sum(t.samples_48k for t in tocs)
    pakt = struct.pack(">qqii", len(packets), frames, 0, 0) + table
    data = struct.pack(">I", 0) + b"".join(packets)
    return (b"caff" + struct.pack(">HH", 1, 0) + _caf_chunk(b"desc", desc)
            + _caf_chunk(b"chan", chan) + _caf_chunk(b"pakt", pakt) + _caf_chunk(b"data", data))


def asr_duration_sec(path: str, size: int):
    """Seconds of audio in a raw file, from its packet count and first TOC byte."""
    n = size // DEFAULT_PACKET_SIZE
    if n <= 0:
        return 0.0
    try:
        with open(path, "rb") as f:
            first = f.read(2)
        return round(n * packet_samples_48k(first) / 48000, 3)
    except (OSError, ValueError):
        return round(n * 0.02, 3)


_caf_mu = threading.Lock()


def ensure_caf(name: str) -> str:
    """Path of the cached CAF for a stored .asr, building it first when missing."""
    src = os.path.join(Config.dir, name)
    dst = src[:-4] + CAF_SUFFIX
    with _caf_mu:
        if regular_size(dst):
            return dst
        with open(src, "rb") as f:
            raw = f.read()
        packets, _ = split_packets(raw)
        data = build_caf_opus(packets)
        tmp = dst + ".part"
        with open(tmp, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, dst)
        fsync_dir(Config.dir)
    return dst


# ===========================================================================
# Minimal QR code encoder (byte mode, ECC L/M, versions 1-10).
# ===========================================================================
# (ec codewords per block, [(block count, data codewords per block), ...])
_QR_BLOCKS = {
    "L": {1: (7, [(1, 19)]), 2: (10, [(1, 34)]), 3: (15, [(1, 55)]), 4: (20, [(1, 80)]),
          5: (26, [(1, 108)]), 6: (18, [(2, 68)]), 7: (20, [(2, 78)]), 8: (24, [(2, 97)]),
          9: (30, [(2, 116)]), 10: (18, [(2, 68), (2, 69)])},
    "M": {1: (10, [(1, 16)]), 2: (16, [(1, 28)]), 3: (26, [(1, 44)]), 4: (18, [(2, 32)]),
          5: (24, [(2, 43)]), 6: (16, [(4, 27)]), 7: (18, [(4, 31)]), 8: (22, [(2, 38), (2, 39)]),
          9: (22, [(3, 36), (2, 37)]), 10: (26, [(4, 43), (1, 44)])},
}
_QR_ALIGN = {1: [], 2: [6, 18], 3: [6, 22], 4: [6, 26], 5: [6, 30], 6: [6, 34],
             7: [6, 22, 38], 8: [6, 24, 42], 9: [6, 26, 46], 10: [6, 28, 50]}
_QR_FORMAT_BITS = {"L": 1, "M": 0}


def _gf_mul(x: int, y: int) -> int:
    z = 0
    for i in range(7, -1, -1):
        z = (z << 1) ^ ((z >> 7) * 0x11D)
        z ^= ((y >> i) & 1) * x
    return z & 0xFF


def _rs_divisor(degree: int) -> list[int]:
    result = [0] * (degree - 1) + [1]
    root = 1
    for _ in range(degree):
        for j in range(degree):
            result[j] = _gf_mul(result[j], root)
            if j + 1 < degree:
                result[j] ^= result[j + 1]
        root = _gf_mul(root, 2)
    return result


def _rs_remainder(data: list[int], divisor: list[int]) -> list[int]:
    result = [0] * len(divisor)
    for b in data:
        factor = b ^ result.pop(0)
        result.append(0)
        for i, coef in enumerate(divisor):
            result[i] ^= _gf_mul(coef, factor)
    return result


def _qr_capacity(ecl: str, version: int) -> int:
    ec, groups = _QR_BLOCKS[ecl][version]
    return sum(n * d for n, d in groups)


def _qr_codewords(data: bytes, version: int, ecl: str) -> list[int]:
    cap = _qr_capacity(ecl, version)
    bits: list[int] = []

    def put(val: int, n: int) -> None:
        bits.extend((val >> i) & 1 for i in range(n - 1, -1, -1))

    put(0b0100, 4)
    put(len(data), 8 if version < 10 else 16)
    for b in data:
        put(b, 8)
    put(0, min(4, cap * 8 - len(bits)))
    put(0, -len(bits) % 8)
    words = [int("".join(map(str, bits[i:i + 8])), 2) for i in range(0, len(bits), 8)]
    pad = 0xEC
    while len(words) < cap:
        words.append(pad)
        pad ^= 0xEC ^ 0x11
    ec_len, groups = _QR_BLOCKS[ecl][version]
    divisor = _rs_divisor(ec_len)
    blocks, ecs, pos = [], [], 0
    for n, d in groups:
        for _ in range(n):
            blk = words[pos:pos + d]
            pos += d
            blocks.append(blk)
            ecs.append(_rs_remainder(blk, divisor))
    out = []
    for i in range(max(len(b) for b in blocks)):
        for b in blocks:
            if i < len(b):
                out.append(b[i])
    for i in range(ec_len):
        for e in ecs:
            out.append(e[i])
    return out


class _QR:
    def __init__(self, version: int, ecl: str, codewords: list[int]):
        self.version, self.ecl = version, ecl
        self.size = size = version * 4 + 17
        self.m = [[False] * size for _ in range(size)]
        self.fn = [[False] * size for _ in range(size)]
        self._draw_function_patterns()
        self._draw_codewords(codewords)
        best, best_mask = None, 0
        for mask in range(8):
            self._apply_mask(mask)
            self._draw_format(mask)
            score = self._penalty()
            if best is None or score < best:
                best, best_mask = score, mask
            self._apply_mask(mask)  # undo (xor)
        self._apply_mask(best_mask)
        self._draw_format(best_mask)

    def _set(self, x: int, y: int, dark: bool) -> None:
        self.m[y][x] = dark
        self.fn[y][x] = True

    def _draw_function_patterns(self) -> None:
        s = self.size
        for i in range(s):
            self._set(6, i, i % 2 == 0)
            self._set(i, 6, i % 2 == 0)
        for cx, cy in ((3, 3), (s - 4, 3), (3, s - 4)):
            for dy in range(-4, 5):
                for dx in range(-4, 5):
                    x, y = cx + dx, cy + dy
                    if 0 <= x < s and 0 <= y < s:
                        self._set(x, y, max(abs(dx), abs(dy)) not in (2, 4))
        pos = _QR_ALIGN[self.version]
        n = len(pos)
        for i in range(n):
            for j in range(n):
                if (i == 0 and j == 0) or (i == 0 and j == n - 1) or (i == n - 1 and j == 0):
                    continue
                for dy in range(-2, 3):
                    for dx in range(-2, 3):
                        self._set(pos[i] + dx, pos[j] + dy, max(abs(dx), abs(dy)) != 1)
        self._draw_format(0)
        if self.version >= 7:
            rem = self.version
            for _ in range(12):
                rem = (rem << 1) ^ ((rem >> 11) * 0x1F25)
            bits = self.version << 12 | rem
            for i in range(18):
                b = (bits >> i) & 1 == 1
                a, c = s - 11 + i % 3, i // 3
                self._set(a, c, b)
                self._set(c, a, b)

    def _draw_format(self, mask: int) -> None:
        s = self.size
        data = _QR_FORMAT_BITS[self.ecl] << 3 | mask
        rem = data
        for _ in range(10):
            rem = (rem << 1) ^ ((rem >> 9) * 0x537)
        bits = (data << 10 | rem) ^ 0x5412

        def bit(i: int) -> bool:
            return (bits >> i) & 1 == 1

        for i in range(6):
            self._set(8, i, bit(i))
        self._set(8, 7, bit(6))
        self._set(8, 8, bit(7))
        self._set(7, 8, bit(8))
        for i in range(9, 15):
            self._set(14 - i, 8, bit(i))
        for i in range(8):
            self._set(s - 1 - i, 8, bit(i))
        for i in range(8, 15):
            self._set(8, s - 15 + i, bit(i))
        self._set(8, s - 8, True)

    def _draw_codewords(self, data: list[int]) -> None:
        s, i = self.size, 0
        total = len(data) * 8
        for right in range(s - 1, 0, -2):
            if right == 6:
                right = 5
            for vert in range(s):
                for j in range(2):
                    x = right - j
                    upward = ((right + 1) & 2) == 0
                    y = s - 1 - vert if upward else vert
                    if not self.fn[y][x] and i < total:
                        self.m[y][x] = (data[i >> 3] >> (7 - (i & 7))) & 1 == 1
                        i += 1

    def _apply_mask(self, mask: int) -> None:
        for y in range(self.size):
            for x in range(self.size):
                if self.fn[y][x]:
                    continue
                if mask == 0: inv = (x + y) % 2 == 0
                elif mask == 1: inv = y % 2 == 0
                elif mask == 2: inv = x % 3 == 0
                elif mask == 3: inv = (x + y) % 3 == 0
                elif mask == 4: inv = (x // 3 + y // 2) % 2 == 0
                elif mask == 5: inv = x * y % 2 + x * y % 3 == 0
                elif mask == 6: inv = (x * y % 2 + x * y % 3) % 2 == 0
                else: inv = ((x + y) % 2 + x * y % 3) % 2 == 0
                if inv:
                    self.m[y][x] = not self.m[y][x]

    def _penalty(self) -> int:
        s, m = self.size, self.m
        score = 0
        lines = [row for row in m] + [[m[y][x] for y in range(s)] for x in range(s)]
        pat_a = [True, False, True, True, True, False, True, False, False, False, False]
        pat_b = pat_a[::-1]
        for line in lines:
            run = 1
            for i in range(1, s):
                if line[i] == line[i - 1]:
                    run += 1
                else:
                    if run >= 5:
                        score += run - 2
                    run = 1
            if run >= 5:
                score += run - 2
            for i in range(s - 10):
                seg = line[i:i + 11]
                if seg == pat_a or seg == pat_b:
                    score += 40
        for y in range(s - 1):
            for x in range(s - 1):
                if m[y][x] == m[y][x + 1] == m[y + 1][x] == m[y + 1][x + 1]:
                    score += 3
        dark = sum(sum(row) for row in m)
        k = (abs(dark * 20 - s * s * 10) + s * s - 1) // (s * s) - 1
        return score + max(k, 0) * 10


def qr_encode(text: str) -> list[list[bool]]:
    """Return the QR module matrix (True = dark), without quiet zone."""
    data = text.encode("utf-8")
    for ecl in ("M", "L"):
        for version in range(1, 11):
            need = 4 + (8 if version < 10 else 16) + 8 * len(data)
            if need <= _qr_capacity(ecl, version) * 8:
                return _QR(version, ecl, _qr_codewords(data, version, ecl)).m
    raise ValueError("text too long for the built-in QR encoder (max ~270 bytes)")


def qr_terminal(matrix: list[list[bool]], invert: bool = False) -> str:
    """Render with Unicode half blocks and a 4-module quiet zone.

    Default suits a dark terminal: light modules are drawn filled, dark modules
    are left as terminal background. invert=True suits a light terminal.
    """
    q = 4
    n = len(matrix) + 2 * q

    def dark(x: int, y: int) -> bool:
        x, y = x - q, y - q
        return 0 <= x < len(matrix) and 0 <= y < len(matrix) and matrix[y][x]

    def filled(x: int, y: int) -> bool:
        return dark(x, y) if invert else not dark(x, y)

    rows = []
    for y in range(0, n, 2):
        line = []
        for x in range(n):
            top, bot = filled(x, y), filled(x, y + 1)
            line.append("█" if top and bot else "▀" if top else "▄" if bot else " ")
        rows.append("".join(line))
    return "\n".join(rows)


def qr_svg(matrix: list[list[bool]]) -> str:
    q, n = 4, len(matrix)
    total = n + 2 * q
    d = "".join(f"M{x + q},{y + q}h1v1h-1z" for y in range(n) for x in range(n) if matrix[y][x])
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {total} {total}" '
            f'shape-rendering="crispEdges"><rect width="{total}" height="{total}" fill="#fff"/>'
            f'<path d="{d}" fill="#000"/></svg>')


# ===========================================================================
# Config / pairing helpers
# ===========================================================================
def setup_uri(public_url: str, token: str, name: str) -> str:
    return (f"opencardmic://setup?url={quote(public_url, safe='')}"
            f"&token={quote(token, safe='')}&name={quote(name, safe='')}")


def load_or_create_token(directory: str) -> str:
    state = os.path.join(directory, STATE_DIR)
    path = os.path.join(state, "token")
    os.makedirs(state, exist_ok=True)
    try:
        with open(path) as f:
            tok = f.read().strip()
        if tok:
            return tok
    except FileNotFoundError:
        pass
    tok = secrets.token_urlsafe(24)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(tok + "\n")
    os.chmod(path, 0o600)
    log.info("generated a new token, stored in %s", path)
    return tok


def guess_ip() -> str:
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("10.255.255.255", 1))  # UDP connect sends nothing
        ip = s.getsockname()[0]
        s.close()
        if not ip.startswith("127."):
            return ip
    except OSError:
        pass
    try:
        for ip in socket.gethostbyname_ex(socket.gethostname())[2]:
            if not ip.startswith("127."):
                return ip
    except OSError:
        pass
    return "127.0.0.1"


def resolve_public_url(public_url: str | None, host: str, port: int) -> str:
    if public_url:
        return public_url.rstrip("/")
    ip = host if host not in ("0.0.0.0", "::", "") else guess_ip()
    url = f"http://{ip}:{port}"
    log.warning("no --public-url given; guessing %s. Set --public-url (OCM_PUBLIC_URL) to the "
                "address your phone can reach, ideally an https:// one.", url)
    return url


PROXY_HEADERS = ("x-forwarded-for", "forwarded", "x-real-ip", "cf-connecting-ip", "x-forwarded-host")


def is_local_request(client_ip: str, headers) -> bool:
    """True only for a direct loopback connection (not via a local reverse proxy)."""
    try:
        if not ipaddress.ip_address(client_ip.split("%")[0]).is_loopback:
            return False
    except ValueError:
        return False
    return not any(headers.get(h) for h in PROXY_HEADERS)


def pairing_text(uri: str, invert: bool) -> str:
    return f"{qr_terminal(qr_encode(uri), invert)}\n\nSetup URI:\n{uri}\n"


# ===========================================================================
# Storage helpers
# ===========================================================================
def file_size(path):
    try:
        return os.stat(path).st_size
    except FileNotFoundError:
        return None


def regular_size(path):
    """Size of a regular, non-symlink file, else None."""
    try:
        st = os.lstat(path)
    except OSError:
        return None
    return st.st_size if stat.S_ISREG(st.st_mode) else None


def sha256_file(path):
    h = hashlib.sha256()
    n = 0
    with open(path, "rb") as f:
        while True:
            b = f.read(CHUNK)
            if not b:
                break
            h.update(b)
            n += len(b)
    return n, h.hexdigest()


def ogg_valid(path):
    if not regular_size(path):
        return False
    try:
        with open(path, "rb") as f:
            return f.read(4) == b"OggS"
    except OSError:
        return False


_name_locks: dict = {}
_name_locks_mu = threading.Lock()


def name_lock(name):
    with _name_locks_mu:
        return _name_locks.setdefault(name, threading.Lock())


def finalize(name, asr_sha=None):
    """Publish a recording whose .asr is on disk. Caller must hold name_lock(name).

    Order: Ogg converted+validated+fsynced+renamed, directory fsynced, catalog commit
    (the ready seq is assigned there), waiters woken. Returns (ready, error_or_None).
    """
    cat = Config.catalog
    if not Config.ogg or cat is None:
        return False, None
    asr_path = os.path.join(Config.dir, name)
    ogg_path = asr_path[:-4] + ".ogg"
    try:
        row = cat.get_by_name(name)
        if row and row["seq"] is not None:
            return True, None
        size = regular_size(asr_path)
        if not size:
            return False, "asr missing or not a regular file"
        if asr_sha is None:
            if row and row["asr_size"] == size:
                asr_sha = row["asr_sha256"]
            else:
                size, asr_sha = sha256_file(asr_path)
        cat.upsert_pending(name, size, asr_sha)
        if not ogg_valid(ogg_path):
            convert_file_to_ogg(asr_path, ogg_path)
            if not ogg_valid(ogg_path):
                raise ValueError("converted ogg failed validation")
        fsync_dir(Config.dir)
        ogg_size, ogg_sha = sha256_file(ogg_path)
        cat.mark_ready(name, ogg_size, ogg_sha)
        return True, None
    except Exception as e:
        log.exception("publishing %s failed", name)
        try:
            os.unlink(ogg_path + ".part")
        except OSError:
            pass
        try:
            cat.mark_failed(name, f"{type(e).__name__}: {e}")
        except Exception:
            log.exception("could not record failure for %s", name)
        return False, f"{type(e).__name__}: {e}"


_convert_mu = threading.Lock()


def publish(name, asr_sha=None):
    """Convert + publish one recording. One conversion at a time process-wide.

    Deliberately does not take name_lock: a duplicate PUT must not wait for a slow
    conversion. mark_ready is idempotent and conversions are serialized.
    """
    with _convert_mu:
        return finalize(name, asr_sha)


class Converter:
    """One background thread that converts + publishes recordings after their raw
    .asr is durable. The queue is bounded and de-duplicated; anything that does not
    fit (or fails) is picked up by reconcile()."""

    def __init__(self, limit=1000):
        self.limit = limit
        self.cv = threading.Condition()
        self.q = deque()
        self.queued = set()
        self.busy = None
        self.stopped = False
        self.thread = None

    def submit(self, name) -> bool:
        with self.cv:
            if self.stopped:
                return False
            if name in self.queued or name == self.busy:
                return True
            if len(self.q) >= self.limit:
                return False
            self.q.append(name)
            self.queued.add(name)
            if self.thread is None:
                self.thread = threading.Thread(target=self._run, name="converter", daemon=True)
                self.thread.start()
            self.cv.notify_all()
            return True

    def _run(self):
        while True:
            with self.cv:
                while not self.q and not self.stopped:
                    self.cv.wait()
                if self.stopped:
                    return
                name = self.q.popleft()
                self.queued.discard(name)
                self.busy = name
            try:
                publish(name)
            except Exception:
                log.exception("background publish of %s failed", name)
            finally:
                with self.cv:
                    self.busy = None
                    self.cv.notify_all()

    def wait_idle(self, timeout=30.0) -> bool:
        deadline = time.monotonic() + timeout
        with self.cv:
            while self.q or self.busy:
                left = deadline - time.monotonic()
                if left <= 0:
                    return False
                self.cv.wait(min(left, 0.5))
        return True

    def stop(self, timeout=10.0):
        with self.cv:
            self.stopped = True
            self.q.clear()
            self.queued.clear()
            self.cv.notify_all()
            t = self.thread
        if t is not None:
            t.join(timeout)


def wait_idle(timeout=30.0) -> bool:
    c = Config.converter
    return c.wait_idle(timeout) if c else True


_repair_mu = threading.Lock()


def reconcile(limit=None):
    """Index .asr files in the folder and publish those not ready yet.

    limit bounds the work of one pass (unseen files first, then least recently attempted).
    Returns the number of recordings attempted, or None if another pass is running.
    """
    cat = Config.catalog
    if cat is None or not Config.ogg:
        return 0
    if not _repair_mu.acquire(blocking=False):
        return None
    try:
        known = cat.states()
        todo = []
        for n in os.listdir(Config.dir):
            if not NAME_RE.match(n) or not regular_size(os.path.join(Config.dir, n)):
                continue
            row = known.get(n)
            if row and row["seq"] is not None:
                continue
            todo.append((1 if row else 0, (row or {}).get("attempted_at") or "", n))
        todo.sort()
        if limit:
            todo = todo[:limit]
        for _, _, n in todo:
            publish(n)
        return len(todo)
    finally:
        _repair_mu.release()


def start_maintenance(interval=300.0, batch=50):
    """Background bootstrap (full pass) then bounded periodic repair. Returns a stop Event."""
    stop = threading.Event()

    def run():
        try:
            reconcile()
        except Exception:
            log.exception("bootstrap failed")
        last_prune = float("-inf")
        try:
            phonelogs_mod.prune(Config.dir)
        except Exception:
            log.exception("phone log cleanup failed")
        last_prune = time.monotonic()
        while not stop.wait(interval):
            try:
                reconcile(batch)
            except Exception:
                log.exception("repair failed")
            if time.monotonic() - last_prune > 3600:
                last_prune = time.monotonic()
                try:
                    phonelogs_mod.prune(Config.dir)
                except Exception:
                    log.exception("phone log cleanup failed")

    threading.Thread(target=run, name="reconcile", daemon=True).start()
    return stop


# ===========================================================================
# HTTP
# ===========================================================================
ACK_PATH = re.compile(r"^/v1/recordings/([0-9a-f-]{36})/ack$")
FILE_PATH = re.compile(r"^/v1/recordings/([0-9a-f-]{36})/files/([a-z]+)$")
PHONE_LIST = "/v1/phone/recordings"
PHONE_AUDIO = re.compile(r"^/v1/phone/recordings/([0-9a-f-]{36})/audio$")
PHONE_AUDIO_NAME = re.compile(r"^/v1/phone/recordings/by-name/([0-9]{8}_[0-9]{6}\.asr)/audio$")
PHONE_ITEM = re.compile(r"^/v1/phone/recordings/([0-9a-f-]{36})$")
PHONE_FW_LATEST = "/v1/phone/firmware/latest"
PHONE_FW_PART = re.compile(r"^/v1/phone/firmware/([A-Za-z0-9][A-Za-z0-9._-]{0,63})/(main|mcu|wifi)$")
LIVE_INGEST = "/v1/phone/live"
PHONE_LOGS = "/v1/phone/logs"
LIVE_LIST = "/v1/live/sessions"
LIVE_ITEM = re.compile(r"^/v1/live/sessions/([0-9a-f-]{36})$")
LIVE_SUB = re.compile(r"^/v1/live/sessions/([0-9a-f-]{36})/(audio|stream|ws)$")
RANGE_RE = re.compile(r"^bytes=(\d*)-(\d*)$")
STATUS_PATH = re.compile(r"^/v1/recordings/([^/]+)/status$")
MAX_ACK_BODY = 4096

_waiters_mu = threading.Lock()
_waiters = {"total": 0, "by": {}}


def acquire_waiter(consumer_id) -> bool:
    with _waiters_mu:
        if (_waiters["total"] >= Config.max_waiters_global
                or _waiters["by"].get(consumer_id, 0) >= Config.max_waiters_per_consumer):
            return False
        _waiters["total"] += 1
        _waiters["by"][consumer_id] = _waiters["by"].get(consumer_id, 0) + 1
        return True


def release_waiter(consumer_id) -> None:
    with _waiters_mu:
        _waiters["total"] -= 1
        n = _waiters["by"].get(consumer_id, 0) - 1
        if n > 0:
            _waiters["by"][consumer_id] = n
        else:
            _waiters["by"].pop(consumer_id, None)


CALL_HEADER = "X-OpenCardMic-Call"
CALL_MAX_BYTES = 1024
_ISO_UTC = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")


def _call_time(v):
    if not isinstance(v, str) or not _ISO_UTC.match(v):
        raise ValueError("bad timestamp")
    return datetime.strptime(v, "%Y-%m-%dT%H:%M:%SZ")


def parse_call_meta(raw):
    """Validate the phone's call metadata header; returns normalized compact JSON. Raises ValueError."""
    if len(raw.encode("utf-8", "replace")) > CALL_MAX_BYTES:
        raise ValueError("too large")
    try:
        d = json.loads(raw)
    except ValueError:
        raise ValueError("not json") from None
    if not isinstance(d, dict):
        raise ValueError("not an object")
    if type(d.get("v")) is not int or d["v"] != 1:
        raise ValueError("unsupported version")
    if d.get("trigger") != "call":
        raise ValueError("bad trigger")
    if d.get("direction") not in ("incoming", "outgoing"):
        raise ValueError("bad direction")
    started, ended = d.get("call_started_at"), d.get("call_ended_at")
    if _call_time(ended) < _call_time(started):
        raise ValueError("call ends before it starts")
    dur = d.get("duration_sec")
    if type(dur) is not int or not 0 <= dur <= 10_000_000:
        raise ValueError("bad duration")
    calls = d.get("calls", 1)
    if type(calls) is not int or not 1 <= calls <= 1000:
        raise ValueError("bad calls")
    return json.dumps({"v": 1, "trigger": "call", "direction": d["direction"],
                       "call_started_at": started, "call_ended_at": ended,
                       "duration_sec": dur, "calls": calls},
                      separators=(",", ":"), sort_keys=True)


def call_meta_obj(row):
    raw = row.get("call_meta") if row else None
    return json.loads(raw) if raw else None


class BadRequest(Exception):
    pass


def recorded_at_local(stem):
    return f"{stem[0:4]}-{stem[4:6]}-{stem[6:8]}T{stem[9:11]}:{stem[11:13]}:{stem[13:15]}"


def shown_path(path):
    """A request path as it may appear in the server's own log. The SideStore secret never does, whatever the case or
    shape of the path, and any long path segment (a token-like value) is hidden as well."""
    if "sidestore" in path.lower():
        return "/sidestore/<redacted>"
    return "/".join("<redacted>" if len(seg) >= 32 else seg for seg in path.split("/"))


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "opencardmic"

    def setup(self):
        # bounded idle time for every socket read (request line, headers, body)
        self.timeout = Config.read_timeout or None
        super().setup()

    def log_message(self, fmt, *args):  # silence default access log
        pass

    def _send(self, code, obj, close=False, headers=None):
        body = json.dumps(obj).encode()
        self._send_raw(code, "application/json", body, close, headers)

    def _send_raw(self, code, ctype, body, close=False, headers=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        if close:
            self.send_header("Connection", "close")
            self.close_connection = True
        self.end_headers()
        self.wfile.write(body)
        self._status = code

    def _done(self, name, size, t0):
        shown = shown_path(urlsplit(self.path).path)
        log.info("%s %s name=%s size=%s -> %s in %.2fs", self.command,
                 shown, name, size, getattr(self, "_status", "?"),
                 time.monotonic() - t0)

    def _drain(self, remaining):
        while remaining > 0:
            b = self.rfile.read(min(CHUNK, remaining))
            if not b:
                self.close_connection = True
                return
            remaining -= len(b)

    def _principal(self):
        """('upload', None) | ('consumer', row) | None. Both checks always run."""
        h = self.headers.get("Authorization", "")
        if h[:7].lower() != "bearer ":
            return None
        tok = h[7:].strip()
        is_upload = hmac.compare_digest(tok.encode(), Config.token.encode())
        consumer = Config.catalog.find_consumer_by_token(tok) if Config.catalog else None
        if is_upload:
            return ("upload", None)
        if consumer:
            return ("consumer", consumer)
        return None

    def _require(self, t0, kind=None, scope=None):
        """kind: None = any valid token, 'upload' or 'consumer' = that scope only.
        scope: a consumer must also hold this scope (live:read, recordings:read, ...)."""
        p = self._principal()
        if p is None:
            self._send(401, {"error": "unauthorized"}, close=True)
        elif kind and p[0] != kind:
            self._send(403, {"error": "forbidden"}, close=True)
        elif scope and p[0] == "consumer" and scope not in catalog_mod.consumer_scopes(p[1]):
            self._send(403, {"error": "forbidden"}, close=True)
        else:
            return p
        self._done("-", "-", t0)
        return None

    def do_GET(self):
        t0 = time.monotonic()
        parts = urlsplit(self.path)
        path = parts.path
        try:
            self._get(t0, parts, path)
        except (BrokenPipeError, ConnectionResetError, TimeoutError) as e:
            self._status = "client-error"
            self.close_connection = True
            log.warning("client error on GET %s: %s", shown_path(path), e)
        except Exception:
            log.exception("GET %s failed", shown_path(path))
            try:
                self._send(500, {"error": "internal error"}, close=True)
            except Exception:
                self.close_connection = True
        self._done("-", "-", t0)

    def _sidestore(self, path, head):
        """Unauthenticated, only below the secret path. Wrong secret, unknown file and any other shape answer alike."""
        m = sidestore_mod.ROUTE.match(path)
        if m is None or not sidestore_mod.secret_matches(Config.dir, m.group(1)):
            return self._send(404, {"error": "not found"})
        kind = m.group(2)
        if kind == "source.json":
            doc = sidestore_mod.source_document(Config.dir, Config.public_url)
            return self._send_raw(200, "application/json", json.dumps(doc, indent=1).encode(), False,
                                  {"X-Content-Type-Options": "nosniff"})
        file_path = sidestore_mod.resolve_file(Config.dir, kind, m.group(3))
        if file_path is None:
            return self._send(404, {"error": "not found"})
        try:
            fd = os.open(file_path, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0))
        except OSError:
            return self._send(404, {"error": "not found"})
        with os.fdopen(fd, "rb") as f:
            st = os.fstat(f.fileno())
            if not stat.S_ISREG(st.st_mode):
                return self._send(404, {"error": "not found"})
            ctype = "image/png" if kind == "icon.png" else "application/octet-stream"
            self._serve_ranged(f, st.st_size, ctype, f'"{st.st_size}-{int(st.st_mtime)}"', "private, max-age=300",
                               "inline" if kind == "icon.png" else f'attachment; filename="{kind}"', head)

    def _get(self, t0, parts, path, head=False):
        if path.startswith("/sidestore/"):
            return self._sidestore(path, head)
        if path == "/v1/ping":
            self._send(200, {"ok": True, "app": "opencardmic", "api": API})
        elif path == "/setup":
            self._setup(parts)
        elif path == "/v1/health":
            p = self._require(t0)
            if p is None:
                return
            try:
                free = shutil.disk_usage(Config.dir).free
            except OSError:
                free = 0
            body = {"ok": True, "api": API, "server_id": Config.catalog.server_id,
                    "name": Config.name, "version": VERSION,
                    "capabilities": {"consumer_api": 1, "long_poll": True,
                                     "formats": ["asr", "ogg"], "live": 1},
                    "dir_writable": os.path.isdir(Config.dir) and os.access(Config.dir, os.W_OK),
                    "free_bytes": free}
            if p[0] == "consumer":
                body["consumer"] = {"id": p[1]["id"], "name": p[1]["name"],
                                    "scopes": catalog_mod.consumer_scopes(p[1])}
            self._send(200, body)
        elif path == "/v1/recordings":
            p = self._require(t0, "consumer", "recordings:read")
            if p is not None:
                self._list(p[1], parts)
        elif FILE_PATH.match(path):
            p = self._require(t0, "consumer", "recordings:read")
            if p is not None:
                m = FILE_PATH.match(path)
                self._download(m.group(1), m.group(2))
        elif STATUS_PATH.match(path):
            p = self._require(t0, "upload")
            if p is not None:
                self._status_of(STATUS_PATH.match(path).group(1))
        elif path == PHONE_LIST:
            p = self._require(t0, "upload")
            if p is not None:
                self._phone_list(parts)
        elif PHONE_AUDIO.match(path):
            p = self._require(t0, "upload")
            if p is not None:
                self._phone_audio(PHONE_AUDIO.match(path).group(1), parts, head=head)
        elif PHONE_AUDIO_NAME.match(path):
            p = self._require(t0, "upload")
            if p is not None:
                self._phone_audio(PHONE_AUDIO_NAME.match(path).group(1), parts, head=head, by_name=True)
        elif path == PHONE_FW_LATEST:
            p = self._require(t0, "upload")
            if p is not None:
                self._phone_fw_latest(parts)
        elif PHONE_FW_PART.match(path):
            p = self._require(t0, "upload")
            if p is not None:
                m = PHONE_FW_PART.match(path)
                self._phone_fw_part(m.group(1), m.group(2), head=head)
        elif path == LIVE_INGEST:
            p = self._require(t0, "upload")
            if p is not None:
                self._live_ingest()
        elif path == LIVE_LIST:
            p = self._require(t0, "consumer", "live:read")
            if p is not None:
                self._live_list(p[1], parts)
        elif LIVE_ITEM.match(path):
            p = self._require(t0, "consumer", "live:read")
            if p is not None:
                self._live_detail(LIVE_ITEM.match(path).group(1))
        elif LIVE_SUB.match(path):
            p = self._require(t0, "consumer", "live:read")
            if p is not None:
                m = LIVE_SUB.match(path)
                self._live_sub(p[1], m.group(1), m.group(2), parts)
        elif path == "/v1/missing" or path.startswith("/v1/recordings/") or path.startswith("/v1/phone/"):
            p = self._require(t0, "upload")
            if p is not None:
                self._send(405, {"error": "method not allowed"})
        else:
            self._send(404, {"error": "not found"})

    def _status_of(self, name):
        """Upload-token status of a stored .asr: digest, ogg readiness, consumer ack counts."""
        if not NAME_RE.match(name):
            return self._send(400, {"error": "bad_request"})
        cat = Config.catalog
        path = os.path.join(Config.dir, name)
        size = regular_size(path)
        if not size:
            return self._send(404, {"error": "not_found"})
        row = cat.get_by_name(name) if cat else None
        if row and row["asr_size"] == size:
            asr_sha = row["asr_sha256"]
        else:
            size, asr_sha = sha256_file(path)
        ready = bool(row and row["seq"] is not None)
        counts = cat.ack_counts(row["id"]) if ready else {"downloaded": 0, "processed": 0}
        self._send(200, {"name": name, "asr": {"size": size, "sha256": asr_sha},
                         "ogg_ready": ready, "consumers": counts, "call": call_meta_obj(row)})

    def do_HEAD(self):
        t0 = time.monotonic()
        parts = urlsplit(self.path)
        try:
            if PHONE_AUDIO.match(parts.path) or PHONE_FW_PART.match(parts.path):
                self._get(t0, parts, parts.path, head=True)
            else:
                self._send(405, {"error": "method not allowed"}, close=True)
        except (BrokenPipeError, ConnectionResetError, TimeoutError):
            self.close_connection = True
        except Exception:
            log.exception("HEAD %s failed", shown_path(parts.path))
            self.close_connection = True
        self._done("-", "-", t0)

    def _phone_list(self, parts):
        cat = Config.catalog
        q = parse_qs(parts.query, keep_blank_values=True)
        try:
            limit = self._int_param(q, "limit", 50, 1, 200)
            before = None
            if "cursor" in q:
                try:
                    before = base64.urlsafe_b64decode(q["cursor"][0] + "=" * (-len(q["cursor"][0]) % 4)).decode()
                except Exception:
                    raise BadRequest("cursor") from None
                if not NAME_RE.match(before):
                    raise BadRequest("cursor")
        except BadRequest:
            return self._send(400, {"error": "bad_request"})
        rows = cat.list_phone(before, limit + 1)
        more = len(rows) > limit
        rows = rows[:limit]
        items = []
        for r in rows:
            path = os.path.join(Config.dir, r["name"])
            size = regular_size(path) or r["asr_size"]
            items.append({
                "id": r["id"], "name": r["name"], "stem": r["stem"],
                "recorded_at_local": recorded_at_local(r["stem"]),
                "size": size, "duration_sec": asr_duration_sec(path, size),
                "ogg_ready": r["seq"] is not None, "audio_ready": regular_size(path) is not None,
                "call": call_meta_obj(r), "consumers": cat.ack_counts(r["id"]),
            })
        nxt = None
        if more and rows:
            nxt = base64.urlsafe_b64encode(rows[-1]["name"].encode()).decode().rstrip("=")
        self._send(200, {"items": items, "next_cursor": nxt, "has_more": more},
                   headers={"Cache-Control": "no-store"})

    def _phone_audio(self, key, parts, head=False, by_name=False):
        cat = Config.catalog
        row = cat.get_by_name(key) if by_name else cat.get_by_id(key)
        if row is None or row["deleted_at"] is not None:
            return self._send(404 if row is None else 410,
                              {"error": "not_found" if row is None else "gone"})
        fmt = parse_qs(parts.query).get("format", ["caf"])[0]
        if fmt not in ("caf", "ogg"):
            return self._send(400, {"error": "bad_request"})
        try:
            if fmt == "caf":
                if not regular_size(os.path.join(Config.dir, row["name"])):
                    return self._send(404, {"error": "not_found"})
                path, ctype = ensure_caf(row["name"]), "audio/x-caf"
                etag = f'"{row["asr_sha256"]}-{CAF_ETAG_TAG}"'
            else:
                if row["seq"] is None:
                    return self._send(404, {"error": "not_found"})
                path, ctype = os.path.join(Config.dir, row["stem"] + ".ogg"), "audio/ogg"
                etag = f'"{row["ogg_sha256"]}"'
        except ValueError:
            return self._send(422, {"error": "unplayable"})
        except OSError:
            return self._send(404, {"error": "not_found"})
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0))
        except OSError:
            return self._send(404, {"error": "not_found"})
        with os.fdopen(fd, "rb") as f:
            st = os.fstat(f.fileno())
            if not stat.S_ISREG(st.st_mode):
                return self._send(404, {"error": "not_found"})
            self._serve_ranged(f, st.st_size, ctype, etag, "private, no-cache",
                               f'inline; filename="{row["stem"]}.{ "caf" if fmt == "caf" else "ogg"}"', head)

    def _serve_ranged(self, f, total, ctype, etag, cache, disposition, head):
        """200/206/304/416 for an open regular file, with ETag and single-range support."""
        start, end, code = 0, total - 1, 200
        rng = self.headers.get("Range")
        if_range = self.headers.get("If-Range")
        if rng and (if_range is None or if_range.strip() == etag):
            m = RANGE_RE.match(rng.strip())
            if m and (m.group(1) or m.group(2)):
                a, b = m.group(1), m.group(2)
                if a:
                    start = int(a)
                    end = min(int(b), total - 1) if b else total - 1
                else:
                    n = int(b)
                    start, end = max(0, total - n), total - 1
                if start >= total or start > end or (not a and int(b) == 0):
                    self.send_response(416)
                    self.send_header("Content-Range", f"bytes */{total}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    self._status = 416
                    return
                code = 206
        elif self.headers.get("If-None-Match", "").strip() == etag:
            self.send_response(304)
            self.send_header("ETag", etag)
            self.end_headers()
            self._status = 304
            return
        length = end - start + 1
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(length))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("ETag", etag)
        self.send_header("Cache-Control", cache)
        self.send_header("Content-Disposition", disposition)
        if code == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
        self.end_headers()
        self._status = code
        if head:
            return
        f.seek(start)
        left = length
        while left > 0:
            b = f.read(min(CHUNK, left))
            if not b:
                self.close_connection = True
                return
            self.wfile.write(b)
            left -= len(b)

    def _phone_fw_latest(self, parts):
        q = parse_qs(parts.query)
        try:
            status, manifest = firmware_mod.latest_for(Config.dir, q.get("serial", [""])[0],
                                                       q.get("version", [""])[0])
        except firmware_mod.FirmwareError as e:
            return self._send(400, {"error": "bad_request", "detail": str(e)})
        self._send(200, {"release": manifest, "status": status})

    def _phone_fw_part(self, release_id, target, head=False):
        manifest = firmware_mod.get_release(Config.dir, release_id)
        found = firmware_mod.part_path(Config.dir, manifest, target) if manifest else None
        if found is None:
            return self._send(404, {"error": "not_found"})
        path, part = found
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0))
        except OSError:
            return self._send(404, {"error": "not_found"})
        with os.fdopen(fd, "rb") as f:
            st = os.fstat(f.fileno())
            if not stat.S_ISREG(st.st_mode) or st.st_size != part["size"]:
                return self._send(404, {"error": "not_found"})
            self._serve_ranged(f, st.st_size, "application/octet-stream", f'"sha256:{part["sha256"]}"',
                               "private, no-cache", f'attachment; filename="{target}.bin"', head)

    def _phone_delete(self, rid):
        cat = Config.catalog
        row = cat.get_by_id(rid)
        if row is None:
            return self._send(404, {"error": "not_found"})
        name = row["name"]
        with name_lock(name):
            with _convert_mu:
                cat.mark_deleted(rid)
                base = os.path.join(Config.dir, name)[:-4]
                for ext in (".asr", ".ogg", CAF_SUFFIX, ".ogg.part", CAF_SUFFIX + ".part"):
                    try:
                        os.unlink(base + ext)
                    except FileNotFoundError:
                        pass
                fsync_dir(Config.dir)
        self._send(200, {"status": "deleted", "id": rid})

    def _int_param(self, q, key, default, lo, hi):
        vals = q.get(key)
        if vals is None:
            return default
        try:
            v = int(vals[0])
        except ValueError:
            raise BadRequest(key) from None
        if not lo <= v <= hi:
            raise BadRequest(key)
        return v

    def _list(self, consumer, parts):
        cat = Config.catalog
        q = parse_qs(parts.query, keep_blank_values=True)
        try:
            limit = self._int_param(q, "limit", 100, 1, 500)
            wait = self._int_param(q, "wait", 0, 0, 30)
            after = 0
            if "after" in q:
                after = cat.parse_cursor(q["after"][0])
        except BadRequest:
            return self._send(400, {"error": "bad_request"})
        except catalog_mod.BadCursor:
            return self._send(400, {"error": "bad_request"})
        except catalog_mod.CursorReset:
            return self._send(409, {"error": "cursor_reset_required"})

        cid = consumer["id"]
        rows = cat.list_ready(after, limit + 1)
        if not rows and wait > 0:
            if not acquire_waiter(cid):
                return self._send(429, {"error": "too_many_waiters"},
                                  headers={"Retry-After": "5"})
            try:
                deadline = time.monotonic() + wait
                with cat.cond:
                    while True:
                        rows = cat.list_ready(after, limit + 1)
                        remaining = deadline - time.monotonic()
                        if rows or remaining <= 0:
                            break
                        cat.cond.wait(min(remaining, 1.0))
                        if not self._consumer_active(cid):
                            break
            finally:
                release_waiter(cid)
        if not self._consumer_active(cid):
            return self._send(401, {"error": "unauthorized"}, close=True)
        has_more = len(rows) > limit
        rows = rows[:limit]
        items = [{
            "id": r["id"], "seq": r["seq"], "name": r["name"], "stem": r["stem"],
            "recorded_at_local": recorded_at_local(r["stem"]), "ready_at": r["ready_at"],
            "files": {"asr": {"size": r["asr_size"], "sha256": r["asr_sha256"]},
                      "ogg": {"size": r["ogg_size"], "sha256": r["ogg_sha256"]}},
            "call": call_meta_obj(r),
        } for r in rows]
        last = rows[-1]["seq"] if rows else after
        self._send(200, {"server_id": cat.server_id, "items": items,
                         "next_cursor": catalog_mod.encode_cursor(cat.server_id, last),
                         "has_more": has_more})

    def _ws_handshake(self, sndbuf=None):
        """Upgrade this request to a WebSocket; None (after replying) when it is not a valid upgrade."""
        h = self.headers
        if ("websocket" not in h.get("Upgrade", "").lower()
                or "upgrade" not in h.get("Connection", "").lower()):
            self._send(426, {"error": "upgrade_required"}, close=True, headers={"Upgrade": "websocket"})
            return None
        key = h.get("Sec-WebSocket-Key", "").strip()
        try:
            key_ok = len(base64.b64decode(key, validate=True)) == 16
        except ValueError:
            key_ok = False
        if not key_ok or h.get("Sec-WebSocket-Version", "").strip() != "13":
            self._send(400, {"error": "bad_request"}, close=True, headers={"Sec-WebSocket-Version": "13"})
            return None
        if sndbuf:
            self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, sndbuf)
        self.wfile.write(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n"
                          "Connection: Upgrade\r\nSec-WebSocket-Accept: "
                          + live_mod.ws_accept_key(key) + "\r\n\r\n").encode())
        self._status = 101
        self.close_connection = True
        return live_mod.WebSocket(self.connection, write_timeout=live_mod.L.consumer_write_timeout)

    def _live_ingest(self):
        ws = self._ws_handshake()
        if ws is not None:
            live_mod.run_ingest(Config.live, ws)

    def _live_list(self, consumer, parts):
        cat, hub = Config.catalog, Config.live
        q = parse_qs(parts.query, keep_blank_values=True)
        try:
            limit = self._int_param(q, "limit", 100, 1, 200)
            wait = self._int_param(q, "wait", 0, 0, 30)
            status = q.get("status", [None])[0]
            if status is not None and status not in ("live", "interrupted", "ended"):
                raise BadRequest("status")
            after = cat.live_parse_cursor(q["after"][0]) if "after" in q else 0
            card = q.get("card_filename", [None])[0]
            if card is not None and not NAME_RE.match(card):
                raise BadRequest("card_filename")
        except (BadRequest, catalog_mod.BadCursor):
            return self._send(400, {"error": "bad_request"})
        except catalog_mod.CursorReset:
            return self._send(409, {"error": "cursor_reset_required"})
        cid = consumer["id"]
        rows = cat.live_list(after, limit + 1, status, card)
        if not rows and wait > 0:
            if not acquire_waiter(cid):
                return self._send(429, {"error": "too_many_waiters"}, headers={"Retry-After": "5"})
            try:
                deadline = time.monotonic() + wait
                with cat.live_cond:
                    while True:
                        rows = cat.live_list(after, limit + 1, status, card)
                        remaining = deadline - time.monotonic()
                        if rows or remaining <= 0:
                            break
                        cat.live_cond.wait(min(remaining, 1.0))
                        if not self._consumer_active(cid):
                            break
            finally:
                release_waiter(cid)
        if not self._consumer_active(cid):
            return self._send(401, {"error": "unauthorized"}, close=True)
        has_more = len(rows) > limit
        rows = rows[:limit]
        items = [live_mod.session_json(r) for r in hub.snapshot_rows(rows)]
        last = rows[-1]["n"] if rows else after
        self._send(200, {"server_id": cat.server_id, "items": items,
                         "next_cursor": catalog_mod.encode_cursor(cat.server_id, last),
                         "has_more": has_more})

    def _live_detail(self, sid):
        row = Config.catalog.live_get(sid)
        if row is None:
            return self._send(404, {"error": "not_found"})
        self._send(200, live_mod.session_json(Config.live.snapshot_rows([row])[0]))

    def _live_sub(self, consumer, sid, what, parts):
        hub = Config.live
        s = hub.get(sid)
        if s is None:
            return self._send(404, {"error": "not_found"})
        if s.snapshot()["file_state"] == "expired":
            return self._send(410, {"error": "gone"})
        if what == "audio":
            return self._live_audio(s)
        origin = parse_qs(parts.query).get("from", ["live"])[0]
        if origin not in ("start", "live"):
            return self._send(400, {"error": "bad_request"})
        cid = consumer["id"]
        if not hub.acquire(hub.streams, cid, live_mod.L.max_streams_per_consumer,
                           live_mod.L.max_streams_total):
            return self._send(429, {"error": "too_many_streams"}, headers={"Retry-After": "5"})
        try:
            active = lambda: self._consumer_active(cid)  # noqa: E731
            if what == "ws":
                ws = self._ws_handshake(live_mod.L.consumer_sndbuf)
                if ws is not None:
                    live_mod.stream_ws(hub, s, ws, origin == "start", active)
                return
            self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, live_mod.L.consumer_sndbuf)
            self.connection.settimeout(live_mod.L.consumer_write_timeout)
            self.send_response(200)
            self.send_header("Content-Type", "audio/ogg")
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Cache-Control", "no-store, no-transform")
            self.send_header("X-Accel-Buffering", "no")
            self.send_header("Connection", "close")
            self.end_headers()
            self._status = 200
            self.close_connection = True
            try:
                live_mod.stream_ogg(hub, s, self.connection, origin == "start", active)
            except OSError as e:
                log.info("live stream of %s ended: %s", sid, e)
        finally:
            hub.release_slot(hub.streams, cid)

    def _live_audio(self, s):
        snap = s.snapshot()
        if snap["file_state"] != "ready":
            if snap["file_state"] == "empty":
                return self._send(404, {"error": "not_found"})
            return self._send(409, {"error": "not_ready", "state": snap["file_state"]})
        try:
            fd = os.open(os.path.join(s.dir, live_mod.AUDIO),
                         os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0))
        except OSError:
            return self._send(404, {"error": "not_found"})
        with os.fdopen(fd, "rb") as f:
            st = os.fstat(f.fileno())
            if not stat.S_ISREG(st.st_mode) or st.st_size != snap["file_size"]:
                return self._send(409, {"error": "not_ready", "state": "stale"})
            self._serve_ranged(f, st.st_size, "audio/ogg", f'"{snap["file_sha256"]}"', "no-store",
                               f'attachment; filename="{s.id}.ogg"', False)

    def _consumer_active(self, cid):
        c = Config.catalog.get_consumer(cid)
        return bool(c) and not c["revoked_at"]

    def _download(self, rid, fmt):
        row = Config.catalog.get_by_id(rid)
        if row is not None and row["deleted_at"] is not None:
            return self._send(410, {"error": "gone"})
        if row is None or row["seq"] is None or fmt not in ("asr", "ogg"):
            return self._send(404, {"error": "not_found"})
        fname = row["name"] if fmt == "asr" else row["stem"] + ".ogg"
        size, sha = row[f"{fmt}_size"], row[f"{fmt}_sha256"]
        try:
            fd = os.open(os.path.join(Config.dir, fname),
                         os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0))
        except OSError:
            return self._send(404, {"error": "not_found"})
        with os.fdopen(fd, "rb") as f:
            st = os.fstat(f.fileno())
            if not stat.S_ISREG(st.st_mode) or st.st_size != size:
                return self._send(404, {"error": "not_found"})
            self.send_response(200)
            self.send_header("Content-Type",
                             "application/octet-stream" if fmt == "asr" else "audio/ogg")
            self.send_header("Content-Length", str(size))
            self.send_header("ETag", f'"{sha}"')
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self._status = 200
            left = size
            while left > 0:
                b = f.read(min(CHUNK, left))
                if not b:
                    self.close_connection = True
                    return
                self.wfile.write(b)
                left -= len(b)

    def _setup(self, parts):
        tok = parse_qs(parts.query).get("token", [""])[0]
        ok = is_local_request(self.client_address[0], self.headers) or (
            bool(tok) and hmac.compare_digest(tok.encode(), Config.token.encode()))
        if not ok:
            return self._send(404, {"error": "not found"})
        uri = setup_uri(Config.public_url, Config.token, Config.name)
        svg = qr_svg(qr_encode(uri))
        page = ("<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'>"
                "<title>OpenCardMic setup</title>"
                "<body style='font-family:sans-serif;max-width:28rem;margin:2rem auto;padding:0 1rem'>"
                f"<h1>OpenCardMic: {html.escape(Config.name)}</h1>"
                "<p>In the app choose <b>Scan QR code</b>.</p>"
                f"<div style='width:20rem;max-width:100%'>{svg}</div>"
                f"<p style='word-break:break-all'><code>{html.escape(uri)}</code></p>")
        self._send_raw(200, "text/html; charset=utf-8", page.encode())

    def do_POST(self):
        t0 = time.monotonic()
        path = urlsplit(self.path).path
        if path == PHONE_LOGS:
            return self._post_logs(t0)
        if path != "/v1/missing":
            self._send(405 if path.startswith("/v1/recordings/") else 404,
                       {"error": "not found"}, close=True)
            return self._done("-", "-", t0)
        if not self._require(t0, "upload"):
            return
        try:
            n = int(self.headers.get("Content-Length", ""))
        except ValueError:
            self._send(400, {"error": "Content-Length required"}, close=True)
            return self._done("-", "-", t0)
        if n < 0 or n > MAX_JSON:
            self._send(413, {"error": "body too large"}, close=True)
            return self._done("-", "-", t0)
        raw = self.rfile.read(n)
        try:
            files = json.loads(raw)["files"]
            if not isinstance(files, list):
                raise ValueError
        except Exception:
            self._send(400, {"error": "expected {\"files\":[{name,size},...]}"})
            return self._done("-", "-", t0)
        missing = []
        for f in files:
            if not isinstance(f, dict):
                continue
            name, size = f.get("name"), f.get("size")
            if not isinstance(name, str) or not NAME_RE.match(name):
                continue
            if file_size(os.path.join(Config.dir, name)) != size:
                missing.append(name)
        self._send(200, {"missing": missing})
        self._done(f"{len(files)} files", f"{len(missing)} missing", t0)

    def _post_logs(self, t0):
        """Opt-in diagnostic logs from the phone: gzip text, phone (upload) token only, stored per install and day.
        Admission (rate limit, concurrency) is decided before any body is read."""
        if not self._require(t0, "upload"):
            return
        try:
            n = int(self.headers.get("Content-Length", ""))
        except ValueError:
            self._send(400, {"error": "Content-Length required"}, close=True)
            return self._done("-", "-", t0)
        install_id = (self.headers.get("X-OCM-Install") or "").strip()
        if n < 0 or n > phonelogs_mod.MAX_COMPRESSED:
            self._send(413, {"error": "body too large"}, close=True)
            return self._done("-", "-", t0)
        if not phonelogs_mod.INSTALL_RE.match(install_id):
            self._send(400, {"error": "bad install id"}, close=True)
            return self._done("-", "-", t0)
        if "gzip" not in (self.headers.get("Content-Encoding") or "").lower():
            self._send(415, {"error": "Content-Encoding: gzip required"}, close=True)
            return self._done("-", "-", t0)
        if phonelogs_mod.rate_limited(install_id):
            self._send(429, {"error": "too many uploads"}, close=True)
            return self._done("-", "-", t0)
        if not phonelogs_mod.concurrency.acquire(blocking=False):
            self._send(429, {"error": "busy"}, close=True)
            return self._done("-", "-", t0)
        try:
            raw = self._read_body_with_deadline(n, phonelogs_mod.BODY_DEADLINE_S)
            if raw is None:
                self._send(408, {"error": "request timeout"}, close=True)
                return self._done("-", "-", t0)
            try:
                text = phonelogs_mod.decompress(raw)
                serials = [x.strip() for x in (self.headers.get("X-OCM-Serials") or "").split(",") if x.strip()]
                stored, capped = phonelogs_mod.store(Config.dir, install_id, (self.headers.get("X-OCM-App-Version") or "").strip(),
                                                     serials, text, secrets=[Config.token])
            except phonelogs_mod.LogError as e:
                self._send(e.status, {"error": str(e)}, close=True)
                return self._done("-", "-", t0)
            self._send(200, {"stored": stored, "capped": capped})
            self._done(f"{len(raw)} B gzip", f"{stored} B stored", t0)
        finally:
            phonelogs_mod.concurrency.release()

    def _read_body_with_deadline(self, n, seconds):
        """The whole body within an absolute deadline (a slow drip cannot hold a worker). None on timeout or a short
        body: after a timeout the buffered reader is never used again."""
        deadline = time.monotonic() + seconds
        chunks = []
        left = n
        previous = self.connection.gettimeout()
        try:
            while left > 0:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return None
                self.connection.settimeout(remaining)
                try:
                    b = self.rfile.read1(min(65536, left))
                except (TimeoutError, socket.timeout, OSError):
                    return None
                if not b:
                    return None
                chunks.append(b)
                left -= len(b)
        finally:
            try:
                self.connection.settimeout(previous)
            except OSError:
                pass
        return b"".join(chunks)

    def do_PUT(self):
        t0 = time.monotonic()
        parts = urlsplit(self.path)
        prefix = "/v1/recordings/"
        if not parts.path.startswith(prefix):
            self._send(404, {"error": "not found"}, close=True)
            return self._done("-", "-", t0)
        m = ACK_PATH.match(parts.path)
        if m:
            p = self._require(t0, "consumer", "recordings:ack")
            if p is None:
                return
            try:
                self._ack(p[1], m.group(1))
            except (BrokenPipeError, ConnectionResetError, TimeoutError):
                self.close_connection = True
            except Exception:
                log.exception("ack failed")
                self._send(500, {"error": "internal error"}, close=True)
            return self._done("-", "-", t0)
        if not self._require(t0, "upload"):
            return
        name = parts.path[len(prefix):]
        size = None
        tmp = None
        try:
            if not NAME_RE.match(name):
                return self._send(400, {"error": "bad name"}, close=True)
            try:
                size = int(parse_qs(parts.query).get("size", [""])[0])
                clen = int(self.headers.get("Content-Length", ""))
            except ValueError:
                return self._send(400, {"error": "size query and Content-Length required"}, close=True)
            if size <= 0 or clen != size:
                return self._send(400, {"error": "size must be > 0 and equal Content-Length"}, close=True)
            if size > Config.max_body:
                return self._send(413, {"error": "too large"}, close=True)

            want_sha = self.headers.get("X-Content-SHA256")
            if want_sha is not None:
                want_sha = want_sha.strip().lower()
                if not catalog_mod.HEX64.match(want_sha):
                    return self._send(400, {"error": "bad_digest"}, close=True)

            call_meta = None
            raw_call = self.headers.get(CALL_HEADER)
            if raw_call is not None:
                try:
                    call_meta = parse_call_meta(raw_call.strip())
                except ValueError:
                    return self._send(400, {"error": "bad_call_meta"}, close=True)

            final = os.path.join(Config.dir, name)
            local = file_size(final)
            if local is not None and local != size:
                self._drain(size)
                return self._send(409, {"status": "conflict", "local_size": local})

            tmp = os.path.join(Config.dir, f"{name}.upload-{secrets.token_hex(6)}.part")
            got = 0
            h = hashlib.sha256()
            with open(tmp, "wb") as f:
                while got < size:
                    b = self.rfile.read(min(CHUNK, size - got))
                    if not b:
                        break
                    f.write(b)
                    h.update(b)
                    got += len(b)
                f.flush()
                os.fsync(f.fileno())
            if got != size:
                self.close_connection = True
                return self._send(400, {"error": "short body", "received": got}, close=True)
            sha = h.hexdigest()
            with name_lock(name):
                cur = file_size(final)
                if cur is None and Config.catalog is not None:
                    dead = Config.catalog.get_by_name(name)
                    if dead and dead["deleted_at"] is not None:
                        if dead["asr_sha256"] == sha and (want_sha is None or want_sha == sha):
                            return self._send(200, {"status": "exists"})
                        if want_sha is None or want_sha == sha:
                            Config.catalog.purge_row(name)
                if want_sha is not None and want_sha != sha:
                    # nothing is stored; an already stored file makes it a conflict
                    if cur is not None:
                        return self._send(409, {"status": "conflict", "local_size": cur})
                    return self._send(400, {"error": "digest_mismatch"})
                if cur is not None:
                    if cur == size and self._stored_sha(name, final, cur) == sha:
                        if call_meta and Config.catalog is not None:
                            Config.catalog.upsert_pending(name, size, sha)
                            Config.catalog.set_call_meta(name, call_meta)
                        self._schedule(name)
                        return self._send(200, {"status": "exists"})
                    return self._send(409, {"status": "conflict", "local_size": cur})
                os.replace(tmp, final)
                tmp = None
                fsync_dir(Config.dir)
                # raw file is durable; record it as stored / not ready (no seq yet)
                if Config.catalog is not None:
                    Config.catalog.upsert_pending(name, size, sha)
                    if call_meta:
                        Config.catalog.set_call_meta(name, call_meta)
            self._schedule(name)
            # "ogg": false = conversion pending; consumers see it once it is published
            self._send(201, {"status": "stored", "ogg": False})
        except (BrokenPipeError, ConnectionResetError, TimeoutError, socket.timeout) as e:
            self._status = "client-error"
            self.close_connection = True
            log.warning("client error on %s: %s", name, e)
        except Exception:
            log.exception("upload failed for %s", name)
            try:
                self._send(500, {"error": "internal error"}, close=True)
            except Exception:
                self.close_connection = True
        finally:
            if tmp:
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
            self._done(name, size, t0)

    def _schedule(self, name):
        """Hand a durable raw recording to the background converter (best effort:
        reconcile() repairs anything that is not queued or fails)."""
        c = Config.converter
        if c is not None and Config.ogg:
            c.submit(name)

    def _stored_sha(self, name, path, size):
        row = Config.catalog.get_by_name(name) if Config.catalog else None
        if row and row["asr_size"] == size:
            return row["asr_sha256"]
        return sha256_file(path)[1]

    def _ack(self, consumer, rid):
        try:
            n = int(self.headers.get("Content-Length", ""))
        except ValueError:
            return self._send(400, {"error": "bad_request"}, close=True)
        if n < 0 or n > MAX_ACK_BODY:
            return self._send(400, {"error": "bad_request"}, close=True)
        raw = self.rfile.read(n)
        try:
            data = json.loads(raw)
            state = data["state"]
            asr, ogg = data["asr_sha256"], data["ogg_sha256"]
            if (state not in catalog_mod.ACK_RANK or not isinstance(asr, str)
                    or not isinstance(ogg, str) or not catalog_mod.HEX64.match(asr)
                    or not catalog_mod.HEX64.match(ogg)):
                raise ValueError
        except Exception:
            return self._send(400, {"error": "bad_request"})
        code, body = Config.catalog.put_ack(consumer["id"], rid, state, asr, ogg)
        self._send(code, body)

    def do_DELETE(self):
        t0 = time.monotonic()
        m = PHONE_ITEM.match(urlsplit(self.path).path)
        if not m:
            self._send(405, {"error": "method not allowed"}, close=True)
            return self._done("-", "-", t0)
        if not self._require(t0, "upload"):
            return
        try:
            self._phone_delete(m.group(1))
        except (BrokenPipeError, ConnectionResetError, TimeoutError):
            self.close_connection = True
        except Exception:
            log.exception("delete failed")
            self._send(500, {"error": "internal error"}, close=True)
        self._done("-", "-", t0)

    def do_PATCH(self):
        self._send(405, {"error": "method not allowed"}, close=True)


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        exc = sys.exc_info()[1]
        if isinstance(exc, (ConnectionResetError, BrokenPipeError, TimeoutError)):
            log.info("client %s closed the connection: %s", client_address[0], exc)
            return
        super().handle_error(request, client_address)


def env_bool(name: str, default: bool) -> bool:
    v = os.environ.get(name)
    if v is None:
        return default
    return v.strip().lower() not in ("0", "false", "no", "off", "")


def consumer_cli(cat, args, out=None, scopes=None) -> int:
    out = out or sys.stdout
    usage = ("usage: server.py consumer add <name> [--scopes a,b] | rotate <id> | revoke <id> | "
             "scopes <id> a,b | list   (scopes: " + ", ".join(catalog_mod.ALL_SCOPES) + ")")
    if not args:
        print(usage, file=sys.stderr)
        return 2
    cmd, rest = args[0], args[1:]
    if cmd == "add" and len(rest) == 1 and rest[0].strip():
        try:
            cid, token = cat.add_consumer(rest[0].strip(), scopes)
        except ValueError as e:
            print(str(e), file=sys.stderr)
            return 1
        print(f"consumer_id: {cid}\ntoken: {token}\n(shown once; only its SHA-256 hash is stored)",
              file=out)
        return 0
    if cmd == "scopes" and len(rest) == 2:
        try:
            found = cat.set_consumer_scopes(rest[0], [x for x in rest[1].split(",") if x])
        except ValueError as e:
            print(str(e), file=sys.stderr)
            return 1
        if not found:
            print("unknown consumer_id", file=sys.stderr)
            return 1
        print(f"scopes of {rest[0]}: {rest[1]}", file=out)
        return 0
    if cmd == "rotate" and len(rest) == 1:
        try:
            token = cat.rotate_consumer(rest[0])
        except KeyError:
            print("unknown consumer_id", file=sys.stderr)
            return 1
        except ValueError as e:
            print(str(e), file=sys.stderr)
            return 1
        print(f"consumer_id: {rest[0]}\ntoken: {token}\n(shown once; the old token no longer works)",
              file=out)
        return 0
    if cmd == "revoke" and len(rest) == 1:
        if not cat.revoke_consumer(rest[0]):
            print("unknown consumer_id", file=sys.stderr)
            return 1
        print(f"revoked {rest[0]}", file=out)
        return 0
    if cmd == "list" and not rest:
        for c in cat.list_consumers():
            state = "revoked " + c["revoked_at"] if c["revoked_at"] else "active"
            print(f"{c['id']}\t{c['name']}\t{state}\tcreated {c['created_at']}\t"
                  f"scopes {','.join(catalog_mod.consumer_scopes(c))}", file=out)
        return 0
    print(usage, file=sys.stderr)
    return 2


def configure(directory, token, name="OpenCardMic", ogg=True):
    Config.dir = os.path.abspath(directory)
    Config.name = name
    Config.ogg = ogg
    Config.token = token
    os.makedirs(Config.dir, exist_ok=True)
    Config.catalog = catalog_mod.Catalog(Config.dir)
    if Config.converter is not None:
        Config.converter.stop()
    Config.converter = Converter()
    if Config.live is not None:
        Config.live.stop()
    Config.live = live_mod.LiveHub(Config.catalog, Config.dir)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("command", nargs="?", choices=["serve", "qr", "consumer", "firmware", "logs", "app"], default="serve",
                    help="serve (default), qr: print the pairing QR code and exit, or "
                         "consumer add|rotate|revoke|list, firmware add|list|remove, logs list|show, or app add|list|secret")
    ap.add_argument("args", nargs="*", help="arguments of the consumer command")
    ap.add_argument("--host", default=os.environ.get("OCM_HOST", "0.0.0.0"))
    ap.add_argument("--port", type=int, default=int(os.environ.get("OCM_PORT", "8791")))
    ap.add_argument("--dir", default=os.environ.get("OCM_DIR", "./recordings"))
    ap.add_argument("--token", default=os.environ.get("OCM_TOKEN"),
                    help="secret token (default: generated once and stored in <dir>/.opencardmic/token)")
    ap.add_argument("--public-url", default=os.environ.get("OCM_PUBLIC_URL"),
                    help="URL the phone uses to reach this server")
    ap.add_argument("--name", default=os.environ.get("OCM_NAME") or socket.gethostname())
    ap.add_argument("--no-ogg", action="store_true", default=not env_bool("OCM_OGG", True),
                    help="do not convert recordings to .ogg (env OCM_OGG=0)")
    ap.add_argument("--max-upload-mb", type=float,
                    default=float(os.environ.get("OCM_MAX_UPLOAD_MB", DEFAULT_MAX_UPLOAD_MB)),
                    help="largest accepted upload in MiB, 413 above it (env OCM_MAX_UPLOAD_MB, "
                         "default 95: under Cloudflare Free's 100 MB body limit)")
    ap.add_argument("--read-timeout", type=float,
                    default=float(os.environ.get("OCM_READ_TIMEOUT", DEFAULT_READ_TIMEOUT)),
                    help="seconds a client may stay silent before its request is dropped "
                         "(env OCM_READ_TIMEOUT, default 60)")
    ap.add_argument("--scopes", help="consumer add: comma-separated scopes (default recordings:read,"
                    "recordings:ack; also live:read)")
    ap.add_argument("--live-retention-days", type=float,
                    default=float(os.environ.get("OCM_LIVE_RETENTION_DAYS", live_mod.L.retention_days)),
                    help="days the live spool and saved Ogg are kept after a session ends; 0 keeps them forever "
                         "(env OCM_LIVE_RETENTION_DAYS, default 7)")
    ap.add_argument("--ipa", help="app add: path of the IPA to publish")
    ap.add_argument("--notes", help="app add: what's new in this build")
    ap.add_argument("--icon", help="app add: PNG used as the app icon in the SideStore source")
    ap.add_argument("--id", help="firmware add: release id")
    ap.add_argument("--model", help="firmware add: device model")
    ap.add_argument("--serial-prefix", action="append", default=[], help="firmware add: serial prefix (repeatable)")
    ap.add_argument("--version", help="firmware add: version, e.g. 19.29.26")
    ap.add_argument("--min-supported", help="firmware add: lowest version that may still sync")
    ap.add_argument("--part", action="append", default=[], help="firmware add: main|mcu|wifi=PATH, in install order")
    ap.add_argument("--qr-invert", action="store_true",
                    help="terminal QR for light-background terminals")
    a = ap.parse_args()

    logging.basicConfig(stream=sys.stderr, level=logging.INFO,
                        format="%(asctime)s %(levelname)s %(message)s")
    if a.command == "consumer":
        os.makedirs(a.dir, exist_ok=True)
        cat = catalog_mod.Catalog(os.path.abspath(a.dir))
        sys.exit(consumer_cli(cat, a.args, scopes=[x for x in a.scopes.split(",") if x] if a.scopes else None))
    if a.command == "app":
        sys.exit(sidestore_mod.app_cli(os.path.abspath(a.dir), a.args, {"ipa": a.ipa, "notes": a.notes, "icon": a.icon},
                                       sys.stdout, sys.stderr, public_url=a.public_url or ""))
    if a.command == "logs":
        sys.exit(phonelogs_mod.logs_cli(os.path.abspath(a.dir), a.args, sys.stdout, sys.stderr))
    if a.command == "firmware":
        fw_parts = []
        for spec in a.part:
            target, _, path = spec.partition("=")
            fw_parts.append((target, path))
        sys.exit(firmware_mod.firmware_cli(
            os.path.abspath(a.dir), a.args,
            {"id": a.id, "model": a.model, "serial_prefix": a.serial_prefix, "version": a.version,
             "min_supported": a.min_supported, "parts": fw_parts}, sys.stdout, sys.stderr))
    os.makedirs(a.dir, exist_ok=True)
    configure(a.dir, a.token or load_or_create_token(os.path.abspath(a.dir)), a.name, not a.no_ogg)
    live_mod.L.retention_days = a.live_retention_days
    Config.max_body = int(a.max_upload_mb * 1024 * 1024)
    Config.read_timeout = a.read_timeout
    Config.public_url = resolve_public_url(a.public_url, a.host, a.port)
    uri = setup_uri(Config.public_url, Config.token, Config.name)

    if a.command == "qr":
        print(pairing_text(uri, a.qr_invert))
        return

    while True:
        try:
            srv = Server((a.host, a.port), Handler)
            break
        except OSError as e:
            if e.errno in (errno.EADDRNOTAVAIL, errno.EADDRINUSE, errno.ENODEV):
                log.warning("cannot bind %s:%d (%s); retrying in 5s", a.host, a.port, e)
                time.sleep(5)
            else:
                raise
    log.info("OpenCardMic %s listening on %s:%d, dir=%s, ogg=%s, server_id=%s, max_upload=%d, "
             "read_timeout=%ss", VERSION, a.host, a.port, Config.dir, Config.ogg,
             Config.catalog.server_id, Config.max_body, Config.read_timeout)
    if sys.stdout.isatty():
        print("\nScan this in the OpenCardMic app (Settings > Server > Scan QR code):\n", flush=True)
        print(pairing_text(uri, a.qr_invert), flush=True)
    else:
        log.info("pairing QR not logged (it contains the upload token); show it with: server.py qr --dir <dir> "
                 "(Docker: docker exec -it <container> python3 /app/server.py qr --dir /data)")
    start_maintenance()
    Config.live.start()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


Config.public_url = ""

if __name__ == "__main__":
    main()
