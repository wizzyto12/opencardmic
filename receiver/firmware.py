"""Firmware release store for OpenCardMic device updates.

Layout: <data dir>/.opencardmic/firmware/<release-id>/manifest.json plus one <target>.bin per part.
Standard library only. The server publishes releases; the phone downloads and verifies them.
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import tempfile
from datetime import datetime, timezone

STATE_DIR = ".opencardmic"
FIRMWARE_DIR = "firmware"
TARGETS = ("main", "mcu", "wifi")
ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
VERSION_RE = re.compile(r"^[vV]?(\d{1,3})\.(\d{1,3})\.(\d{1,3})$")
MAX_PART_BYTES = 64 * 1024 * 1024


class FirmwareError(Exception):
    pass


def parse_version(text):
    """'19.29.26' or 'v19.29.26' -> (19, 29, 26), else None."""
    m = VERSION_RE.match(str(text).strip())
    return tuple(int(g) for g in m.groups()) if m else None


def root(data_dir):
    return os.path.join(data_dir, STATE_DIR, FIRMWARE_DIR)


def _hashes(path):
    sha, md5, size = hashlib.sha256(), hashlib.md5(), 0
    with open(path, "rb") as f:
        while True:
            b = f.read(1 << 20)
            if not b:
                break
            sha.update(b)
            md5.update(b)
            size += len(b)
    return size, sha.hexdigest(), md5.hexdigest()


def _valid_manifest(m, release_id):
    try:
        if m["id"] != release_id or not ID_RE.match(m["id"]):
            return False
        if parse_version(m["version"]) is None or parse_version(m["minSupported"]) is None:
            return False
        if not isinstance(m["model"], str) or not m["model"]:
            return False
        if not isinstance(m["serialPrefixes"], list) or not m["serialPrefixes"]:
            return False
        if not all(isinstance(p, str) and p for p in m["serialPrefixes"]):
            return False
        if not isinstance(m["parts"], list) or not m["parts"]:
            return False
        seen = set()
        for p in m["parts"]:
            if p["target"] not in TARGETS or p["target"] in seen:
                return False
            seen.add(p["target"])
            if p["file"] != p["target"] + ".bin":
                return False
            if not isinstance(p["size"], int) or p["size"] <= 0:
                return False
            if not re.fullmatch(r"[0-9a-f]{64}", p["sha256"]) or not re.fullmatch(r"[0-9a-f]{32}", p["md5"]):
                return False
        return True
    except (KeyError, TypeError):
        return False


def list_releases(data_dir):
    """All valid manifests, oldest version first."""
    base = root(data_dir)
    out = []
    try:
        names = sorted(os.listdir(base))
    except OSError:
        return out
    for name in names:
        if name.startswith(".") or not ID_RE.match(name):
            continue
        try:
            with open(os.path.join(base, name, "manifest.json"), "rb") as f:
                m = json.loads(f.read(1 << 20))
        except (OSError, ValueError):
            continue
        if isinstance(m, dict) and _valid_manifest(m, name):
            out.append(m)
    out.sort(key=lambda m: (parse_version(m["version"]), m["id"]))
    return out


def get_release(data_dir, release_id):
    if not ID_RE.match(release_id or ""):
        return None
    for m in list_releases(data_dir):
        if m["id"] == release_id:
            return m
    return None


def part_path(data_dir, manifest, target):
    """Absolute path of a part file, or None when the release has no such part."""
    for p in manifest["parts"]:
        if p["target"] == target:
            return os.path.join(root(data_dir), manifest["id"], p["file"]), p
    return None


def matches_serial(manifest, serial):
    s = serial.strip().upper()
    return any(s.startswith(p.upper()) for p in manifest["serialPrefixes"])


def latest_for(data_dir, serial, version_text):
    """-> (status, manifest|None). Raises FirmwareError for a bad serial or version."""
    device = parse_version(version_text or "")
    if device is None:
        raise FirmwareError("bad version")
    serial = (serial or "").strip()
    if not serial or len(serial) > 64 or not serial.isascii():
        raise FirmwareError("bad serial")
    best = None
    for m in list_releases(data_dir):
        if matches_serial(m, serial):
            best = m  # sorted ascending: the last match is the highest version
    if best is None:
        return "upToDate", None
    if device < parse_version(best["minSupported"]):
        return "required", best
    if device < parse_version(best["version"]):
        return "available", best
    return "upToDate", best


def add_release(data_dir, release_id, model, serial_prefixes, version, min_supported, parts):
    """parts: [(target, source path)] in install order. Copies atomically; refuses an existing id."""
    if not ID_RE.match(release_id or ""):
        raise FirmwareError("bad release id")
    if not model or not serial_prefixes or any(not p for p in serial_prefixes):
        raise FirmwareError("model and at least one serial prefix are required")
    if parse_version(version) is None or parse_version(min_supported) is None:
        raise FirmwareError("version and min-supported must look like 19.29.26")
    if parse_version(min_supported) > parse_version(version):
        raise FirmwareError("min-supported cannot be higher than version")
    if not parts:
        raise FirmwareError("at least one --part is required")
    targets = [t for t, _ in parts]
    if any(t not in TARGETS for t in targets) or len(set(targets)) != len(targets):
        raise FirmwareError("targets must be unique and one of main, mcu, wifi")
    base = root(data_dir)
    final = os.path.join(base, release_id)
    if os.path.exists(final):
        raise FirmwareError(f"release {release_id} already exists")
    os.makedirs(base, exist_ok=True)
    tmp = tempfile.mkdtemp(prefix=f".{release_id}.", dir=base)
    try:
        entries = []
        for target, src in parts:
            if not os.path.isfile(src):
                raise FirmwareError(f"{src}: not a file")
            if os.path.getsize(src) > MAX_PART_BYTES:
                raise FirmwareError(f"{src}: too large")
            dst = os.path.join(tmp, target + ".bin")
            shutil.copyfile(src, dst)
            size, sha, md5 = _hashes(dst)
            if size == 0:
                raise FirmwareError(f"{src}: empty")
            entries.append({"target": target, "file": target + ".bin", "size": size,
                            "sha256": sha, "md5": md5})
        manifest = {"id": release_id, "model": model, "serialPrefixes": list(serial_prefixes),
                    "version": version.lstrip("vV"), "minSupported": min_supported.lstrip("vV"),
                    "parts": entries,
                    "createdAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")}
        mp = os.path.join(tmp, "manifest.json")
        with open(mp, "w") as f:
            json.dump(manifest, f, indent=2)
            f.flush()
            os.fsync(f.fileno())
        os.rename(tmp, final)
    except BaseException:
        shutil.rmtree(tmp, ignore_errors=True)
        raise
    return manifest


def remove_release(data_dir, release_id):
    if not ID_RE.match(release_id or ""):
        raise FirmwareError("bad release id")
    path = os.path.join(root(data_dir), release_id)
    if not os.path.isdir(path):
        raise FirmwareError("unknown release")
    shutil.rmtree(path)


def firmware_cli(data_dir, args, parts, out, err):
    """args: ['add'] | ['list'] | ['remove', ID]; `parts` and the rest come from the parsed options."""
    cmd, rest = (args[0], args[1:]) if args else ("", [])
    try:
        if cmd == "add" and not rest:
            m = add_release(data_dir, parts["id"], parts["model"], parts["serial_prefix"],
                            parts["version"], parts["min_supported"], parts["parts"])
            print(f"added {m['id']} {m['version']} ({len(m['parts'])} part(s))", file=out)
            return 0
        if cmd == "list" and not rest:
            for m in list_releases(data_dir):
                print(f"{m['id']}\t{m['model']}\t{','.join(m['serialPrefixes'])}\t{m['version']}\t"
                      f"min {m['minSupported']}\t{','.join(p['target'] for p in m['parts'])}", file=out)
            return 0
        if cmd == "remove" and len(rest) == 1:
            remove_release(data_dir, rest[0])
            print(f"removed {rest[0]}", file=out)
            return 0
    except FirmwareError as e:
        print(str(e), file=err)
        return 1
    print("usage: server.py firmware add --id ID --model M --serial-prefix P --version V "
          "--min-supported V --part main=PATH [--part mcu=PATH] [--part wifi=PATH] | list | remove ID",
          file=err)
    return 2
