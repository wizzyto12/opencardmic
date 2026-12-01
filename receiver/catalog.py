"""Durable catalog for the OpenCardMic server (stdlib sqlite3, WAL).

Holds the persistent server_id, the recordings that are ready for consumers
(with the ready sequence), consumers (SHA-256 token hashes only) and acks.
"""
from __future__ import annotations

import base64
import contextlib
import hashlib
import hmac
import os
import re
import secrets
import sqlite3
import threading
import uuid
from datetime import datetime, timezone

STATE_DIR = ".opencardmic"
DB_NAME = "catalog.sqlite3"
SCOPES = ["recordings:read", "recordings:ack"]
ACK_RANK = {"downloaded": 1, "processed": 2}
HEX64 = re.compile(r"^[0-9a-f]{64}$")

SCHEMA = """
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS recordings (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL UNIQUE,
  stem TEXT NOT NULL,
  asr_size INTEGER NOT NULL,
  asr_sha256 TEXT NOT NULL,
  ogg_size INTEGER,
  ogg_sha256 TEXT,
  conv_state TEXT NOT NULL DEFAULT 'pending',
  conv_error TEXT,
  attempted_at TEXT,
  seq INTEGER UNIQUE,
  ready_at TEXT,
  created_at TEXT NOT NULL,
  call_meta TEXT,
  deleted_at TEXT
);
CREATE TABLE IF NOT EXISTS consumers (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  token_hash TEXT NOT NULL,
  created_at TEXT NOT NULL,
  rotated_at TEXT,
  revoked_at TEXT
);
CREATE TABLE IF NOT EXISTS acks (
  consumer_id TEXT NOT NULL,
  recording_id TEXT NOT NULL,
  state TEXT NOT NULL,
  acked_at TEXT NOT NULL,
  asr_sha256 TEXT NOT NULL,
  ogg_sha256 TEXT NOT NULL,
  PRIMARY KEY (consumer_id, recording_id)
);
"""


