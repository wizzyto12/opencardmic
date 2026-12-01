<p align="center">
  <img src="design/icon/AppIcon-1024.png" width="104" height="104" alt="OpenCardMic app icon">
</p>

<h1 align="center">OpenCardMic</h1>

<p align="center">
  An iPhone bridge from your recorder to your own server.
</p>

<p align="center">
  <a href="#install">Install on iPhone</a> ·
  <a href="#compatible-devices">Compatible devices</a> ·
  <a href="#run-the-server">Run the server</a> ·
  <a href="#development">Development</a>
</p>

OpenCardMic copies recordings from a WisdomNote / AI Note NOTE-001 card to your own server, using your iPhone as the Bluetooth bridge. The server keeps the original files and makes playable Ogg Opus copies. Your desktop app can then fetch new recordings for transcription or archiving.

You choose where the audio goes and what processes it. This project includes the iPhone app and the self-hosted receiver; transcription happens in a separate app.

**Unofficial and not affiliated with the device maker.** Only one recorder model and firmware have been tested so far. The phone never deletes recordings from the card.

## A look at the app

These are screenshot placeholders, not pictures of the app. Real captures will replace them after the next device build.

<p align="center">
  <img src="docs/images/screenshot-home.png" width="160" alt="Screenshot pending: Home, paired recorder ready to sync">
  <img src="docs/images/screenshot-sync.png" width="160" alt="Screenshot pending: Sync, download and upload progress">
  <img src="docs/images/screenshot-settings.png" width="160" alt="Screenshot pending: Settings, device and server configuration">
  <img src="docs/images/screenshot-pairing.png" width="160" alt="Screenshot pending: Server pairing, QR setup">
</p>

## What it does

- Pairs with the recorder you choose by serial number, rather than connecting to whichever nearby device answers first.
- Scans a server QR code to fill in its address and upload token.
- Uploads each completed file while the next recording downloads over Bluetooth.
- Keeps the original `.asr` alongside a playable `.ogg`, using a Python-only converter with no ffmpeg dependency.
- Lets desktop apps wait for new recordings through long-polling. The desktop needs no inbound port or webhook receiver.

The receiver keeps a durable SQLite catalog. Repeating an upload with the same name and content is safe; different content under that name is rejected rather than overwritten. Desktop consumers get separate tokens that can read recordings and acknowledge their own progress, but cannot upload or delete recordings.

## How it works

1. Record on the card as usual.
2. Open OpenCardMic on your iPhone. It connects over Bluetooth LE, lists the recordings and checks which files your server is missing.
3. The phone downloads missing recordings and uploads completed files to the receiver.
4. The receiver saves the raw audio, wraps the Opus packets in an Ogg container and publishes the completed recording to its catalog.
5. A consumer, such as a desktop transcription app, fetches the files and acknowledges the copies it verified.

A consumer acknowledgment includes the SHA-256 digests of both files. It records progress against those exact copies; it does not delete anything on the server or the card.

Keep the app open during a sync. Do not rely on iOS to finish a long Bluetooth transfer after you background the app.

## Compatible devices

Compatibility depends on the Bluetooth protocol and recording format, **not a known processor or chip**. The chip has not been identified. A similar-looking card, an “AI recorder” label or a Nordic-style service UUID alone does not establish compatibility.

### Tested devices

| Recorder | Firmware | Result |
| --- | --- | --- |
| AI Note / WisdomNote NOTE-001 | `v19.29.26` | Tested on one physical card |

The tested card advertised as `AI Note-ACC4`, had a serial beginning `RP3010…`, and used the vendor's Wisdomuse app (`com.szdigital.globalwisdom`). This is the only hardware/firmware combination verified live.

### Check another recorder

