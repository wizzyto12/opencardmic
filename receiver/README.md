# OpenCardMic server

A small self-hosted server that receives recordings from the OpenCardMic iPhone app and keeps them in one folder. For every recording `YYYYMMDD_HHMMSS.asr` it also writes a playable `YYYYMMDD_HHMMSS.ogg` (Ogg Opus, converted by pure Python code, no ffmpeg). Other programs can pick the files up from that folder.

- One file, `server.py`, Python 3.9+ standard library only. Docker image included.
- Auth is a single secret token (`Authorization: Bearer ...`). No accounts.
- The app is paired by scanning a QR code that carries the server URL and the token.

## Quick start

### Docker

```sh
docker build -t opencardmic receiver/
docker run -d --name opencardmic --restart unless-stopped \
  -p 8791:8791 -v "$PWD/recordings:/data" \
  -e OCM_PUBLIC_URL=https://rec.example.com \
  opencardmic
docker logs opencardmic        # shows the pairing QR code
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
| `--no-ogg` | `OCM_OGG=0` | convert | Keep only `.asr`. |
| `--qr-invert` | | | Terminal QR for light-background terminals (default suits dark ones). |

The `.opencardmic/` subfolder holds only the token; tools that scan the recordings folder for `.asr`/`.ogg` files ignore it.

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
| `PUT /v1/recordings/<name>?size=N` raw body, `Content-Length` = N | `201 {"status":"stored","ogg":true}` new file (`"ogg":false,"ogg_error":"..."` if conversion failed; the `.asr` is kept). `200 {"status":"exists"}` same size already stored. `409 {"status":"conflict","local_size":N}` different size stored; never overwritten. `400` bad name / size mismatch / short body. `413` over 500 MB. |

`<name>` must match `^[0-9]{8}_[0-9]{6}\.asr$`. Uploads are streamed to a temporary file, fsynced, size-checked and then renamed into place.

```sh
T=$(cat recordings/.opencardmic/token)
curl http://localhost:8791/v1/ping
curl -H "Authorization: Bearer $T" http://localhost:8791/v1/health
curl -X PUT -H "Authorization: Bearer $T" --data-binary @20261128_101500.asr \
  "http://localhost:8791/v1/recordings/20261128_101500.asr?size=$(stat -c%s 20261128_101500.asr)"
```

## HTTPS

The server speaks plain HTTP. For anything beyond your own LAN or VPN put a reverse proxy with TLS in front of it and use its `https://` address as `--public-url`.

Caddy (automatic certificates):

```sh
caddy reverse-proxy --from rec.example.com --to 127.0.0.1:8791
```

Cloudflare Tunnel: `cloudflared tunnel --url http://localhost:8791` (quick tunnel) or a named tunnel with `service: http://localhost:8791`. Upload bodies can be large (up to 500 MB), so keep the proxy's body-size and timeout limits generous.

## Security notes

- The token is the only credential. Anyone who has it can upload recordings and read the server name and free disk space. Recordings cannot be listed or downloaded through the API.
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
