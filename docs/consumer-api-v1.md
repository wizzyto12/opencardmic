# OpenCardMic consumer API v1 (frozen contract)

Consumers are programs that download recordings from an OpenCardMic server, usually for transcription. The phone uploads those recordings from AI recording cards.

This is the shared contract for the server and its consumers. Coordinate changes with the project maintainer.

## Credentials and scopes

| Credential | Scopes | Can call |
|---|---|---|
| Phone upload token | `upload` | `GET /v1/health`, `POST /v1/missing`, `PUT /v1/recordings/<name>?size=N` |
| Consumer token | `recordings:read`, `recordings:ack` | `GET /v1/health`, `GET /v1/recordings`, `GET /v1/recordings/<id>/files/<fmt>`, `PUT /v1/recordings/<id>/ack` |
| Consumer token | `live:read` (opt-in) | `GET /v1/health`, `GET /v1/live/sessions` and the live endpoints below |

Send the token in `Authorization: Bearer <token>`. These endpoints do not accept tokens in query parameters. A token used outside its scope gets `403 {"error":"forbidden"}`. An unknown token gets `401 {"error":"unauthorized"}`.

Manage consumers with the CLI on the server host. There is no admin HTTP endpoint:

- `server.py consumer add <name> [--scopes a,b]` prints `consumer_id` and a new token once. Without `--scopes` the consumer gets `recordings:read,recordings:ack`; add `live:read` to receive live audio. Each endpoint needs its own scope, so a `live:read`-only token cannot list recordings.
- `server.py consumer scopes <consumer_id> a,b` replaces the scopes of an existing consumer. Existing consumers keep `recordings:read,recordings:ack` and do not get `live:read` automatically.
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
  "capabilities": {"consumer_api": 1, "long_poll": true, "formats": ["asr", "ogg"], "live": 1},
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

`source` and `live` are additive. `source` is `"card"` for a recording the phone uploaded from the card's storage and `"live"` for a recording saved from a live session (see [Live audio](#live-audio)). `live` is `null` for card recordings and otherwise `{"session_id": "<uuid>", "gaps": 1, "gap_ms": 600, "interrupted": false}`: how many gaps the stream had, how many milliseconds of audio were lost in them, and whether the session ended without the phone's `end` message. A live recording's `name` and `stem` carry a `-live` marker (`20261202_103000-live.asr`, or `-live2`, `-live3` when several start in the same second), so it never collides with a card upload of the same second. Both files follow the usual contract; lost audio is replaced by packets that decode to silence, so the timeline is exact. Older servers omit both fields; treat a missing `source` as `"card"`.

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

## Live audio

Scope `live:read`. In live mode the card does not store a file, so the server's copy is the recording. The phone streams the card's Opus packets to the server while it records. The server saves them as they arrive, relays them raw to any number of consumers, and when the session ends it publishes the result as a normal recording (`source: "live"`, see above). The relay does no decoding or transcription.

Audio format: Opus packets of 80 bytes, 20 ms each, 16 kHz, stereo, with no header. Packets are numbered `seq` (u32, counting from 0 at the start of the recording). A gap in `seq` means packets were lost on the way, for example when the phone had no internet; the phone does not buffer them.

### Sessions

`GET /v1/live/sessions?after=<cursor>&limit=100&wait=25&status=live`

Lists sessions in creation order. `limit` accepts 1..200, `wait` 0..30 seconds (long-poll for new sessions, like recordings), and `status` filters on `live`, `interrupted` or `ended`. Cursors work like the recordings cursors (`400` for a malformed one, `409 cursor_reset_required` for one from another catalog). The list wakes for new sessions only; read a session or follow its stream to see it change.

`GET /v1/live/sessions/<id>` returns one session. Unknown IDs get `404`.

```json
{
  "id": "5d0f...-uuid",
  "device_serial": "RP300000A0000001",
  "status": "ended",
  "end_reason": "stopped",
  "started_at": "2026-12-02T10:30:00+02:00",
  "created_at": "2026-12-02T08:30:01Z",
  "updated_at": "2026-12-02T08:41:12Z",
  "ended_at": "2026-12-02T08:41:12Z",
  "audio": {"codec": "opus", "sample_rate": 16000, "channels": 2, "frame_ms": 20, "packet_bytes": 80},
  "card_filename": null,
  "recording": {"name": "20261202_103000-live.asr", "published": true},
  "packets": 32000,
  "next_seq": 32030,
  "duration_sec": 640.6,
  "received_sec": 640.0,
  "gaps": {"count": 1, "packets": 30, "duration_sec": 0.6},
  "duplicate_packets": 0,
  "connections": 2,
  "file": {"state": "ready", "size": 1043200, "sha256": "<64 hex>", "error": null}
}
```