Close the vendor app first: the tested card stops advertising while connected. Use a BLE scanner such as [nRF Connect](https://www.nordicsemi.com/Products/Development-tools/nRF-Connect-for-mobile) or [LightBlue](https://punchthrough.com/lightblue/).

1. Look for an advertised name such as `AI Note-XXXX`. Treat the name as a hint, not proof.
2. Connect in the scanner and inspect the GATT services. Look for primary service `6e400001-b5a3-f393-e0a9-e50e24dcca9e` and the following characteristics. All share the suffix `-b5a3-f393-e0a9-e50e24dcca9e`.

   | UUID prefix | Required role |
   | --- | --- |
   | `6e400002` | Notify: command responses |
   | `6e400003` | Write: commands |
   | `6e400006` | Notify: recording file data |

   This resembles Nordic UART, but the directions are reversed: `0002` notifies and `0003` accepts writes.

3. Inspect the manufacturer data. The known client IDs are `SZDJiang` and `dNCPdSgm`, followed by the serial field (16 characters in the vendor advertisement layout). Scanners may display the first two ASCII bytes separately as the company ID: `0x5a53` for `SZ`, or `0x4e64` for `dN`. OpenCardMic uses the serial to identify the card.
4. Check the recording format if you can export an original file. The tested firmware stores `YYYYMMDD_HHMMSS.asr`: headerless 80-byte Opus packets, each representing 20 ms of audio (4,000 bytes/s, about 32 kbps). A BLE scanner alone cannot confirm this format.

If these match, the recorder is a candidate for testing, not a confirmed supported model. A different protocol or audio format needs code changes. Disconnect the scanner before trying OpenCardMic. The app uses Bluetooth LE only, without a pairing PIN or OS-level bonding; it does not use the recorder's Wi-Fi transfer mode.

### Related platforms

Vendor-code research found the `AiRecorder` SDK (`com.visualworld.qhsdr.airecorderk`) and a native library attributed to Shenzhen Ailyworld Technology Co., Ltd. The same platform appears in code associated with `com.palmzem.voicerecorder`, `com.qihoo.smartvox` and `com.aiview.sound_record`.

Other recorders using this platform may work, but none of those other products has been tested here. These are software clues, not a supported-device list or evidence of a particular chip.

If you try another model, [open a compatibility report](https://github.com/wizzyto12/opencardmic/issues) with its product name, advertised Bluetooth name, serial **prefix** and firmware version. Include which checks passed and whether a recording transferred and played correctly. Omit the full serial, private recordings and server credentials.

## Install

You need an iPhone running **iOS 16 or later**, a compatible recorder, and a server reachable from the phone.

1. Open [Build OpenCardMic in GitHub Actions](https://github.com/wizzyto12/opencardmic/actions/workflows/build.yml).
2. Choose a completed successful run and download the **OpenCardMic-ipa** artifact. GitHub requires you to sign in to download artifacts. Unzip it to get `OpenCardMic.ipa`.
3. Sign and install the IPA with [Sideloadly](https://sideloadly.io/) on your computer, or import it into [AltStore Classic](https://altstore.io/). The artifact is unsigned and cannot be installed by tapping it.
4. Follow your sideloading tool's instructions for trusting the app and enabling Developer Mode if prompted.

With a free Apple ID, sideloaded apps normally need re-signing or refreshing every **7 days**. Follow the tool's refresh instructions before the signing period expires.

If there is no available artifact, a maintainer can start the workflow manually. You can also fork the repository and run it yourself, as described under [Development](#development).

## Run the server

The receiver runs on Python 3.9+ with standard-library modules only. The included Docker image uses Python 3.12.

From a checkout of this repository:

```sh
docker build -t opencardmic receiver/
```

Set up an HTTPS reverse proxy or tunnel that forwards to the receiver, then start the container. Replace `https://rec.example.com` with the address your phone will actually use:

```sh
docker run -d --name opencardmic --restart unless-stopped -p 127.0.0.1:8791:8791 -v opencardmic-data:/data -e OCM_PUBLIC_URL=https://rec.example.com opencardmic
```

This example publishes HTTP only on the Docker host's loopback interface, for a proxy or tunnel running on that host. `OCM_PUBLIC_URL` tells the app where to connect; it does **not** create a domain, configure a tunnel or enable HTTPS.

The named volume persists recordings, the generated upload token and the catalog across container replacements. The image runs as UID `10001`. If you use a host-directory bind mount instead, make that directory writable by this UID. Back up the entire data volume, including `.opencardmic/`.

Display the phone's pairing QR:

```sh
docker exec -it opencardmic python3 /app/server.py qr --dir /data
```

In the app, open server setup and scan it. You can also use the server's `/setup` page, which requires a direct loopback connection or the upload token; see the [pairing instructions](receiver/README.md#pairing). **The QR code contains a credential. Do not share it or include it in screenshots.**

Add your recorder in the app, check its serial and start a sync. Close the vendor app if the card does not appear.

For plain-Python setup, Docker Compose, configuration flags and proxy timeouts, see the [receiver guide](receiver/README.md). A TrueNAS Custom App can run the same receiver with persistent storage; a Cloudflare Tunnel is one option for providing its HTTPS address without router port forwarding.

### Connect a desktop app

Create a separate consumer token on the server:

```sh
docker exec opencardmic python3 /app/server.py --dir /data consumer add "Desktop transcription"
```

Save the token when the command prints it; the server stores only its hash. Configure your consumer with that token and the server URL, not the phone's upload token.

Consumers can list ready recordings, download the original and Ogg files, and acknowledge `downloaded` or `processed` states. They can long-poll for new files and resume from a cursor. You can rotate or revoke each consumer's token independently.

The [consumer API v1 contract](docs/consumer-api-v1.md) defines endpoints, digests, cursors and error handling. Ogg conversion must remain enabled for recordings to become visible to consumers.

## Limits worth knowing

- The phone never sends the card's delete command. Syncing does not reclaim storage on the recorder.
- Transfers use Bluetooth LE, not the recorder's Wi-Fi mode.
- The receiver serves plain HTTP. Use HTTPS through a reverse proxy or tunnel for access beyond a trusted LAN or VPN.
- The default upload limit is 95 MiB per recording. A larger limit also requires a proxy that accepts the larger request.
- Serial matching prevents accidental selection of another card; it is not Bluetooth authentication. The recorder protocol does not require a pairing secret.
- Keep backups. Preserving recordings on the card and server does not protect against a lost card or failed server disk.

In progress: a Stop control for transfers, releasing the Bluetooth connection for another app, and automatic call recording. These are not listed as finished features.

## Development

The iPhone app uses SwiftUI and CoreBluetooth. XcodeGen and xtool share the same app sources.

```sh
git clone https://github.com/wizzyto12/opencardmic.git
cd opencardmic
```

### GitHub Actions

Use the [Build OpenCardMic workflow](.github/workflows/build.yml) in your fork, or in this repository if you have permission to dispatch it. Select **Run workflow** and the branch to build.

The workflow generates the Xcode project, builds an unsigned Release app on a macOS runner and packages `OpenCardMic.ipa`. Artifacts are named `OpenCardMic-ipa` and `OpenCardMic-logs`.

Enable **Also run unit tests on the simulator** when dispatching to run the app's unit tests. Tests are off by default. This workflow is manual only; pushing a commit does not trigger a build.

### Linux or WSL with xtool

Install Swift and [xtool](https://github.com/xtool-org/xtool) using its current Linux instructions. You also need Apple's iOS SDK from an **Xcode `.xip` download**, which requires an Apple ID and acceptance of Apple's license. xtool does not remove that requirement.

Install a compatible SDK and confirm it is available:

```sh
xtool sdk install /path/to/Xcode.xip
swift sdk list
# Should include: darwin
```

Build from the repository root with an explicit output path:

```sh
mkdir -p build
scripts/build-local.sh "$PWD/build/OpenCardMic.ipa"
```

The script runs `xtool dev build --ipa -c release` in `xtool/`. Pass the output path: the script's default is a maintainer-specific Windows Downloads folder. Building this unsigned IPA does not require signing into Apple through xtool; installing it still requires signing.

The Swift package in `xtool/` links to `app/Sources/OpenCardMic`. Edit the shared sources rather than making a second copy.

### macOS with Xcode

Install Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen), then generate the project:

```sh
cd app
xcodegen generate
open OpenCardMic.xcodeproj
```

The project configuration disables signing for unsigned builds. To run on a physical iPhone from Xcode, configure your signing team and enable signing locally. A simulator can run unit tests, but real Bluetooth transfers need a physical phone and recorder.

### Receiver tests

From the repository root:

```sh
python3 -m unittest discover -s receiver/tests
```

Read the [receiver documentation](receiver/README.md) before changing persistence or authentication, and the [consumer contract](docs/consumer-api-v1.md) before changing the API.

### Project layout

```text
app/
  Sources/OpenCardMic/    SwiftUI app, BLE protocol and sync
  Tests/OpenCardMicTests/ App unit tests
  project.yml            XcodeGen project definition
xtool/                   SwiftPM package and xtool configuration
scripts/build-local.sh   Local unsigned IPA build
receiver/                Python server, catalog, Docker and tests
docs/consumer-api-v1.md   Consumer API contract
docs/images/             README screenshots and capture notes
design/icon/             App icon sources
deploy/                  Deployment notes
.github/workflows/       Manual iOS build workflow
```

## Contributing

Bug reports are most useful with steps to reproduce, the iOS version, recorder model and firmware, and the build you installed. Remove tokens, full serial numbers, private URLs and recording contents from logs before posting them.

For protocol changes, distinguish observations from a real device from assumptions based on vendor code. Add tests for parsers and error cases. Preserve the command allowlist and the rule that syncing never deletes recordings from the card.

Discuss new hardware support or API changes in an [issue](https://github.com/wizzyto12/opencardmic/issues) before a large pull request. For UI changes, include real iPhone captures and say which states you checked.

## License

No license has been selected yet. This repository does not currently include a `LICENSE` file.
