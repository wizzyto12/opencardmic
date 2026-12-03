"""SideStore / AltStore source for OTA app updates from this server.

Served unauthenticated but only below a long random secret path: GET /sidestore/<secret>/source.json, .../icon.png and
.../OpenCardMic-<build>.ipa. Publishing is host-side only (`server.py app add|list|secret`); nothing here is writable
over HTTP. Files are looked up by names generated from the stored build list, never from the request path.
"""
from __future__ import annotations

import hashlib
import hmac
import json
import os
import plistlib
import re
import secrets
import shutil
import stat
import zipfile
from datetime import datetime, timezone

KEEP_BUILDS = 5
MAX_PLIST = 1024 * 1024
MAX_ICON = 2 * 1024 * 1024
BUILD_RE = re.compile(r"^[0-9]{1,9}$")
SECRET_RE = re.compile(r"^[A-Za-z0-9_-]{40,128}$")
ROUTE = re.compile(r"^/sidestore/([A-Za-z0-9_-]{1,200})/(source\.json|icon\.png|OpenCardMic-([0-9]{1,9})\.ipa)$")
PLIST_NAME = re.compile(r"^Payload/[^/]+\.app/Info\.plist$")


class SideStoreError(Exception):
    pass


def root(data_dir):
    return os.path.join(data_dir, ".opencardmic", "sidestore")


def _builds_dir(data_dir):
    return os.path.join(root(data_dir), "builds")


def ipa_name(build):
    return f"OpenCardMic-{build}.ipa"


def _state_path(data_dir):
    return os.path.join(root(data_dir), "state.json")


def load_state(data_dir):
    try:
        with open(_state_path(data_dir), encoding="utf-8") as f:
            st = json.load(f)
        if isinstance(st, dict) and isinstance(st.get("builds"), list):
            return st
    except (OSError, ValueError):
        pass
    return {"builds": []}


def _save_state(data_dir, st):
    os.makedirs(root(data_dir), mode=0o700, exist_ok=True)
    tmp = _state_path(data_dir) + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(st, f, indent=1)
    os.replace(tmp, _state_path(data_dir))


def get_secret(data_dir, create=True):
    """The URL secret: 32 random bytes, urlsafe (43 characters), stored 0600."""
    path = os.path.join(root(data_dir), "secret")
    try:
        with open(path, encoding="ascii") as f:
            s = f.read().strip()
        if SECRET_RE.match(s):
            return s
    except OSError:
        pass
    if not create:
        return None
    os.makedirs(root(data_dir), mode=0o700, exist_ok=True)
    s = secrets.token_urlsafe(32)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="ascii") as f:
        f.write(s + "\n")
    return s


def secret_matches(data_dir, candidate):
    real = get_secret(data_dir, create=False)
    if real is None:
        return False
    return hmac.compare_digest(candidate.encode("utf-8", "replace"), real.encode("ascii"))


def read_ipa_info(ipa_path):
    """(info_plist_dict) from Payload/<x>.app/Info.plist; reads only that member, bounded."""
    try:
        with zipfile.ZipFile(ipa_path) as z:
            names = [n for n in z.namelist() if PLIST_NAME.match(n)]
            if len(names) != 1:
                raise SideStoreError("expected exactly one Payload/<name>.app/Info.plist in the IPA")
            info = z.getinfo(names[0])
            if info.file_size > MAX_PLIST:
                raise SideStoreError("Info.plist is too large")
            with z.open(names[0]) as f:
                data = f.read(MAX_PLIST + 1)
        if len(data) > MAX_PLIST:
            raise SideStoreError("Info.plist is too large")
        return plistlib.loads(data)
    except (zipfile.BadZipFile, plistlib.InvalidFileException, ValueError, OSError) as e:
        raise SideStoreError(f"not a readable IPA: {e}")


def _sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def add_build(data_dir, ipa_path, notes="", icon_path=None, now=None):
    info = read_ipa_info(ipa_path)
    build = str(info.get("CFBundleVersion", ""))
    version = str(info.get("CFBundleShortVersionString", ""))
    bundle = str(info.get("CFBundleIdentifier", ""))
    if not BUILD_RE.match(build):
        raise SideStoreError(f"CFBundleVersion must be a whole number, got {build!r}")
    if not version or not bundle:
        raise SideStoreError("the IPA has no version or bundle identifier")
    privacy = {k: str(v) for k, v in info.items() if k.endswith("UsageDescription") and isinstance(v, str)}
    os.makedirs(_builds_dir(data_dir), mode=0o700, exist_ok=True)
    dest = os.path.join(_builds_dir(data_dir), ipa_name(build))
    tmp = dest + ".part"
    shutil.copyfile(ipa_path, tmp)
    os.chmod(tmp, 0o600)
    os.replace(tmp, dest)
    st = load_state(data_dir)
    entry = {"build": build, "version": version, "bundleIdentifier": bundle,
             "name": str(info.get("CFBundleDisplayName") or info.get("CFBundleName") or "OpenCardMic"),
             "minOS": str(info.get("MinimumOSVersion", "16.0")), "size": os.path.getsize(dest),
             "sha256": _sha256_file(dest), "notes": notes or "",
             "date": (now or datetime.now(timezone.utc)).strftime("%Y-%m-%dT%H:%M:%SZ"), "privacy": privacy}
    st["builds"] = [b for b in st["builds"] if b.get("build") != build] + [entry]
    st["builds"].sort(key=lambda b: int(b["build"]), reverse=True)
    for old in st["builds"][KEEP_BUILDS:]:
        try:
            os.remove(os.path.join(_builds_dir(data_dir), ipa_name(old["build"])))
        except OSError:
            pass
    st["builds"] = st["builds"][:KEEP_BUILDS]
    if icon_path:
        set_icon(data_dir, icon_path)
    _save_state(data_dir, st)
    get_secret(data_dir)
    return entry