- `status`: `live` while the phone is connected, `interrupted` after the connection dropped without `end` (the same session may resume within 60 seconds), `ended` after the phone sent `end`. An interrupted session is finalized when the resume window passes, keeps the status `interrupted`, and cannot resume afterwards.
- `started_at` is the phone's clock as sent. `duration_sec` is the timeline (`next_seq` x 20 ms); `received_sec` is the audio actually received.
- `file.state` is `none` while the session is open, `pending` while the file is built, then `ready` (`size`, `sha256` set), `empty` (no audio arrived, nothing is published), `failed`, or `expired` (the live copy was removed, see retention below).
- `recording.published` becomes true once the recording is in `/v1/recordings`. A session is published exactly once, after finalization. A failed publication is retried with a growing delay; if Ogg conversion is switched off on the server (`--no-ogg`) the session stays unpublished until it is switched on again.

Retention: the server keeps a session's spool and saved Ogg for 7 days after publication (`--live-retention-days` or `OCM_LIVE_RETENTION_DAYS`; 0 keeps them forever) and removes them afterwards, at startup and hourly. The session then reads `file.state: "expired"`; the published recording is unaffected. When the phone deletes the recording from the server, its live session is deleted too: the spool and the Ogg are removed, the session disappears from the list, and its detail, audio and stream endpoints answer `410 {"error":"gone"}`. The `audio`, `stream` and `ws` endpoints answer 410 for expired sessions as well.

`GET /v1/live/sessions/<id>/audio` downloads the finalized Ogg Opus file (`audio/ogg`, `ETag`, `Range` and `If-None-Match` supported). Before it is ready the answer is `409 {"error":"not_ready","state":"..."}`; for an `empty` session it is `404`.

### Following a session

Both stream endpoints take `?from=live` (default: only audio that arrives after you connect) or `?from=start` (everything so far, then the audio as it arrives). Both end when the session is finalized. A consumer may follow a finished session with `from=start` to replay it. At most 8 streams per consumer and 64 in total are allowed (`429 too_many_streams`, `Retry-After: 5`).

A consumer never slows the phone down. Each stream reads from the server's own copy at its own pace. A consumer that stops reading for 15 seconds is disconnected; a `from=live` consumer that falls more than 2 minutes behind is closed with code 4008 (`too slow`); a revoked token ends its streams.

**WebSocket of raw packets** — `GET /v1/live/sessions/<id>/ws?from=start|live` with the usual `Upgrade: websocket` headers and `Authorization: Bearer <token>`. The server sends:

- one text frame first: `{"type":"hello","session_id":"...","status":"live","from":"live","start_index":0,"audio":{...},"frame":"u32 seq (BE) + N x 80-byte packets"}`;
- binary frames: a big-endian `u32` seq of the first packet, then N whole 80-byte packets (N up to 100). Frames are contiguous runs; a jump in seq between frames is a gap;
- a last text frame `{"type":"end","status":"ended","end_reason":"stopped","packets":N,"next_seq":N}`, then a normal close.

The server sends WebSocket pings every 20 seconds; answer them (every client library does). Messages from the consumer are ignored.

**Chunked Ogg Opus** — `GET /v1/live/sessions/<id>/stream?from=start|live`. The response is `200 audio/ogg` with `Transfer-Encoding: chunked`, `Cache-Control: no-store, no-transform` and `X-Accel-Buffering: no`: an Ogg Opus stream with headers first and pages as audio arrives, ended by an Ogg end-of-stream page. `ffmpeg -i <url> ...` and most players read it directly. Lost audio is replaced by silent packets so the timeline stays right.

Through Cloudflare Tunnel both forms work: WebSockets are proxied, and chunked responses are flushed as they are written. Cloudflare closes a connection that is silent for 100 seconds; sessions send audio continuously, so only a stalled session is affected.

## Phone endpoints (upload token)

These endpoints require the upload token and sit outside the consumer contract. Consumer tokens get `403`.

The phone calls `GET /v1/recordings/<name>/status`, where `<name>` is the upload filename, such as `20261201_214819.asr`. The response includes the `.asr` size and SHA-256, Ogg readiness, and counts of consumers that reached `downloaded` or `processed`, and `call` (the same object as in the list, or `null`).

