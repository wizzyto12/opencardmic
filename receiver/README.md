# OpenCardMic server

A small self-hosted server that receives recordings from the OpenCardMic iPhone app and keeps them in one folder. For every recording `YYYYMMDD_HHMMSS.asr` it also writes a playable `YYYYMMDD_HHMMSS.ogg` (Ogg Opus, converted by pure Python code, no ffmpeg). Desktop apps (for example a transcription app) fetch new recordings through the read-only consumer API, with long-poll notifications, so the desktop needs no open port.

- Two files, `server.py` and `catalog.py`, Python 3.9+ standard library only. Docker image included.
- Auth is by Bearer tokens, no accounts: one upload token for the phone, and separate read-only consumer tokens (`server.py consumer add`) for desktop apps.
- The app is paired by scanning a QR code that carries the server URL and the token.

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

or `docker compose up -d` with [docker-compose.yml](docker-compose.yml). The container runs as uid 10001; either `chown 10001 recordings` or set `user: "1000:1000"` in compose.

### Plain Python

```sh
python3 server.py --dir ./recordings --public-url https://rec.example.com
```

On start the server prints the pairing QR code and the setup URI. `python3 server.py qr` prints only those and exits.

## Configuration

| Flag | Env | Default | |
|---|---|---|---|
| `--host` | `OCM_HOST` | `0.0.0.0` | Bind address. If the address is not up yet, binding is retried every 5 s. |
| `--port` | `OCM_PORT` | `8791` | |
| `--dir` | `OCM_DIR` | `./recordings` (`/data` in Docker) | Where recordings are kept. |
| `--token` | `OCM_TOKEN` | generated | Generated once and stored in `<dir>/.opencardmic/token` (mode 0600), reused on restart. |
| `--public-url` | `OCM_PUBLIC_URL` | guessed `http://<ip>:<port>` | The URL the **phone** uses. Set it; the guess logs a warning. |
| `--name` | `OCM_NAME` | hostname | Shown in the app. |
| `--max-upload-mb` | `OCM_MAX_UPLOAD_MB` | `95` | Largest accepted upload (MiB); 413 above it. 95 stays under Cloudflare Free/Pro's 100 MB request body limit; raise it only on a direct connection. |
| `--read-timeout` | `OCM_READ_TIMEOUT` | `60` | Seconds a client may stay silent (request line, headers or body) before the server drops it. |
| `--no-ogg` | `OCM_OGG=0` | convert | Keep only `.asr`. |
| `--qr-invert` | | | Terminal QR for light-background terminals (default suits dark ones). |

The `.opencardmic/` subfolder holds the upload token and the catalog `catalog.sqlite3` (SQLite, WAL); tools that scan the recordings folder for `.asr`/`.ogg` files ignore it. Nothing is ever deleted by the server.

## Pairing

The setup URI is `opencardmic://setup?url=<url>&token=<token>&name=<name>`. In the app, scan the QR code printed in the server log, or open `/setup` in a browser:

- from the server machine itself (direct loopback connection), or
- from anywhere with `/setup?token=<token>`.

Anything else gets 404. A request that arrives through a reverse proxy (it carries `X-Forwarded-For` and similar headers) is never treated as local, so `/setup` stays protected behind Caddy or Cloudflare.

## API (v1)

JSON. Everything except `GET /v1/ping` needs `Authorization: Bearer <token>`; otherwise `401 {"error":"unauthorized"}`.

| Request | Response |
|---|---|
| `GET /v1/ping` | `{"ok":true,"app":"opencardmic","api":1}`. No auth, so the app can tell "server reachable, wrong key" from "unreachable". |
| `GET /v1/health` | `{"ok":true,"api":1,"name":"...","version":"1.0.0","dir_writable":true,"free_bytes":123}` |
| `POST /v1/missing` body `{"files":[{"name":"20261128_101500.asr","size":3624000}]}` | `{"missing":[...]}`: names for which no file of exactly that size is stored. Invalid names are ignored. |
| `PUT /v1/recordings/<name>?size=N` raw body, `Content-Length` = N | `201 {"status":"stored","ogg":false}` new file: sent as soon as the `.asr` is fsynced (file and directory) and recorded in the catalog; the Ogg is converted afterwards by one background worker and consumers see the recording only when both files are durable (`"ogg":false` means conversion pending). A failed conversion keeps the `.asr` and is retried by the repair pass. `200 {"status":"exists"}` the same content (SHA-256 of the body) is already stored. `409 {"status":"conflict","local_size":N}` different size or different content under that name; never overwritten. `400` bad name / size mismatch / short body. `413` over the upload limit (default 95 MiB, permanent for that file). A client that sends nothing for 60 s is dropped and its partial `.part` file is removed. Optional header `X-Content-SHA256: <64 hex>`: if it differs from the SHA-256 computed while streaming, `400 {"error":"digest_mismatch"}` and nothing is stored (`409` instead when a file of that name already exists); a malformed value is `400 {"error":"bad_digest"}`. Without the header nothing changes. |
| `GET /v1/recordings/<name>/status` (upload token; `<name>` is the upload filename, e.g. `20261201_214819.asr`) | `200 {"name":"...","asr":{"size":N,"sha256":"<64 hex>"},"ogg_ready":true,"consumers":{"downloaded":2,"processed":1}}`. `ogg_ready` is true once both files are durable and the recording is listed for consumers. The counts are the distinct consumers whose ack is at least `downloaded` / `processed` (`processed` counts toward `downloaded`); they are 0 until `ogg_ready`. `404 {"error":"not_found"}` if no `.asr` of that name is stored, `400` for a bad name, `403` for a consumer token. `Cache-Control: no-store`. Read-only: the server never deletes anything. |

