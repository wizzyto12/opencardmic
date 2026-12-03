# OpenCardMic server

The OpenCardMic iPhone app uploads recordings from AI recording cards to this server, which keeps them in one directory. For each `YYYYMMDD_HHMMSS.asr` file, the server writes a playable `YYYYMMDD_HHMMSS.ogg`. Conversion uses Python and does not need ffmpeg.

Desktop apps fetch recordings through the consumer API. Long-polling lets them wait for new files without opening an inbound port.

The server is three files, `server.py`, `catalog.py` and `firmware.py`, and uses only the Python 3.9+ standard library. Run it directly or use the included Docker image.

Authentication uses Bearer tokens, without user accounts. The phone gets an upload token through a pairing QR code. Each desktop app gets its own consumer token, which can read recordings and acknowledge progress but cannot upload.

## Quick start

### Docker

```sh
docker build -t opencardmic receiver/
docker run -d --name opencardmic --restart unless-stopped \
  -p 8791:8791 -v "$PWD/recordings:/data" \
  -e OCM_PUBLIC_URL=https://rec.example.com \
  opencardmic
docker exec -it opencardmic python3 /app/server.py qr --dir /data   # shows the pairing QR code
```

For Docker Compose, use [docker-compose.yml](docker-compose.yml) and run `docker compose up -d`. The container runs as UID `10001`. Make the data directory writable with `chown 10001 recordings`, or set `user: "1000:1000"` in Compose if that user owns it.

### Plain Python

```sh
python3 server.py --dir ./recordings --public-url https://rec.example.com
```

At startup, the server prints the pairing QR code and setup URI. To print them without starting the server, run `python3 server.py qr`.

## Configuration

| Flag | Environment variable | Default | Purpose |
|---|---|---|---|
| `--host` | `OCM_HOST` | `0.0.0.0` | Bind address. The server retries every 5 s if the address is unavailable. |
| `--port` | `OCM_PORT` | `8791` | HTTP port. |
| `--dir` | `OCM_DIR` | `./recordings` (`/data` in Docker) | Recording storage directory. |
| `--token` | `OCM_TOKEN` | generated | Upload token. The server saves a generated token in `<dir>/.opencardmic/token` with mode 0600 and reuses it on restart. |
| `--public-url` | `OCM_PUBLIC_URL` | guessed `http://<ip>:<port>` | Address the phone uses. Set this explicitly; the server logs a warning if it has to guess. |
| `--name` | `OCM_NAME` | hostname | Server name shown in the app. |
| `--max-upload-mb` | `OCM_MAX_UPLOAD_MB` | `95` | Maximum upload size in MiB. Larger requests get 413. The default stays below Cloudflare Free/Pro's 100 MB body limit; raise it only on a direct connection. |
| `--read-timeout` | `OCM_READ_TIMEOUT` | `60` | Seconds of silence allowed while reading a request line, headers or body. |
| `--no-ogg` | `OCM_OGG=0` | convert | Store `.asr` files without converting them. |
| `--qr-invert` | | | Invert the terminal QR for a light background. The default suits a dark background. |

The `.opencardmic/` subfolder holds the upload token and `catalog.sqlite3` (SQLite with WAL). Tools looking for `.asr` or `.ogg` files can ignore that folder. Include it in backups. The server never deletes recordings.

## Pairing

The pairing QR contains `opencardmic://setup?url=<url>&token=<token>&name=<name>`. Scan the code from the server log with the app, or open `/setup` in a browser:

- from the server machine itself (direct loopback connection), or
- from anywhere with `/setup?token=<token>`.

Other requests get 404. Requests with proxy headers such as `X-Forwarded-For` do not count as local connections, even when the proxy runs on the server. They need the token.

## API (v1)

Responses use JSON. Except for `GET /v1/ping`, requests need `Authorization: Bearer <token>`. Missing or invalid credentials get `401 {"error":"unauthorized"}`.

| Request | Response |
|---|---|
| `GET /v1/ping` | `{"ok":true,"app":"opencardmic","api":1}`. Works without a token, so the app can distinguish an unreachable server from a rejected credential. |
| `GET /v1/health` | `{"ok":true,"api":1,"name":"...","version":"1.0.0","dir_writable":true,"free_bytes":123}` |
| `POST /v1/missing` body `{"files":[{"name":"20261128_101500.asr","size":3624000}]}` | `{"missing":[...]}` lists names without a stored file of that size. The server ignores invalid names. |
| `PUT /v1/recordings/<name>?size=N` | Upload a raw body with `Content-Length` = N. See upload responses below. |
| `GET /v1/recordings/<name>/status` | Read storage and consumer progress with the upload token. See recording status below. |

