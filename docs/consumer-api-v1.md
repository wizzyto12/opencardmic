# OpenCardMic consumer API v1 (frozen contract)

Consumers are programs that download recordings from an OpenCardMic server, usually for transcription. The phone uploads those recordings from AI recording cards.

This is the shared contract for the server and its consumers. Coordinate changes with the project maintainer.

## Credentials and scopes

| Credential | Scopes | Can call |
|---|---|---|
| Phone upload token | `upload` | `GET /v1/health`, `POST /v1/missing`, `PUT /v1/recordings/<name>?size=N` |
| Consumer token | `recordings:read`, `recordings:ack` | `GET /v1/health`, `GET /v1/recordings`, `GET /v1/recordings/<id>/files/<fmt>`, `PUT /v1/recordings/<id>/ack` |

Send the token in `Authorization: Bearer <token>`. These endpoints do not accept tokens in query parameters. A token used outside its scope gets `403 {"error":"forbidden"}`. An unknown token gets `401 {"error":"unauthorized"}`.

Manage consumers with the CLI on the server host. There is no admin HTTP endpoint:

- `server.py consumer add <name>` prints `consumer_id` and a new token once.
- `server.py consumer rotate <consumer_id>` prints a replacement token. The consumer ID, cursors and acknowledgments remain valid.
- `server.py consumer revoke <consumer_id>` revokes access.
- `server.py consumer list` lists consumers.

The server stores only SHA-256 hashes of consumer tokens.

## Health (additive)

`GET /v1/health` with a consumer token:

```json
{
  "ok": true,
  "api": 1,
  "server_id": "8a3f2c1e-...",
  "name": "Home OpenCardMic",
  "capabilities": {"consumer_api": 1, "long_poll": true, "formats": ["asr", "ogg"]},
  "consumer": {"id": "c0ffee00-...", "name": "Meeting Recorder", "scopes": ["recordings:read", "recordings:ack"]}
}
```

The response to an upload token omits `consumer`. Existing health fields remain unchanged.

## List ready recordings

`GET /v1/recordings?after=<cursor>&limit=100&wait=25`