`<name>` must match `^[0-9]{8}_[0-9]{6}\.asr$`. Uploads are streamed to a temporary file, fsynced, size-checked and then renamed into place.

```sh
T=$(cat recordings/.opencardmic/token)
curl http://localhost:8791/v1/ping
curl -H "Authorization: Bearer $T" http://localhost:8791/v1/health
curl -X PUT -H "Authorization: Bearer $T" --data-binary @20261128_101500.asr \
  "http://localhost:8791/v1/recordings/20261128_101500.asr?size=$(stat -c%s 20261128_101500.asr)"
```

## Consumer API (v1)

Programs that fetch recordings (for example Meeting Recorder) use their own tokens, not the phone's upload token. The contract is [../docs/consumer-api-v1.md](../docs/consumer-api-v1.md).

| Request (consumer token) | |
|---|---|
| `GET /v1/health` | adds `server_id`, `capabilities`, `consumer` |
| `GET /v1/recordings?after=<cursor>&limit=100&wait=25` | ready recordings in ready-sequence order; long-polls up to `wait` s (max 30) when caught up. `409 cursor_reset_required` for a cursor from another catalog |
| `GET /v1/recordings/<id>/files/asr` or `/ogg` | full file, `ETag: "<sha256>"`, no Range |
| `PUT /v1/recordings/<id>/ack` | `{"state":"downloaded"\|"processed","asr_sha256":...,"ogg_sha256":...}`; digest-bound, monotonic, idempotent |

Scopes are separate: the upload token gets `403` on these endpoints, a consumer token gets `403` on upload and `/v1/missing`. Limits: 4 held long-polls per consumer, 64 in total (`429` + `Retry-After: 5`).

Consumers are managed on the server host only (the catalog lives in `<dir>/.opencardmic/`, so use the same `--dir`; no restart is needed):

```sh
python3 server.py --dir ./recordings consumer add "Meeting Recorder"   # prints consumer_id and the token once
python3 server.py --dir ./recordings consumer rotate <consumer_id>     # new token; id, cursors and acks stay
python3 server.py --dir ./recordings consumer revoke <consumer_id>     # also stops a held long-poll
python3 server.py --dir ./recordings consumer list
```

Only SHA-256 hashes of consumer tokens are stored. In Docker: `docker exec opencardmic python3 /app/server.py --dir /data consumer add NAME`.

A recording becomes visible to consumers only when it is complete: the `.asr` and a validated `.ogg` are fsynced and renamed, the directory is fsynced, then the catalog row gets its ready sequence. On start the server indexes the existing `.asr`/`.ogg` pairs in the folder in the background (in filename order, hashing both files; the first run over a large folder takes a while and `/v1/recordings` serves what is indexed so far). A repair pass every 5 minutes converts `.asr` files without a valid `.ogg` and publishes them (a late conversion gets a later sequence). The consumer API needs Ogg conversion; with `--no-ogg` nothing becomes ready.

**Reverse proxy:** a long-poll holds the request for up to 30 s, so the proxy read/idle timeout must be longer than that (for example 60 s; nginx `proxy_read_timeout 60s`, Caddy `reverse_proxy { transport http { response_header_timeout 60s } }`), otherwise consumers see spurious 502/504.

## HTTPS

The server speaks plain HTTP. For anything beyond your own LAN or VPN put a reverse proxy with TLS in front of it and use its `https://` address as `--public-url`.

Caddy (automatic certificates):

```sh
caddy reverse-proxy --from rec.example.com --to 127.0.0.1:8791
```

Cloudflare Tunnel: `cloudflared tunnel --url http://localhost:8791` (quick tunnel) or a named tunnel with `service: http://localhost:8791`. Uploads are limited to 95 MiB by default (Cloudflare Free/Pro reject request bodies over 100 MB); the server answers right after the raw file is durable, so the proxy timeout is not affected by conversion.

## Security notes

- The upload token lets the phone upload recordings, check which ones are missing and read their status. It cannot list or download recordings.
- Consumer tokens can list and download recordings and acknowledge them, but cannot upload. Issue one per desktop app and revoke it with `server.py consumer revoke`.
- The token travels in a header and the pairing QR contains it: use HTTPS on the internet, and do not post the QR or the setup URI.
- To rotate the token, delete `<dir>/.opencardmic/token` (or change `OCM_TOKEN`), restart, and pair the app again.
- File names are strictly validated, so nothing can be written outside the recordings folder.

## systemd

[opencardmic-receiver.service](opencardmic-receiver.service) is an example unit. Adjust the paths, host and URL, then:

```sh
sudo cp opencardmic-receiver.service /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now opencardmic-receiver
journalctl -u opencardmic-receiver -f
```
