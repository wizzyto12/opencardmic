import gzip
import http.client
import io
import os
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

import phonelogs  # noqa: E402
import server  # noqa: E402
from test_receiver import Base, UPLOAD_TOKEN  # noqa: E402

INSTALL = "0A1B2C3D-4E5F-6789-ABCD-EF0123456789"


class RedactTests(unittest.TestCase):
    def test_tokens_headers_and_urls_never_survive(self):
        text = "\n".join([
            "Authorization: Bearer abcdef123456789",
            "authorization=Basic Zm9vOmJhcg==",
            "GET https://x.example/v1/x?token=SECRETTOKEN123&a=1",
            "setup https://host/setup?key=ABCDEFGH12345678",
            'body {"token":"ZZZZZZZZ1234"}',
            "plain mention of upload-token-for-tests here",
            "harmless line 12 BLE",
        ])
        out = phonelogs.redact(text, secrets=["upload-token-for-tests"])
        for leak in ("abcdef123456789", "Zm9vOmJhcg", "SECRETTOKEN123", "ABCDEFGH12345678", "ZZZZZZZZ1234",
                     "upload-token-for-tests"):
            self.assertNotIn(leak, out)
        self.assertIn("harmless line 12 BLE", out)
        self.assertIn("a=1", out)


class StoreTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = self._tmp.name
        self.now = datetime(2026, 12, 3, 10, 0, tzinfo=timezone.utc)

    def tearDown(self):
        self._tmp.cleanup()

    def test_append_per_install_and_day_with_header(self):
        phonelogs.store(self.dir, INSTALL, "1.2 (34)", ["SN123456"], "a\nb\n", now=self.now)
        phonelogs.store(self.dir, INSTALL, "1.2 (34)", [], "c\n", now=self.now)
        path = os.path.join(phonelogs.root(self.dir), INSTALL, "2026-12-03.log")
        body = open(path).read().split("\n")
        self.assertEqual(body[0], "# upload 2026-12-03T10:00:00Z app=1.2 (34) serials=SN123456 lines=2")
        self.assertEqual(body[1:3], ["a", "b"])
        self.assertIn("serials=- lines=1", body[3])
        self.assertEqual(oct(os.stat(path).st_mode & 0o777), "0o600")
        nxt = self.now + timedelta(days=1)
        phonelogs.store(self.dir, INSTALL, "x", [], "d", now=nxt)
        self.assertTrue(os.path.exists(os.path.join(phonelogs.root(self.dir), INSTALL, "2026-12-04.log")))

    def test_bad_install_ids_cannot_escape_the_folder(self):
        for bad in ["", "../x", "a/b", "short", "x" * 65, "ok id with space"]:
            with self.assertRaises(phonelogs.LogError):
                phonelogs.store(self.dir, bad, "1", [], "x", now=self.now)

    def test_daily_cap_truncates_then_refuses(self):
        big = "x" * 1000 + "\n"
        total = 0
        capped = False
        for _ in range(8):
            stored, capped = phonelogs.store(self.dir, INSTALL, "1", [], big * 1000, now=self.now)
            total += stored
            if capped:
                break
        self.assertTrue(capped)
        self.assertLessEqual(total, phonelogs.DAY_CAP + 64)
        self.assertEqual(phonelogs.store(self.dir, INSTALL, "1", [], "more", now=self.now), (0, True))

    def test_prune_removes_old_days_only(self):
        for d in range(0, 45, 5):
            phonelogs.store(self.dir, INSTALL, "1", [], "x", now=self.now - timedelta(days=d))
        removed = phonelogs.prune(self.dir, 30, now=self.now)
        self.assertEqual(removed, 2)
        days = phonelogs.list_logs(self.dir)[0][1]
        self.assertEqual(days[0], (self.now - timedelta(days=30)).strftime("%Y-%m-%d"))
        for d in days:
            self.assertGreaterEqual(d, (self.now - timedelta(days=30)).strftime("%Y-%m-%d"))

    def test_gzip_bomb_and_garbage_are_refused(self):
        with self.assertRaises(phonelogs.LogError) as e:
            phonelogs.decompress(gzip.compress(b"a" * (phonelogs.MAX_TEXT + 10)))
        self.assertEqual(e.exception.status, 413)
        with self.assertRaises(phonelogs.LogError) as e:
            phonelogs.decompress(b"not gzip")
        self.assertEqual(e.exception.status, 400)
        self.assertEqual(phonelogs.decompress(gzip.compress("héllo\nworld".encode())), "héllo\nworld")

    def test_cli_list_and_show(self):
        phonelogs.store(self.dir, INSTALL, "1", [], "first line", now=self.now)
        out, err = io.StringIO(), io.StringIO()
        self.assertEqual(phonelogs.logs_cli(self.dir, ["list"], out, err), 0)
        self.assertIn(INSTALL, out.getvalue())
        out = io.StringIO()
        self.assertEqual(phonelogs.logs_cli(self.dir, ["show", INSTALL], out, err), 0)
        self.assertIn("first line", out.getvalue())
        self.assertEqual(phonelogs.logs_cli(self.dir, ["show", "../etc"], io.StringIO(), err), 1)
        self.assertEqual(phonelogs.logs_cli(self.dir, ["show", INSTALL, "2020-01-01"], io.StringIO(), err), 1)
        self.assertEqual(phonelogs.logs_cli(self.dir, ["bogus"], io.StringIO(), err), 2)


