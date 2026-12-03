"""Opt-in diagnostic logs uploaded by the phone app (POST /v1/phone/logs).

Stored per phone install and UTC day under <data>/.opencardmic/phone-logs/<install-id>/<YYYY-MM-DD>.log, appended.
Never served to consumers: reading is `server.py logs list|show` on the host only.
"""
from __future__ import annotations

import gzip
import os
import re
import threading
import time
import zlib
from urllib.parse import quote, unquote
from datetime import datetime, timedelta, timezone

MAX_COMPRESSED = 1024 * 1024
MAX_TEXT = 8 * 1024 * 1024
PER_INSTALL_PER_MINUTE = 20
GLOBAL_PER_MINUTE = 60
DAY_CAP = 5 * 1024 * 1024
GLOBAL_DAY_CAP = 20 * 1024 * 1024
TOTAL_CAP = 200 * 1024 * 1024
MAX_INSTALLS = 10
BODY_DEADLINE_S = 20.0
MAX_CONCURRENT = 2
RETENTION_DAYS = 30

INSTALL_RE = re.compile(r"^[0-9A-Za-z-]{8,64}$")
DAY_RE = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}$")
VERSION_RE = re.compile(r"^[0-9A-Za-z._() +-]{1,40}$")
SERIAL_RE = re.compile(r"^[0-9A-Za-z]{4,32}$")

_SECRET_PATTERNS = [
    re.compile(r"(?im)(\bauthorization[\"']?[ \t]*[:=][ \t]*).*$"),
    re.compile(r"(?i)(\bbearer\s+)[A-Za-z0-9._~+/=%-]+"),
    re.compile(r"(?i)(\bbasic\s+)[A-Za-z0-9+/=_-]{6,}"),
    re.compile(r"(?i)\b([A-Za-z0-9_-]{0,30}(?:token|key|secret|password|passwd|pwd)[\"']?[ \t]*[=:][ \t]*[\"']?)[^\s&\"',;}]+"),
    re.compile(r"(?i)(://)[^/\s:@]+:[^/\s@]*@"),
]
ENCODED_LINE = "<redacted: encoded credential>"


_write_lock = threading.Lock()
concurrency = threading.BoundedSemaphore(MAX_CONCURRENT)
_rate_lock = threading.Lock()
_hits = {}


def rate_limited(install, now=None):
    """True when this install (or everyone together) has sent too many uploads in the last minute."""
    now = time.monotonic() if now is None else now
    with _rate_lock:
        for key in list(_hits):
            _hits[key] = [t for t in _hits[key] if now - t < 60]
            if not _hits[key]:
                del _hits[key]
        mine = _hits.setdefault(install, [])
        total = sum(len(v) for v in _hits.values())
        if len(mine) >= PER_INSTALL_PER_MINUTE or total >= GLOBAL_PER_MINUTE:
            return True
        mine.append(now)
        return False


class LogError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


CAP_MARKER = b"# truncated: daily cap reached\n"


def _is_capped(path, size):
    if size < len(CAP_MARKER):
        return False
    with open(path, "rb") as f:
        f.seek(size - len(CAP_MARKER))
        return f.read() == CAP_MARKER


def _scrub(text):
    for p in _SECRET_PATTERNS:
        text = p.sub(lambda m: (m.group(1) if m.re.groups else "") + "<redacted>", text)
    return text


def redact(text, secrets=()):
    """Server tokens, Authorization values, token-bearing URLs and JSON credential fields never reach a file. Known
    secrets go first in every spelling; a line that only reveals a credential once percent-decoded is dropped whole."""
    for s in secrets:
        if s and len(s) >= 6:
            for spelling in {s, quote(s, safe=""), quote(s, safe="~")}:
                text = text.replace(spelling, "<redacted>")
    out = []
    for line in text.split("\n"):
        scrubbed = _scrub(line)
        if "%" in scrubbed:
            decoded = unquote(scrubbed)
            if decoded != scrubbed and (_scrub(decoded) != decoded
                                        or any(s and len(s) >= 6 and s in decoded for s in secrets)):
                scrubbed = ENCODED_LINE
        out.append(scrubbed)
    return "\n".join(out)


def root(data_dir):
    return os.path.join(data_dir, ".opencardmic", "phone-logs")


def decompress(body, limit=MAX_TEXT):
    """One complete gzip member, at most `limit` bytes inflated (checked while inflating, so a bomb is never expanded)."""
    if len(body) > MAX_COMPRESSED:
        raise LogError(413, "body too large")
    d = zlib.decompressobj(16 + zlib.MAX_WBITS)
    try:
        out = d.decompress(body, limit + 1)
        if len(out) > limit or d.unconsumed_tail:
            raise LogError(413, "log text too large")
        out += d.flush()
    except zlib.error:
        raise LogError(400, "bad gzip body")
    if len(out) > limit:
        raise LogError(413, "log text too large")
    if not d.eof:
        raise LogError(400, "truncated gzip body")
    if d.unused_data:
        raise LogError(400, "trailing data after the gzip member")
    return out.decode("utf-8", "replace")