def set_icon(data_dir, icon_path):
    with open(icon_path, "rb") as f:
        data = f.read(MAX_ICON + 1)
    if len(data) > MAX_ICON or not data.startswith(b"\x89PNG\r\n\x1a\n"):
        raise SideStoreError("the icon must be a PNG of at most 2 MiB")
    os.makedirs(root(data_dir), mode=0o700, exist_ok=True)
    out = os.path.join(root(data_dir), "icon.png")
    fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(data)


def source_document(data_dir, public_url):
    """The v2 source. Newest build first: AltStore takes the first version as the latest."""
    st = load_state(data_dir)
    secret = get_secret(data_dir, create=False) or ""
    base = f"{public_url.rstrip('/')}/sidestore/{secret}"
    builds = st["builds"]
    versions = [{"version": b["version"], "buildVersion": b["build"], "date": b["date"],
                 "localizedDescription": b.get("notes") or f"Build {b['build']}",
                 "downloadURL": f"{base}/{ipa_name(b['build'])}", "size": b["size"], "sha256": b["sha256"],
                 "minOSVersion": b.get("minOS") or "16.0"} for b in builds]
    app = {"name": "OpenCardMic", "bundleIdentifier": builds[0]["bundleIdentifier"] if builds else "com.example.opencardmic",
           "developerName": "OpenCardMic", "subtitle": "Records calls with your card",
           "localizedDescription": "OpenCardMic syncs recordings from your recording card to your own server.",
           "iconURL": f"{base}/icon.png", "tintColor": "#0A84FF", "category": "utilities", "screenshots": [],
           "versions": versions,
           "appPermissions": {"entitlements": [], "privacy": builds[0].get("privacy", {}) if builds else {}}}
    if builds:
        top = builds[0]
        app.update({"version": top["version"], "versionDate": top["date"], "versionDescription": top.get("notes") or "",
                    "downloadURL": versions[0]["downloadURL"], "size": top["size"], "minOSVersion": top.get("minOS") or "16.0"})
    return {"name": "OpenCardMic", "identifier": "opencardmic.self-hosted", "sourceURL": f"{base}/source.json",
            "subtitle": "Updates for OpenCardMic", "iconURL": f"{base}/icon.png", "apps": [app], "news": []}


def resolve_file(data_dir, kind, build):
    """Absolute path of a served file, from generated names only; None if it isn't a regular stored file."""
    if kind == "icon.png":
        path = os.path.join(root(data_dir), "icon.png")
    else:
        if not BUILD_RE.match(build or "") or not any(b["build"] == build for b in load_state(data_dir)["builds"]):
            return None
        path = os.path.join(_builds_dir(data_dir), ipa_name(build))
    try:
        st = os.lstat(path)
    except OSError:
        return None
    return path if stat.S_ISREG(st.st_mode) else None


def app_cli(data_dir, args, opts, out, err, public_url=""):
    """args: ['add'] | ['list'] | ['secret']; opts: ipa, notes, icon."""
    cmd = args[0] if args else ""
    try:
        if cmd == "add" and len(args) == 1 and opts.get("ipa"):
            e = add_build(data_dir, opts["ipa"], opts.get("notes") or "", opts.get("icon"))
            print(f"added build {e['build']} (version {e['version']}, {e['size']} bytes, sha256 {e['sha256']})", file=out)
            return 0
        if cmd == "list" and len(args) == 1:
            for b in load_state(data_dir)["builds"]:
                print(f"{b['build']}\t{b['version']}\t{b['bundleIdentifier']}\t{b['size']} bytes\t{b['date']}\t{b['sha256']}", file=out)
            return 0
        if cmd == "secret" and len(args) == 1:
            print(f"{public_url.rstrip('/')}/sidestore/{get_secret(data_dir)}/source.json", file=out)
            return 0
    except (SideStoreError, OSError) as e:
        print(str(e), file=err)
        return 1
    print("usage: server.py app add --ipa PATH [--notes TEXT] [--icon PNG] | app list | app secret", file=err)
    return 2