`<name>` must match `^[0-9]{8}_[0-9]{6}\.asr$`. The server streams uploads to a temporary file, fsyncs it, checks the size and renames it into place.

### Upload responses

| Response | Meaning |
| --- | --- |
| `201 {"status":"stored","ogg":false}` | New recording saved. The `.asr` file and directory have been fsynced, and the catalog has recorded it. Ogg conversion is pending. |
| `200 {"status":"exists"}` | A file with the same name and content is already stored, checked by SHA-256. |
| `409 {"status":"conflict","local_size":N}` | A file with that name has different content or size. The server keeps the existing file. |
| `400` | Invalid name, size mismatch or short body. |
| `413` | Above the upload limit, 95 MiB by default. Retrying the same file will not help unless the limit changes. |

One background worker converts the saved `.asr` to Ogg after the upload response. Consumers see the recording only when both files are durable. If conversion fails, the server keeps the `.asr` and the repair pass retries it.

With the default read timeout, the server disconnects a client that sends nothing for 60 s and removes its partial `.part` file.

Clients can send `X-Content-SHA256: <64 hex>`. The server compares it with the SHA-256 it computes during upload. A mismatch stores nothing and returns `400 {"error":"digest_mismatch"}`, or `409` if a file with that name already exists. A malformed header gets `400 {"error":"bad_digest"}`. The header is optional; omitting it keeps the existing upload behavior.

### Recording status

`GET /v1/recordings/<name>/status` takes the upload filename, such as `20261201_214819.asr`, and requires the upload token.

It returns `200 {"name":"...","asr":{"size":N,"sha256":"<64 hex>"},"ogg_ready":true,"consumers":{"downloaded":2,"processed":1}}`.

`ogg_ready` becomes true when both files are durable and the recording is listed for consumers. The counts report distinct consumers whose acknowledgment has reached at least `downloaded` or `processed`. A `processed` acknowledgment also counts as `downloaded`. Both counts stay at 0 until `ogg_ready`.

Errors are `404 {"error":"not_found"}` when no `.asr` with that name exists, `400` for an invalid name and `403` for a consumer token. Responses include `Cache-Control: no-store`. This endpoint reads status without changing or deleting recordings.

### Request examples

```sh
T=$(cat recordings/.opencardmic/token)
curl http://localhost:8791/v1/ping
curl -H "Authorization: Bearer $T" http://localhost:8791/v1/health
curl -X PUT -H "Authorization: Bearer $T" --data-binary @20261128_101500.asr \
  "http://localhost:8791/v1/recordings/20261128_101500.asr?size=$(stat -c%s 20261128_101500.asr)"
```

## Consumer API (v1)

Give each program that fetches recordings its own consumer token. The [consumer API contract](../docs/consumer-api-v1.md) defines the requests and responses.

| Request (consumer token) | Result |
|---|---|
| `GET /v1/health` | adds `server_id`, `capabilities`, `consumer` |
| `GET /v1/recordings?after=<cursor>&limit=100&wait=25` | Lists recordings in ready-sequence order. When caught up, waits up to `wait` seconds (maximum 30). A cursor from another catalog gets `409 cursor_reset_required`. |
| `GET /v1/recordings/<id>/files/asr` or `/ogg` | full file, `ETag: "<sha256>"`, no Range |
| `PUT /v1/recordings/<id>/ack` | `{"state":"downloaded"\|"processed","asr_sha256":...,"ogg_sha256":...}`. Requires matching digests. Progress only moves forward, and repeated acknowledgments are safe. |

The upload token cannot list, download or acknowledge recordings; those requests get `403`. Consumer tokens get `403` on uploads and `/v1/missing`. Both token types can call `/v1/health`.

The server allows 4 held long-polls per consumer and 64 in total. Extra requests get `429` with `Retry-After: 5`.

## Live audio

