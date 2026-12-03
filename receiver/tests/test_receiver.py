import base64
import hashlib
import http.client
import io
import socket
import json
import os
import sys
import tempfile
import threading
import time
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

import catalog as catalog_mod  # noqa: E402
import server  # noqa: E402

UPLOAD_TOKEN = "upload-token-for-tests"


def make_asr(packets=20, seed=0):
    return b"".join(bytes([0xBC]) + bytes([(seed + i + j) % 256 for j in range(79)])
                    for i in range(packets))


def asr_name(i):
    return f"20261201_10{i // 60:02d}{i % 60:02d}.asr"


def sha(b):
    return hashlib.sha256(b).hexdigest()


class Base(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = self._tmp.name
        server.Config.max_waiters_per_consumer = 4
        server.Config.max_waiters_global = 64
        server._waiters.update(total=0, by={})
        self.srv = None
        self.start()

    def tearDown(self):
        self.stop()
        self._tmp.cleanup()

    def start(self, background=False):
        server.configure(self.dir, UPLOAD_TOKEN, "Test OCM", True)
        self.cat = server.Config.catalog
        self.srv = server.Server(("127.0.0.1", 0), server.Handler)
        self.port = self.srv.server_address[1]
        self.thread = threading.Thread(target=self.srv.serve_forever, daemon=True)
        self.thread.start()

    def stop(self):
        if server.Config.converter is not None:
            server.Config.converter.stop()
        if self.srv:
            self.srv.shutdown()
            self.srv.server_close()
            self.srv = None
            server.Config.catalog.close()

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
        try:
            parsed = json.loads(data) if hdrs.get("content-type", "").startswith("application/json") else data
        except ValueError:
            parsed = data
        return r.status, hdrs, parsed

    def upload(self, name, body, token=UPLOAD_TOKEN, wait=True):
        """PUT; by default also wait for the background conversion to finish."""
        res = self.req("PUT", f"/v1/recordings/{name}?size={len(body)}", token, body,
                       {"Content-Length": str(len(body))})
        if wait:
            self.assertTrue(server.wait_idle(30))
        return res

    def add_consumer(self, name="Meeting Recorder"):
        out = io.StringIO()
        self.assertEqual(server.consumer_cli(self.cat, ["add", name], out), 0)
        lines = dict(l.split(": ", 1) for l in out.getvalue().splitlines() if ": " in l)
        return lines["consumer_id"], lines["token"]

    def list(self, token, query=""):
        return self.req("GET", "/v1/recordings" + (("?" + query) if query else ""), token)


class PhoneCompat(Base):
    def test_health_missing_upload(self):
        st, _, h = self.req("GET", "/v1/health", UPLOAD_TOKEN)
        self.assertEqual(st, 200)
        self.assertTrue(h["ok"])
        self.assertNotIn("consumer", h)
        self.assertEqual(h["name"], "Test OCM")
        self.assertEqual(h["server_id"], self.cat.server_id)
        self.assertEqual(self.req("GET", "/v1/health")[0], 401)
        self.assertEqual(self.req("GET", "/v1/health", "nope")[0], 401)

        body = make_asr(10)
        name = asr_name(1)
        st, _, r = self.upload(name, body)
        self.assertEqual((st, r), (201, {"status": "stored", "ogg": False}))
        with open(os.path.join(self.dir, name), "rb") as f:
            self.assertEqual(f.read(), body)
        with open(os.path.join(self.dir, name[:-4] + ".ogg"), "rb") as f:
            self.assertEqual(f.read(4), b"OggS")

        st, _, r = self.req("POST", "/v1/missing", UPLOAD_TOKEN, json.dumps(
            {"files": [{"name": name, "size": len(body)}, {"name": asr_name(2), "size": 5},
                       {"name": name.replace("1", "x"), "size": 1}]}))
        self.assertEqual(r, {"missing": [asr_name(2)]})
        st, _, r = self.req("POST", "/v1/missing", UPLOAD_TOKEN, json.dumps(
            {"files": [{"name": name, "size": len(body) + 1}]}))
        self.assertEqual(r, {"missing": [name]})

    def test_exists_and_conflict_by_content(self):
        name, body = asr_name(1), make_asr(10, 1)
        self.assertEqual(self.upload(name, body)[0], 201)
        st, _, r = self.upload(name, body)
        self.assertEqual((st, r), (200, {"status": "exists"}))
        other = make_asr(10, 2)
        self.assertEqual(len(other), len(body))
        st, _, r = self.upload(name, other)
        self.assertEqual(st, 409)
        self.assertEqual(r, {"status": "conflict", "local_size": len(body)})
        st, _, r = self.upload(name, make_asr(11, 1))
        self.assertEqual((st, r["status"]), (409, "conflict"))
        with open(os.path.join(self.dir, name), "rb") as f:
            self.assertEqual(f.read(), body)
        self.assertEqual(len(self.cat.list_ready(0, 10)), 1)


class Scopes(Base):
    def test_scope_isolation(self):
        cid, ctok = self.add_consumer()
        self.assertEqual(self.upload(asr_name(1), make_asr())[0], 201)
        rid = self.cat.list_ready(0, 1)[0]["id"]
        for path in ("/v1/recordings", f"/v1/recordings/{rid}/files/asr"):
            st, _, r = self.req("GET", path, UPLOAD_TOKEN)
            self.assertEqual((st, r), (403, {"error": "forbidden"}), path)
            self.assertEqual(self.req("GET", path)[0], 401)
            self.assertEqual(self.req("GET", path, "bad")[0], 401)
        row = self.cat.list_ready(0, 1)[0]
        ack = json.dumps({"state": "downloaded", "asr_sha256": row["asr_sha256"],
                          "ogg_sha256": row["ogg_sha256"]})
        self.assertEqual(self.req("PUT", f"/v1/recordings/{rid}/ack", UPLOAD_TOKEN, ack)[0], 403)

        body = make_asr()
        self.assertEqual(self.upload(asr_name(2), body, ctok)[0], 403)
        self.assertFalse(os.path.exists(os.path.join(self.dir, asr_name(2))))
        self.assertEqual(self.req("POST", "/v1/missing", ctok, '{"files":[]}')[0], 403)

        st, _, h = self.req("GET", "/v1/health", ctok)
        self.assertEqual(st, 200)
        self.assertEqual(h["consumer"], {"id": cid, "name": "Meeting Recorder",
                                         "scopes": ["recordings:read", "recordings:ack"]})
        self.assertEqual(h["capabilities"], {"consumer_api": 1, "long_poll": True,
                                             "formats": ["asr", "ogg"],
                                             "live": 1})
        self.assertEqual(self.list(ctok)[0], 200)


class PhoneStatus(Base):
    def status(self, name, token=UPLOAD_TOKEN):
        return self.req("GET", f"/v1/recordings/{name}/status", token)

    def ack(self, tok, row, state):
        body = json.dumps({"state": state, "asr_sha256": row["asr_sha256"],
                           "ogg_sha256": row["ogg_sha256"]})
        self.assertEqual(self.req("PUT", f"/v1/recordings/{row['id']}/ack", tok, body)[0], 200)

    def test_stored_not_ready(self):
        body = make_asr(5, 3)
        with Gate() as gate:
            self.assertEqual(self.upload(asr_name(1), body, wait=False)[0], 201)
            self.assertTrue(gate.entered.wait(10))
            st, hdrs, r = self.status(asr_name(1))
            self.assertEqual(st, 200)
            self.assertEqual(hdrs["cache-control"], "no-store")
            self.assertEqual(r, {"name": asr_name(1),
                                 "asr": {"size": len(body), "sha256": sha(body)},
                                 "ogg_ready": False,
                                 "consumers": {"downloaded": 0, "processed": 0},
                                 "call": None})
            gate.release.set()
            self.assertTrue(server.wait_idle(30))

    def test_ready_and_consumer_counts(self):
        _, t1 = self.add_consumer("one")
        _, t2 = self.add_consumer("two")
        body = make_asr(5, 4)
        self.upload(asr_name(1), body)
        row = self.cat.list_ready(0, 1)[0]
        want = {"name": asr_name(1), "asr": {"size": len(body), "sha256": sha(body)},
                "ogg_ready": True, "call": None}
        self.assertEqual(self.status(asr_name(1))[2],
                         {**want, "consumers": {"downloaded": 0, "processed": 0}})
        self.ack(t1, row, "downloaded")
        self.assertEqual(self.status(asr_name(1))[2]["consumers"],
                         {"downloaded": 1, "processed": 0})
        self.ack(t2, row, "processed")
        self.assertEqual(self.status(asr_name(1))[2]["consumers"],
                         {"downloaded": 2, "processed": 1})
        self.ack(t1, row, "processed")
        self.ack(t1, row, "downloaded")
        self.assertEqual(self.status(asr_name(1))[2]["consumers"],
                         {"downloaded": 2, "processed": 2})

    def test_unknown_bad_name_and_auth(self):
        _, ctok = self.add_consumer()
        self.upload(asr_name(1), make_asr())
        st, hdrs, r = self.status(asr_name(2))
        self.assertEqual((st, r), (404, {"error": "not_found"}))
        self.assertEqual(hdrs["cache-control"], "no-store")
        for bad in ("..x.asr", "20261201_1.asr", "20261201_100001.ogg", "x"):
            self.assertEqual(self.status(bad)[0], 400, bad)
        self.assertEqual(self.status(asr_name(1), ctok)[0], 403)
        self.assertEqual(self.status(asr_name(1), None)[0], 401)
        self.assertEqual(self.status(asr_name(1), "bad")[0], 401)


class UploadDigest(Base):
    def put(self, name, body, digest=None):
        h = {"Content-Length": str(len(body))}
        if digest is not None:
            h["X-Content-SHA256"] = digest
        return self.req("PUT", f"/v1/recordings/{name}?size={len(body)}", UPLOAD_TOKEN, body, h)

    def test_match_and_no_header(self):
        body = make_asr(5, 5)
        st, _, r = self.put(asr_name(1), body, sha(body).upper())
        self.assertEqual((st, r), (201, {"status": "stored", "ogg": False}))
        self.assertTrue(server.wait_idle(30))
        self.assertEqual(self.put(asr_name(1), body, sha(body))[0], 200)
        self.assertEqual(self.put(asr_name(1), body)[0], 200)

    def test_mismatch_stores_nothing(self):
        body = make_asr(5, 6)
        st, _, r = self.put(asr_name(1), body, sha(b"other"))
        self.assertEqual((st, r), (400, {"error": "digest_mismatch"}))
        self.assertEqual(self.put(asr_name(1), body, "xyz")[0], 400)
        self.assertEqual(os.listdir(self.dir), [server.STATE_DIR])
        self.assertIsNone(self.cat.get_by_name(asr_name(1)))
        self.assertEqual(self.req("GET", f"/v1/recordings/{asr_name(1)}/status", UPLOAD_TOKEN)[0], 404)

    def test_exists_mismatch_is_conflict(self):
        body = make_asr(5, 7)
        self.assertEqual(self.put(asr_name(1), body, sha(body))[0], 201)
        self.assertTrue(server.wait_idle(30))
        st, _, r = self.put(asr_name(1), body, sha(b"other"))
        self.assertEqual((st, r["status"]), (409, "conflict"))
        with open(os.path.join(self.dir, asr_name(1)), "rb") as f:
            self.assertEqual(f.read(), body)


class CallMeta(Base):
    CALL = {"v": 1, "trigger": "call", "direction": "outgoing",
            "call_started_at": "2026-12-01T10:00:00Z", "call_ended_at": "2026-12-01T10:02:03Z",
            "duration_sec": 123, "calls": 1}

    def put(self, name, body, call=None, raw=None):
        h = {"Content-Length": str(len(body))}
        if raw is not None:
            h["X-OpenCardMic-Call"] = raw
        elif call is not None:
            h["X-OpenCardMic-Call"] = json.dumps(call, separators=(",", ":"))
        return self.req("PUT", f"/v1/recordings/{name}?size={len(body)}", UPLOAD_TOKEN, body, h)

    def listed(self, tok):
        return self.list(tok)[2]["items"]

    def test_valid_header_is_stored_listed_and_in_status(self):
        _, tok = self.add_consumer()
        self.assertEqual(self.put(asr_name(1), make_asr(5, 1), self.CALL)[0], 201)
        self.assertTrue(server.wait_idle(30))
        self.assertEqual(self.listed(tok)[0]["call"], self.CALL)
        st, _, r = self.req("GET", f"/v1/recordings/{asr_name(1)}/status", UPLOAD_TOKEN)
        self.assertEqual(r["call"], self.CALL)

    def test_missing_header_is_null(self):
        _, tok = self.add_consumer()
        self.put(asr_name(1), make_asr(5, 2))
        self.assertTrue(server.wait_idle(30))
        self.assertIsNone(self.listed(tok)[0]["call"])

    def test_invalid_headers_are_rejected_and_store_nothing(self):
        bad = [
            "not json", "[]", "1",
            json.dumps({**self.CALL, "v": 2}),
            json.dumps({**self.CALL, "trigger": "manual"}),
            json.dumps({**self.CALL, "direction": "sideways"}),
            json.dumps({**self.CALL, "call_started_at": "2026-12-01 10:00:00"}),
            json.dumps({**self.CALL, "call_ended_at": "2026-12-01T09:00:00Z"}),
            json.dumps({**self.CALL, "duration_sec": -1}),
            json.dumps({**self.CALL, "duration_sec": True}),
            json.dumps({**self.CALL, "calls": 0}),
            json.dumps({**self.CALL, "pad": "x" * 1100}),
        ]
        for raw in bad:
            st, _, r = self.put(asr_name(1), make_asr(5, 3), raw=raw)
            self.assertEqual((st, r), (400, {"error": "bad_call_meta"}), raw[:40])
        self.assertEqual(os.listdir(self.dir), [server.STATE_DIR])
        self.assertIsNone(self.cat.get_by_name(asr_name(1)))

    def test_unknown_extra_keys_are_dropped(self):
        _, tok = self.add_consumer()
        self.put(asr_name(1), make_asr(5, 4), {**self.CALL, "future": 1})
        self.assertTrue(server.wait_idle(30))
        self.assertEqual(self.listed(tok)[0]["call"], self.CALL)

    def test_reupload_fills_missing_meta_but_never_overwrites(self):
        _, tok = self.add_consumer()
        body = make_asr(5, 5)
        self.assertEqual(self.put(asr_name(1), body)[0], 201)
        self.assertTrue(server.wait_idle(30))
        self.assertIsNone(self.listed(tok)[0]["call"])
        self.assertEqual(self.put(asr_name(1), body, self.CALL)[0], 200)
        self.assertEqual(self.listed(tok)[0]["call"], self.CALL)
        other = {**self.CALL, "direction": "incoming"}
        self.assertEqual(self.put(asr_name(1), body, other)[0], 200)
        self.assertEqual(self.listed(tok)[0]["call"], self.CALL)

    def test_migration_adds_column_to_an_old_database(self):
        self.stop()
        import sqlite3
        path = os.path.join(self.dir, catalog_mod.STATE_DIR, catalog_mod.DB_NAME)
        db = sqlite3.connect(path)
        db.execute("ALTER TABLE recordings RENAME TO old")
        db.execute("CREATE TABLE recordings (id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, "
                   "stem TEXT NOT NULL, asr_size INTEGER NOT NULL, asr_sha256 TEXT NOT NULL, "
                   "ogg_size INTEGER, ogg_sha256 TEXT, conv_state TEXT NOT NULL DEFAULT 'pending', "
                   "conv_error TEXT, attempted_at TEXT, seq INTEGER UNIQUE, ready_at TEXT, "
                   "created_at TEXT NOT NULL)")
        db.execute("DROP TABLE old")
        db.execute("INSERT INTO recordings (id,name,stem,asr_size,asr_sha256,created_at) "
                   "VALUES ('x','20261201_100000.asr','20261201_100000',1,'a','2026-12-01T10:00:00Z')")
        db.commit()
        db.close()
        self.start()
        row = self.cat.get_by_name("20261201_100000.asr")
        self.assertIsNone(row["call_meta"])
        self.cat.set_call_meta("20261201_100000.asr", "{}")
        self.assertEqual(self.cat.get_by_name("20261201_100000.asr")["call_meta"], "{}")


def parse_caf(data):
    """Minimal CAF reader: returns (desc dict, packet sizes, payload)."""
    import struct
    assert data[:8] == b"caff\x00\x01\x00\x00"
    pos, chunks = 8, {}
    while pos < len(data):
        kind = data[pos:pos + 4]
        (size,) = struct.unpack(">q", data[pos + 4:pos + 12])
        chunks[kind] = data[pos + 12:pos + 12 + size]
        assert len(chunks[kind]) == size
        pos += 12 + size
    assert pos == len(data)
    rate, fmt, flags, bpp, fpp, ch, bits = struct.unpack(">dIIIIII", chunks[b"desc"])
    desc = {"rate": rate, "fmt": fmt, "bpp": bpp, "fpp": fpp, "ch": ch}
    n, frames, prime, rem = struct.unpack(">qqii", chunks[b"pakt"][:24])
    table, sizes, i = chunks[b"pakt"][24:], [], 0
    for _ in range(n):
        v = 0
        while True:
            b = table[i]
            i += 1
            v = (v << 7) | (b & 0x7F)
            if not b & 0x80:
                break
        sizes.append(v)
        if fpp == 0:
            while table[i] & 0x80:
                i += 1
            i += 1
    assert i == len(table)
    payload = chunks[b"data"]
    assert payload[:4] == b"\x00\x00\x00\x00" and len(payload) - 4 == sum(sizes)
    desc["frames"] = frames
    return desc, sizes, payload[4:]


class PhoneApi(Base):
    def phone(self, method, path, token=UPLOAD_TOKEN, headers=None):
        return self.req(method, path, token, None, headers)

    def ids(self, r):
        return [i["name"] for i in r["items"]]

    def test_caf_is_valid_and_decodes_like_the_ogg(self):
        import shutil
        import subprocess
        body = make_asr(50, 9)
        self.upload(asr_name(1), body)
        _, tok = self.add_consumer()
        rid = self.list(tok)[2]["items"][0]["id"]
        st, hdrs, caf = self.phone("GET", f"/v1/phone/recordings/{rid}/audio")
        self.assertEqual(st, 200)
        self.assertEqual(hdrs["content-type"], "audio/x-caf")
        self.assertEqual(hdrs["accept-ranges"], "bytes")
        self.assertEqual(int(hdrs["content-length"]), len(caf))
        desc, sizes, payload = parse_caf(caf)
        self.assertEqual(desc, {"rate": 48000.0, "fmt": 0x6F707573, "bpp": 0, "fpp": 960,
                                "ch": 2, "frames": 50 * 960})
        self.assertEqual(sizes, [80] * 50)
        self.assertEqual(payload, body)
        if shutil.which("ffmpeg") and shutil.which("ffprobe"):
            caf_path = os.path.join(self.dir, asr_name(1)[:-4] + ".caf")
            with open(caf_path, "rb") as f:
                self.assertEqual(f.read(), caf)

            def pcm(path):
                return subprocess.run(["ffmpeg", "-v", "error", "-i", path, "-f", "s16le", "-"],
                                      capture_output=True, check=True).stdout
            self.assertEqual(pcm(caf_path), pcm(os.path.join(self.dir, asr_name(1)[:-4] + ".ogg")))
            info = subprocess.run(["ffprobe", "-v", "error", "-show_entries",
                                   "stream=codec_name,channels,sample_rate:format=duration",
                                   "-of", "json", caf_path], capture_output=True, check=True).stdout
            j = json.loads(info)
            self.assertEqual((j["streams"][0]["codec_name"], j["streams"][0]["channels"]),
                             ("opus", 2))
            self.assertAlmostEqual(float(j["format"]["duration"]), 1.0, places=2)

    def test_variable_frame_sizes_use_per_packet_frames(self):
        a = bytes([0xBC]) + bytes(79)
        b = bytes([0xB4]) + bytes(79)  # config 22: CELT 10 ms, stereo
        desc, sizes, _ = parse_caf(server.build_caf_opus([a, b, a]))
        self.assertEqual((desc["fpp"], sizes, desc["frames"]), (0, [80, 80, 80], 960 + 480 + 960))

    def test_audio_by_name_matches_audio_by_id(self):
        self.upload(asr_name(1), make_asr(10, 1))
        rid = self.cat.get_by_name(asr_name(1))["id"]
        _, h_id, by_id = self.phone("GET", f"/v1/phone/recordings/{rid}/audio")
        st, h, by_name = self.phone("GET", f"/v1/phone/recordings/by-name/{asr_name(1)}/audio")
        self.assertEqual((st, by_name, h["etag"], h["content-type"]), (200, by_id, h_id["etag"], "audio/x-caf"))
        st, h, part = self.phone("GET", f"/v1/phone/recordings/by-name/{asr_name(1)}/audio",
                                 headers={"Range": "bytes=0-1"})
        self.assertEqual((st, part), (206, by_id[:2]))

    def test_audio_by_name_errors_and_auth(self):
        self.upload(asr_name(1), make_asr(10, 1))
        base = "/v1/phone/recordings/by-name/"
        self.assertEqual(self.phone("GET", f"{base}{asr_name(2)}/audio")[0], 404)
        self.assertEqual(self.phone("GET", f"{base}..%2Fx.asr/audio")[0], 405)
        self.assertEqual(self.phone("GET", f"{base}notaname/audio")[0], 405)
        self.assertEqual(self.req("GET", f"{base}{asr_name(1)}/audio", None)[0], 401)
        _, tok = self.add_consumer()
        self.assertEqual(self.req("GET", f"{base}{asr_name(1)}/audio", tok)[0], 403)
        rid = self.cat.get_by_name(asr_name(1))["id"]
        self.assertEqual(self.phone("DELETE", f"/v1/phone/recordings/{rid}")[0], 200)
        self.assertEqual(self.phone("GET", f"{base}{asr_name(1)}/audio")[0], 410)

    def test_range_and_etag(self):
        self.upload(asr_name(1), make_asr(10, 1))
        rid = self.cat.get_by_name(asr_name(1))["id"]
        path = f"/v1/phone/recordings/{rid}/audio"
        _, h, full = self.phone("GET", path)
        total = len(full)
        self.assertEqual(h["etag"], f'"{sha(make_asr(10, 1))}-caf1"')
        st, h, part = self.phone("GET", path, headers={"Range": "bytes=0-1"})
        self.assertEqual((st, part, h["content-range"]), (206, full[:2], f"bytes 0-1/{total}"))
        st, h, part = self.phone("GET", path, headers={"Range": "bytes=10-"})
        self.assertEqual((st, part, h["content-length"]), (206, full[10:], str(total - 10)))
        st, h, part = self.phone("GET", path, headers={"Range": "bytes=-5"})
        self.assertEqual((st, part), (206, full[-5:]))
        st, h, part = self.phone("GET", path, headers={"Range": f"bytes=5-{total + 100}"})
        self.assertEqual((st, part, h["content-range"]), (206, full[5:], f"bytes 5-{total - 1}/{total}"))
        st, h, _ = self.phone("GET", path, headers={"Range": f"bytes={total}-"})
        self.assertEqual((st, h["content-range"]), (416, f"bytes */{total}"))
        st, _, part = self.phone("GET", path, headers={"Range": "bytes=0-1,5-6"})
        self.assertEqual((st, part), (200, full))
        st, _, part = self.phone("GET", path, headers={"If-None-Match": f'"{sha(make_asr(10, 1))}-caf1"'})
        self.assertEqual(st, 304)
        st, _, part = self.phone("HEAD", path)
        self.assertEqual((st, part), (200, b""))

    def test_ogg_variant_and_bad_format(self):
        self.upload(asr_name(1), make_asr(10, 2))
        rid = self.cat.get_by_name(asr_name(1))["id"]
        st, h, body = self.phone("GET", f"/v1/phone/recordings/{rid}/audio?format=ogg")
        self.assertEqual((st, h["content-type"], body[:4]), (200, "audio/ogg", b"OggS"))
        self.assertEqual(self.phone("GET", f"/v1/phone/recordings/{rid}/audio?format=x")[0], 400)

    def test_list_newest_first_paginated_with_fields(self):
        _, ctok = self.add_consumer()
        for i in (1, 2, 3):
            self.upload(asr_name(i), make_asr(50, i))
        self.assertEqual(self.put_call(asr_name(4)), 201)
        st, h, r = self.phone("GET", "/v1/phone/recordings?limit=3")
        self.assertEqual(st, 200)
        self.assertEqual(self.ids(r), [asr_name(4), asr_name(3), asr_name(2)])
        self.assertTrue(r["has_more"])
        _, _, r2 = self.phone("GET", "/v1/phone/recordings?limit=3&cursor=" + r["next_cursor"])
        self.assertEqual(self.ids(r2), [asr_name(1)])
        self.assertEqual((r2["has_more"], r2["next_cursor"]), (False, None))
        it = r["items"][0]
        self.assertEqual(it["call"], CallMeta.CALL)
        it3 = r["items"][1]
        self.assertEqual((it3["size"], it3["duration_sec"], it3["audio_ready"]), (4000, 1.0, True))
        self.assertEqual(it3["recorded_at_local"], "2026-12-01T10:00:03")
        self.assertEqual(it3["consumers"], {"downloaded": 0, "processed": 0})
        self.assertIsNone(it3["call"])
        for bad in ("limit=0", "limit=201", "cursor=%%%", "cursor=" + base64.urlsafe_b64encode(b"x").decode()):
            self.assertEqual(self.phone("GET", "/v1/phone/recordings?" + bad)[0], 400, bad)

    def put_call(self, name):
        body = make_asr(5, 7)
        return self.req("PUT", f"/v1/recordings/{name}?size={len(body)}", UPLOAD_TOKEN, body,
                        {"Content-Length": str(len(body)),
                         "X-OpenCardMic-Call": json.dumps(CallMeta.CALL)})[0]

    def test_consumer_summary_in_phone_list(self):
        _, tok = self.add_consumer()
        self.upload(asr_name(1), make_asr(5, 1))
        row = self.cat.list_ready(0, 1)[0]
        body = json.dumps({"state": "processed", "asr_sha256": row["asr_sha256"],
                           "ogg_sha256": row["ogg_sha256"]})
        self.assertEqual(self.req("PUT", f"/v1/recordings/{row['id']}/ack", tok, body)[0], 200)
        r = self.phone("GET", "/v1/phone/recordings")[2]
        self.assertEqual(r["items"][0]["consumers"], {"downloaded": 1, "processed": 1})

    def test_auth_scoping(self):
        _, ctok = self.add_consumer()
        self.upload(asr_name(1), make_asr(5, 1))
        rid = self.cat.get_by_name(asr_name(1))["id"]
        for method, path in (("GET", "/v1/phone/recordings"), ("GET", f"/v1/phone/recordings/{rid}/audio"),
                             ("DELETE", f"/v1/phone/recordings/{rid}")):
            self.assertEqual(self.phone(method, path, ctok)[0], 403, path)
            self.assertEqual(self.phone(method, path, None)[0], 401, path)
            self.assertEqual(self.phone(method, path, "bad")[0], 401, path)
        self.assertEqual(self.req("GET", "/v1/recordings", UPLOAD_TOKEN)[0], 403)
        self.assertEqual(self.phone("GET", f"/v1/phone/recordings/{rid}")[0], 405)
        self.assertEqual(self.phone("GET", "/v1/phone/recordings/nope/audio")[0], 405)

    def test_delete_tombstone_and_consumer_visibility(self):
        _, ctok = self.add_consumer()
        body = make_asr(5, 1)
        self.upload(asr_name(1), body)
        self.upload(asr_name(2), make_asr(5, 2))
        items = self.list(ctok)[2]["items"]
        rid, row = items[0]["id"], self.cat.list_ready(0, 1)[0]
        st, _, r = self.phone("DELETE", f"/v1/phone/recordings/{rid}")
        self.assertEqual((st, r["status"]), (200, "deleted"))
        self.assertEqual(self.phone("DELETE", f"/v1/phone/recordings/{rid}")[0], 200)
        self.assertEqual(self.phone("DELETE", "/v1/phone/recordings/" + "0" * 8 + "-0000-0000-0000-" + "0" * 12)[0], 404)
        left = sorted(os.listdir(self.dir))
        self.assertNotIn(asr_name(1), left)
        self.assertFalse([n for n in left if n.startswith(asr_name(1)[:-4])])
        self.assertEqual([i["name"] for i in self.list(ctok)[2]["items"]], [asr_name(2)])
        self.assertEqual(self.ids(self.phone("GET", "/v1/phone/recordings")[2]), [asr_name(2)])
        for fmt in ("asr", "ogg"):
            self.assertEqual(self.req("GET", f"/v1/recordings/{rid}/files/{fmt}", ctok)[0], 410)
        ack = json.dumps({"state": "downloaded", "asr_sha256": row["asr_sha256"],
                          "ogg_sha256": row["ogg_sha256"]})
        self.assertEqual(self.req("PUT", f"/v1/recordings/{rid}/ack", ctok, ack)[0], 410)
        self.assertEqual(self.phone("GET", f"/v1/phone/recordings/{rid}/audio")[0], 410)
        self.assertEqual(self.req("GET", f"/v1/recordings/{asr_name(1)}/status", UPLOAD_TOKEN)[0], 404)

    def test_reupload_after_delete_same_content_is_not_readded(self):
        _, ctok = self.add_consumer()
        body = make_asr(5, 1)
        self.upload(asr_name(1), body)
        rid = self.cat.get_by_name(asr_name(1))["id"]
        self.phone("DELETE", f"/v1/phone/recordings/{rid}")
        st, _, r = self.upload(asr_name(1), body)
        self.assertEqual((st, r), (200, {"status": "exists"}))
        self.assertEqual(os.listdir(self.dir), [server.STATE_DIR])
        self.assertEqual(self.list(ctok)[2]["items"], [])
        self.assertEqual(self.phone("GET", "/v1/phone/recordings")[2]["items"], [])

    def test_reupload_after_delete_different_content_is_a_new_recording(self):
        _, ctok = self.add_consumer()
        self.upload(asr_name(1), make_asr(5, 1))
        rid = self.cat.get_by_name(asr_name(1))["id"]
        self.phone("DELETE", f"/v1/phone/recordings/{rid}")
        st, _, r = self.upload(asr_name(1), make_asr(6, 2))
        self.assertEqual(st, 201)
        items = self.list(ctok)[2]["items"]
        self.assertEqual(len(items), 1)
        self.assertNotEqual(items[0]["id"], rid)
        self.assertEqual(self.req("GET", f"/v1/recordings/{rid}/files/asr", ctok)[0], 404)

    def test_tombstone_survives_restart_and_reconcile(self):
        _, ctok = self.add_consumer()
        self.upload(asr_name(1), make_asr(5, 1))
        rid = self.cat.get_by_name(asr_name(1))["id"]
        self.phone("DELETE", f"/v1/phone/recordings/{rid}")
        self.stop()
        self.start()
        server.reconcile()
        self.assertEqual(self.list(ctok)[2]["items"], [])
        self.assertEqual(self.req("GET", f"/v1/recordings/{rid}/files/ogg", ctok)[0], 410)

    def test_migration_adds_deleted_at(self):
        self.upload(asr_name(1), make_asr(5, 1))
        self.stop()
        import sqlite3
        path = os.path.join(self.dir, catalog_mod.STATE_DIR, catalog_mod.DB_NAME)
        db = sqlite3.connect(path)
        db.execute("ALTER TABLE recordings DROP COLUMN deleted_at")
        db.commit()
        db.close()
        self.start()
        self.assertIsNone(self.cat.get_by_name(asr_name(1))["deleted_at"])


class ConsumerCli(Base):
    def test_add_rotate_revoke_list(self):
        cid, tok = self.add_consumer("A")
        self.assertEqual(self.list(tok)[0], 200)

        self.assertEqual(self.upload(asr_name(1), make_asr())[0], 201)
        row = self.cat.list_ready(0, 1)[0]
        ack = json.dumps({"state": "downloaded", "asr_sha256": row["asr_sha256"],
                          "ogg_sha256": row["ogg_sha256"]})
        st, _, a1 = self.req("PUT", f"/v1/recordings/{row['id']}/ack", tok, ack)
        self.assertEqual(st, 200)
        _, _, lst = self.list(tok)
        cursor = lst["next_cursor"]

        out = io.StringIO()
        self.assertEqual(server.consumer_cli(self.cat, ["rotate", cid], out), 0)
        new = out.getvalue().split("token: ")[1].split()[0]
        self.assertNotEqual(new, tok)
        self.assertEqual(self.list(tok)[0], 401)
        self.assertEqual(self.list(new, "after=" + cursor)[0], 200)
        st, _, a2 = self.req("PUT", f"/v1/recordings/{row['id']}/ack", new, ack)
        self.assertEqual(a2["acked_at"], a1["acked_at"])
        self.assertEqual(a2["consumer_id"], cid)

        out = io.StringIO()
        server.consumer_cli(self.cat, ["list"], out)
        self.assertIn(cid, out.getvalue())
        self.assertIn("active", out.getvalue())
        self.assertNotIn(new, out.getvalue())

        out = io.StringIO()
        self.assertEqual(server.consumer_cli(self.cat, ["revoke", cid], out), 0)
        self.assertEqual(self.list(new)[0], 401)
        out = io.StringIO()
        server.consumer_cli(self.cat, ["list"], out)
        self.assertIn("revoked", out.getvalue())
        self.assertEqual(server.consumer_cli(self.cat, ["rotate", cid], io.StringIO()), 1)
        self.assertEqual(server.consumer_cli(self.cat, ["revoke", "nope"], io.StringIO()), 1)
        self.assertEqual(server.consumer_cli(self.cat, ["bogus"], io.StringIO()), 2)

        self.cat._db.execute("PRAGMA wal_checkpoint(FULL)")
        blob = b""
        for suffix in ("", "-wal"):
            p = self.cat.path + suffix
            if os.path.exists(p):
                with open(p, "rb") as f:
                    blob += f.read()
        for t in (tok, new):
            self.assertNotIn(t.encode(), blob)
        self.assertIn(catalog_mod.hash_token(new).encode(), blob)


class FirmwareStore(Base):
    """Synthetic firmware files only."""

    def blob(self, n, seed):
        return bytes((seed + i * 7) % 256 for i in range(n))

    def add(self, rid="rel-1", version="2.5.0", minimum="2.5.0", prefixes=("TST1",), parts=None):
        d = os.path.join(self.dir, "src")
        os.makedirs(d, exist_ok=True)
        specs = []
        for target, data in (parts or {"main": self.blob(3000, 1)}).items():
            path = os.path.join(d, rid + target)
            with open(path, "wb") as f:
                f.write(data)
            specs.append((target, path))
        return server.firmware_mod.add_release(self.dir, rid, "TESTM", list(prefixes), version, minimum, specs)

    def latest(self, serial, version, token=UPLOAD_TOKEN):
        return self.req("GET", f"/v1/phone/firmware/latest?serial={serial}&version={version}", token)

    def test_add_computes_hashes_and_lists(self):
        data = self.blob(3000, 1)
        m = self.add()
        part = m["parts"][0]
        self.assertEqual((part["target"], part["size"], part["sha256"], part["md5"]),
                         ("main", 3000, sha(data), hashlib.md5(data).hexdigest()))
        out, err = io.StringIO(), io.StringIO()
        self.assertEqual(server.firmware_mod.firmware_cli(self.dir, ["list"], {}, out, err), 0)
        self.assertIn("rel-1", out.getvalue())
        self.assertEqual(server.firmware_mod.firmware_cli(self.dir, ["remove", "rel-1"], {}, out, err), 0)
        self.assertEqual(server.firmware_mod.list_releases(self.dir), [])
        self.assertEqual(server.firmware_mod.firmware_cli(self.dir, ["remove", "rel-1"], {}, out, err), 1)

    def test_add_rejects_bad_input_and_duplicates(self):
        self.add()
        with self.assertRaises(server.firmware_mod.FirmwareError):
            self.add()  # same id
        for kw in ({"rid": "../x"}, {"version": "abc"}, {"minimum": "9.0.0"}, {"prefixes": ()}):
            with self.assertRaises(server.firmware_mod.FirmwareError):
                self.add(**{"rid": "rel-2", **kw})
        with self.assertRaises(server.firmware_mod.FirmwareError):
            self.add(rid="rel-3", parts={"bogus": b"x"})
        self.assertEqual([m["id"] for m in server.firmware_mod.list_releases(self.dir)], ["rel-1"])
        leftovers = [n for n in os.listdir(server.firmware_mod.root(self.dir)) if n.startswith(".")]
        self.assertEqual(leftovers, [])

    def test_latest_status(self):
        self.add("a", version="2.5.0", minimum="2.0.0")
        self.add("b", version="2.6.1", minimum="2.6.0")
        st, _, r = self.latest("TST1234", "2.6.1")
        self.assertEqual((st, r["status"], r["release"]["id"]), (200, "upToDate", "b"))
        st, _, r = self.latest("tst1234", "9.0.0")
        self.assertEqual(r["status"], "upToDate")
        st, _, r = self.latest("TST1234", "v2.5.9")
        self.assertEqual((r["status"], r["release"]["id"]), ("required", "b"))
        self.add("c", version="2.7.0", minimum="2.0.0")
        st, _, r = self.latest("TST1234", "2.6.1")
        self.assertEqual((r["status"], r["release"]["id"]), ("available", "c"))
        st, _, r = self.latest("OTHER99", "1.0.0")
        self.assertEqual((st, r), (200, {"release": None, "status": "upToDate"}))

    def test_latest_validation_and_auth(self):
        self.assertEqual(self.latest("", "1.0.0")[0], 400)
        self.assertEqual(self.latest("TST1", "x")[0], 400)
        self.assertEqual(self.req("GET", "/v1/phone/firmware/latest?serial=TST1")[0], 401)
        _, ctok = self.add_consumer()
        self.assertEqual(self.latest("TST1", "1.0.0", ctok)[0], 403)

    def test_part_download_range_etag_and_auth(self):
        data = self.blob(5000, 3)
        self.add("rel-9", parts={"main": data, "wifi": self.blob(100, 4)})
        path = "/v1/phone/firmware/rel-9/main"
        st, h, body = self.req("GET", path, UPLOAD_TOKEN)
        self.assertEqual((st, body, h["content-length"], h["etag"]), (200, data, "5000", f'"sha256:{sha(data)}"'))
        st, h, body = self.req("GET", path, UPLOAD_TOKEN, headers={"Range": "bytes=4000-"})
        self.assertEqual((st, body, h["content-range"]), (206, data[4000:], "bytes 4000-4999/5000"))
        st, h, _ = self.req("GET", path, UPLOAD_TOKEN, headers={"Range": "bytes=5000-"})
        self.assertEqual((st, h["content-range"]), (416, "bytes */5000"))
        st, _, _ = self.req("GET", path, UPLOAD_TOKEN, headers={"If-None-Match": f'"sha256:{sha(data)}"'})
        self.assertEqual(st, 304)
        st, _, body = self.req("HEAD", path, UPLOAD_TOKEN)
        self.assertEqual((st, body), (200, b""))
        self.assertEqual(self.req("GET", path)[0], 401)
        _, ctok = self.add_consumer()
        self.assertEqual(self.req("GET", path, ctok)[0], 403)

    def test_part_download_unknown_is_404(self):
        self.add("rel-9")
        for p in ("/v1/phone/firmware/nope/main", "/v1/phone/firmware/rel-9/mcu"):
            self.assertEqual(self.req("GET", p, UPLOAD_TOKEN)[0], 404, p)

    def test_tampered_part_size_is_not_served(self):
        self.add("rel-9")
        with open(os.path.join(server.firmware_mod.root(self.dir), "rel-9", "main.bin"), "ab") as f:
            f.write(b"x")
        self.assertEqual(self.req("GET", "/v1/phone/firmware/rel-9/main", UPLOAD_TOKEN)[0], 404)

    def test_cli_add_through_main(self):
        import subprocess
        src = os.path.join(self.dir, "m.bin")
        with open(src, "wb") as f:
            f.write(self.blob(64, 9))
        r = subprocess.run([sys.executable, os.path.join(os.path.dirname(server.__file__), "server.py"),
                            "firmware", "add", "--dir", self.dir, "--id", "cli-1", "--model", "TESTM",
                            "--serial-prefix", "AA", "--serial-prefix", "BB", "--version", "1.2.3",
                            "--min-supported", "1.2.3", "--part", f"main={src}"],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        m = server.firmware_mod.get_release(self.dir, "cli-1")
        self.assertEqual(m["serialPrefixes"], ["AA", "BB"])
        r = subprocess.run([sys.executable, os.path.join(os.path.dirname(server.__file__), "server.py"),
                            "firmware", "add", "--dir", self.dir], capture_output=True, text=True)
        self.assertEqual(r.returncode, 1)


class Listing(Base):
    def test_pagination_with_concurrent_uploads(self):
        _, tok = self.add_consumer()
        total = 24
        errors = []

        def uploader(rng):
            for i in rng:
                try:
                    st = self.upload(asr_name(i), make_asr(5, i))[0]
                    if st != 201:
                        errors.append((i, st))
                except Exception as e:  # pragma: no cover
                    errors.append((i, e))

        threads = [threading.Thread(target=uploader, args=(range(k, total, 4),)) for k in range(4)]
        for t in threads:
            t.start()
        seen, cursor = [], None
        deadline = time.monotonic() + 30
        while len(seen) < total and time.monotonic() < deadline:
            q = "limit=3&wait=1" + (f"&after={cursor}" if cursor else "")
            st, _, r = self.list(tok, q)
            self.assertEqual(st, 200)
            seen.extend(it["seq"] for it in r["items"])
            cursor = r["next_cursor"]
        for t in threads:
            t.join()
        self.assertEqual(errors, [])
        self.assertEqual(seen, list(range(1, total + 1)))

    def test_item_shape(self):
        _, tok = self.add_consumer()
        body = make_asr(7)
        self.upload("20261201_101500.asr", body)
        st, _, r = self.list(tok)
        it = r["items"][0]
        self.assertEqual(r["server_id"], self.cat.server_id)
        self.assertEqual(it["name"], "20261201_101500.asr")
        self.assertEqual(it["stem"], "20261201_101500")
        self.assertEqual(it["recorded_at_local"], "2026-12-01T10:15:00")
        self.assertEqual(it["files"]["asr"], {"size": len(body), "sha256": sha(body)})
        self.assertRegex(it["ready_at"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
        self.assertFalse(r["has_more"])
        with open(os.path.join(self.dir, "20261201_101500.ogg"), "rb") as f:
            ogg = f.read()
        self.assertEqual(it["files"]["ogg"], {"size": len(ogg), "sha256": sha(ogg)})

    def test_late_conversion_gets_later_seq(self):
        _, tok = self.add_consumer()
        real = server.convert_file_to_ogg

        def flaky(src, dst):
            if src.endswith(asr_name(1)):
                raise RuntimeError("boom")
            return real(src, dst)

        server.convert_file_to_ogg = flaky
        try:
            st, _, r = self.upload(asr_name(1), make_asr(5, 1))
            self.assertEqual((st, r), (201, {"status": "stored", "ogg": False}))
            self.upload(asr_name(2), make_asr(5, 2))
            self.upload(asr_name(3), make_asr(5, 3))
        finally:
            server.convert_file_to_ogg = real
        _, _, r = self.list(tok)
        self.assertEqual([i["name"] for i in r["items"]], [asr_name(2), asr_name(3)])
        cursor = r["next_cursor"]
        self.assertEqual(server.reconcile(), 1)  # repair pass publishes it
        _, _, r = self.list(tok, "after=" + cursor)
        self.assertEqual([(i["name"], i["seq"]) for i in r["items"]], [(asr_name(1), 3)])
        self.assertEqual(server.reconcile(), 0)

    def test_crash_between_rename_and_commit(self):
        _, tok = self.add_consumer()
        body = make_asr(5, 9)
        with open(os.path.join(self.dir, asr_name(5)), "wb") as f:
            f.write(body)
        body2 = make_asr(5, 8)
        with open(os.path.join(self.dir, asr_name(6)), "wb") as f:
            f.write(body2)
        with open(os.path.join(self.dir, asr_name(6)[:-4] + ".ogg"), "wb") as f:
            f.write(server.raw_to_ogg(body2)[0])
        with open(os.path.join(self.dir, asr_name(7) + ".upload-abc.part"), "wb") as f:
            f.write(b"x" * 80)
        self.assertEqual(self.list(tok)[2]["items"], [])
        server.reconcile()
        _, _, r = self.list(tok)
        self.assertEqual([i["name"] for i in r["items"]], [asr_name(5), asr_name(6)])
        self.assertEqual(r["items"][0]["files"]["asr"]["sha256"], sha(body))
        self.assertTrue(os.path.exists(os.path.join(self.dir, asr_name(5)[:-4] + ".ogg")))

    def test_bootstrap_prefilled_dir(self):
        self.stop()
        bodies = {}
        for i in (3, 1, 2, 5, 4):
            bodies[i] = make_asr(8, i)
            with open(os.path.join(self.dir, asr_name(i)), "wb") as f:
                f.write(bodies[i])
            if i != 4:
                with open(os.path.join(self.dir, asr_name(i)[:-4] + ".ogg"), "wb") as f:
                    f.write(server.raw_to_ogg(bodies[i])[0])
        with open(os.path.join(self.dir, "20261201_999999.ogg.part"), "wb") as f:
            f.write(b"junk")
        os.mkdir(os.path.join(self.dir, "20261201_888888.asr"))
        self.start()
        _, tok = self.add_consumer()
        stop = server.start_maintenance(interval=3600)
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline and len(self.cat.list_ready(0, 10)) < 5:
            time.sleep(0.05)
        stop.set()
        _, _, r = self.list(tok)
        self.assertEqual([i["name"] for i in r["items"]], [asr_name(i) for i in range(1, 6)])
        self.assertEqual([i["seq"] for i in r["items"]], [1, 2, 3, 4, 5])
        for it in r["items"]:
            n = int(it["name"][-8:-4]) % 60
            with open(os.path.join(self.dir, it["stem"] + ".ogg"), "rb") as f:
                ogg = f.read()
            self.assertEqual(it["files"]["ogg"]["sha256"], sha(ogg))
            self.assertEqual(it["files"]["asr"]["sha256"], sha(bodies[n]))

    def test_cursor_and_param_validation(self):
        _, tok = self.add_consumer()
        self.upload(asr_name(1), make_asr())
        enc = lambda s: base64.urlsafe_b64encode(s.encode()).decode().rstrip("=")
        other = enc("00000000-0000-0000-0000-000000000000:0")
        st, _, r = self.list(tok, "after=" + other)
        self.assertEqual((st, r), (409, {"error": "cursor_reset_required"}))
        beyond = catalog_mod.encode_cursor(self.cat.server_id, 99)
        self.assertEqual(self.list(tok, "after=" + beyond)[0], 409)
        self.assertEqual(self.list(tok, "after=!!!")[0], 400)
        for q in ("limit=0", "limit=501", "limit=x", "wait=31", "wait=-1"):
            st, _, r = self.list(tok, q)
            self.assertEqual((st, r), (400, {"error": "bad_request"}), q)
        self.assertEqual(self.list(tok, "limit=500&wait=0")[0], 200)
        _, _, r = self.list(tok, "limit=1")
        self.assertEqual(self.list(tok, "after=" + r["next_cursor"])[2]["items"], [])


class Download(Base):
    def test_download_and_symlink(self):
        _, tok = self.add_consumer()
        body = make_asr(3000)
        self.upload(asr_name(1), body)
        _, _, r = self.list(tok)
        it = r["items"][0]
        for fmt, ctype in (("asr", "application/octet-stream"), ("ogg", "audio/ogg")):
            st, h, data = self.req("GET", f"/v1/recordings/{it['id']}/files/{fmt}", tok,
                                   headers={"Range": "bytes=0-9"})
            self.assertEqual(st, 200)
            self.assertEqual(h["content-type"], ctype)
            self.assertEqual(int(h["content-length"]), it["files"][fmt]["size"])
            self.assertEqual(len(data), it["files"][fmt]["size"])
            self.assertEqual(sha(data), it["files"][fmt]["sha256"])
            self.assertEqual(h["etag"], f'"{it["files"][fmt]["sha256"]}"')
        self.assertEqual(data[:4], b"OggS")
        self.assertEqual(self.req("GET", f"/v1/recordings/{it['id']}/files/txt", tok)[0], 404)
        self.assertEqual(self.req("GET", "/v1/recordings/" + "0" * 36 + "/files/asr", tok)[0], 404)

        ogg = os.path.join(self.dir, it["stem"] + ".ogg")
        target = os.path.join(self.dir, "elsewhere")
        os.rename(ogg, target)
        os.symlink(target, ogg)
        self.assertEqual(self.req("GET", f"/v1/recordings/{it['id']}/files/ogg", tok)[0], 404)


class LongPoll(Base):
    def test_timeout_returns_empty_unchanged_cursor(self):
        _, tok = self.add_consumer()
        _, _, r0 = self.list(tok)
        t = time.monotonic()
        st, _, r = self.list(tok, "after=" + r0["next_cursor"] + "&wait=1")
        self.assertEqual(st, 200)
        self.assertGreaterEqual(time.monotonic() - t, 0.9)
        self.assertEqual(r["items"], [])
        self.assertEqual(r["next_cursor"], r0["next_cursor"])
        self.assertFalse(r["has_more"])

    def test_wake_on_upload(self):
        _, tok = self.add_consumer()
        _, _, r0 = self.list(tok)
        threading.Timer(0.4, lambda: self.upload(asr_name(1), make_asr())).start()
        t = time.monotonic()
        st, _, r = self.list(tok, "after=" + r0["next_cursor"] + "&wait=10")
        self.assertEqual(st, 200)
        self.assertLess(time.monotonic() - t, 5)
        self.assertEqual([i["name"] for i in r["items"]], [asr_name(1)])

    def test_waiter_caps(self):
        _, tok = self.add_consumer()
        _, tok2 = self.add_consumer("second")
        server.Config.max_waiters_per_consumer = 2
        server.Config.max_waiters_global = 3
        results = []

        def hold(token):
            results.append(self.list(token, "wait=3")[0])

        ts = [threading.Thread(target=hold, args=(tok,)) for _ in range(2)]
        for t in ts:
            t.start()
        time.sleep(0.5)
        st, h, r = self.list(tok, "wait=3")
        self.assertEqual((st, r, h["retry-after"]), (429, {"error": "too_many_waiters"}, "5"))
        t3 = threading.Thread(target=hold, args=(tok2,))
        t3.start()
        time.sleep(0.3)
        st, _, _ = self.list(tok2, "wait=3")
        self.assertEqual(st, 429)
        for t in ts + [t3]:
            t.join()
        self.assertEqual(results, [200, 200, 200])
        self.assertEqual(server._waiters["total"], 0)

    def test_revoked_while_waiting(self):
        cid, tok = self.add_consumer()
        _, _, r0 = self.list(tok)
        res = []
        t = threading.Thread(target=lambda: res.append(
            self.list(tok, "after=" + r0["next_cursor"] + "&wait=20")))
        t0 = time.monotonic()
        t.start()
        time.sleep(0.5)
        self.cat.revoke_consumer(cid)
        t.join(10)
        self.assertLess(time.monotonic() - t0, 8)
        self.assertEqual(res[0][0], 401)

    def test_revoked_before_items_returned(self):
        cid, tok = self.add_consumer()
        self.upload(asr_name(1), make_asr())
        self.cat.revoke_consumer(cid)
        self.assertEqual(self.list(tok)[0], 401)


class Acks(Base):
    def test_ack_rules(self):
        cid, tok = self.add_consumer()
        self.upload(asr_name(1), make_asr())
        row = self.cat.list_ready(0, 1)[0]
        path = f"/v1/recordings/{row['id']}/ack"
        good = {"asr_sha256": row["asr_sha256"], "ogg_sha256": row["ogg_sha256"]}

        def ack(state, **over):
            return self.req("PUT", path, tok, json.dumps({"state": state, **good, **over}))

        st, _, r = ack("downloaded", ogg_sha256="0" * 64)
        self.assertEqual((st, r), (409, {"error": "digest_mismatch"}))
        st, _, r = ack("downloaded", asr_sha256="0" * 64)
        self.assertEqual(st, 409)
        self.assertEqual(ack("weird")[0], 400)
        self.assertEqual(ack("downloaded", asr_sha256="xyz")[0], 400)
        self.assertEqual(self.req("PUT", path, tok, "not json")[0], 400)

        st, _, d1 = ack("downloaded")
        self.assertEqual((st, d1["state"], d1["consumer_id"], d1["recording_id"]),
                         (200, "downloaded", cid, row["id"]))
        self.assertTrue(d1["ok"])
        time.sleep(1.1)
        _, _, d2 = ack("downloaded")
        self.assertEqual(d2, d1)
        st, _, p = ack("processed")
        self.assertEqual((st, p["state"]), (200, "processed"))
        self.assertGreater(p["acked_at"], d1["acked_at"])
        st, _, back = ack("downloaded")
        self.assertEqual((st, back["state"], back["acked_at"]), (200, "processed", p["acked_at"]))
        _, _, again = ack("processed")
        self.assertEqual(again["acked_at"], p["acked_at"])
        st, _, _ = self.req("PUT", f"/v1/recordings/{'0' * 8}-0000-0000-0000-{'0' * 12}/ack", tok,
                            json.dumps({"state": "downloaded", **good}))
        self.assertEqual(st, 404)
        self.assertTrue(os.path.exists(os.path.join(self.dir, asr_name(1))))
        self.assertTrue(os.path.exists(os.path.join(self.dir, asr_name(1)[:-4] + ".ogg")))

    def test_ack_is_per_consumer(self):
        _, t1 = self.add_consumer("one")
        c2, t2 = self.add_consumer("two")
        self.upload(asr_name(1), make_asr())
        row = self.cat.list_ready(0, 1)[0]
        body = json.dumps({"state": "processed", "asr_sha256": row["asr_sha256"],
                           "ogg_sha256": row["ogg_sha256"]})
        path = f"/v1/recordings/{row['id']}/ack"
        self.req("PUT", path, t1, body)
        body2 = body.replace("processed", "downloaded")
        _, _, r = self.req("PUT", path, t2, body2)
        self.assertEqual((r["consumer_id"], r["state"]), (c2, "downloaded"))


class Restart(Base):
    def test_restart_preserves_everything(self):
        cid, tok = self.add_consumer()
        sid = self.cat.server_id
        self.upload(asr_name(1), make_asr(4, 1))
        _, _, r = self.list(tok)
        cursor, rid = r["next_cursor"], r["items"][0]["id"]
        self.stop()
        self.start()
        self.assertEqual(self.cat.server_id, sid)
        st, _, r2 = self.list(tok)
        self.assertEqual(st, 200)
        self.assertEqual((r2["items"][0]["id"], r2["next_cursor"]), (rid, cursor))
        self.assertEqual(self.list(tok, "after=" + cursor)[2]["items"], [])
        self.assertEqual(self.req("GET", "/v1/health", UPLOAD_TOKEN)[0], 200)
        self.upload(asr_name(2), make_asr(4, 2))
        _, _, r3 = self.list(tok, "after=" + cursor)
        self.assertEqual([i["seq"] for i in r3["items"]], [2])
        self.assertEqual(server.reconcile(), 0)


if __name__ == "__main__":
    unittest.main()


class Gate:
    """Replaces convert_file_to_ogg: blocks (or fails) until released."""

    def __init__(self, fail=False):
        self.real = server.convert_file_to_ogg
        self.release = threading.Event()
        self.entered = threading.Event()
        self.fail = fail

    def __call__(self, src, dst):
        self.entered.set()
        self.release.wait(30)
        if self.fail:
            raise RuntimeError("conversion failed")
        return self.real(src, dst)

    def __enter__(self):
        server.convert_file_to_ogg = self
        return self

    def __exit__(self, *a):
        self.release.set()
        server.convert_file_to_ogg = self.real


class AsyncConversion(Base):
    def test_raw_acked_before_slow_conversion_then_published_with_later_seq(self):
        _, tok = self.add_consumer()
        with Gate() as gate:
            t = time.monotonic()
            st, _, r = self.upload(asr_name(1), make_asr(5, 1), wait=False)
            self.assertEqual((st, r), (201, {"status": "stored", "ogg": False}))
            self.assertLess(time.monotonic() - t, 5)
            self.assertTrue(gate.entered.wait(10))
            # raw is durable and catalogued as stored/not-ready; consumers do not see it
            self.assertTrue(os.path.exists(os.path.join(self.dir, asr_name(1))))
            row = self.cat.get_by_name(asr_name(1))
            self.assertIsNone(row["seq"])
            self.assertEqual(row["asr_sha256"], sha(make_asr(5, 1)))
            self.assertEqual(self.list(tok)[2]["items"], [])
            # a different recording is acknowledged while the first conversion is stuck
            st, _, r = self.upload(asr_name(2), make_asr(5, 2), wait=False)
            self.assertEqual(st, 201)
            self.assertEqual(self.list(tok)[2]["items"], [])
            gate.release.set()
            self.assertTrue(server.wait_idle(30))
        _, _, r = self.list(tok)
        self.assertEqual([(i["name"], i["seq"]) for i in r["items"]],
                         [(asr_name(1), 1), (asr_name(2), 2)])

    def test_failed_conversion_stays_hidden_then_later_seq(self):
        _, tok = self.add_consumer()
        with Gate(fail=True) as gate:
            gate.release.set()
            self.assertEqual(self.upload(asr_name(1), make_asr(5, 1))[0], 201)
        self.assertEqual(self.upload(asr_name(2), make_asr(5, 2))[0], 201)
        _, _, r = self.list(tok)
        self.assertEqual([i["name"] for i in r["items"]], [asr_name(2)])
        self.assertEqual(self.cat.get_by_name(asr_name(1))["conv_state"], "failed")
        self.assertEqual(server.reconcile(), 1)
        _, _, r = self.list(tok)
        self.assertEqual([(i["name"], i["seq"]) for i in r["items"]],
                         [(asr_name(2), 1), (asr_name(1), 2)])

    def test_duplicate_put_while_conversion_pending(self):
        body = make_asr(5, 1)
        with Gate() as gate:
            self.assertEqual(self.upload(asr_name(1), body, wait=False)[0], 201)
            self.assertTrue(gate.entered.wait(10))
            t = time.monotonic()
            st, _, r = self.upload(asr_name(1), body, wait=False)
            self.assertEqual((st, r), (200, {"status": "exists"}))
            self.assertLess(time.monotonic() - t, 5)  # does not wait for the conversion
            st, _, r = self.upload(asr_name(1), make_asr(5, 2), wait=False)
            self.assertEqual((st, r["status"]), (409, "conflict"))
            gate.release.set()
            self.assertTrue(server.wait_idle(30))
        self.assertEqual(len(self.cat.list_ready(0, 10)), 1)
        self.assertEqual(self.upload(asr_name(1), body)[0], 200)

    def test_concurrent_duplicate_puts(self):
        body = make_asr(30, 4)
        results = []

        def put():
            results.append(self.upload(asr_name(1), body, wait=False)[0])

        ts = [threading.Thread(target=put) for _ in range(6)]
        for t in ts:
            t.start()
        for t in ts:
            t.join()
        self.assertTrue(server.wait_idle(30))
        self.assertEqual(sorted(results), [200] * 5 + [201])
        rows = self.cat.list_ready(0, 10)
        self.assertEqual([r["seq"] for r in rows], [1])
        self.assertEqual(rows[0]["asr_sha256"], sha(body))

    def test_restart_between_raw_commit_and_publication(self):
        body = make_asr(6, 3)
        with Gate() as gate:
            self.assertEqual(self.upload(asr_name(1), body, wait=False)[0], 201)
            self.assertTrue(gate.entered.wait(10))
            gate.fail = True  # the "crash": conversion never completes
            gate.release.set()
            server.wait_idle(30)
        self.stop()
        self.assertFalse(os.path.exists(os.path.join(self.dir, asr_name(1)[:-4] + ".ogg")))
        self.start()
        _, tok = self.add_consumer()
        self.assertEqual(self.list(tok)[2]["items"], [])
        stop = server.start_maintenance(interval=3600)
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline and not self.cat.list_ready(0, 10):
            time.sleep(0.05)
        stop.set()
        _, _, r = self.list(tok)
        self.assertEqual([(i["name"], i["seq"]) for i in r["items"]], [(asr_name(1), 1)])
        self.assertEqual(r["items"][0]["files"]["asr"]["sha256"], sha(body))

    def test_queue_is_bounded_and_deduplicated(self):
        c = server.Converter(limit=2)
        c.stopped = False
        c.thread = object()  # no worker: inspect the queue only
        self.assertTrue(c.submit("a"))
        self.assertTrue(c.submit("a"))
        self.assertTrue(c.submit("b"))
        self.assertFalse(c.submit("c"))
        self.assertEqual(list(c.q), ["a", "b"])


class UploadLimits(Base):
    def raw_put(self, name, size, send, hold=0.0):
        s = socket.create_connection(("127.0.0.1", self.port), timeout=15)
        head = (f"PUT /v1/recordings/{name}?size={size} HTTP/1.1\r\nHost: x\r\n"
                f"Authorization: Bearer {UPLOAD_TOKEN}\r\nContent-Length: {size}\r\n\r\n")
        s.sendall(head.encode() + send)
        return s

    def parts(self):
        return [n for n in os.listdir(self.dir) if n.endswith(".part")]

    def test_interrupted_put_cleans_part(self):
        s = self.raw_put(asr_name(1), 8000, b"x" * 800)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and not self.parts():
            time.sleep(0.02)
        self.assertTrue(self.parts())
        s.close()
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and self.parts():
            time.sleep(0.05)
        self.assertEqual(self.parts(), [])
        self.assertFalse(os.path.exists(os.path.join(self.dir, asr_name(1))))
        self.assertIsNone(self.cat.get_by_name(asr_name(1)))

    def test_stalled_body_times_out_and_frees_worker(self):
        server.Config.read_timeout = 0.5
        try:
            s = self.raw_put(asr_name(1), 8000, b"x" * 800)
            t = time.monotonic()
            data = b""
            while True:  # server must give up on its own and close the connection
                chunk = s.recv(4096)
                if not chunk:
                    break
                data += chunk
            self.assertLess(time.monotonic() - t, 10)
            s.close()
        finally:
            server.Config.read_timeout = server.DEFAULT_READ_TIMEOUT
        self.assertEqual(self.parts(), [])
        self.assertFalse(os.path.exists(os.path.join(self.dir, asr_name(1))))
        # the server still serves new uploads
        self.assertEqual(self.upload(asr_name(2), make_asr(5))[0], 201)

    def test_oversize_is_413_and_limit_configurable(self):
        old = server.Config.max_body
        server.Config.max_body = 1000
        try:
            body = b"y" * 1001
            st, _, r = self.upload(asr_name(1), body, wait=False)
            self.assertEqual((st, r), (413, {"error": "too large"}))
            self.assertEqual(self.upload(asr_name(2), make_asr(5, 1))[0], 201)  # 400 B
        finally:
            server.Config.max_body = old
        self.assertEqual(old, 95 * 1024 * 1024)
