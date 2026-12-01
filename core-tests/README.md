# core-tests

Linux test harness for the Foundation-only part of the iPhone app. Every file under `Sources/OpenCardMic` and
`Tests/OpenCardMicCoreTests` is a symlink into `app/`, so there is one copy of the code. The module is named
`OpenCardMic`, so the app's own tests (`@testable import OpenCardMic`) run unchanged.

    ./run-tests.sh        # swiftc + XCTest, no SwiftPM (swift test could not find swiftc on the WSL toolchain)
    swift test            # works on a normal Swift install

UI, CoreBluetooth, Security and URLSession code (SyncController, CardSession, Uploader, views) is not covered
here; it needs an iOS build.
