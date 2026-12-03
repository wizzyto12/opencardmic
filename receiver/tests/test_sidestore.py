import hashlib
import http.client
import io
import json
import os
import plistlib
import sys
import tempfile
import time
import unittest
import zipfile
from datetime import datetime, timezone

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

import phonelogs  # noqa: E402
import sidestore  # noqa: E402
import server  # noqa: E402
from test_receiver import Base, UPLOAD_TOKEN  # noqa: E402

PNG = b"\x89PNG\r\n\x1a\n" + b"x" * 40


def make_ipa(path, build="7", version="1.0", bundle="com.example.ocm", extra=None):
    info = {"CFBundleVersion": build, "CFBundleShortVersionString": version, "CFBundleIdentifier": bundle,
            "CFBundleName": "OpenCardMic", "MinimumOSVersion": "16.0",
            "NSMicrophoneUsageDescription": "Records calls."}
    info.update(extra or {})
    with zipfile.ZipFile(path, "w") as z:
        z.writestr("Payload/OpenCardMic.app/Info.plist", plistlib.dumps(info))
        z.writestr("Payload/OpenCardMic.app/OpenCardMic", b"\x00" * 1000)
    return path


class SideStoreUnit(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = self._tmp.name

    def tearDown(self):
        self._tmp.cleanup()

    def ipa(self, build, **kw):
        return make_ipa(os.path.join(self.dir, f"in-{build}.ipa"), build=str(build), **kw)

    def test_add_reads_the_plist_and_keeps_five(self):
        for b in range(1, 8):
            e = sidestore.add_build(self.dir, self.ipa(b), notes=f"notes {b}")
        self.assertEqual(e["version"], "1.0")
        self.assertEqual(e["bundleIdentifier"], "com.example.ocm")
        self.assertEqual(e["minOS"], "16.0")
        builds = [b["build"] for b in sidestore.load_state(self.dir)["builds"]]
        self.assertEqual(builds, ["7", "6", "5", "4", "3"])
        files = sorted(os.listdir(sidestore._builds_dir(self.dir)))
        self.assertEqual(files, [f"OpenCardMic-{b}.ipa" for b in (3, 4, 5, 6, 7)])

    def test_readding_a_build_replaces_it(self):
        sidestore.add_build(self.dir, self.ipa(4), notes="one")
        sidestore.add_build(self.dir, self.ipa(4), notes="two")
        st = sidestore.load_state(self.dir)["builds"]
        self.assertEqual(len(st), 1)
        self.assertEqual(st[0]["notes"], "two")

    def test_source_document_shape_and_ordering(self):
        sidestore.add_build(self.dir, self.ipa(5), notes="five")
        sidestore.add_build(self.dir, self.ipa(9), notes="nine")
        icon = os.path.join(self.dir, "icon.png")
        open(icon, "wb").write(PNG)
        sidestore.set_icon(self.dir, icon)
        doc = sidestore.source_document(self.dir, "https://rec.example.com/")
        secret = sidestore.get_secret(self.dir)
        self.assertGreaterEqual(len(secret), 43)
        base = f"https://rec.example.com/sidestore/{secret}"
        self.assertEqual(doc["sourceURL"], base + "/source.json")
        self.assertEqual(doc["news"], [])
        app = doc["apps"][0]
        for key in ("name", "bundleIdentifier", "developerName", "localizedDescription", "iconURL", "versions"):
            self.assertIn(key, app)
        v = app["versions"]
        self.assertEqual([x["buildVersion"] for x in v], ["9", "5"], "newest first drives 'update available'")
        self.assertEqual(v[0]["version"], "1.0")
        self.assertEqual(v[0]["downloadURL"], base + "/OpenCardMic-9.ipa")
        self.assertEqual(v[0]["minOSVersion"], "16.0")
        self.assertEqual(v[0]["date"][:4], str(datetime.now(timezone.utc).year))
        self.assertIsInstance(v[0]["size"], int)
        self.assertEqual(app["appPermissions"]["privacy"], {"NSMicrophoneUsageDescription": "Records calls."})
        json.dumps(doc)

    def test_bad_ipas_and_icons_are_refused(self):
        bad = os.path.join(self.dir, "bad.ipa")
        open(bad, "wb").write(b"not a zip")
        with self.assertRaises(sidestore.SideStoreError):
            sidestore.add_build(self.dir, bad)
        with self.assertRaises(sidestore.SideStoreError):
            sidestore.add_build(self.dir, self.ipa("1.5"))
        two = os.path.join(self.dir, "two.ipa")
        with zipfile.ZipFile(two, "w") as z:
            z.writestr("Payload/A.app/Info.plist", plistlib.dumps({"CFBundleVersion": "1"}))
            z.writestr("Payload/B.app/Info.plist", plistlib.dumps({"CFBundleVersion": "2"}))
        with self.assertRaises(sidestore.SideStoreError):
            sidestore.add_build(self.dir, two)
        notpng = os.path.join(self.dir, "x.png")
        open(notpng, "wb").write(b"GIF89a")
        with self.assertRaises(sidestore.SideStoreError):
            sidestore.set_icon(self.dir, notpng)

    def test_secret_is_stable_long_private_and_compared_in_constant_time_api(self):
        s = sidestore.get_secret(self.dir)
        self.assertEqual(s, sidestore.get_secret(self.dir))
        self.assertTrue(sidestore.SECRET_RE.match(s))
        path = os.path.join(sidestore.root(self.dir), "secret")
        self.assertEqual(oct(os.stat(path).st_mode & 0o777), "0o600")
        self.assertTrue(sidestore.secret_matches(self.dir, s))
        self.assertFalse(sidestore.secret_matches(self.dir, s[:-1] + ("A" if s[-1] != "A" else "B")))
        self.assertFalse(sidestore.secret_matches(self.dir, ""))

    def test_cli(self):
        out, err = io.StringIO(), io.StringIO()
        self.assertEqual(sidestore.app_cli(self.dir, ["add"], {"ipa": self.ipa(3)}, out, err), 0)
        self.assertIn("added build 3", out.getvalue())
        out = io.StringIO()
        self.assertEqual(sidestore.app_cli(self.dir, ["list"], {}, out, err), 0)
        self.assertIn("com.example.ocm", out.getvalue())
        out = io.StringIO()
        self.assertEqual(sidestore.app_cli(self.dir, ["secret"], {}, out, err, public_url="https://x.example/"), 0)
        self.assertTrue(out.getvalue().startswith("https://x.example/sidestore/"))
        self.assertTrue(out.getvalue().strip().endswith("/source.json"))
        self.assertEqual(sidestore.app_cli(self.dir, ["add"], {}, io.StringIO(), err), 2)
        self.assertEqual(sidestore.app_cli(self.dir, ["add"], {"ipa": "/nonexistent.ipa"}, io.StringIO(), err), 1)


class SideStoreHttp(Base):
    def setUp(self):
        super().setUp()
        server.Config.public_url = "https://rec.example.com"
        self.ipa_path = make_ipa(os.path.join(self.dir, "in.ipa"), build="12")
        sidestore.add_build(self.dir, self.ipa_path, notes="n")
        icon = os.path.join(self.dir, "icon.png")
        open(icon, "wb").write(PNG)
        sidestore.set_icon(self.dir, icon)
        self.secret = sidestore.get_secret(self.dir)

    def get(self, path, headers=None, method="GET"):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        c.request(method, path, headers=headers or {})
        r = c.getresponse()
        body = r.read()
        hdrs = dict(r.getheaders())
        c.close()
        return r.status, hdrs, body

    def test_source_and_files_without_any_token(self):
        s, h, b = self.get(f"/sidestore/{self.secret}/source.json")
        self.assertEqual(s, 200)
        self.assertEqual(h["Content-Type"], "application/json")
        doc = json.loads(b)
        self.assertEqual(doc["apps"][0]["versions"][0]["buildVersion"], "12")
        s, h, b = self.get(f"/sidestore/{self.secret}/OpenCardMic-12.ipa")
        self.assertEqual(s, 200)
        self.assertEqual(hashlib.sha256(b).hexdigest(), hashlib.sha256(open(self.ipa_path, "rb").read()).hexdigest())
        self.assertEqual(h["Content-Type"], "application/octet-stream")
        s, h, b = self.get(f"/sidestore/{self.secret}/icon.png")
        self.assertEqual((s, h["Content-Type"], b), (200, "image/png", PNG))
        s, _, b = self.get(f"/sidestore/{self.secret}/OpenCardMic-12.ipa", {"Range": "bytes=0-9"})
        self.assertEqual((s, len(b)), (206, 10))

    def test_wrong_secret_missing_file_and_odd_paths_all_look_alike(self):
        wrong = self.secret[:-1] + ("A" if self.secret[-1] != "A" else "B")
        paths = [f"/sidestore/{wrong}/source.json", f"/sidestore/{self.secret}/OpenCardMic-99.ipa",
                 f"/sidestore/{self.secret}/OpenCardMic-012x.ipa", "/sidestore/", "/sidestore", f"/sidestore/{self.secret}",
                 f"/sidestore/{self.secret}/", f"/sidestore/{self.secret}/../source.json",
                 f"/sidestore/{self.secret}/..%2fsecret", f"/sidestore/{self.secret}/%2e%2e/secret",
                 f"/sidestore/{self.secret}/state.json", f"/sidestore/{self.secret}/secret",
                 f"/sidestore/{self.secret}/builds/OpenCardMic-12.ipa", f"/sidestore/{self.secret}//source.json",
                 "/sidestore/x/source.json", f"/SIDESTORE/{self.secret}/source.json"]
        bodies = set()
        for p in paths:
            s, h, b = self.get(p)
            self.assertEqual(s, 404, p)
            self.assertNotIn("Location", h, p)
            bodies.add(b)
        self.assertEqual(len(bodies), 1, "identical 404 bodies")

    def test_no_directory_listing_and_only_get_and_head(self):
        s, _, _ = self.get("/sidestore/")
        self.assertEqual(s, 404)
        for method in ("POST", "PUT", "DELETE"):
            c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
            c.request(method, f"/sidestore/{self.secret}/source.json", body=b"x" if method != "DELETE" else None)
            r = c.getresponse()
            r.read()
            c.close()
            self.assertIn(r.status, (404, 405, 401, 403, 501), method)
        s, _, b = self.get(f"/sidestore/{self.secret}/source.json", method="HEAD")
        self.assertEqual((s, b), (405, b""), "HEAD stays unsupported, like every non-firmware route")

    def test_the_secret_never_reaches_the_log_path_helper(self):
        shown = server.shown_path(f"/sidestore/{self.secret}/source.json")
        self.assertNotIn(self.secret, shown)

    def test_existing_endpoints_are_unchanged(self):
        s, _, b = self.get("/v1/ping")
        self.assertEqual(s, 200)
        s, _, _ = self.get("/v1/health")
        self.assertEqual(s, 401)
        s, _, _ = self.get("/v1/recordings")
        self.assertEqual(s, 401)


class LogHardening(Base):
    def post(self, body, headers=None, token=UPLOAD_TOKEN):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        h = {"Content-Length": str(len(body)), "Content-Encoding": "gzip", "X-OCM-Install": "0A1B2C3D-4E5F-6789-ABCD-EF0123456789"}
        if token:
            h["Authorization"] = "Bearer " + token
        h.update(headers or {})
        c.request("POST", "/v1/phone/logs", body=body, headers=h)
        r = c.getresponse()
        data = r.read()
        c.close()
        return r.status, data

    def setUp(self):
        super().setUp()
        phonelogs._hits.clear()

    def test_limits_are_the_documented_ones(self):
        self.assertEqual(phonelogs.MAX_COMPRESSED, 1024 * 1024)
        self.assertEqual(phonelogs.MAX_TEXT, 8 * 1024 * 1024)

    def test_rate_limit_per_install(self):
        import gzip
        codes = [self.post(gzip.compress(b"x"))[0] for _ in range(phonelogs.PER_INSTALL_PER_MINUTE + 3)]
        self.assertEqual(codes[:phonelogs.PER_INSTALL_PER_MINUTE], [200] * phonelogs.PER_INSTALL_PER_MINUTE)
        self.assertEqual(set(codes[phonelogs.PER_INSTALL_PER_MINUTE:]), {429})

    def test_responses_never_contain_log_text(self):
        import gzip
        s, b = self.post(gzip.compress(b"SECRET-LOG-CONTENT"))
        self.assertEqual(s, 200)
        self.assertNotIn(b"SECRET-LOG-CONTENT", b)
        self.assertEqual(set(json.loads(b)), {"stored", "capped"})
        s, b = self.post(gzip.compress(b"x"), {"X-OCM-Install": "../../etc/passwd"})
        self.assertEqual(s, 400)
        self.assertNotIn(b"passwd", b)

    def test_path_traversal_in_install_id_writes_nothing_outside(self):
        import gzip
        for bad in ["../x" * 4, "..%2f..%2fetc", "a/../../b", "x" * 200, "id with space", "\x00nul"]:
            try:
                s, _ = self.post(gzip.compress(b"x"), {"X-OCM-Install": bad})
            except (ValueError, http.client.InvalidURL):
                continue
            self.assertIn(s, (400,), bad)
        self.assertFalse(os.path.exists(os.path.join(self.dir, "x")))
        self.assertEqual(sorted(n for n in os.listdir(self.dir) if not n.startswith(".")), [])

    def test_gzip_bomb_is_refused_without_inflating_it_all(self):
        import gzip
        bomb = gzip.compress(b"\0" * (phonelogs.MAX_TEXT + 1024 * 1024), 9)
        self.assertLess(len(bomb), phonelogs.MAX_COMPRESSED)
        s, _ = self.post(bomb)
        self.assertEqual(s, 413)


if __name__ == "__main__":
    unittest.main()


class ReviewRegressions(Base):
    """Findings of the independent review: each has a test."""

    def setUp(self):
        super().setUp()
        phonelogs._hits.clear()
        self.secret = sidestore.get_secret(self.dir)

    def post(self, body, install="0A1B2C3D-4E5F-6789-ABCD-EF0123456789", extra=None, token=UPLOAD_TOKEN):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        h = {"Content-Length": str(len(body)), "Content-Encoding": "gzip", "X-OCM-Install": install,
             "Authorization": "Bearer " + token}
        h.update(extra or {})
        c.request("POST", "/v1/phone/logs", body=body, headers=h)
        r = c.getresponse()
        data = r.read()
        c.close()
        return r.status, data

    # 2. rotating install ids cannot dodge the quotas
    def test_receiver_wide_daily_quota_survives_rotating_install_ids(self):
        import gzip
        old = (phonelogs.DAY_CAP, phonelogs.GLOBAL_DAY_CAP, phonelogs.MAX_INSTALLS)
        phonelogs.DAY_CAP, phonelogs.GLOBAL_DAY_CAP, phonelogs.MAX_INSTALLS = 4000, 6000, 10
        self.addCleanup(lambda: setattr(phonelogs, "DAY_CAP", old[0]) or setattr(phonelogs, "GLOBAL_DAY_CAP", old[1])
                        or setattr(phonelogs, "MAX_INSTALLS", old[2]))
        line = ("x" * 99 + "\n") * 40
        total = 0
        for i in range(6):
            s, body = self.post(gzip.compress(line.encode()), install=f"install-{i:04d}-aaaa")
            self.assertEqual(s, 200)
            total += json.loads(body)["stored"]
        self.assertLessEqual(total, 6000)
        days = sum(os.path.getsize(os.path.join(root, n)) for root, _, names in os.walk(phonelogs.root(self.dir)) for n in names)
        self.assertLessEqual(days, 6000)

    def test_total_quota_and_install_directory_cap(self):
        old = (phonelogs.TOTAL_CAP, phonelogs.MAX_INSTALLS)
        phonelogs.TOTAL_CAP, phonelogs.MAX_INSTALLS = 10 ** 9, 3
        self.addCleanup(lambda: setattr(phonelogs, "TOTAL_CAP", old[0]) or setattr(phonelogs, "MAX_INSTALLS", old[1]))
        for i in range(5):
            phonelogs.store(self.dir, f"install-{i:04d}-aaaa", "1", [], "x\n")
        dirs = [n for n in os.listdir(phonelogs.root(self.dir))]
        self.assertEqual(len(dirs), 3, "no directory is created beyond the cap")
        self.assertEqual(phonelogs.store(self.dir, "install-9999-aaaa", "1", [], "x\n"), (0, True))
        self.assertFalse(os.path.exists(os.path.join(phonelogs.root(self.dir), "install-9999-aaaa")))
        phonelogs.TOTAL_CAP = 100
        self.assertEqual(phonelogs.store(self.dir, "install-0000-aaaa", "1", [], "y" * 500), (0, True))

    # 3. the secret never reaches the server's own log
    def test_shown_path_never_contains_the_secret_in_any_shape(self):
        for p in [f"/sidestore/{self.secret}", f"/sidestore/{self.secret}/source.json", f"/SIDESTORE/{self.secret}/source.json",
                  f"/SideStore/{self.secret}/x", f"//sidestore/{self.secret}", f"/sidestore%2F{self.secret}",
                  f"/x/{self.secret}", f"/v1/{self.secret}/abc"]:
            shown = server.shown_path(p)
            self.assertNotIn(self.secret, shown, p)
            self.assertNotIn(self.secret[:12], shown, p)
        self.assertEqual(server.shown_path("/v1/ping"), "/v1/ping")
        self.assertEqual(server.shown_path("/v1/recordings/abc/files/asr"), "/v1/recordings/abc/files/asr")

    def test_access_log_lines_do_not_leak_the_secret(self):
        import logging
        records = []

        class H(logging.Handler):
            def emit(self, rec):
                records.append(rec.getMessage())

        h = H()
        server.log.addHandler(h)
        server.log.setLevel(logging.INFO)
        self.addCleanup(lambda: server.log.removeHandler(h))
        for p in [f"/sidestore/{self.secret}", f"/SIDESTORE/{self.secret}/source.json", f"/sidestore/{self.secret}/source.json"]:
            c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
            c.request("GET", p)
            c.getresponse().read()
            c.close()
        time.sleep(0.2)
        self.assertTrue(records)
        for r in records:
            self.assertNotIn(self.secret, r)
            self.assertNotIn(self.secret[:12], r)

    # 4. redaction gaps (server side)
    def test_redaction_gaps(self):
        for line in ["Authorization: Basic dXNlcjpwYXNzd29yZA==", "authorization=Basic Zm9vOmJhcg==",
                     "Authorization: Digest username=x, response=deadbeefcafe", '{"Authorization":"Basic QUJDREVGRw=="}']:
            out = phonelogs.redact(line)
            for leak in ("dXNlcjpwYXNz", "Zm9vOmJh", "deadbeefcafe", "QUJDREVG"):
                self.assertNotIn(leak, out, line)
        for line in ["GET /x?%74oken=SECRETVALUE123", "setup ocm%3A%2F%2Fhost%3Ftoken%3DSECRETVALUE123%26name%3Dx",
                     'body {"token":"%41BCDEFGH%42SECRET123"}', "url https://h/?key%3DSECRETVALUE123"]:
            out = phonelogs.redact(line)
            self.assertNotIn("SECRETVALUE123", out, line)
            self.assertNotIn("BCDEFGH", out, line)
        self.assertEqual(phonelogs.redact("plain 100% sure, 50%25 done"), "plain 100% sure, 50%25 done")
        tok = "tok-ABCDEFGH-12345678-xyz"
        from urllib.parse import quote
        for spelling in (tok, quote(tok, safe=""), quote(tok, safe="~")):
            self.assertNotIn("ABCDEFGH", phonelogs.redact("v " + spelling + " end", secrets=[tok]))

    # 5. hardening
    def test_rate_limit_is_decided_before_the_body_is_read(self):
        for _ in range(phonelogs.PER_INSTALL_PER_MINUTE):
            self.assertTrue(phonelogs.rate_limited("flood-install-1") is False)
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        c.putrequest("POST", "/v1/phone/logs")
        for k, v in {"Content-Length": "500000", "Content-Encoding": "gzip", "X-OCM-Install": "flood-install-1",
                     "Authorization": "Bearer " + UPLOAD_TOKEN}.items():
            c.putheader(k, v)
        c.endheaders()
        t0 = time.monotonic()
        r = c.getresponse()
        self.assertEqual(r.status, 429, "answered without any body being sent")
        r.read()
        self.assertLess(time.monotonic() - t0, 2)
        c.close()

    def test_slow_body_hits_the_absolute_deadline(self):
        old = phonelogs.BODY_DEADLINE_S
        phonelogs.BODY_DEADLINE_S = 0.6
        self.addCleanup(lambda: setattr(phonelogs, "BODY_DEADLINE_S", old))
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        c.putrequest("POST", "/v1/phone/logs")
        for k, v in {"Content-Length": "100000", "Content-Encoding": "gzip", "X-OCM-Install": "slow-install-01",
                     "Authorization": "Bearer " + UPLOAD_TOKEN}.items():
            c.putheader(k, v)
        c.endheaders()
        for _ in range(4):
            try:
                c.send(b"x")
            except OSError:
                break
            time.sleep(0.4)
        r = c.getresponse()
        self.assertEqual(r.status, 408)
        c.close()

    def test_concurrency_is_limited(self):
        got = [phonelogs.concurrency.acquire(blocking=False) for _ in range(phonelogs.MAX_CONCURRENT)]
        self.addCleanup(lambda: [phonelogs.concurrency.release() for g in got if g])
        import gzip
        s, _ = self.post(gzip.compress(b"x"))
        self.assertEqual(s, 429)

    def test_gzip_must_be_one_complete_member(self):
        import gzip
        good = gzip.compress(b"hello")
        self.assertEqual(phonelogs.decompress(good), "hello")
        for bad, status in [(good[:-6], 400), (good + gzip.compress(b"more"), 400), (good + b"junk", 400), (good[:10], 400)]:
            with self.assertRaises(phonelogs.LogError) as e:
                phonelogs.decompress(bad)
            self.assertEqual(e.exception.status, status)
        s, _ = self.post(good + gzip.compress(b"second member"))
        self.assertEqual(s, 400)
        phonelogs._hits.clear()
        s, _ = self.post(good[:-4])
        self.assertEqual(s, 400)


class SecondReview(Base):
    def setUp(self):
        super().setUp()
        phonelogs._hits.clear()

    def test_every_redaction_pattern_scales_linearly(self):
        mb = 1_000_000
        rep = lambda s: s * (mb // len(s) + 1)
        attacks = [rep("authorization "), rep('Authorization" '), rep("authorization:"), rep("bearer "), rep("basic "), rep("key "),
                   rep("token"), rep("a-key "), rep("://a:"), rep("://"), rep(":@"), rep("%41"), rep("%"), rep("abc_"),
                   " " * mb, "a" * mb, "key" + " " * mb, "authorization" + "\t" * mb, rep("secret="), rep("x\n")]
        for attack in attacks:
            t0 = time.monotonic()
            phonelogs.redact(attack, secrets=["tok-ABCDEFGH-12345678-xyz"])
            took = time.monotonic() - t0
            self.assertLess(took, 0.5, f"{attack[:20]!r} took {took:.2f}s")
        t0 = time.monotonic()
        phonelogs.redact("authorization " * 4000)
        self.assertLess(time.monotonic() - t0, 0.2)

    def test_access_token_and_mixed_encoding(self):
        out = phonelogs.redact("GET /x?access_token=ABCDEF123456&a=1")
        self.assertNotIn("ABCDEF123456", out)
        self.assertIn("a=1", out)
        for line in ["refresh_token=ZZZZ99999", "client-secret: QQQQ88888", "api_key=WWWW77777"]:
            self.assertNotIn(line[-9:], phonelogs.redact(line), line)
        tok = "tok-ABCDEFGH-12345678-xyz"
        mixed = "see tok%2DABCDEFGH%2D12345678%2Dxyz and %74ok-ABCDEFGH-12345678-xyz"
        self.assertEqual(phonelogs.redact(mixed, secrets=[tok]), phonelogs.ENCODED_LINE)
        self.assertEqual(phonelogs.redact("tok-ABC%2DDEFGH", secrets=[tok]), "tok-ABC%2DDEFGH")

    def _headers_only(self, content_length, deadline):
        old = phonelogs.BODY_DEADLINE_S
        phonelogs.BODY_DEADLINE_S = deadline
        self.addCleanup(lambda: setattr(phonelogs, "BODY_DEADLINE_S", old))
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        c.putrequest("POST", "/v1/phone/logs")
        for k, v in {"Content-Length": str(content_length), "Content-Encoding": "gzip", "X-OCM-Install": "deadline-install-1",
                     "Authorization": "Bearer " + UPLOAD_TOKEN}.items():
            c.putheader(k, v)
        c.endheaders()
        return c

    def test_a_silent_client_gets_a_408_not_a_dropped_connection(self):
        c = self._headers_only(50000, 0.7)
        t0 = time.monotonic()
        r = c.getresponse()
        self.assertEqual(r.status, 408)
        r.read()
        took = time.monotonic() - t0
        self.assertGreater(took, 0.5)
        self.assertLess(took, 3)
        c.close()

    def test_a_partial_body_then_silence_gets_a_408_at_the_deadline(self):
        c = self._headers_only(50000, 0.8)
        c.send(b"x" * 100)
        r = c.getresponse()
        self.assertEqual(r.status, 408)
        c.close()

    def test_the_deadline_is_not_cut_short_by_a_fixed_five_seconds(self):
        src = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "server.py")).read()
        body = src[src.index("def _read_body_with_deadline"):src.index("    def do_PUT(self):")]
        self.assertNotIn("5.0", body)
        self.assertNotIn("continue", body, "a timed-out buffered reader is never retried")