In record mode 11 the card streams its audio in real time and also keeps the complete file. The phone forwards the live Opus packets to the server over a WebSocket (`/v1/phone/live`, upload token). The server spools them to disk as they arrive and relays them raw to consumers that hold the `live:read` scope, and when a session ends it builds an Ogg Opus file for it. The live stream is a real-time copy: the official recording still arrives later through `/v1/recordings`, and live sessions never enter that catalog. Match a session with its recording by `card_filename` (sent by the phone as soon as it knows it; `GET /v1/live/sessions?card_filename=<name>`). No transcription and no provider code live here. The protocol, the consumer endpoints (`/v1/live/sessions...`, a WebSocket of raw packets and a chunked Ogg stream) and the limits are in the [consumer API contract](../docs/consumer-api-v1.md#live-audio). Everything is stdlib Python: the WebSocket framing is in `live.py`, so there is no new dependency. Spool files live in `<dir>/.opencardmic/live/<session id>/` and are removed 7 days after the session ended (`--live-retention-days`, 0 keeps them). Create a relay consumer with `server.py --dir <dir> consumer add "Relay" --scopes live:read`.

Manage consumers from the server host. Use the same `--dir` as the running server so the commands find its catalog in `<dir>/.opencardmic/`. Changes take effect without a restart:

```sh
python3 server.py --dir ./recordings consumer add "Meeting Recorder"   # prints consumer_id and the token once
python3 server.py --dir ./recordings consumer rotate <consumer_id>     # new token; id, cursors and acks stay
python3 server.py --dir ./recordings consumer revoke <consumer_id>     # also stops a held long-poll
python3 server.py --dir ./recordings consumer list
```

The server stores only SHA-256 hashes of consumer tokens. In Docker, use `docker exec opencardmic python3 /app/server.py --dir /data consumer add NAME`.

A recording becomes visible after the server fsyncs and renames the `.asr` and validated `.ogg`, fsyncs the directory, and assigns a ready sequence in the catalog.

At startup, the server indexes existing `.asr`/`.ogg` pairs in the background, in filename order, hashing both files. This can take time for a large folder. Meanwhile, `/v1/recordings` returns the files indexed so far.

Every 5 minutes, a repair pass converts `.asr` files that lack a valid `.ogg` and publishes them. A late conversion gets a later ready sequence. Leave Ogg conversion enabled: with `--no-ogg`, no recordings become ready for consumers.

Long-polls hold a request for up to 30 s. Set the proxy's read/idle timeout above that, for example to 60 s, to avoid 502/504 errors. Use nginx `proxy_read_timeout 60s` or Caddy `reverse_proxy { transport http { response_header_timeout 60s } }`.

## Device firmware

The server can publish device firmware releases; the app downloads, verifies and installs them over Bluetooth. Releases live in `<dir>/.opencardmic/firmware/<id>/` (`manifest.json` plus one `<target>.bin` per part). Manage them from the server host with the same `--dir` as the running server; changes take effect without a restart:

```sh
python3 server.py --dir ./recordings firmware add --id MODEL-1.2.3 --model MODEL --serial-prefix ABC \
  --version 1.2.3 --min-supported 1.2.3 --part main=main.bin [--part mcu=mcu.bin] [--part wifi=wifi.bin]
python3 server.py --dir ./recordings firmware list
python3 server.py --dir ./recordings firmware remove MODEL-1.2.3
```

Parts are installed in the order given. A device is matched to a release by its serial prefix. Devices below `--min-supported` are told the update is required.

| Request (upload token) | Result |
|---|---|
| `GET /v1/phone/firmware/latest?serial=<sn>&version=<x.y.z>` | `{"release": <manifest>\|null, "status": "upToDate"\|"available"\|"required"}` for the highest release matching the serial |
| `GET /v1/phone/firmware/<id>/<main\|mcu\|wifi>` | the part file, `ETag: "sha256:<hex>"`, Range supported |

## HTTPS

The server uses plain HTTP. For access outside your LAN or VPN, put a TLS reverse proxy in front of it and set `--public-url` to the proxy's `https://` address.

Caddy (automatic certificates):

```sh
caddy reverse-proxy --from rec.example.com --to 127.0.0.1:8791
```

For a Cloudflare quick tunnel, run `cloudflared tunnel --url http://localhost:8791`. For a named tunnel, set `service: http://localhost:8791`. The default 95 MiB upload limit stays below Cloudflare Free/Pro's 100 MB request limit. The server responds once the raw file is durable, before Ogg conversion, so conversion time does not count toward the proxy timeout.

## Security notes

- The upload token lets the phone upload recordings, check which ones are missing and read their status. It cannot list or download recordings.
- Consumer tokens can list and download recordings and acknowledge them, but cannot upload. Issue one per desktop app and revoke it with `server.py consumer revoke`.
- API requests carry tokens in the Authorization header. The pairing QR and setup URI contain the upload token. Use HTTPS on the internet and keep these credentials private.
- To rotate the upload token, delete `<dir>/.opencardmic/token` (or change `OCM_TOKEN`), restart the server and pair the phone again.
- The server validates filenames to keep uploads inside the recordings folder.

## systemd

These commands assume you have created `opencardmic-receiver.service` in this directory, with the paths, host and URL set for your server. The repository does not include that unit file.

```sh
sudo cp opencardmic-receiver.service /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now opencardmic-receiver
journalctl -u opencardmic-receiver -f
```
