<p align="center">
  <img src="design/icon/AppIcon-1024.png" width="104" height="104" alt="OpenCardMic app icon">
</p>

<h1 align="center">OpenCardMic</h1>

<p align="center">
  Copy recordings from AI recording cards to your own server.
</p>

<p align="center">
  <a href="#install">Install on iPhone</a> ·
  <a href="#compatible-devices">Compatible devices</a> ·
  <a href="#run-the-server">Run the server</a> ·
  <a href="#development">Development</a>
</p>

OpenCardMic is an iPhone app for AI recording cards: the credit-card-sized Bluetooth voice recorders that come with a companion app. It copies their recordings over Bluetooth and uploads them to a server you run.

The server keeps the original files and makes playable Ogg Opus copies. A desktop app can fetch them for transcription or archiving. This repository contains the iPhone app and server; you choose the transcription software.

**Unofficial and not affiliated with any card manufacturer.** So far, testing covers one physical card. Check the [Bluetooth protocol](#compatible-devices) before trying another. The phone never deletes recordings from the card.

## A look at the app

Screenshot placeholders below. Real iPhone captures will replace them after the next build.

<p align="center">
  <img src="docs/images/screenshot-home.png" width="160" alt="Screenshot pending: Home, paired card ready to sync">
  <img src="docs/images/screenshot-sync.png" width="160" alt="Screenshot pending: Sync, download and upload progress">
  <img src="docs/images/screenshot-settings.png" width="160" alt="Screenshot pending: Settings, device and server configuration">
  <img src="docs/images/screenshot-pairing.png" width="160" alt="Screenshot pending: Server pairing, QR setup">
</p>

## What it does

- Identifies your paired card by serial number.
- Scans a server QR code to fill in its address and upload token.
- Uploads each completed file while the next recording downloads over Bluetooth.
- Keeps the original `.asr` alongside a playable `.ogg`. Conversion uses Python and does not need ffmpeg.
- Notifies desktop apps of new recordings through long-polling, without an inbound port or webhook receiver on the desktop.

The server tracks recordings in a durable SQLite catalog. Retrying an upload with the same name and content is safe. If the content differs, the server rejects it and keeps the existing file.

Each desktop app gets its own consumer token. It can read recordings and acknowledge its progress, but cannot upload or delete them.

## How it works

Record on the card, then open OpenCardMic. The phone connects over Bluetooth LE and compares the card's file list with the server. It downloads missing recordings and starts uploading each completed file while the next one downloads.

The server saves the raw audio and wraps its Opus packets in an Ogg container. Once both files are durable, it lists the recording for consumers. Your desktop app can then download and verify both copies.

The desktop app acknowledges a download by sending the SHA-256 digests of both files. An acknowledgment records progress without deleting anything on the server or card.

Keep OpenCardMic open during a sync. iOS may interrupt a long Bluetooth transfer when the app is in the background.

## Compatible devices

AI recording cards come with different firmware and companion apps. OpenCardMic needs the Bluetooth protocol and audio format described below. The chip is unknown, so there is no processor-based compatibility list.

### Tested cards

| Firmware | Test coverage |
| --- | --- |
| `v19.29.26` | One physical AI recording card |

Other cards have not been tested. A matching case or Bluetooth name is not enough to confirm support.

### Check your card

Close the companion app first. The tested card stops advertising while connected. Open a BLE scanner such as [nRF Connect](https://www.nordicsemi.com/Products/Development-tools/nRF-Connect-for-mobile) or [LightBlue](https://punchthrough.com/lightblue/), then check:

1. Connect to the card and inspect its GATT services. Look for primary service `6e400001-b5a3-f393-e0a9-e50e24dcca9e` and these characteristics. All share the suffix `-b5a3-f393-e0a9-e50e24dcca9e`.

   | UUID prefix | Required role |
   | --- | --- |
   | `6e400002` | Notify: command responses |
   | `6e400003` | Write: commands |
   | `6e400006` | Notify: recording file data |

   The UUIDs resemble Nordic UART. Check the directions: here `0002` notifies and `0003` accepts writes.

2. Inspect the manufacturer data. It contains a client ID followed by a 16-character serial field. OpenCardMic recognizes the client IDs `SZDJiang` and `dNCPdSgm`. Scanners may show the first two ASCII bytes separately as company ID `0x5a53` (`SZ`) or `0x4e64` (`dN`). The app uses the serial to identify the card.
3. If you can export an original recording, check its format. The app expects `YYYYMMDD_HHMMSS.asr` files containing headerless 80-byte Opus packets. Each packet holds 20 ms of audio: 4,000 bytes/s, about 32 kbps. A BLE scanner cannot confirm the file format.

Matching these checks makes a card worth testing. Confirm it by transferring a recording and playing it. A different protocol or audio format needs code changes.

Disconnect the scanner before opening OpenCardMic. The app uses Bluetooth LE without a pairing PIN or OS-level bonding. It does not use the card's Wi-Fi transfer mode.

If you test another card, [report the result](https://github.com/wizzyto12/opencardmic/issues). Include its product name, firmware and the checks above, plus whether a recording transferred and played correctly. An advertised name or serial prefix can help identify the hardware. Leave out the full serial and any private recordings or credentials.

## Install

You need an iPhone running **iOS 16 or later**, a compatible AI recording card and a server the phone can reach.

1. Open [Build OpenCardMic in GitHub Actions](https://github.com/wizzyto12/opencardmic/actions/workflows/build.yml).
2. Sign in to GitHub, choose a successful run and download the **OpenCardMic-ipa** artifact. Unzip it to get `OpenCardMic.ipa`.
3. Sign and install the IPA with [Sideloadly](https://sideloadly.io/) on your computer, or import it into [AltStore Classic](https://altstore.io/). The artifact is unsigned and cannot be installed by tapping it.
4. Follow your sideloading tool's instructions for trusting the app and enabling Developer Mode if prompted.

With a free Apple ID, sideloaded apps normally need re-signing or refreshing every **7 days**. Follow the tool's refresh instructions before the signing period expires.

If no artifact is available, a maintainer can start a build. You can also fork the repository and [build it yourself](#development).

## Run the server

The receiver runs on Python 3.9+ with standard-library modules only. The included Docker image uses Python 3.12.

From a checkout of this repository:

```sh
docker build -t opencardmic receiver/
```

Set up an HTTPS reverse proxy or tunnel that forwards to the receiver, then start the container. Replace `https://rec.example.com` with your server's address:

```sh
docker run -d --name opencardmic --restart unless-stopped -p 127.0.0.1:8791:8791 -v opencardmic-data:/data -e OCM_PUBLIC_URL=https://rec.example.com opencardmic
```

This command binds HTTP to the Docker host's loopback interface. Run the proxy or tunnel on that host. `OCM_PUBLIC_URL` only supplies the address for phone pairing; you must configure DNS and HTTPS separately.

The named volume keeps your data when you replace the container, including the upload token and catalog. Back up the whole volume, including `.opencardmic/`.

The image runs as UID `10001`. If you use a host-directory bind mount, that UID needs write access to the directory.

Display the phone's pairing QR:

```sh
docker exec -it opencardmic python3 /app/server.py qr --dir /data
```

Open server setup in the app and scan the code. The server also has a `/setup` page, accessible over a direct loopback connection or with the upload token. See the [pairing instructions](receiver/README.md#pairing).

**The QR code contains a credential. Do not share it or include it in screenshots.**

Add your card in the app, check its serial and start a sync. Close the companion app if the card does not appear.

The [receiver guide](receiver/README.md) covers plain Python, Docker Compose and server configuration. You can also run the receiver as a TrueNAS Custom App with persistent storage. Cloudflare Tunnel can provide an HTTPS address without router port forwarding.

### Connect a desktop app

Create a separate consumer token on the server:

```sh
docker exec opencardmic python3 /app/server.py --dir /data consumer add "Desktop transcription"
```

Save the token when the command prints it. The server stores only its hash. Give your desktop app this consumer token and the server URL. Keep the upload token for the phone.

Consumers can list ready recordings, download the original and Ogg files, and acknowledge `downloaded` or `processed` states. They can long-poll for new files and resume from a cursor. You can rotate or revoke each consumer's token independently.

The [consumer API v1 contract](docs/consumer-api-v1.md) describes the requests and responses. Leave Ogg conversion enabled: consumers only see recordings with a completed Ogg file.

## Limitations

- The phone never sends the card's delete command. Syncing does not free space on the card.
- Transfers use Bluetooth LE. Wi-Fi transfer is not supported.
- The receiver serves plain HTTP. Use HTTPS through a reverse proxy or tunnel for access beyond a trusted LAN or VPN.
- The default upload limit is 95 MiB per recording. A larger limit also requires a proxy that accepts the larger request.
- Serial matching prevents accidental selection of another card. The Bluetooth protocol has no pairing secret, so a serial number is not an authentication credential.
- Back up the server. Keeping the card's recordings does not protect against losing the card and server data.

Work in progress includes a Stop control for transfers, releasing the Bluetooth connection for another app, and automatic call recording.

## Development

The iPhone app uses SwiftUI and CoreBluetooth. XcodeGen and xtool share the same app sources.

```sh
git clone https://github.com/wizzyto12/opencardmic.git
cd opencardmic
```

### GitHub Actions

Open the [Build OpenCardMic workflow](.github/workflows/build.yml) in your fork. If you have dispatch permission here, you can use this repository instead. Select **Run workflow** and the branch to build.

The workflow generates the Xcode project, builds an unsigned Release app on a macOS runner and packages `OpenCardMic.ipa`. Artifacts are named `OpenCardMic-ipa` and `OpenCardMic-logs`.

Check **Also run unit tests on the simulator** to include the app's tests; they are off by default. Builds run only when dispatched, never on push.

### Linux or WSL with xtool

Install Swift and [xtool](https://github.com/xtool-org/xtool) using its Linux instructions. The iOS SDK comes from an **Xcode `.xip` download**. Apple requires an Apple ID and acceptance of its license to download it.

Install the SDK and check that Swift finds it:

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

The script runs `xtool dev build --ipa -c release` in `xtool/`. Always pass an output path; the default points to the maintainer's Windows Downloads folder. xtool can build the unsigned IPA without an Apple login. You still need to sign it before installing.

The Swift package in `xtool/` links to `app/Sources/OpenCardMic`. Make app changes in those shared sources.

### macOS with Xcode

Install Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen), then generate the project:

```sh
cd app
xcodegen generate
open OpenCardMic.xcodeproj
```

The project disables signing by default. To run on your iPhone from Xcode, set your signing team and enable signing locally. Unit tests can run in a simulator. Bluetooth transfers need a physical phone and card.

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

In bug reports, include the steps to reproduce and the build you installed. Add the iOS version and your card's model and firmware. Remove credentials, full serials, private URLs and recording details from any logs.

For protocol changes, say what you tested on hardware and what you inferred from code. Add parser and error-case tests. Keep the command allowlist: syncing must never delete recordings from the card.

Before a large pull request for hardware support or API changes, [open an issue](https://github.com/wizzyto12/opencardmic/issues) to discuss it. For UI changes, include real iPhone screenshots and list the states you checked.

## License

[MIT](LICENSE).