def _usage(data_dir, day):
    """Receiver-wide usage read from the disk (so it survives restarts and cannot be dodged by rotating install ids)."""
    base = root(data_dir)
    day_bytes = total = installs = 0
    if os.path.isdir(base):
        for install in os.listdir(base):
            folder = os.path.join(base, install)
            if not os.path.isdir(folder):
                continue
            installs += 1
            for name in os.listdir(folder):
                try:
                    size = os.path.getsize(os.path.join(folder, name))
                except OSError:
                    continue
                total += size
                if name == day + ".log":
                    day_bytes += size
    return {"day": day_bytes, "total": total, "installs": installs}


def store(data_dir, install, app_version, serials, text, secrets=(), now=None):
    """Appends one upload. Returns (stored_bytes, capped)."""
    if not INSTALL_RE.match(install or ""):
        raise LogError(400, "bad install id")
    version = app_version if VERSION_RE.match(app_version or "") else "unknown"
    serial_list = [s for s in (serials or []) if SERIAL_RE.match(s)][:4]
    now = now or datetime.now(timezone.utc)
    day = now.strftime("%Y-%m-%d")
    folder = os.path.join(root(data_dir), install)
    path = os.path.join(folder, day + ".log")
    lines = redact(text, secrets).replace("\r", "").split("\n")
    lines = [l for l in lines if l != ""]
    header = f"# upload {now.strftime('%Y-%m-%dT%H:%M:%SZ')} app={version} serials={','.join(serial_list) or '-'} lines={len(lines)}"
    blob = (header + "\n" + "\n".join(lines) + "\n").encode("utf-8")
    with _write_lock:
        used = os.path.getsize(path) if os.path.exists(path) else 0
        usage = _usage(data_dir, day)
        room = min(DAY_CAP - used, GLOBAL_DAY_CAP - usage["day"], TOTAL_CAP - usage["total"])
        if room <= len(CAP_MARKER) or _is_capped(path, used):
            return 0, True
        if not os.path.isdir(folder):
            if usage["installs"] >= MAX_INSTALLS:
                return 0, True
            os.makedirs(folder, mode=0o700, exist_ok=True)
        capped = len(blob) > room
        if capped:
            blob = blob[:max(0, room - len(CAP_MARKER))]
            cut = blob.rfind(b"\n")
            blob = (blob[:cut + 1] if cut >= 0 else b"") + CAP_MARKER
        fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        try:
            os.write(fd, blob)
        finally:
            os.close(fd)
        return len(blob), capped


def prune(data_dir, days=RETENTION_DAYS, now=None):
    """Deletes day files older than `days` and empty install folders. Returns the number of files removed."""
    base = root(data_dir)
    if not os.path.isdir(base):
        return 0
    cutoff = ((now or datetime.now(timezone.utc)) - timedelta(days=days)).strftime("%Y-%m-%d")
    removed = 0
    for install in os.listdir(base):
        folder = os.path.join(base, install)
        if not os.path.isdir(folder):
            continue
        for name in os.listdir(folder):
            day = name[:-4] if name.endswith(".log") else ""
            if DAY_RE.match(day) and day < cutoff:
                try:
                    os.remove(os.path.join(folder, name))
                    removed += 1
                except OSError:
                    pass
        try:
            os.rmdir(folder)
        except OSError:
            pass
    return removed


def list_logs(data_dir):
    base = root(data_dir)
    rows = []
    if not os.path.isdir(base):
        return rows
    for install in sorted(os.listdir(base)):
        folder = os.path.join(base, install)
        if not os.path.isdir(folder):
            continue
        days = sorted(n[:-4] for n in os.listdir(folder) if n.endswith(".log") and DAY_RE.match(n[:-4]))
        if days:
            size = sum(os.path.getsize(os.path.join(folder, d + ".log")) for d in days)
            rows.append((install, days, size))
    return rows


def logs_cli(data_dir, args, out, err):
    """args: ['list'] | ['show', INSTALL [DAY]]"""
    cmd, rest = (args[0], args[1:]) if args else ("", [])
    if cmd == "list" and not rest:
        for install, days, size in list_logs(data_dir):
            print(f"{install}\t{days[0]}..{days[-1]}\t{len(days)} day(s)\t{size} bytes", file=out)
        return 0
    if cmd == "show" and 1 <= len(rest) <= 2:
        install = rest[0]
        if not INSTALL_RE.match(install):
            print("bad install id", file=err)
            return 1
        folder = os.path.join(root(data_dir), install)
        days = sorted(n[:-4] for n in os.listdir(folder) if n.endswith(".log")) if os.path.isdir(folder) else []
        if not days:
            print("no logs for this install", file=err)
            return 1
        day = rest[1] if len(rest) == 2 else days[-1]
        if not DAY_RE.match(day) or day not in days:
            print("no log for that day; days: " + ", ".join(days), file=err)
            return 1
        with open(os.path.join(folder, day + ".log"), encoding="utf-8", errors="replace") as f:
            out.write(f.read())
        return 0
    print("usage: server.py logs list | logs show INSTALL [YYYY-MM-DD]", file=err)
    return 2