def utcnow() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def hash_token(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def encode_cursor(server_id: str, seq: int) -> str:
    return base64.urlsafe_b64encode(f"{server_id}:{seq}".encode()).decode().rstrip("=")


class BadCursor(Exception):
    """Malformed cursor (-> 400)."""


class CursorReset(Exception):
    """Cursor from another catalog or beyond the head (-> 409)."""


class Catalog:
    def __init__(self, directory: str):
        state = os.path.join(directory, STATE_DIR)
        os.makedirs(state, exist_ok=True)
        self.path = os.path.join(state, DB_NAME)
        self._mu = threading.RLock()
        self.cond = threading.Condition()  # waiters for new ready recordings
        self._db = sqlite3.connect(self.path, check_same_thread=False, timeout=30,
                                   isolation_level=None)
        self._db.row_factory = sqlite3.Row
        self._db.execute("PRAGMA journal_mode=WAL")
        self._db.execute("PRAGMA synchronous=FULL")
        self._db.executescript(SCHEMA)
        cols = [r[1] for r in self._db.execute("PRAGMA table_info(recordings)").fetchall()]
        for col in ("call_meta", "deleted_at"):
            if col not in cols:
                self._db.execute(f"ALTER TABLE recordings ADD COLUMN {col} TEXT")
        with self._tx() as db:
            row = db.execute("SELECT value FROM meta WHERE key='server_id'").fetchone()
            if row is None:
                db.execute("INSERT INTO meta VALUES ('server_id', ?)", (str(uuid.uuid4()),))
            if db.execute("SELECT 1 FROM meta WHERE key='next_seq'").fetchone() is None:
                db.execute("INSERT INTO meta VALUES ('next_seq', '1')")
        self.server_id = self._db.execute(
            "SELECT value FROM meta WHERE key='server_id'").fetchone()[0]

    def close(self) -> None:
        with self._mu:
            self._db.close()

    @contextlib.contextmanager
    def _tx(self):
        with self._mu:
            self._db.execute("BEGIN IMMEDIATE")
            try:
                yield self._db
            except BaseException:
                self._db.execute("ROLLBACK")
                raise
            else:
                self._db.execute("COMMIT")

    def _q(self, sql, args=()):
        with self._mu:
            return [dict(r) for r in self._db.execute(sql, args).fetchall()]

    # ----------------------------------------------------------------- recordings
    def head_seq(self) -> int:
        r = self._q("SELECT COALESCE(MAX(seq), 0) AS m FROM recordings")
        return r[0]["m"]

    def get_by_name(self, name: str):
        r = self._q("SELECT * FROM recordings WHERE name=?", (name,))
        return r[0] if r else None

    def get_by_id(self, rid: str):
        r = self._q("SELECT * FROM recordings WHERE id=?", (rid,))
        return r[0] if r else None

    def states(self) -> dict:
        return {r["name"]: r for r in self._q(
            "SELECT name, seq, attempted_at FROM recordings")}

    def upsert_pending(self, name: str, asr_size: int, asr_sha256: str) -> dict:
        """Create the row for an ASR on disk; refresh its digest while not yet ready."""
        stem = name[:-4]
        with self._tx() as db:
            row = db.execute("SELECT * FROM recordings WHERE name=?", (name,)).fetchone()
            if row is None:
                db.execute(
                    "INSERT INTO recordings (id,name,stem,asr_size,asr_sha256,created_at) "
                    "VALUES (?,?,?,?,?,?)",
                    (str(uuid.uuid4()), name, stem, asr_size, asr_sha256, utcnow()))
            elif row["seq"] is None and row["deleted_at"] is None:
                db.execute("UPDATE recordings SET asr_size=?, asr_sha256=? WHERE name=?",
                           (asr_size, asr_sha256, name))
        return self.get_by_name(name)

    def set_call_meta(self, name: str, meta_json: str) -> None:
        """Store call metadata once; the first value wins."""
        with self._tx() as db:
            db.execute("UPDATE recordings SET call_meta=? WHERE name=? AND call_meta IS NULL",
                       (meta_json, name))

    def mark_ready(self, name: str, ogg_size: int, ogg_sha256: str):
        """Assign the next ready seq (only now) and commit. Returns seq (None if already ready)."""
        with self._tx() as db:
            row = db.execute("SELECT seq, deleted_at FROM recordings WHERE name=?", (name,)).fetchone()
            if row is None or row["seq"] is not None or row["deleted_at"] is not None:
                return None
            seq = int(db.execute("SELECT value FROM meta WHERE key='next_seq'").fetchone()[0])
            db.execute("UPDATE meta SET value=? WHERE key='next_seq'", (str(seq + 1),))
            db.execute(
                "UPDATE recordings SET seq=?, ready_at=?, ogg_size=?, ogg_sha256=?, "
                "conv_state='ready', conv_error=NULL WHERE name=?",
                (seq, utcnow(), ogg_size, ogg_sha256, name))
        self.notify()
        return seq

    def mark_failed(self, name: str, error: str) -> None:
        with self._tx() as db:
            db.execute("UPDATE recordings SET conv_state='failed', conv_error=?, attempted_at=? "
                       "WHERE name=? AND seq IS NULL AND deleted_at IS NULL", (error[:500], utcnow(), name))

    def notify(self) -> None:
        with self.cond:
            self.cond.notify_all()

    def list_ready(self, after_seq: int, limit: int) -> list:
        return self._q("SELECT * FROM recordings WHERE seq > ? AND deleted_at IS NULL "
                       "ORDER BY seq LIMIT ?", (after_seq, limit))

    def list_phone(self, before_name, limit: int) -> list:
        """All live recordings, newest first (names sort by recording time)."""
        if before_name is None:
            return self._q("SELECT * FROM recordings WHERE deleted_at IS NULL "
                           "ORDER BY name DESC LIMIT ?", (limit,))
        return self._q("SELECT * FROM recordings WHERE deleted_at IS NULL AND name < ? "
                       "ORDER BY name DESC LIMIT ?", (before_name, limit))

    def mark_deleted(self, rid: str) -> None:
        with self._tx() as db:
            db.execute("UPDATE recordings SET deleted_at=COALESCE(deleted_at, ?) WHERE id=?",
                       (utcnow(), rid))

    def purge_row(self, name: str) -> None:
        """Forget a tombstone so the same name can be stored as a new recording."""
        with self._tx() as db:
            row = db.execute("SELECT id FROM recordings WHERE name=? AND deleted_at IS NOT NULL",
                             (name,)).fetchone()
            if row:
                db.execute("DELETE FROM acks WHERE recording_id=?", (row["id"],))
                db.execute("DELETE FROM recordings WHERE id=?", (row["id"],))

    def parse_cursor(self, cursor: str) -> int:
        try:
            raw = base64.urlsafe_b64decode(cursor + "=" * (-len(cursor) % 4)).decode()
            sid, _, seq = raw.rpartition(":")
            seq_i = int(seq)
            if not sid or seq_i < 0:
                raise ValueError
        except Exception:
            raise BadCursor() from None
        if sid != self.server_id or seq_i > self.head_seq():
            raise CursorReset()
        return seq_i

    # ----------------------------------------------------------------- consumers
    def add_consumer(self, name: str):
        token = secrets.token_urlsafe(32)
        cid = str(uuid.uuid4())
        with self._tx() as db:
            db.execute("INSERT INTO consumers (id,name,token_hash,created_at) VALUES (?,?,?,?)",
                       (cid, name, hash_token(token), utcnow()))
        return cid, token

    def get_consumer(self, cid: str):
        r = self._q("SELECT * FROM consumers WHERE id=?", (cid,))
        return r[0] if r else None

    def rotate_consumer(self, cid: str) -> str:
        token = secrets.token_urlsafe(32)
        with self._tx() as db:
            row = db.execute("SELECT revoked_at FROM consumers WHERE id=?", (cid,)).fetchone()
            if row is None:
                raise KeyError(cid)
            if row["revoked_at"]:
                raise ValueError("consumer is revoked")
            db.execute("UPDATE consumers SET token_hash=?, rotated_at=? WHERE id=?",
                       (hash_token(token), utcnow(), cid))
        return token

    def revoke_consumer(self, cid: str) -> bool:
        with self._tx() as db:
            cur = db.execute("UPDATE consumers SET revoked_at=COALESCE(revoked_at, ?) WHERE id=?",
                             (utcnow(), cid))
            return cur.rowcount > 0

    def list_consumers(self) -> list:
        return self._q("SELECT id,name,created_at,rotated_at,revoked_at FROM consumers "
                       "ORDER BY created_at, id")

    def find_consumer_by_token(self, token: str):
        """Constant-time lookup among active consumers; no early exit."""
        h = hash_token(token).encode()
        found = None
        for c in self._q("SELECT * FROM consumers WHERE revoked_at IS NULL"):
            if hmac.compare_digest(h, c["token_hash"].encode()) and found is None:
                found = c
        return found

    # ----------------------------------------------------------------- acks
    def ack_counts(self, recording_id: str) -> dict:
        """Distinct consumers whose ack is at least downloaded / processed (processed counts
        toward downloaded too)."""
        r = self._q("SELECT COUNT(*) AS d, COALESCE(SUM(state='processed'), 0) AS p "
                    "FROM acks WHERE recording_id=?", (recording_id,))[0]
        return {"downloaded": r["d"], "processed": r["p"]}

    def put_ack(self, consumer_id: str, recording_id: str, state: str,
                asr_sha256: str, ogg_sha256: str):
        """Returns (http_code, body)."""
        with self._tx() as db:
            rec = db.execute("SELECT * FROM recordings WHERE id=? AND seq IS NOT NULL",
                             (recording_id,)).fetchone()
            if rec is None:
                return 404, {"error": "not_found"}
            if rec["deleted_at"] is not None:
                return 410, {"error": "gone"}
            if asr_sha256 != rec["asr_sha256"] or ogg_sha256 != rec["ogg_sha256"]:
                return 409, {"error": "digest_mismatch"}
            cur = db.execute("SELECT * FROM acks WHERE consumer_id=? AND recording_id=?",
                             (consumer_id, recording_id)).fetchone()
            if cur is None:
                now = utcnow()
                db.execute("INSERT INTO acks VALUES (?,?,?,?,?,?)",
                           (consumer_id, recording_id, state, now, asr_sha256, ogg_sha256))
                cur_state, acked_at = state, now
            elif ACK_RANK[state] > ACK_RANK[cur["state"]]:
                now = utcnow()
                db.execute("UPDATE acks SET state=?, acked_at=? WHERE consumer_id=? "
                           "AND recording_id=?", (state, now, consumer_id, recording_id))
                cur_state, acked_at = state, now
            else:  # repeat or backwards: current state, original timestamp
                cur_state, acked_at = cur["state"], cur["acked_at"]
        return 200, {"ok": True, "consumer_id": consumer_id, "recording_id": recording_id,
                     "state": cur_state, "acked_at": acked_at}
