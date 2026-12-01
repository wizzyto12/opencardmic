# Delete from device after backup — spec (1 Dec 2026)

Status: requested by Martin, not implemented. Implement after the Stop/freeze/Release/storage pass, together with or before call recording. Safety design follows docs/review-2026-12-01.md and the Oracle cutover plan (§2 "Device cleanup").

## Setting (English UI)
- **Delete from device after backup** — toggle, off by default.
  - Footer: "Recordings are deleted from the device only after the server has an exact copy."
  - Sub-toggle **Wait until downloaded by a computer** — on by default: also require at least one consumer `downloaded` (or `processed`) ack, so two copies exist (server + computer). The server has no snapshots (Martin declined them).
- Device details shows storage (opcode E8) so the effect is visible.

## Eligibility (all must hold, checked fresh per file)
1. The phone downloaded this file in a sync and computed its SHA-256 off the main thread; receipt stores (device serial, filename, size, sha256, server_id).
2. Server confirms the exact bytes: new upload-token endpoint, e.g. `GET /v1/recordings/<name>/status` → `{asr: {size, sha256}, ogg_ready: bool, consumers: {downloaded: n, processed: n}}`. sha256 and size must equal the receipt; `ogg_ready` true; consumer condition per sub-toggle.
3. Connected device serial equals the receipt serial; fresh complete `03` file list contains the exact name and size.
4. Device idle (record state 0, also no unsolicited "recording" update since).
5. Not released, no Stop requested.

## Deletion
- Send `05 <len><name>` only for names matching `^[0-9]{8}_[0-9]{6}\.asr$` (existing allowlist rule; 05 becomes allowed only through this path).
- Require reply `05 01` **and** absence from a fresh `03` list.
- Stop the batch on the first failure or ambiguity; log it; leave the rest.
- Never delete the file currently being recorded or any file without a receipt.

## Older recordings
Files uploaded before receipts existed (no phone-side sha256) are not eligible automatically. Later option: "Verify and clean up older recordings" re-downloads each file over BLE, hashes it, compares with the server, then deletes (slow: ~74 KB/s).

## Server
- Add the status endpoint (upload-token scope; reveals only metadata for names the phone could upload). Tests: exact/mismatch sha, conversion pending, consumer counts, unknown name 404.
- No server-side deletion.