- Omit `after` to read from the beginning of the catalog.
- `limit` accepts 1..500 (default 100). `wait` accepts 0..30 seconds (default 0). Values outside these ranges get `400 {"error":"bad_request"}`.
- If recordings are available, the server returns immediately. Once caught up, it waits up to `wait` seconds for more.
- An empty result is `200` with `"items": []` and the same `next_cursor`.
- Treat cursors as opaque. Internally, they are base64url-encoded `<server_id>:<sequence>`. A cursor from another catalog or beyond its head gets `409 {"error":"cursor_reset_required"}`.
- Results follow the server's ready sequence, assigned when each Ogg file is finalized. This can differ from recording-time order.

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
      },
      "call": {
        "v": 1,
        "trigger": "call",
        "direction": "incoming",
        "call_started_at": "2026-12-01T10:15:02Z",
        "call_ended_at": "2026-12-01T10:19:40Z",
        "duration_sec": 278,
        "calls": 1
      }
    }
  ],
  "next_cursor": "<opaque>",
  "has_more": false
}
```

`call` is additive and is `null` for recordings the phone did not start because of a phone call. When present, the phone started the recording automatically for a call. `direction` is `incoming` or `outgoing` (of the first call), the timestamps are UTC, `duration_sec` is the call length, and `calls` is how many calls overlapped during the recording. The app that carried the call (phone, WhatsApp, Viber) is not known. Older servers and older phones simply omit it; treat a missing `call` like `null`.

## Download

`GET /v1/recordings/<id>/files/asr` and `.../files/ogg`

Successful downloads return `200` with `Content-Length`, `Content-Type` and `ETag: "<sha256>"`. The content type is `application/octet-stream` for asr and `audio/ogg` for ogg.

Downloads always return the full file. Version 1 ignores the Range header. An unknown ID or format gets `404`.

The phone user can delete a recording from the server. A deleted recording disappears from the list, a download or acknowledgment for its ID returns `410 {"error":"gone"}`, and its sequence number is never reused, so cursors stay valid. Treat `410` as "drop this item": delete any local copy you no longer need and do not retry. Consumers are not told in advance; a recording you already downloaded or processed is unaffected on your side.

## Acknowledge

`PUT /v1/recordings/<id>/ack` with JSON:

```json
{"state": "downloaded", "asr_sha256": "<64 hex>", "ogg_sha256": "<64 hex>"}
```

Set `state` to `downloaded` after verifying and storing both files locally. Set it to `processed` after producing a finished, non-empty local transcript.

Both digests must match the catalog, or the server returns `409 {"error":"digest_mismatch"}`.

Progress only moves forward from `downloaded` to `processed`. Repeating an acknowledgment returns `200` with the original timestamp. Requesting an earlier state returns `200` with the current state.

Response: `{"ok": true, "consumer_id": "...", "recording_id": "...", "state": "processed", "acked_at": "2026-12-01T08:20:00Z"}`.

Acknowledgments never delete recordings on the server or card.

## Phone endpoints (upload token)

These endpoints require the upload token and sit outside the consumer contract. Consumer tokens get `403`.

The phone calls `GET /v1/recordings/<name>/status`, where `<name>` is the upload filename, such as `20261201_214819.asr`. The response includes the `.asr` size and SHA-256, Ogg readiness, and counts of consumers that reached `downloaded` or `processed`, and `call` (the same object as in the list, or `null`).

The phone can also send `X-Content-SHA256` and, for recordings it started because of a call, `X-OpenCardMic-Call` (compact JSON, at most 1024 bytes; an invalid value gets `400 {"error":"bad_call_meta"}` and nothing is stored) on `PUT /v1/recordings/<name>`. The first valid value is kept; a later upload never overwrites it. See the [receiver guide](../receiver/README.md) for both endpoints.

## Phone API: browse, play, delete (upload token)

Additive to v1 and only for the upload token (consumer tokens get `403`). All responses are `no-store` JSON unless noted.

- `GET /v1/phone/recordings?limit=50&cursor=<opaque>`: every live recording on the server, newest first (`limit` 1..200). Response: `{"items": [...], "next_cursor": "<opaque>" | null, "has_more": bool}`. Each item has `id`, `name`, `stem`, `recorded_at_local`, `size` (raw file bytes), `duration_sec`, `ogg_ready`, `audio_ready`, `call` (object or `null`) and `consumers` (`{"downloaded": n, "processed": n}`, distinct consumers). The server does not learn which device a recording came from, so there is no device field.
- `GET /v1/phone/recordings/<id>/audio`: the recording as Opus in a CAF container (`audio/x-caf`, played by AVPlayer/AVAudioPlayer on iOS 11 and later; Ogg is not reliably playable before iOS 18.4). It is built on first request and cached next to the raw file. Supports `Range` (single range, `206`/`416`), `HEAD`, `If-None-Match` (`304`) and `ETag`. `?format=ogg` returns the Ogg Opus file instead, once it is ready. Use the CAF for in-app playback and for sharing a file that opens on an iPhone or Mac; use `?format=ogg` for sharing with other platforms.
- `GET /v1/phone/recordings/by-name/<name>/audio`: the same response as `/audio` above, addressed by the upload file name (`YYYYMMDD_HHMMSS.asr`) instead of the ID, for a phone that knows only the name. Same CAF/`?format=ogg`, `Range`, `ETag` and `410` behaviour; an unknown name is `404`, a malformed name `405`.
- `DELETE /v1/phone/recordings/<id>`: removes the raw, Ogg and CAF files and keeps a tombstone row. Idempotent: `200 {"status":"deleted"}` again for a deleted ID, `404` for an unknown ID. The tombstone remembers the content digest: if the phone later uploads the same name with the same content (it may still hold the file), the server answers `200 {"status":"exists"}` and stores nothing, so the recording stays deleted. A different content under the same name is stored as a new recording with a new ID.
- Audio of a deleted recording returns `410 {"error":"gone"}`.

## Errors

Errors return `{"error": "<code>"}`:

| Code | HTTP status |
| --- | --- |
| `unauthorized` | 401 |
| `forbidden` | 403 |
| `not_found` | 404 |
| `gone` | 410 |
| `unplayable` | 422 |
| `bad_request` | 400 |
| `cursor_reset_required` | 409 |
| `digest_mismatch` | 409 |
| `too_many_waiters` | 429, with `Retry-After` |