class EndpointTests(Base):
    def setUp(self):
        super().setUp()
        phonelogs._hits.clear()

    def post(self, body, headers=None, token=UPLOAD_TOKEN):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        h = {"Content-Length": str(len(body)), "Content-Encoding": "gzip",
             "X-OCM-Install": INSTALL, "X-OCM-App-Version": "1.0 (7)"}
        if token:
            h["Authorization"] = "Bearer " + token
        h.update(headers or {})
        c.request("POST", "/v1/phone/logs", body=body, headers=h)
        r = c.getresponse()
        data = r.read()
        c.close()
        return r.status, data

    def test_phone_token_stores_and_redacts(self):
        status, _ = self.post(gzip.compress(f"line one\nAuthorization: Bearer {UPLOAD_TOKEN}\nend".encode()),
                              {"X-OCM-Serials": "SN123456"})
        self.assertEqual(status, 200)
        day = datetime.now(timezone.utc).strftime("%Y-%m-%d")
        text = open(os.path.join(phonelogs.root(self.dir), INSTALL, day + ".log")).read()
        self.assertIn("line one", text)
        self.assertNotIn(UPLOAD_TOKEN, text)
        self.assertIn("serials=SN123456", text)

    def test_auth_and_input_rules(self):
        body = gzip.compress(b"x")
        self.assertEqual(self.post(body, token=None)[0], 401)
        self.assertEqual(self.post(body, token="wrong-token")[0], 401)
        self.assertEqual(self.post(b"x", {"Content-Encoding": "identity"})[0], 415)
        self.assertEqual(self.post(b"not gzip")[0], 400)
        self.assertEqual(self.post(body, {"X-OCM-Install": "../x"})[0], 400)
        self.assertEqual(self.post(b"x" * (phonelogs.MAX_COMPRESSED + 1))[0], 413)

    def test_consumers_cannot_post_logs_and_nothing_is_readable_over_http(self):
        tok = self.cat.add_consumer("c", ["recordings:read"])[1] if hasattr(self.cat, "add_consumer") else None
        if tok:
            self.assertEqual(self.post(gzip.compress(b"x"), token=tok)[0], 403)
        self.post(gzip.compress(b"x"))
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        c.request("GET", "/v1/phone/logs", headers={"Authorization": "Bearer " + UPLOAD_TOKEN})
        r = c.getresponse()
        r.read()
        self.assertIn(r.status, (404, 405))

    def test_catalog_is_untouched(self):
        before = self.cat.list_ready(0, 100)
        self.post(gzip.compress(b"x"))
        self.assertEqual(self.cat.list_ready(0, 100), before)
        self.assertEqual(sorted(n for n in os.listdir(self.dir) if not n.startswith(".")), [])


if __name__ == "__main__":
    unittest.main()
