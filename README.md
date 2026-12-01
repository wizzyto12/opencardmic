
## Local iOS build (xtool, no GitHub)

Builds an unsigned `OpenCardMic.ipa` on this WSL machine; sign and install it with Sideloadly.

- Toolchain: Swift 6.4.3 in `/opt/swift` (symlinked into `/usr/local/bin`), xtool 1.24.0 in `/opt/xtool` (`/usr/local/bin/xtool`).
- Build config: `xtool/` (`Package.swift`, `xtool.yml`, `Info.plist`). `xtool/Sources/OpenCardMic` is a symlink to `app/Sources/OpenCardMic`, so the app sources are shared with the Xcode/CI project.
- One-time SDK setup: download `Xcode_27.1.xip` from https://developer.apple.com/download/all/?q=Xcode (Apple ID needed), put it in `C:\Users\wizzy\Downloads`, then run `xtool sdk install /mnt/c/Users/wizzy/Downloads/Xcode_27.1.xip`. It needs about 40 GB free temporarily. No `xtool setup` and no Apple login are needed.
- Build: `scripts/build-local.sh`. The result is `C:\Users\wizzy\Downloads\OpenCardMic.ipa`.

## Server

Recordings are uploaded to a self-hosted OpenCardMic server: one Python file (`receiver/server.py`, stdlib only) or a Docker image. It stores the `.asr` files plus converted `.ogg`, uses a secret token for auth and pairs with the app by QR code. See [receiver/README.md](receiver/README.md).