The phone can also send `X-Content-SHA256` and, for recordings it started because of a call, `X-OpenCardMic-Call` (compact JSON, at most 1024 bytes; an invalid value gets `400 {"error":"bad_call_meta"}` and nothing is stored) on `PUT /v1/recordings/<name>`. The first valid value is kept; a later upload never overwrites it. See the [receiver guide](../receiver/README.md) for both endpoints.

### Phone: live ingest

`GET /v1/phone/live` with the upload token and `Upgrade: websocket` (a plain GET gets `426 upgrade_required`; consumer tokens get `403`). The phone sends JSON text frames and binary frames:

- `{"type":"start","session_id":"<uuid>","device_serial":"...","started_at":"<ISO 8601, phone clock>","codec":"opus","sample_rate":16000,"channels":2,"frame_ms":20,"packet_bytes":80}` plus optional `"recording_name":"YYYYMMDD_HHMMSS"` (the phone's local time at the start; default: the wall time in `started_at`), `"card_filename"` and `"call"` (the object of the `X-OpenCardMic-Call` header). The server answers `{"type":"ready","session_id":"...","resumed":false,"next_seq":0,"recording_name":"20261202_103000-live.asr","limits":{...}}`. `next_seq` is where the stream continues when `resumed` is true.
- binary frames: big-endian `u32 seq` + 1..500 whole 80-byte packets (the first packet of the session has seq 0). Packets already held are skipped (`duplicate_packets`); a jump forward is recorded as a gap.
- `{"type":"meta","card_filename":"YYYYMMDD_HHMMSS.asr","call":{...}}` any time; fields are optional.
- `{"type":"end","reason":"stopped","call":{...}}` finishes the session. The server answers `{"type":"ended",...}` and closes.

If the connection drops without `end`, the session becomes `interrupted`. The phone may reconnect with the same `session_id` and a new `start` within 60 seconds; the stream continues at `next_seq`. A newer connection for the same session replaces the old one (close code 4009).

Errors arrive as `{"type":"error","code":"...","detail":"..."}` followed by a close (code 1008): `bad_start` (including a `recording_name` that is not exactly `YYYYMMDD_HHMMSS`), `unsupported` (any audio field other than the values above), `bad_call_meta`, `session_ended`, `session_finalized`, `session_gone` (the recording was deleted), `server_error` (the spool could not be opened), `serial_mismatch`, `busy` (16 concurrent sessions at most), `bad_packet_size`, `bad_frame`, `bad_seq` (a jump of more than 1 hour), `rate_limited` (more than 4x real time, after a 30 second allowance), `session_too_long` (6 hours), `start_timeout` (no `start` within 10 seconds) and `bad_message`. A session that fails this way stays `interrupted` and can resume, except `session_too_long`, which ends it. A connection silent for 60 seconds is dropped; the server pings every 20 seconds. Text frames must be valid UTF-8 (close code 1007); close frames with a one-byte payload or a reserved code get close code 1002. A connection that a newer one replaced can no longer add audio.

`PUT /v1/recordings/<live name>/call` attaches call metadata to a live recording by its name (the JSON object of the `X-OpenCardMic-Call` header as the body, at most 1024 bytes). It works before and after publication; the first value wins, like for uploads. It returns `200 {"status":"attached"}` or `{"status":"kept"}` when a value was already set, `400 bad_call_meta`, or `404` for an unknown name.

## Phone API: browse, play, delete (upload token)

Additive to v1 and only for the upload token (consumer tokens get `403`). All responses are `no-store` JSON unless noted.

- `GET /v1/phone/recordings?limit=50&cursor=<opaque>`: every live recording on the server, newest first (`limit` 1..200). Response: `{"items": [...], "next_cursor": "<opaque>" | null, "has_more": bool}`. Each item has `id`, `name`, `stem`, `recorded_at_local`, `size` (raw file bytes), `duration_sec`, `ogg_ready`, `audio_ready`, `source` (`card` or `live`), `live` (gap statistics or `null`), `call` (object or `null`) and `consumers` (`{"downloaded": n, "processed": n}`, distinct consumers). The server does not learn which device a recording came from, so there is no device field.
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
| `bad_call_meta` | 400 |
| `upgrade_required` | 426 |
| `not_ready` | 409 |
| `gone` (live session deleted or expired) | 410 |
| `too_many_streams` | 429, with `Retry-After` |
| `cursor_reset_required` | 409 |
| `digest_mismatch` | 409 |
| `too_many_waiters` | 429, with `Retry-After` |
