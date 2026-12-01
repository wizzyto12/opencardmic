#!/usr/bin/env python3
"""opencardmic receiver: accepts .asr recordings from the iPhone app and
drops them (plus a converted .ogg) into the Meeting Recorder folder."""
from __future__ import annotations

import argparse
import errno
import json
import logging
import os
import re
import secrets
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

NAME_RE = re.compile(r"^[0-9]{8}_[0-9]{6}\.asr$")
MAX_BODY = 500 * 1024 * 1024
CHUNK = 256 * 1024
MAX_JSON = 4 * 1024 * 1024

log = logging.getLogger("opencardmic")


class Config:
    dir = "/mnt/c/Users/wizzy/Music/Recordings/NOTE-001"
    convert = None  # callable(asr_path, ogg_path)


def file_size(path):
    try:
        return os.stat(path).st_size
    except FileNotFoundError:
        return None


def ogg_ok(path):
    s = file_size(path)
    return bool(s)


def ensure_ogg(asr_path):
    """Return (ogg_ok, error_or_None)."""
    ogg_path = asr_path[:-4] + ".ogg"
    if ogg_ok(ogg_path):
        return True, None
    try:
        Config.convert(asr_path, ogg_path)
        return True, None
    except Exception as e:  # asr stays safe
        log.exception("ogg conversion failed for %s", os.path.basename(asr_path))
        try:
            os.unlink(ogg_path + ".part")
        except OSError:
            pass
        return False, f"{type(e).__name__}: {e}"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "opencardmic-receiver"

    def log_message(self, fmt, *args):  # silence default access log
        pass

    # -- helpers
    def _send(self, code, obj, close=False):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        if close:
            self.send_header("Connection", "close")
            self.close_connection = True
        self.end_headers()
        self.wfile.write(body)
        self._status = code

    def _done(self, name, size, t0):
        log.info("%s %s name=%s size=%s -> %s in %.2fs", self.command,
                 urlsplit(self.path).path, name, size, getattr(self, "_status", "?"),
                 time.monotonic() - t0)

    def _drain(self, remaining):
        while remaining > 0:
            b = self.rfile.read(min(CHUNK, remaining))
            if not b:
                self.close_connection = True
                return
            remaining -= len(b)

    # -- routing
    def do_GET(self):
        t0 = time.monotonic()
        path = urlsplit(self.path).path
        if path == "/health":
            self._send(200, {"ok": True, "dir": Config.dir,
                             "dir_writable": os.path.isdir(Config.dir) and os.access(Config.dir, os.W_OK)})
        elif path in ("/missing",) or path.startswith("/upload/"):
            self._send(405, {"error": "method not allowed"})
        else:
            self._send(404, {"error": "not found"})
        self._done("-", "-", t0)

    def do_POST(self):
        t0 = time.monotonic()
        if urlsplit(self.path).path != "/missing":
            self._send(404 if not urlsplit(self.path).path.startswith("/upload/") else 405,
                       {"error": "not found"}, close=True)
            return self._done("-", "-", t0)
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

    def do_PUT(self):
        t0 = time.monotonic()
        parts = urlsplit(self.path)
        if not parts.path.startswith("/upload/"):
            self._send(404, {"error": "not found"}, close=True)
            return self._done("-", "-", t0)
        name = parts.path[len("/upload/"):]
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
            if size > MAX_BODY:
                return self._send(413, {"error": "too large"}, close=True)

            final = os.path.join(Config.dir, name)
            local = file_size(final)
            if local is not None and local != size:
                self._drain(size)
                return self._send(409, {"status": "conflict", "local_size": local})
            if local == size:
                self._drain(size)
                ensure_ogg(final)
                return self._send(200, {"status": "exists"})

            tmp = os.path.join(Config.dir, f"{name}.upload-{secrets.token_hex(6)}.part")
            got = 0
            with open(tmp, "wb") as f:
                while got < size:
                    b = self.rfile.read(min(CHUNK, size - got))
                    if not b:
                        break
                    f.write(b)
                    got += len(b)
                f.flush()
                os.fsync(f.fileno())
            if got != size:
                self.close_connection = True
                return self._send(400, {"error": "short body", "received": got}, close=True)
            if file_size(final) == size:
                ensure_ogg(final)
                return self._send(200, {"status": "exists"})
            if file_size(final) is not None:
                return self._send(409, {"status": "conflict", "local_size": file_size(final)})
            os.replace(tmp, final)
            tmp = None
            ok, err = ensure_ogg(final)
            resp = {"status": "stored", "ogg": ok}
            if err:
                resp["ogg_error"] = err
            self._send(201, resp)
        except (BrokenPipeError, ConnectionResetError, TimeoutError) as e:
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

    def do_DELETE(self):
        self._send(405, {"error": "method not allowed"}, close=True)

    do_PATCH = do_DELETE


class Server(ThreadingHTTPServer):
    def handle_error(self, request, client_address):
        exc = sys.exc_info()[1]
        if isinstance(exc, (ConnectionResetError, BrokenPipeError, TimeoutError)):
            log.info("client %s closed the connection: %s", client_address[0], exc)
            return
        super().handle_error(request, client_address)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--host", default=os.environ.get("OCM_HOST", "100.64.0.10"))
    ap.add_argument("--port", type=int, default=int(os.environ.get("OCM_PORT", "8791")))
    ap.add_argument("--dir", default=os.environ.get("OCM_DIR", Config.dir))
    ap.add_argument("--wisdomnote", default=os.environ.get("OCM_WISDOMNOTE", "/home/wisdomnote"))
    a = ap.parse_args()

    logging.basicConfig(stream=sys.stderr, level=logging.INFO,
                        format="%(asctime)s %(levelname)s %(message)s")
    sys.path.insert(0, a.wisdomnote)
    from wisdomnote.audio import convert_file_to_ogg
    Config.convert = convert_file_to_ogg
    Config.dir = a.dir
    os.makedirs(a.dir, exist_ok=True)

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
    srv.daemon_threads = True
    log.info("listening on %s:%d, dir=%s", a.host, a.port, a.dir)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
