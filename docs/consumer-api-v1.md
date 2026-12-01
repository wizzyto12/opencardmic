# OpenCardMic consumer API v1 (frozen contract)

Consumers (for example Meeting Recorder) download recordings from an OpenCardMic server and transcribe them.
This document is the contract both the server and consumers build against. Change it only with the coordinator.

## Credentials and scopes

| Credential | Scopes | Can call |
|---|---|---|
| Upload token (existing, phone) | `upload` | `GET /v1/health`, `POST /v1/missing`, `PUT /v1/recordings/<name>?size=N` |
| Consumer token | `recordings:read`, `recordings:ack` | `GET /v1/health`, `GET /v1/recordings`, `GET /v1/recordings/<id>/files/<fmt>`, `PUT /v1/recordings/<id>/ack` |

- Bearer header only (`Authorization: Bearer <token>`); never a query parameter on these endpoints.
- A token used outside its scope gets `403 {"error":"forbidden"}`; an unknown token `401 {"error":"unauthorized"}`.
- Consumers are issued and revoked by local CLI on the server host only (no admin HTTP endpoint):
  - `server.py consumer add <name>` prints `consumer_id` and a new token once.
  - `server.py consumer rotate <consumer_id>` prints a new token; the consumer_id, cursor validity and acks are kept.
  - `server.py consumer revoke <consumer_id>`.
  - `server.py consumer list`.
- The server stores only SHA-256 hashes of consumer tokens.

## Health (additive)

`GET /v1/health` with a consumer token:

```json
{
  "ok": true,
  "api": 1,
  "server_id": "8a3f2c1e-...",
  "name": "Martin OpenCardMic",
  "capabilities": {"consumer_api": 1, "long_poll": true, "formats": ["asr", "ogg"]},
  "consumer": {"id": "c0ffee00-...", "name": "Meeting Recorder", "scopes": ["recordings:read", "recordings:ack"]}
}
```

With the upload token the `consumer` key is absent. Existing fields stay.

## List ready recordings

`GET /v1/recordings?after=<cursor>&limit=100&wait=25`

- `after` omitted: from the beginning of the catalog (not "now").
- `limit` 1..500 (default 100). `wait` 0..30 seconds (default 0). Out of range: `400 {"error":"bad_request"}`.
- Returns immediately when items exist; holds up to `wait` seconds only when caught up.
- Empty result: `200` with `"items": []` and the unchanged `next_cursor`.
- Cursor is opaque (base64url of `<server_id>:<sequence>`); a cursor for another catalog or beyond the head: `409 {"error":"cursor_reset_required"}`.
- Order is the server's ready sequence (assigned when the Ogg is finalized), not recording time.

```json
{
  "server_id": "8a3f2c1e-...",
  "items": [
    {
      "id": "4b1d...-uuid",
      "seq": 17,
      "name": "20261201_101500.asr",
      "stem": "20261201_101500",
      "recorded_at_local": "2026-12-01T10:15:00",
      "ready_at": "2026-12-01T08:16:00Z",
      "files": {
        "asr": {"size": 240000, "sha256": "<64 hex>"},
        "ogg": {"size": 245100, "sha256": "<64 hex>"}
      }
    }
  ],
  "next_cursor": "<opaque>",
  "has_more": false
}
```

## Download

`GET /v1/recordings/<id>/files/asr` and `.../files/ogg`

- `200`, `Content-Length`, `Content-Type` (`application/octet-stream` for asr, `audio/ogg` for ogg), `ETag: "<sha256>"`.
- Full body only; no Range support in v1 (a Range header is ignored). Unknown id or format: `404`.

## Acknowledge

`PUT /v1/recordings/<id>/ack` with JSON:

```json
{"state": "downloaded", "asr_sha256": "<64 hex>", "ogg_sha256": "<64 hex>"}
```

`state` is `downloaded` (both files verified and stored locally) or `processed` (local transcript finished with non-empty text).

- Digests must equal the catalog's, else `409 {"error":"digest_mismatch"}`.
- States only move forward (`downloaded` -> `processed`); repeating an ack returns `200` with the original timestamp; going backwards returns `200` with the current state.
- Response: `{"ok": true, "consumer_id": "...", "recording_id": "...", "state": "processed", "acked_at": "2026-12-01T08:20:00Z"}`.
- Acks never delete anything on the server or on the device.

## Phone endpoints (upload token)

Not part of the consumer contract; consumer tokens get `403` here. The phone app uses `GET /v1/recordings/<name>/status` (name = upload filename such as `20261201_214819.asr`) to read a stored recording's `.asr` size/sha256, whether its Ogg is ready, and how many consumers acked it (`downloaded` / `processed`), and may send `X-Content-SHA256` on `PUT /v1/recordings/<name>`. Details: `receiver/README.md`.

## Errors

JSON body `{"error": "<code>"}` with codes `unauthorized` (401), `forbidden` (403), `not_found` (404), `bad_request` (400), `cursor_reset_required` (409), `digest_mismatch` (409), `too_many_waiters` (429, with `Retry-After`).
