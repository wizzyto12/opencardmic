# opencardmic receiver

Tiny stdlib-only HTTP server. The iPhone app uploads `YYYYMMDD_HHMMSS.asr` card recordings here; the receiver stores `<stem>.asr` and converts it to `<stem>.ogg` (via `/home/wisdomnote` `wisdomnote.audio.convert_file_to_ogg`) in the Meeting Recorder folder `/mnt/c/Users/wizzy/Music/Recordings/NOTE-001`.

```
python3 receiver/opencardmic_receiver.py [--host 100.64.0.10] [--port 8791] [--dir DIR] [--wisdomnote /home/wisdomnote]
```
Env equivalents: `OCM_HOST`, `OCM_PORT`, `OCM_DIR`, `OCM_WISDOMNOTE`. If the host address is not up yet (NetBird `wt0`), it retries binding every 5 s.

## Endpoints

- `GET /health` -> `{"ok":true,"dir":"...","dir_writable":true}`
- `POST /missing` body `{"files":[{"name":"20261128_101500.asr","size":3624000}]}` -> `{"missing":[...]}` (name missing unless a file with exactly that size exists; invalid names ignored)
- `PUT /upload/<name>?size=<N>` raw body, `Content-Length` must equal N (> 0, max 500 MB)
  - `200 {"status":"exists"}` same size already stored (.ogg created if missing)
  - `409 {"status":"conflict","local_size":..}` different size stored; never overwritten
  - `201 {"status":"stored","ogg":true}` (or `"ogg":false,"ogg_error":"..."`; the .asr is kept)
  - `400` bad name / size mismatch / short body, `413` too large

```
curl http://100.64.0.10:8791/health
curl -X POST -d '{"files":[{"name":"20261128_101500.asr","size":8000}]}' http://100.64.0.10:8791/missing
curl -X PUT --data-binary @20261128_101500.asr "http://100.64.0.10:8791/upload/20261128_101500.asr?size=8000"
```

## Install (systemd)

```
sudo cp /home/note-ios/receiver/opencardmic-receiver.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now opencardmic-receiver
journalctl -u opencardmic-receiver -f
```
